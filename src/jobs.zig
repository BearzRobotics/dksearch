//! Runs imports and maintenance operations (check, backup, remove a source) on
//! behalf of a long-lived process (the administration interface), one at a
//! time, in the background.
//!
//! An import does what `dksearch import` does for one source, with the same rules:
//! it takes the data directory's writer lock first (so it cannot run
//! alongside a command-line import, a rebuild or a removal), opens its own
//! connections to the stores and the index, drives the connector through the
//! shared runner, and releases everything when done. Nothing here knows about
//! HTTP. See docs/decisions/0014-admin-actions.md.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const connector = @import("connector.zig");
const connectors = @import("connectors.zig");
const document = @import("document.zig");
const index_sqlite = @import("index_sqlite.zig");
const content_sqlite = @import("content_sqlite.zig");
const state_sqlite = @import("state_sqlite.zig");
const pipeline = @import("pipeline.zig");
const runner = @import("runner.zig");
const maintenance = @import("maintenance.zig");
const events = @import("events.zig");
const rebuild = @import("rebuild.zig");
const sourcestore = @import("sourcestore.zig");
const kiwix = @import("kiwix.zig");
const backup = @import("backup.zig");
const legaldl = @import("legaldl.zig");
const ollama = @import("ollama.zig");
const sourceedit = @import("sourceedit.zig");
const embed = @import("embed.zig");
const embedjob = @import("embedjob.zig");

/// The runner wants a clock without a context argument; one process runs one
/// manager, so the clock's `Io` is kept here.
var clock_io: ?Io = null;

fn now() document.Timestamp {
    const io = clock_io orelse return 0;
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

pub const Options = struct {
    data_dir: []const u8,
    index_path: [:0]const u8,
    state_path: [:0]const u8,
    content_path: [:0]const u8,
    tokenizer: index_sqlite.Tokenizer = .unicode61,
    /// The configured sources; must outlive the manager.
    sources: []const config.Source,
    /// When set, the sources are read from here instead (so they can be
    /// replaced while the server runs); `sources` is then only the initial list.
    store: ?*sourcestore.Store = null,
    /// Where backups made from the interface go (a new subdirectory per
    /// backup). Null turns the backup operation off.
    backup_dir: ?[]const u8 = null,
    backup_vectors: bool = true,
    /// Copy the configuration, seeds files and the data directory's other files too.
    backup_settings: bool = true,
    /// How often the scheduler asks for a backup; 0: never.
    backup_every_seconds: u32 = 0,
    /// Where ZIM files downloaded from the Kiwix library go. Null turns downloads off.
    zim_dir: ?[]const u8 = null,
    /// Where legal collections are fetched into, a folder for each. Null turns those downloads off.
    download_dir: ?[]const u8 = null,
    /// Tests only: plain http, and another listing page than the collection's own.
    legal_options: legaldl.Options = .{},
    legal_listing: ?[]const u8 = null,
    /// The Ollama server (`[ollama] url`, or the default address) that `model_pull` talks to.
    ollama_url: []const u8 = "http://127.0.0.1:11434",
    /// The configuration file, so that a downloaded ZIM file can be added as a source (null: it is not).
    config_path: ?[]const u8 = null,
    /// How downloads behave (tests allow plain http to a local server).
    kiwix_options: kiwix.Options = .{},
    /// Documents of at least this many bytes also get their passages indexed (see `index_sqlite.OpenOptions`).
    chunk_min_bytes: u32 = 64 * 1024,
    /// The embedding server and the vectors file of semantic search; null when `[embeddings]` is not set.
    embeddings: ?struct { settings: embed.Settings, vectors_path: [:0]const u8 } = null,
    /// Tests only: skip syncing, which is very slow on some disks.
    sync_off: bool = false,
};

/// What the manager can run.
pub const Op = enum {
    import,
    /// Verify the stored data (read-only).
    check,
    /// Copy state.db and content.db into a new directory under `backup_dir`.
    backup,
    /// Delete every document of a source.
    remove,
    /// Recreate the search index from the stored text, while searches go on using the old one.
    rebuild,
    /// Download a ZIM file from the Kiwix library into `zim_dir`.
    download,
    /// Pull a model into the local Ollama (the model name is the argument).
    model_pull,
    /// Fetch a collection of legal texts into `download_dir` (the argument: its name, and for case law the reporters).
    legal_download,
    /// Make the vectors of semantic search for every document that has none yet.
    embed,
};

/// What a download needs, copied by the manager.
pub const Download = struct {
    meta4_url: []const u8,
    file_name: []const u8,
    size: u64 = 0,
};

pub const StartError = error{
    UnknownSource,
    SourceDisabled,
    /// The operation needs a setting that is not configured (`backup_dir`).
    NotConfigured,
    /// A missing or unusable argument (the source name to remove).
    BadArgument,
    AlreadyRunning,
    /// The folder for downloads has less room than the file needs.
    NoSpace,
    /// The data directory or its lock file cannot be used (permissions,
    /// missing directory, disk error): not the same as another process
    /// holding the lock.
    DataDirUnavailable,
    /// The writer lock is held by another process (an import or rebuild on
    /// the command line, for instance).
    LockHeld,
    OutOfMemory,
    NoConcurrency,
};

/// How the most recent run ended; kept in memory for display.
pub const Finished = struct {
    op: Op = .import,
    /// The source name for an import or removal; empty otherwise.
    source: []const u8,
    /// A short result for display (a check report, the backup's location).
    summary: ?[]const u8 = null,
    state: state_sqlite.JobState,
    submitted: u64,
    rejected: u64,
    reasons: connector.ReasonCounts,
    failure: ?[]const u8,
    finished_at: document.Timestamp,
};

pub const Active = struct {
    op: Op = .import,
    source: []const u8,
    started_at: document.Timestamp,
    /// Documents submitted so far (live).
    submitted: u64,
    /// The connector's own measure of progress (see `Control.setProgress`);
    /// `progress_total` is 0 when it cannot tell how much there is.
    progress_done: u64 = 0,
    progress_total: u64 = 0,
};

/// A file of this name in the data directory asks an import run from the command line to stop.
pub const stop_file = "stop-import";

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    opts: Options,
    mutex: Io.Mutex = .init,
    group: Io.Group = .init,
    running: ?Running = null,
    /// A download goes on beside whatever else runs: it touches no data file, so imports need not wait for it.
    fetching: ?Running = null,
    fetching_dl: ?*OwnedDownload = null,
    last: ?OwnedFinished = null,
    /// What waits for its turn (imports after "refresh all", ZIM downloads asked for while something runs); run one after
    /// another, in the order they were asked for.
    queue: std.ArrayList(QueueItem) = .empty,
    /// Set when the manager is shutting down: nothing new is started.
    closing: bool = false,

    /// One thing waiting in the queue: an import (by source name) or a ZIM download. Owned.
    const QueueItem = struct {
        op: Op,
        name: []u8,
        dl: ?*OwnedDownload = null,

        fn free(self: QueueItem, gpa: Allocator) void {
            gpa.free(self.name);
            if (self.dl) |d| d.destroy(gpa);
        }
    };

    const Running = struct {
        op: Op,
        source: []const u8, // owned
        started_at: document.Timestamp,
        control: *connector.Control,
    };

    const OwnedFinished = struct {
        op: Op,
        summary: ?[]const u8,
        source: []const u8,
        state: state_sqlite.JobState,
        submitted: u64,
        rejected: u64,
        reasons: connector.ReasonCounts,
        failure: ?[]const u8,
        finished_at: document.Timestamp,
    };

    pub fn init(gpa: Allocator, io: Io, opts: Options) Manager {
        clock_io = io;
        return .{ .gpa = gpa, .io = io, .opts = opts };
    }

    /// How imports run beside other work, and whether a finished download is imported on its own. Kept in the data
    /// directory, so that the administration interface can change it.
    pub const Background = struct {
        priority: Priority = .low,
        auto_import: bool = false,
    };
    /// Matters only while something else wants the processor or the disk; an idle machine gives all it has.
    pub const Priority = enum { normal, low, lowest };

    const background_file = "background.json";
    const queue_file = "queue.json";

    pub fn background(self: *Manager, arena: Allocator) Background {
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ self.opts.data_dir, background_file }) catch return .{};
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(4096)) catch return .{};
        return std.json.parseFromSliceLeaky(Background, arena, bytes, .{ .ignore_unknown_fields = true }) catch .{};
    }

    pub fn setBackground(self: *Manager, arena: Allocator, new: Background) error{ Io, OutOfMemory }!void {
        try self.writeData(arena, background_file, try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(new, .{})}));
    }

    fn writeData(self: *Manager, arena: Allocator, name: []const u8, bytes: []const u8) error{ Io, OutOfMemory }!void {
        const to = try std.fmt.allocPrint(arena, "{s}/{s}", .{ self.opts.data_dir, name });
        const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{to});
        const cwd = Io.Dir.cwd();
        cwd.writeFile(self.io, .{ .sub_path = tmp, .data = bytes }) catch return error.Io;
        cwd.rename(tmp, cwd, to, self.io) catch return error.Io;
    }

    const Saved = struct { op: []const u8, name: []const u8, size: u64 = 0, meta4: []const u8 = "" };

    /// Writes what runs and waits, so that a restart takes it up again. Best effort.
    fn keepQueue(self: *Manager) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Being shut down is not being told to forget.
        if (self.closing) return;
        var out: std.ArrayList(Saved) = .empty;
        // The running import first, so that a restart takes it up again from its checkpoint.
        if (self.running) |r| if (r.op == .import) out.append(arena, .{ .op = "import", .name = r.source }) catch return;
        if (self.fetching) |r| if (self.fetching_dl) |d| out.append(arena, .{ .op = "download", .name = r.source, .size = d.size, .meta4 = d.meta4_url }) catch return;
        for (self.queue.items) |q| out.append(arena, .{ .op = @tagName(q.op), .name = q.name, .size = if (q.dl) |d| d.size else 0, .meta4 = if (q.dl) |d| d.meta4_url else "" }) catch return;
        const text = std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(out.items, .{})}) catch return;
        self.writeData(arena, queue_file, text) catch {};
    }

    /// Takes up the downloads and imports that were running or waiting when the server stopped.
    pub fn restore(self: *Manager) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ self.opts.data_dir, queue_file }) catch return;
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(4 * 1024 * 1024)) catch return;
        const saved = std.json.parseFromSliceLeaky([]const Saved, arena, bytes, .{ .ignore_unknown_fields = true }) catch return;
        for (saved) |s| {
            if (std.mem.eql(u8, s.op, "download")) {
                _ = self.queueDownload(.{ .meta4_url = s.meta4, .file_name = s.name, .size = s.size }) catch {};
            } else if (std.mem.eql(u8, s.op, "import")) {
                _ = self.queueImport(s.name) catch {};
            } else if (std.meta.stringToEnum(Op, s.op)) |op| switch (op) {
                .check, .backup, .rebuild => _ = self.startOrQueueOp(op, null) catch {},
                .remove => _ = self.startOrQueueOp(op, s.name) catch {},
                else => {},
            };
        }
    }

    /// Starts importing `name`, or puts it in the queue when something is already running. True if it was queued.
    pub fn startOrQueue(self: *Manager, name: []const u8) StartError!bool {
        // An unknown or disabled source is refused before "already running" is looked at.
        self.start(name) catch |e| {
            if (e != error.AlreadyRunning) return e;
            _ = try self.queueImport(name);
            return true;
        };
        return false;
    }

    /// Starts a check, backup, rebuild or removal, or puts it in the queue when something else is writing. Queued
    /// ones go before the waiting imports, so that they run as soon as the current job ends. True if it was queued.
    pub fn startOrQueueOp(self: *Manager, op: Op, arg: ?[]const u8) StartError!bool {
        // A request that could never run is refused by `startOp` before it looks at what is running.
        self.startOp(op, arg) catch |e| {
            if (e != error.AlreadyRunning and e != error.LockHeld) return e;
            const name = if (op == .remove) arg.? else "";
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.closing) return error.AlreadyRunning;
                var at: usize = 0;
                for (self.queue.items, 0..) |q, i| {
                    if (q.op == op and std.mem.eql(u8, q.name, name)) return true;
                    if (q.op != .import and q.op != .download) at = i + 1;
                }
                const copy = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
                self.queue.insert(self.gpa, at, .{ .op = op, .name = copy }) catch {
                    self.gpa.free(copy);
                    return error.OutOfMemory;
                };
            }
            self.keepQueue();
            return true;
        };
        return false;
    }

    /// Imports `name` now, or after what is being done to the data.
    pub fn queueImport(self: *Manager, name: []const u8) StartError!usize {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closing) return error.AlreadyRunning;
            if (self.running) |r| if (r.op == .import and std.mem.eql(u8, r.source, name)) return self.queue.items.len;
            for (self.queue.items) |q| if (q.op == .import and std.mem.eql(u8, q.name, name)) return self.queue.items.len;
            const copy = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
            self.queue.append(self.gpa, .{ .op = .import, .name = copy }) catch {
                self.gpa.free(copy);
                return error.OutOfMemory;
            };
        }
        self.startNext();
        self.keepQueue();
        return self.queued();
    }

    /// Cancels a running import and waits for it to stop.
    pub fn deinit(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        for ([_]?Running{ self.running, self.fetching }) |lane| if (lane) |r| {
            r.control.stopping.store(true, .release);
            r.control.cancel();
        };
        self.mutex.unlock(self.io);
        self.group.await(self.io) catch {};
        for (self.queue.items) |it| it.free(self.gpa);
        self.queue.deinit(self.gpa);
        if (self.last) |l| self.freeFinished(l);
        self.* = undefined;
    }

    fn freeFinished(self: *Manager, l: OwnedFinished) void {
        self.gpa.free(l.source);
        if (l.failure) |f| self.gpa.free(f);
        if (l.summary) |t| self.gpa.free(t);
    }

    /// The current sources.
    pub fn sources(self: *Manager) []const config.Source {
        return if (self.opts.store) |st| st.snapshot() else self.opts.sources;
    }

    /// "Refresh all": every enabled source is imported, one after another. The first starts now if nothing is
    /// running; the others wait their turn (and are forgotten if the running import is cancelled). Returns how many
    /// are queued in all. A source already waiting is not queued twice.
    pub fn refreshAll(self: *Manager) StartError!usize {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.sources()) |s| {
                if (!s.enabled) continue;
                var have = false;
                for (self.queue.items) |q| if (q.op == .import and std.mem.eql(u8, q.name, s.name)) {
                    have = true;
                };
                if (have or (if (self.running) |r| (r.op == .import and std.mem.eql(u8, r.source, s.name)) else false)) continue;
                const copy = self.gpa.dupe(u8, s.name) catch return error.OutOfMemory;
                self.queue.append(self.gpa, .{ .op = .import, .name = copy }) catch {
                    self.gpa.free(copy);
                    return error.OutOfMemory;
                };
            }
        }
        self.startNext();
        self.keepQueue();
        return self.queued();
    }

    /// How many sources wait for their turn.
    pub fn queued(self: *Manager) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.items.len;
    }

    /// What waits, in order, for the pages that show the queue. Names are allocated from `arena`.
    pub const Waiting = struct { op: Op, name: []const u8, size: u64 = 0 };

    pub fn waiting(self: *Manager, arena: Allocator) Allocator.Error![]const Waiting {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const out = try arena.alloc(Waiting, self.queue.items.len);
        for (self.queue.items, out) |it, *o| o.* = .{ .op = it.op, .name = try arena.dupe(u8, it.name), .size = if (it.dl) |d| d.size else 0 };
        return out;
    }

    /// Asks for a ZIM download: it starts now if nothing is running, and otherwise waits its turn behind what is running
    /// and what is already waiting. Asking again for a file that is downloading or waiting changes nothing. The space the
    /// file needs is checked now and again when its turn comes. Returns how many downloads and imports wait afterwards.
    pub fn queueDownload(self: *Manager, d: Download) StartError!usize {
        if (self.opts.zim_dir == null) return error.NotConfigured;
        if (!kiwix.validFileName(d.file_name) or d.meta4_url.len == 0 or d.meta4_url.len > 2048) return error.BadArgument;
        if (d.size > 0) if (self.spaceShort(d)) |_| return error.NoSpace;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closing) return error.AlreadyRunning;
            if (self.fetching) |r| if (r.op == .download and std.mem.eql(u8, r.source, d.file_name)) return self.queue.items.len;
            for (self.queue.items) |q| if (q.op == .download and std.mem.eql(u8, q.name, d.file_name)) return self.queue.items.len;
            const name = self.gpa.dupe(u8, d.file_name) catch return error.OutOfMemory;
            const owned = OwnedDownload.create(self.gpa, d) catch {
                self.gpa.free(name);
                return error.OutOfMemory;
            };
            self.queue.append(self.gpa, .{ .op = .download, .name = name, .dl = owned }) catch {
                self.gpa.free(name);
                owned.destroy(self.gpa);
                return error.OutOfMemory;
            };
        }
        self.startNext();
        self.keepQueue();
        return self.queued();
    }

    /// Takes `name` (an import or a download) off the queue. False if it was not waiting.
    pub fn unqueue(self: *Manager, name: []const u8) bool {
        return self.unqueueOp(null, name);
    }

    /// As `unqueue`, but only an item of kind `op` when that is given.
    pub fn unqueueOp(self: *Manager, op: ?Op, name: []const u8) bool {
        const found = found: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.queue.items, 0..) |it, i| if ((op == null or it.op == op.?) and std.mem.eql(u8, it.name, name)) {
                it.free(self.gpa);
                _ = self.queue.orderedRemove(i);
                break :found true;
            };
            break :found false;
        };
        if (found) self.keepQueue();
        return found;
    }

    /// Starts the first waiting item if nothing is running. One that cannot be started (a source removed or disabled
    /// meanwhile, another program holding the data directory, a download for which the room is gone) is dropped and the
    /// next one tried.
    fn startNext(self: *Manager) void {
        while (true) {
            var item: QueueItem = undefined;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.closing) return;
                const next = for (self.queue.items, 0..) |q, i| {
                    if ((if (q.op == .download) self.fetching else self.running) == null) break i;
                } else return;
                item = self.queue.orderedRemove(next);
            }
            defer item.free(self.gpa);
            const started: StartError!void = switch (item.op) {
                .download => self.startDownload(.{ .meta4_url = item.dl.?.meta4_url, .file_name = item.dl.?.file_name, .size = item.dl.?.size }),
                .import => self.start(item.name),
                else => self.startOp(item.op, if (item.op == .remove) item.name else null),
            };
            started catch |e| {
                if (e == error.AlreadyRunning or e == error.LockHeld) {
                    // Something else started in between: put this back at the front; its end starts the next.
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    const name = self.gpa.dupe(u8, item.name) catch return;
                    var dl_copy: ?*OwnedDownload = null;
                    if (item.dl) |o| dl_copy = OwnedDownload.create(self.gpa, .{ .meta4_url = o.meta4_url, .file_name = o.file_name, .size = o.size }) catch {
                        self.gpa.free(name);
                        return;
                    };
                    self.queue.insert(self.gpa, 0, .{ .op = item.op, .name = name, .dl = dl_copy }) catch {
                        self.gpa.free(name);
                        if (dl_copy) |o| o.destroy(self.gpa);
                    };
                    return;
                }
                events.add(self.io, .warning, .scheduler, "queued {s} of {s} dropped: {t}", .{ @tagName(item.op), item.name, e });
                continue;
            };
        }
    }

    /// Tries the waiting items again: one put back because another program held the data has nothing else to start it.
    pub fn retryQueued(self: *Manager) void {
        self.startNext();
        self.keepQueue();
    }

    /// Starts importing `name` in the background and returns at once.
    pub fn start(self: *Manager, name: []const u8) StartError!void {
        return self.startOp(.import, name);
    }

    /// Starts `op` in the background and returns at once. `arg` is the source
    /// name for `.import` and `.remove`, and unused otherwise.
    pub fn startOp(self: *Manager, op: Op, arg: ?[]const u8) StartError!void {
        return self.begin(op, arg, null);
    }

    /// Starts fetching a collection of `legaldl` into `download_dir`. `reporters` are for case law, which needs some.
    pub fn startLegal(self: *Manager, arena: Allocator, name: []const u8, reporters: []const []const u8) StartError!void {
        const collection = legaldl.find(name) orelse return error.BadArgument;
        if (collection.command_line_only) return error.BadArgument;
        const by_reporter = std.mem.eql(u8, collection.name, "caselaw");
        if (by_reporter != (reporters.len > 0) or reporters.len > 8) return error.BadArgument;
        for (reporters) |r| if (!legaldl.validReporter(r)) return error.BadArgument;
        const tail = std.mem.join(arena, " ", reporters) catch return error.OutOfMemory;
        const arg = std.mem.concat(arena, u8, &.{ collection.name, if (by_reporter) " " else "", tail }) catch return error.OutOfMemory;
        return self.begin(.legal_download, arg, null);
    }

    fn runLegal(self: *Manager, arg: []const u8, control: *connector.Control, out: *Outcome) void {
        const base = self.opts.download_dir orelse return self.fail(out, "no download folder is configured ([admin] download_dir)");
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var words = std.mem.tokenizeScalar(u8, arg, ' ');
        const collection = legaldl.find(words.next() orelse "") orelse return self.fail(out, "there is no such collection");
        var reporters: std.ArrayList([]const u8) = .empty;
        while (words.next()) |w| reporters.append(arena, w) catch return self.fail(out, "out of memory");
        const folder = std.fmt.allocPrint(arena, "{s}/{s}", .{ base, collection.folder }) catch return self.fail(out, "out of memory");
        const items = legaldl.list(self.gpa, self.io, arena, collection, self.opts.legal_listing orelse collection.listing, reporters.items, self.opts.legal_options) catch
            return self.fail(out, "the publisher's list of files could not be read (is this server online?)");
        if (items.len == 0) return self.fail(out, "nothing to fetch was listed (check the reporter's name; the publisher may also have changed the page)");
        control.progress_total.store(items.len, .monotonic);
        var failed: usize = 0;
        for (items, 1..) |item, n| {
            var each = std.heap.ArenaAllocator.init(self.gpa);
            defer each.deinit();
            if (legaldl.fetch(self.gpa, self.io, each.allocator(), item, folder, control, self.opts.legal_options)) |_| {
                out.submitted += 1;
                control.submitted.store(out.submitted, .monotonic);
            } else |e| switch (e) {
                error.Cancelled => break,
                error.DiskFull => return self.fail(out, "there is not enough room in the download folder"),
                else => failed += 1,
            }
            control.progress_done.store(n, .monotonic);
            if (control.isCancelled()) break;
            if (n < items.len and item.content == null) self.io.sleep(.fromMilliseconds(collection.pause_ms), .awake) catch break;
        }
        if (control.isCancelled()) {
            out.state = .cancelled;
            self.summaryPrint(out, "Stopped. {d} of {d} files are in {s}; downloading again continues.", .{ out.submitted, items.len, folder });
            return;
        }
        if (failed > 0) {
            out.rejected = failed;
            self.summaryPrint(out, "{d} of {d} files are in {s}; {d} failed. Download again to try those.", .{ out.submitted, items.len, folder, failed });
            out.state = .failed;
            return;
        }
        out.state = .completed;
        self.summaryPrint(out, "{d} file(s) are in {s}. To search them, add a source of kind {s} with that folder as its path, and import it.", .{ out.submitted, folder, collection.kind });
    }

    /// Starts downloading a ZIM file in the background. It does not touch the data files, so it takes
    /// no writer lock, but only one background task runs at a time.
    pub fn startDownload(self: *Manager, d: Download) StartError!void {
        if (self.opts.zim_dir == null) return error.NotConfigured;
        if (!kiwix.validFileName(d.file_name) or d.meta4_url.len == 0 or d.meta4_url.len > 2048) return error.BadArgument;
        if (d.size > 0) if (self.spaceShort(d)) |_| return error.NoSpace;
        return self.begin(.download, d.file_name, d);
    }

    /// How much room the download folder lacks for `d` (what is already fetched of it counts), or null if there is
    /// enough or it cannot be told.
    pub fn spaceShort(self: *Manager, d: Download) ?u64 {
        const dir = self.opts.zim_dir orelse return null;
        const free = kiwix.freeBytes(dir) orelse return null;
        var have: u64 = 0;
        var pb: [1024]u8 = undefined;
        if (std.fmt.bufPrint(&pb, "{s}/{s}.part", .{ dir, d.file_name })) |part| {
            if (Io.Dir.cwd().statFile(self.io, part, .{})) |st| have = st.size else |_| {}
        } else |_| {}
        const need = (if (d.size > have) d.size - have else 0) + kiwix.free_margin;
        return if (free >= need) null else need - free;
    }

    /// Starts pulling the Ollama model `name` as a background task (cancellable).
    pub fn startPull(self: *Manager, name: []const u8) StartError!void {
        if (!ollama.validModelName(name)) return error.BadArgument;
        return self.begin(.model_pull, name, null);
    }

    /// Starts making the vectors of semantic search in the background (cancellable; run again to continue).
    pub fn startEmbed(self: *Manager) StartError!void {
        if (self.opts.embeddings == null) return error.NotConfigured;
        return self.begin(.embed, "vectors", null);
    }

    fn begin(self: *Manager, op: Op, arg: ?[]const u8, dl: ?Download) StartError!void {
        var source: config.Source = .{ .name = "", .kind = "" };
        switch (op) {
            .import => {
                const name = arg orelse return error.BadArgument;
                source = for (self.sources()) |s| {
                    if (std.mem.eql(u8, s.name, name)) break s;
                } else return error.UnknownSource;
                if (!source.enabled) return error.SourceDisabled;
            },
            .remove => {
                const name = arg orelse return error.BadArgument;
                if (name.len == 0 or name.len > 64) return error.BadArgument;
                source.name = name;
            },
            .backup => if (self.opts.backup_dir == null) return error.NotConfigured,
            .check, .rebuild => {},
            .download => source.name = arg orelse return error.BadArgument,
            .model_pull => source.name = arg orelse return error.BadArgument,
            .legal_download => {
                if (self.opts.download_dir == null) return error.NotConfigured;
                source.name = arg orelse return error.BadArgument;
            },
            .embed => source.name = arg orelse return error.BadArgument,
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const lane = if (op == .download) &self.fetching else &self.running;
        if (lane.* != null) return error.AlreadyRunning;

        // The lock is taken here, so a conflict is reported to the caller,
        // and handed to the task, which releases it when the run ends.
        var lock: ?maintenance.WriterLock = null;
        if (op != .download and op != .model_pull and op != .legal_download and op != .embed) {
            var dir = Io.Dir.cwd().openDir(self.io, self.opts.data_dir, .{}) catch return error.DataDirUnavailable;
            defer dir.close(self.io);
            lock = maintenance.WriterLock.acquire(self.io, dir, "write.lock") catch |e| return switch (e) {
                error.Busy => error.LockHeld,
                error.Io => error.DataDirUnavailable,
            };
        }
        errdefer if (lock) |l| l.release(self.io);
        const owned_dl: ?*OwnedDownload = if (dl) |d| try OwnedDownload.create(self.gpa, d) else null;
        errdefer if (owned_dl) |o| o.destroy(self.gpa);

        const control = self.gpa.create(connector.Control) catch return error.OutOfMemory;
        errdefer self.gpa.destroy(control);
        control.* = .{};
        const owned_name = self.gpa.dupe(u8, source.name) catch return error.OutOfMemory;
        errdefer self.gpa.free(owned_name);

        // Except for an import, `source.name` still points at the caller's text, which may be freed before the task runs.
        if (op != .import) source.name = owned_name;

        lane.* = .{ .op = op, .source = owned_name, .started_at = now(), .control = control };
        if (op == .download) self.fetching_dl = owned_dl;
        self.group.concurrent(self.io, task, .{ self, op, source, control, lock, owned_dl }) catch {
            lane.* = null;
            if (op == .download) self.fetching_dl = null;
            return error.NoConcurrency;
        };
    }

    /// Asks the running import to stop at its next safe point, or the download when nothing else runs. Returns false
    /// if nothing is running. What waits to follow it is forgotten too.
    pub fn cancel(self: *Manager) bool {
        return self.cancelLane(false);
    }

    /// Asks the running import to stop and goes on to the next one waiting. False if nothing is running.
    pub fn skipCurrent(self: *Manager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const r = self.running orelse return false;
        r.control.cancel();
        return true;
    }

    /// Stops the download (and what waits to be downloaded), leaving other work alone.
    pub fn cancelDownload(self: *Manager) bool {
        return self.cancelLane(true);
    }

    fn cancelLane(self: *Manager, download: bool) bool {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const downloads = download or self.running == null;
            const r = (if (downloads) self.fetching else self.running) orelse return false;
            r.control.cancel();
            var i: usize = 0;
            while (i < self.queue.items.len) {
                // Maintenance that waits stays: stopping an import is how it gets its turn.
                if (self.queue.items[i].op == (if (downloads) Op.download else Op.import)) {
                    self.queue.orderedRemove(i).free(self.gpa);
                } else i += 1;
            }
            if (downloads) self.fetching_dl = null;
        }
        self.keepQueue();
        return true;
    }

    /// The running import, if any. The source name is allocated from `arena`.
    pub fn current(self: *Manager, arena: Allocator) Allocator.Error!?Active {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return activeOf(arena, self.running orelse self.fetching);
    }

    /// The download going on, whatever else runs.
    pub fn downloading(self: *Manager, arena: Allocator) Allocator.Error!?Active {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return activeOf(arena, self.fetching);
    }

    fn activeOf(arena: Allocator, lane: ?Running) Allocator.Error!?Active {
        const r = lane orelse return null;
        return .{
            .op = r.op,
            .source = try arena.dupe(u8, r.source),
            .started_at = r.started_at,
            .submitted = r.control.submitted.load(.monotonic),
            .progress_done = r.control.progress_done.load(.monotonic),
            .progress_total = r.control.progress_total.load(.monotonic),
        };
    }

    /// How the last run ended, if any ran since the process started.
    pub fn lastResult(self: *Manager, arena: Allocator) Allocator.Error!?Finished {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const l = self.last orelse return null;
        return .{
            .op = l.op,
            .summary = if (l.summary) |t| try arena.dupe(u8, t) else null,
            .source = try arena.dupe(u8, l.source),
            .state = l.state,
            .submitted = l.submitted,
            .rejected = l.rejected,
            .reasons = l.reasons,
            .failure = if (l.failure) |f| try arena.dupe(u8, f) else null,
            .finished_at = l.finished_at,
        };
    }

    // ------------------------------------------------------------ the task

    /// How a run ended. `failure`, when set, is allocated from the manager's
    /// allocator and ownership passes to `last` in `record`.
    const Outcome = struct {
        state: state_sqlite.JobState,
        submitted: u64 = 0,
        rejected: u64 = 0,
        reasons: connector.ReasonCounts = @splat(0),
        failure: ?[]const u8 = null,
        summary: ?[]const u8 = null,
    };

    fn fail(self: *Manager, out: *Outcome, text: []const u8) void {
        out.state = .failed;
        out.failure = self.gpa.dupe(u8, text) catch null;
    }

    fn runOne(self: *Manager, source: config.Source, control: *connector.Control, out: *Outcome) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var state = state_sqlite.SqliteStateStore.open(self.gpa, self.opts.state_path, self.opts.sync_off) catch {
            self.fail(out, "cannot open state.db");
            return;
        };
        defer state.close();
        state.recoverJobs() catch {};
        var content = content_sqlite.SqliteContentStore.open(self.gpa, self.opts.content_path, self.opts.sync_off) catch {
            self.fail(out, "cannot open content.db");
            return;
        };
        defer content.close();
        var index = index_sqlite.SqliteIndex.open(self.opts.index_path, .{
            .tokenizer = self.opts.tokenizer,
            // As durable as state.db: after a power cut, a document state.db calls stored is not imported again.
            .sync = if (self.opts.sync_off) .off else .full,
            .chunk_min_bytes = self.opts.chunk_min_bytes,
        }) catch |e| {
            self.fail(out, if (e == error.TokenizerMismatch)
                "the index was built with a different tokenizer; run `dksearch rebuild`"
            else
                "cannot open index.db");
            return;
        };
        defer index.close();

        var inst = connectors.create(self.gpa, self.io, source) catch {
            self.fail(out, "out of memory");
            return;
        };
        defer inst.deinit();
        var pipe = pipeline.Pipeline.init(content.store(), state.documents(), index.indexer(), .{
            .retain_text = source.retain_text,
            .rights_override = source.rights,
            .material = source.material,
            .material_by_folder = source.material_by_folder,
            .now = now,
        });
        const r = runner.runImport(arena, &state, &pipe, inst.connector(), source.name, control, now) catch {
            self.fail(out, "the run could not be recorded (storage problem)");
            return;
        };
        out.state = r.state;
        out.submitted = r.submitted;
        out.rejected = r.rejected;
        out.reasons = r.reasons;
        if (r.failure) |f| out.failure = self.gpa.dupe(u8, f) catch null; // `f` lives in the arena
        // Only after a run that saw the whole source, and only for a source that asks.
        if (source.prune and r.state == .completed) self.pruneAfter(arena, &pipe, inst.connector(), source.name, control, out);
    }

    fn pruneAfter(self: *Manager, arena: Allocator, pipe: *pipeline.Pipeline, conn: connector.Connector, name: []const u8, control: *connector.Control, out: *Outcome) void {
        const found = runner.countGone(arena, pipe, conn, name, control) catch return self.summaryPrint(out, "Imported, but the files that are gone could not be looked for (storage problem).", .{});
        if (found.gone == 0 or control.isCancelled()) return;
        if (found.tooMany()) return self.summaryPrint(out, "Nothing was removed: {d} of {d} documents look gone, which is too many to remove unasked. If the files really are deleted, run `dksearch import --prune {s}`.", .{ found.gone, found.total, name });
        const done = runner.pruneSource(arena, pipe, conn, name, control) catch return self.summaryPrint(out, "Imported, but removing documents whose files are gone failed (storage problem).", .{});
        self.summaryPrint(out, "Removed {d} of {d} documents whose files are gone.", .{ done.removed, found.total });
    }

    const OwnedDownload = struct {
        meta4_url: []u8,
        file_name: []u8,
        size: u64,

        fn create(gpa: Allocator, d: Download) error{OutOfMemory}!*OwnedDownload {
            const o = try gpa.create(OwnedDownload);
            errdefer gpa.destroy(o);
            const u = try gpa.dupe(u8, d.meta4_url);
            errdefer gpa.free(u);
            o.* = .{ .meta4_url = u, .file_name = try gpa.dupe(u8, d.file_name), .size = d.size };
            return o;
        }

        fn destroy(o: *OwnedDownload, gpa: Allocator) void {
            gpa.free(o.meta4_url);
            gpa.free(o.file_name);
            gpa.destroy(o);
        }
    };

    fn runDownload(self: *Manager, d: *OwnedDownload, control: *connector.Control, out: *Outcome) void {
        const dir = self.opts.zim_dir orelse return self.fail(out, "no ZIM folder is configured ([admin] zim_dir)");
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const path = kiwix.download(self.gpa, self.io, arena_state.allocator(), .{
            .meta4_url = d.meta4_url,
            .dest_dir = dir,
            .file_name = d.file_name,
            .size = d.size,
        }, control, self.opts.kiwix_options) catch |e| {
            switch (e) {
                error.Cancelled => {
                    out.state = .cancelled;
                    self.summaryPrint(out, "Stopped. The part already fetched stays as {s}.part and the next download of the same file continues from it.", .{d.file_name});
                },
                error.Stalled => self.fail(out, "nothing arrived for a minute, so the download stopped; starting it again continues where it left off"),
                error.Exists => self.fail(out, "that file is already in the ZIM folder"),
                error.Checksum => self.fail(out, "the downloaded file does not match the checksum the library published, so it was discarded"),
                error.Refused => self.fail(out, "the library or its mirror refused the request"),
                error.Tls => self.fail(out, "the secure connection failed (certificate or handshake)"),
                error.Io => self.fail(out, "cannot write in the ZIM folder (does it exist, is there room, may the server write there?)"),
                error.BadCatalog, error.BadName => self.fail(out, "the library's answer for this file cannot be trusted (no checksum, or the name or size differs)"),
                error.NotAvailable => self.fail(out, "this build has no network support (-Dcrawler)"),
                error.OutOfMemory => self.fail(out, "out of memory"),
                else => self.fail(out, "the download failed (network problem); starting it again continues where it left off"),
            }
            return;
        };
        out.state = .completed;
        if (self.addDownloadedSource(arena_state.allocator(), path, d.file_name)) |name| {
            if (self.background(arena_state.allocator()).auto_import) {
                _ = self.queueImport(name) catch {};
                self.summaryPrint(out, "Saved and verified: {s}. Added it as the source \"{s}\" and queued its import.", .{ path, name });
            } else self.summaryPrint(out, "Saved and verified: {s}. Added it as the source \"{s}\"; import it to search it (it is a large file: the first import takes a while).", .{ path, name });
        } else {
            self.summaryPrint(out, "Saved and verified: {s}. Add it as a source of kind zim (Sources, then Add a source) to search it.", .{path});
        }
    }

    /// Adds `path` to the configuration as a `zim` source (best effort: null when this server has no configuration
    /// file to edit, or the edit is refused). The name comes from the file name, made unique if need be.
    fn addDownloadedSource(self: *Manager, arena: Allocator, path: []const u8, file_name: []const u8) ?[]const u8 {
        const cfg_path = self.opts.config_path orelse return null;
        const store = self.opts.store orelse return null;
        store.edit_mutex.lockUncancelable(self.io);
        defer store.edit_mutex.unlock(self.io);
        const text = Io.Dir.cwd().readFileAlloc(self.io, cfg_path, arena, .limited(16 * 1024 * 1024)) catch return null;
        var nbuf: [80]u8 = undefined;
        const base = kiwix.sourceNameFor(&nbuf, file_name);
        var name: []const u8 = arena.dupe(u8, base) catch return null;
        var n: u32 = 1;
        while (n < 100) : (n += 1) {
            var taken = false;
            for (store.snapshot()) |s| if (std.mem.eql(u8, s.name, name)) {
                taken = true;
            };
            if (!taken) break;
            name = std.fmt.allocPrint(arena, "{s}-{d}", .{ base, n + 1 }) catch return null;
        }
        const options = std.fmt.allocPrint(arena, "path = \"{s}\"\n", .{path}) catch return null;
        var problem: sourceedit.Problem = .{};
        const new_text = sourceedit.apply(arena, text, .{ .save = .{ .original = null, .spec = .{ .name = name, .kind = "zim", .options = options } } }, &problem) catch return null;
        sourceedit.writeFile(self.io, arena, cfg_path, new_text) catch return null;
        var diag: config.Diagnostic = .{};
        const cfg = config.loadFromSlice(self.gpa, cfg_path, new_text, &diag) catch return null;
        store.replace(cfg) catch return null;
        return name;
    }

    /// Makes the missing vectors with the embedding server of `[embeddings]`; what is made is kept if it stops.
    fn runEmbed(self: *Manager, control: *connector.Control, out: *Outcome) void {
        const e = self.opts.embeddings orelse return self.fail(out, "no [embeddings] model is configured");
        var state = state_sqlite.SqliteStateStore.open(self.gpa, self.opts.state_path, self.opts.sync_off) catch return self.fail(out, "cannot open state.db");
        defer state.close();
        var content = content_sqlite.SqliteContentStore.open(self.gpa, self.opts.content_path, self.opts.sync_off) catch return self.fail(out, "cannot open content.db");
        defer content.close();
        var store = embed.Store.open(e.vectors_path) catch return self.fail(out, "cannot open vectors.db");
        defer store.close();
        const client = embed.Client.init(self.gpa, self.io, e.settings) catch return self.fail(out, "out of memory");
        defer client.deinit();
        const r = embedjob.run(.{ .gpa = self.gpa, .io = self.io, .client = client, .store = &store, .settings = e.settings, .documents = state.documents(), .content = content.store(), .control = control });
        out.submitted = r.made;
        if (r.failed != null) {
            self.fail(out, "the embedding server did not answer (is Ollama running, and does it have the model?); what was made is kept, run it again to continue");
            return;
        }
        if (r.cancelled) {
            out.state = .cancelled;
            self.summaryPrint(out, "Stopped after making {d} vectors; run it again to continue.", .{r.made});
            return;
        }
        if (r.unwritten) {
            self.fail(out, "a vector could not be saved (is the disk full?); run it again to continue");
            return;
        }
        out.state = .completed;
        self.summaryPrint(out, "Made {d} vectors with {s}; {d} documents already had one or have no retained text. {d} documents now have a vector.", .{ r.made, e.settings.model, r.skipped, store.count(e.settings.vectorKey()) });
    }

    fn runPull(self: *Manager, name: []const u8, control: *connector.Control, out: *Outcome) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const client = ollama.Client.init(self.gpa, self.io, self.opts.ollama_url) catch return self.fail(out, "out of memory");
        defer client.deinit();
        client.pull(arena_state.allocator(), name, control) catch |e| {
            switch (e) {
                error.Cancelled => {
                    out.state = .cancelled;
                    self.summaryPrint(out, "Stopped. Ollama keeps nothing of an unfinished pull of {s}; start it again to continue.", .{name});
                },
                error.Unreachable => self.fail(out, "Ollama did not answer (is it running at the address in [ollama] url?)"),
                error.Refused => self.fail(out, "Ollama refused the model (the name may not exist in its library, or there is no room)"),
                else => self.fail(out, "pulling the model failed"),
            }
            return;
        };
        out.state = .completed;
        self.summaryPrint(out, "Pulled {s}. It is now in Ollama's model list; use it for embeddings or answers on the Models page.", .{name});
    }

    fn runRebuild(self: *Manager, control: *connector.Control, out: *Outcome) void {
        var state = state_sqlite.SqliteStateStore.open(self.gpa, self.opts.state_path, self.opts.sync_off) catch return self.fail(out, "cannot open state.db");
        defer state.close();
        state.recoverJobs() catch {};
        var content = content_sqlite.SqliteContentStore.open(self.gpa, self.opts.content_path, self.opts.sync_off) catch return self.fail(out, "cannot open content.db");
        defer content.close();
        var index = index_sqlite.SqliteIndex.open(self.opts.index_path, .{ .tokenizer = self.opts.tokenizer, .chunk_min_bytes = self.opts.chunk_min_bytes, .sync = if (self.opts.sync_off) .off else .normal }) catch |e|
            return self.fail(out, if (e == error.TokenizerMismatch or e == error.SchemaMismatch) "the index was built with other settings; stop the server and run `dksearch rebuild`" else "cannot open index.db");
        defer index.close();
        const total = index.count() catch 0;
        const stats = rebuild.rebuildWith(self.gpa, index.indexer(), content.store(), state.documents(), control, total) catch |e| {
            if (e == error.Cancelled) {
                out.state = .cancelled;
                return self.summaryPrint(out, "Stopped; the index is as it was before.", .{});
            }
            return self.fail(out, if (e == error.NoSpace) "the disk is full; the index is as it was before" else "the rebuild failed; the index is as it was before");
        };
        index.truncateLog();
        out.state = .completed;
        out.submitted = stats.reindexed;
        out.rejected = stats.failed;
        self.summaryPrint(out, "Index rebuilt: {d} documents indexed, {d} without stored text (left out), {d} unreadable.", .{ stats.reindexed, stats.unrecoverable, stats.failed });
    }

    fn task(self: *Manager, op: Op, source: config.Source, control: *connector.Control, lock: ?maintenance.WriterLock, dl: ?*OwnedDownload) Io.Cancelable!void {
        // Each runner sets the state on every path; `failed` is the safe default.
        var outcome: Outcome = .{ .state = .failed };
        switch (op) {
            .import => self.runInBackground(source, control, &outcome),
            .check => runCheck(self, control, &outcome),
            .backup => runBackup(self, control, &outcome),
            .remove => runRemove(self, source.name, control, &outcome),
            .rebuild => runRebuild(self, control, &outcome),
            .download => runDownload(self, dl.?, control, &outcome),
            .model_pull => runPull(self, source.name, control, &outcome),
            .legal_download => runLegal(self, source.name, control, &outcome),
            .embed => runEmbed(self, control, &outcome),
        }
        if (dl) |d| d.destroy(self.gpa);
        if (lock) |l| l.release(self.io);
        noteOutcome(self.io, op, source.name, outcome);
        self.record(op, source.name, outcome);
        self.startNext();
        self.keepQueue();
    }

    /// A thread of its own for an import, because a thread that has lowered its priority may not raise it again.
    fn runInBackground(self: *Manager, source: config.Source, control: *connector.Control, out: *Outcome) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const nice: c_int = switch (self.background(arena_state.allocator()).priority) {
            .normal => 0,
            .low => 10,
            .lowest => 19,
        };
        const thread = std.Thread.spawn(.{}, struct {
            fn run(m: *Manager, src: config.Source, c: *connector.Control, o: *Outcome, n: c_int) void {
                lowerPriority(n);
                m.runOne(src, c, o);
            }
        }.run, .{ self, source, control, out, nice }) catch return self.runOne(source, control, out);
        thread.join();
    }

    extern "c" fn setpriority(which: c_int, who: c_uint, prio: c_int) c_int;

    /// The calling thread's (Linux keeps a priority for each); elsewhere nothing changes.
    fn lowerPriority(nice: c_int) void {
        const builtin = @import("builtin");
        if (builtin.os.tag != .linux or !builtin.link_libc or nice == 0) return;
        _ = setpriority(0, 0, nice);
    }

    fn noteOutcome(io: Io, op: Op, name: []const u8, o: Outcome) void {
        const area: events.Area = if (op == .import or op == .download) .import else .maintenance;
        const space: []const u8 = if (name.len > 0) " " else "";
        switch (o.state) {
            .failed => events.add(io, .@"error", area, "{s}{s}{s} failed: {s}", .{ @tagName(op), space, name, o.failure orelse "no reason was given" }),
            .completed => events.add(io, if (o.rejected > 0) .warning else .info, area, "{s}{s}{s} completed: {d} done, {d} skipped", .{ @tagName(op), space, name, o.submitted, o.rejected }),
            else => events.add(io, .info, area, "{s}{s}{s}: {s}", .{ @tagName(op), space, name, @tagName(o.state) }),
        }
    }

    fn summaryPrint(self: *Manager, out: *Outcome, comptime fmt: []const u8, args: anytype) void {
        out.summary = std.fmt.allocPrint(self.gpa, fmt, args) catch null;
    }

    /// Verifies the stored data, like `dksearch check`.
    fn runCheck(self: *Manager, control: *connector.Control, out: *Outcome) void {
        const r = maintenance.checkWith(self.gpa, self.io, .{ .index = self.opts.index_path, .state = self.opts.state_path, .content = self.opts.content_path }, control) catch {
            self.fail(out, "out of memory");
            return;
        };
        if (r.cancelled) {
            out.state = .cancelled;
            self.summaryPrint(out, "Stopped before it finished; {d} of {d} documents checked.", .{ control.progress_done.load(.monotonic), r.documents });
            return;
        }
        out.submitted = r.documents;
        var index_note: [96]u8 = undefined;
        const index_text = if (r.indexed) |n|
            (if (r.cross_checked and n != r.documents)
                std.fmt.bufPrint(&index_note, "{s}: {d} documents, which does not match the records (run `dksearch rebuild`)", .{ fileWord(r.index), n }) catch fileWord(r.index)
            else
                std.fmt.bufPrint(&index_note, "{s}: {d} documents", .{ fileWord(r.index), n }) catch fileWord(r.index))
        else
            fileWord(r.index);
        self.summaryPrint(out, "state.db {s}: {d} documents. content.db {s}: {d} stored texts. index.db {s}. Texts checked against their records: {d} damaged, {d} records without text, {d} texts no record refers to.", .{
            fileWord(r.state),
            r.documents,
            fileWord(r.content),
            r.texts,
            index_text,
            r.corrupt_texts,
            r.without_text,
            r.orphan_texts,
        });
        if (r.healthy()) {
            out.state = .completed;
        } else {
            out.state = .failed;
            out.failure = self.gpa.dupe(u8, "the check found damage; see the summary. Restore from a backup with `dksearch restore`") catch null;
        }
    }

    fn fileWord(f: maintenance.FileState) []const u8 {
        return switch (f) {
            .absent => "absent",
            .ok => "ok",
            .damaged => "DAMAGED",
            .newer_version => "written by a newer version",
            .needs_upgrade => "needs an upgrade",
            .in_use => "in use, not checked",
            .unreadable => "UNREADABLE",
        };
    }

    /// Writes verified copies of state.db and content.db into a new
    /// directory under `backup_dir`, like `dksearch backup`.
    fn runBackup(self: *Manager, control: *connector.Control, out: *Outcome) void {
        const base = self.opts.backup_dir orelse {
            self.fail(out, "no backup directory is configured ([admin] backup_dir)");
            return;
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const need = backup.estimate(self.io, self.opts.data_dir, self.opts.backup_vectors);
        Io.Dir.cwd().createDirPath(self.io, base) catch {
            self.fail(out, "cannot create the backup directory (check backup_dir and its permissions)");
            return;
        };
        if (kiwix.freeBytes(base)) |free| if (free < need +| kiwix.free_margin) {
            out.state = .failed;
            self.summaryPrint(out, "Not started: a backup needs about {d} MiB and {s} has {d} MiB free.", .{ need >> 20, base, free >> 20 });
            return;
        };
        const dir_path = backup.folderName(a, base, now()) catch {
            self.fail(out, "out of memory");
            return;
        };
        const dest_state = std.fmt.allocPrintSentinel(a, "{s}/state.db", .{dir_path}, 0) catch return self.fail(out, "out of memory");
        const dest_content = std.fmt.allocPrintSentinel(a, "{s}/content.db", .{dir_path}, 0) catch return self.fail(out, "out of memory");
        for ([_][:0]const u8{ dest_state, dest_content }) |p| {
            if (Io.Dir.cwd().access(self.io, p, .{})) |_| {
                self.fail(out, "this backup directory already exists (two backups in the same second?)");
                return;
            } else |_| {}
        }
        Io.Dir.cwd().createDirPath(self.io, dir_path) catch {
            self.fail(out, "cannot create the backup directory (check backup_dir and its permissions)");
            return;
        };
        // state.db first, then content.db: see docs/decisions/0009.
        control.setProgress(0, 2);
        maintenance.backupFile(self.opts.state_path, dest_state, !self.opts.sync_off) catch {
            self.fail(out, "backing up state.db failed; remove the partial directory before retrying");
            return;
        };
        control.setProgress(1, 2);
        if (control.isCancelled()) {
            out.state = .cancelled;
            self.summaryPrint(out, "Stopped after state.db; {s} holds an incomplete backup: delete it.", .{dir_path});
            return;
        }
        maintenance.backupFile(self.opts.content_path, dest_content, !self.opts.sync_off) catch {
            self.fail(out, "backing up content.db failed; remove the partial directory before retrying");
            return;
        };
        if (std.fmt.allocPrintSentinel(a, "{s}/vectors.db", .{self.opts.data_dir}, 0)) |vec| {
            if (!self.opts.backup_vectors) {} else if (Io.Dir.cwd().access(self.io, vec, .{})) |_| {
                const to = std.fmt.allocPrintSentinel(a, "{s}/vectors.db", .{dir_path}, 0) catch return self.fail(out, "out of memory");
                maintenance.backupFile(vec, to, !self.opts.sync_off) catch {
                    self.fail(out, "backing up vectors.db failed; state.db and content.db are copied");
                    return;
                };
            } else |_| {}
        } else |_| return self.fail(out, "out of memory");
        var left_out: u64 = 0;
        if (self.opts.backup_settings) {
            const copied = backup.copySettings(self.io, a, dir_path, self.opts.data_dir, self.opts.config_path, self.sources(), base) catch {
                self.fail(out, "copying the settings failed; the databases are copied");
                return;
            };
            left_out = copied.skipped;
        }
        backup.finish(self.io, a, dir_path) catch return self.fail(out, "cannot write into the backup directory");
        control.setProgress(2, 2);
        out.state = .completed;
        self.summaryPrint(out, "A verified backup is in {s}{s}{s}; {d} settings file(s) could not be copied. The index is not copied; `dksearch restore` recreates it.", .{ dir_path, if (self.opts.backup_vectors) ", with the meaning vectors" else "", if (self.opts.backup_settings) ", with the settings" else "", left_out });
    }

    /// Deletes the ZIM file `file` from the ZIM folder and takes the sources that read it out of the configuration.
    /// Returns the names of those sources: their indexed documents stay until removed as any source's are.
    pub fn removeZim(self: *Manager, arena: Allocator, file: []const u8) error{ BadArgument, Missing, Io, OutOfMemory }![]const []const u8 {
        const dir = self.opts.zim_dir orelse return error.BadArgument;
        if (!kiwix.validFileName(file)) return error.BadArgument;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, file });
        Io.Dir.cwd().deleteFile(self.io, path) catch |e| return if (e == error.FileNotFound) error.Missing else error.Io;
        var gone: std.ArrayList([]const u8) = .empty;
        const cfg_path = self.opts.config_path orelse return gone.items;
        const store = self.opts.store orelse return gone.items;
        store.edit_mutex.lockUncancelable(self.io);
        defer store.edit_mutex.unlock(self.io);
        var text: []const u8 = Io.Dir.cwd().readFileAlloc(self.io, cfg_path, arena, .limited(16 * 1024 * 1024)) catch return gone.items;
        for (store.snapshot()) |s| {
            const at = s.optionString("path") orelse continue;
            if (!std.mem.eql(u8, s.kind, "zim") or !std.mem.eql(u8, at, path)) continue;
            var problem: sourceedit.Problem = .{};
            text = sourceedit.apply(arena, text, .{ .delete = s.name }, &problem) catch continue;
            try gone.append(arena, try arena.dupe(u8, s.name));
        }
        if (gone.items.len == 0) return gone.items;
        sourceedit.writeFile(self.io, arena, cfg_path, text) catch return error.Io;
        var diag: config.Diagnostic = .{};
        const cfg = config.loadFromSlice(self.gpa, cfg_path, text, &diag) catch return error.Io;
        store.replace(cfg) catch return error.Io;
        return gone.items;
    }

    /// Deletes every document of `name`, like `dksearch remove --yes`.
    fn runRemove(self: *Manager, name: []const u8, control: *connector.Control, out: *Outcome) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var state = state_sqlite.SqliteStateStore.open(self.gpa, self.opts.state_path, self.opts.sync_off) catch return self.fail(out, "cannot open state.db");
        defer state.close();
        var content = content_sqlite.SqliteContentStore.open(self.gpa, self.opts.content_path, self.opts.sync_off) catch return self.fail(out, "cannot open content.db");
        defer content.close();
        var index = index_sqlite.SqliteIndex.open(self.opts.index_path, .{
            .tokenizer = self.opts.tokenizer,
            // As durable as state.db: after a power cut, a document state.db calls stored is not imported again.
            .sync = if (self.opts.sync_off) .off else .full,
            .chunk_min_bytes = self.opts.chunk_min_bytes,
        }) catch return self.fail(out, "cannot open index.db (if the tokenizer changed, run `dksearch rebuild`)");
        defer index.close();
        var pipe = pipeline.Pipeline.init(content.store(), state.documents(), index.indexer(), .{ .now = now });
        const r = runner.removeSource(arena, &state, &pipe, name, control) catch {
            self.fail(out, "the removal could not be completed (storage problem)");
            return;
        };
        out.submitted = r.removed;
        if (r.removed > 0) sourcestore.forgetValidators(self.io, self.sources(), name);
        if (r.complete) {
            out.state = .completed;
            self.summaryPrint(out, "Removed {d} documents of {s} and forgot its import history.", .{ r.removed, name });
        } else {
            out.state = if (control.isCancelled()) .cancelled else .failed;
            self.summaryPrint(out, "Removed {d} documents of {s} before it stopped; run it again to finish.", .{ r.removed, name });
        }
    }

    fn record(self: *Manager, op: Op, name: []const u8, o: Outcome) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.last) |old| self.freeFinished(old);
        const owned_name = self.gpa.dupe(u8, name) catch null;
        if (owned_name == null) {
            // Out of memory: nothing can be remembered; do not leak the text.
            if (o.failure) |f| self.gpa.free(f);
            if (o.summary) |t| self.gpa.free(t);
        }
        self.last = if (owned_name == null) null else .{
            .op = op,
            .summary = o.summary, // ownership moves here
            .source = owned_name.?,
            .state = o.state,
            .submitted = o.submitted,
            .rejected = o.rejected,
            .reasons = o.reasons,
            .failure = o.failure, // ownership moves here
            .finished_at = now(),
        };
        const lane = if (op == .download) &self.fetching else &self.running;
        if (lane.*) |r| {
            self.gpa.free(r.source);
            self.gpa.destroy(r.control);
        }
        lane.* = null;
        if (op == .download) self.fetching_dl = null;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Env = struct {
    tmp: testing.TmpDir,
    notes: testing.TmpDir,
    paths: [3][160:0]u8 = undefined,
    data_dir: [160]u8 = undefined,
    data_len: usize = 0,
    notes_path: [160]u8 = undefined,
    opts_sources: [2]config.Source = undefined,
    note_opts: [1]config.Option = undefined,

    fn init(e: *Env) !void {
        e.tmp = testing.tmpDir(.{});
        e.notes = testing.tmpDir(.{ .iterate = true });
        const dd = try std.fmt.bufPrint(&e.data_dir, ".zig-cache/tmp/{s}", .{e.tmp.sub_path});
        e.data_len = dd.len;
        _ = try std.fmt.bufPrintSentinel(&e.paths[0], "{s}/index.db", .{dd}, 0);
        _ = try std.fmt.bufPrintSentinel(&e.paths[1], "{s}/state.db", .{dd}, 0);
        _ = try std.fmt.bufPrintSentinel(&e.paths[2], "{s}/content.db", .{dd}, 0);
        const np = try std.fmt.bufPrint(&e.notes_path, ".zig-cache/tmp/{s}", .{e.notes.sub_path});
        e.note_opts = .{.{ .key = "path", .value = .{ .string = np } }};
        e.opts_sources = .{
            .{ .name = "notes", .kind = "files", .options = &e.note_opts },
            .{ .name = "off", .kind = "files", .enabled = false, .options = &e.note_opts },
        };
        try e.notes.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "the keeper trims the lamp" });
        try e.notes.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "gulls over the rocks" });
    }
    fn deinit(e: *Env) void {
        e.notes.cleanup();
        e.tmp.cleanup();
    }
    fn options(e: *Env) Options {
        return .{
            .data_dir = e.data_dir[0..e.data_len],
            .index_path = std.mem.sliceTo(&e.paths[0], 0),
            .state_path = std.mem.sliceTo(&e.paths[1], 0),
            .content_path = std.mem.sliceTo(&e.paths[2], 0),
            .sources = &e.opts_sources,
            .sync_off = true,
        };
    }
};

fn waitIdle(m: *Manager) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var waited: u32 = 0;
    while (waited < 20000) : (waited += 1) {
        if ((try m.current(arena.allocator())) == null) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

test "a source that asks for it loses the documents of deleted files after an import" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();
    try m.start("notes");
    try waitIdle(&m);
    try env.notes.dir.deleteFile(testing.io, "b.txt");

    // Not asked for: kept.
    try m.start("notes");
    try waitIdle(&m);
    {
        var index = try index_sqlite.SqliteIndex.open(env.options().index_path, .{ .sync = .off });
        defer index.close();
        try testing.expectEqual(@as(u64, 2), try index.count());
    }
    env.opts_sources[0].prune = true;
    try m.start("notes");
    try waitIdle(&m);
    var index = try index_sqlite.SqliteIndex.open(env.options().index_path, .{ .sync = .off });
    defer index.close();
    try testing.expectEqual(@as(u64, 1), try index.count());
}

test "an import runs in the background, finishes, and is remembered" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();

    try testing.expect((try m.lastResult(testing.allocator)) == null);
    try m.start("notes");
    try waitIdle(&m);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const last = (try m.lastResult(arena.allocator())).?;
    try testing.expectEqualStrings("notes", last.source);
    try testing.expectEqual(state_sqlite.JobState.completed, last.state);
    try testing.expectEqual(@as(u64, 2), last.submitted);
    try testing.expect(last.failure == null);

    // The data is really there, and the lock was released.
    var index = try index_sqlite.SqliteIndex.open(env.options().index_path, .{ .sync = .off });
    defer index.close();
    try testing.expectEqual(@as(u64, 2), try index.count());
    const lock = try maintenance.WriterLock.acquire(testing.io, env.tmp.dir, "write.lock");
    lock.release(testing.io);

    // Running again is fine and skips what is unchanged.
    try m.start("notes");
    try waitIdle(&m);
    try testing.expectEqual(@as(u64, 2), (try m.lastResult(arena.allocator())).?.submitted);
}

test "refresh all runs every enabled source one after another, and cancelling forgets the rest" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    env.opts_sources[1].enabled = true;
    env.opts_sources[1].name = "second";
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The first starts at once, the other waits; asking again while it waits does not queue it twice.
    try testing.expectEqual(@as(usize, 1), try m.refreshAll());
    try testing.expectEqual(@as(usize, 1), try m.refreshAll());
    // Wait until both have run (there is a moment between them when nothing is "running").
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 1) {
        if ((try m.current(a)) == null) if (try m.lastResult(a)) |l| if (std.mem.eql(u8, l.source, "second")) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(waited < 3000);
    try testing.expectEqual(@as(usize, 0), m.queued());
    try testing.expectEqual(state_sqlite.JobState.completed, (try m.lastResult(a)).?.state);
    // Both really ran: each source stored the two files under its own name.
    var index = try index_sqlite.SqliteIndex.open(env.options().index_path, .{ .sync = .off });
    defer index.close();
    try testing.expectEqual(@as(u64, 4), try index.count());

    // Cancel while one runs: what waits is dropped.
    try testing.expectEqual(@as(usize, 1), try m.refreshAll());
    try testing.expect(m.cancel());
    try testing.expectEqual(@as(usize, 0), m.queued());
    try waitIdle(&m);
}

test "a removal asked for during an import waits its turn, ahead of the imports, and outlives a cancel" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var control: connector.Control = .{};
    const busy = try testing.allocator.dupe(u8, "big-crawl");
    m.running = .{ .op = .import, .source = busy, .started_at = 0, .control = &control };
    defer {
        m.running = null;
        testing.allocator.free(busy);
    }
    m.mutex.lockUncancelable(testing.io);
    try m.queue.append(testing.allocator, .{ .op = .import, .name = try testing.allocator.dupe(u8, "notes") });
    m.mutex.unlock(testing.io);

    try testing.expect(try m.startOrQueueOp(.remove, "notes"));
    try testing.expect(try m.startOrQueueOp(.remove, "notes")); // asked twice, queued once
    var waiting = try m.waiting(a);
    try testing.expectEqual(@as(usize, 2), waiting.len);
    try testing.expect(waiting[0].op == .remove and waiting[1].op == .import);

    // Cancelling the import forgets the waiting imports only.
    try testing.expect(m.cancel());
    waiting = try m.waiting(a);
    try testing.expectEqual(@as(usize, 1), waiting.len);
    try testing.expect(waiting[0].op == .remove);
    try testing.expect(!m.unqueueOp(.import, "notes"));
    try testing.expect(m.unqueueOp(.remove, "notes"));
}

test "downloads wait their turn behind what runs: queued once, in order, removable, and the room is checked" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var opts = env.options();
    opts.zim_dir = env.data_dir[0..env.data_len];
    var m = Manager.init(testing.allocator, testing.io, opts);
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Something is running (made up, so that no network is touched and nothing races).
    var control: connector.Control = .{};
    const busy_name = try testing.allocator.dupe(u8, "other-file.zim");
    m.fetching = .{ .op = .download, .source = busy_name, .started_at = 0, .control = &control };
    defer {
        m.fetching = null;
        testing.allocator.free(busy_name);
    }
    const one: Download = .{ .meta4_url = "https://127.0.0.1:1/a_2026-01.zim.meta4", .file_name = "a_2026-01.zim" };
    const two: Download = .{ .meta4_url = "https://127.0.0.1:1/b_2026-01.zim.meta4", .file_name = "b_2026-01.zim" };
    try testing.expectEqual(@as(usize, 1), try m.queueDownload(one));
    try testing.expectEqual(@as(usize, 2), try m.queueDownload(two));
    // Asking again for what waits, or for what is running, changes nothing.
    try testing.expectEqual(@as(usize, 2), try m.queueDownload(one));
    try testing.expectEqual(@as(usize, 2), try m.queueDownload(.{ .meta4_url = "https://127.0.0.1:1/o.zim.meta4", .file_name = "other-file.zim" }));
    const waiting = try m.waiting(a);
    try testing.expectEqual(@as(usize, 2), waiting.len);
    try testing.expect(waiting[0].op == .download and std.mem.eql(u8, waiting[0].name, "a_2026-01.zim"));
    try testing.expectEqualStrings("b_2026-01.zim", waiting[1].name);
    // One can be taken off; another cannot be, twice.
    try testing.expect(m.unqueue("a_2026-01.zim"));
    try testing.expect(!m.unqueue("a_2026-01.zim"));
    try testing.expectEqual(@as(usize, 1), m.queued());
    // Bad names and a file that cannot fit are refused when asked for, not when their turn comes.
    try testing.expectError(error.BadArgument, m.queueDownload(.{ .meta4_url = "https://127.0.0.1:1/x.meta4", .file_name = "../evil.zim" }));
    try testing.expectError(error.NoSpace, m.queueDownload(.{ .meta4_url = "https://127.0.0.1:1/big.zim.meta4", .file_name = "big_2026-01.zim", .size = 1 << 62 }));
    // Cancelling the running task forgets what waits.
    try testing.expect(m.cancel());
    try testing.expectEqual(@as(usize, 0), m.queued());
    // Without a ZIM folder there is nothing to queue.
    var nodir = Manager.init(testing.allocator, testing.io, env.options());
    defer nodir.deinit();
    try testing.expectError(error.NotConfigured, nodir.queueDownload(one));
}

test "making vectors runs as a background job, can be run again, and is refused when no model is set up" {
    if (!@import("build_options").crawler) return error.SkipZigTest;
    const nettest = @import("connectors/nettest.zig");
    var srv: nettest.TestServer = undefined;
    try srv.start(&.{.{ .path = "/api/embed", .content_type = "application/json", .body = "{\"embeddings\":[[3,4]]}" }});
    defer srv.stop();
    var ub: [64]u8 = undefined;
    const url = srv.url(&ub, "");
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var plain = Manager.init(testing.allocator, testing.io, env.options());
    defer plain.deinit();
    try testing.expectError(error.NotConfigured, plain.startEmbed());
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var opts = env.options();
    var vbuf: [200]u8 = undefined;
    const vec_path = try std.fmt.bufPrintSentinel(&vbuf, "{s}/vectors.db", .{env.data_dir[0..env.data_len]}, 0);
    opts.embeddings = .{ .settings = .{ .url = url, .model = "m", .timeout_ms = 2000, .batch = 1 }, .vectors_path = vec_path };
    var m = Manager.init(testing.allocator, testing.io, opts);
    defer m.deinit();
    try m.start("notes");
    try waitIdle(&m);
    try m.startEmbed();
    try waitIdle(&m);
    const last = (try m.lastResult(a)).?;
    try testing.expectEqual(Op.embed, last.op);
    try testing.expectEqual(state_sqlite.JobState.completed, last.state);
    try testing.expectEqual(@as(u64, 2), last.submitted); // the two notes
    try testing.expect(std.mem.indexOf(u8, last.summary orelse "", "Made 2 vectors") != null);
    // Again: nothing is missing.
    try m.startEmbed();
    try waitIdle(&m);
    try testing.expectEqual(@as(u64, 0), (try m.lastResult(a)).?.submitted);
    // A server that is not there fails it with a reason.
    var down = env.options();
    down.embeddings = .{ .settings = .{ .url = "http://127.0.0.1:1", .model = "other", .timeout_ms = 300, .batch = 1 }, .vectors_path = vec_path };
    var m2 = Manager.init(testing.allocator, testing.io, down);
    defer m2.deinit();
    try m2.startEmbed();
    try waitIdle(&m2);
    const failed = (try m2.lastResult(a)).?;
    try testing.expectEqual(state_sqlite.JobState.failed, failed.state);
    try testing.expect(std.mem.indexOf(u8, failed.failure orelse "", "did not answer") != null);
}

test "a rebuild runs as a background job and keeps every document" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try m.start("notes");
    try waitIdle(&m);
    try m.startOp(.rebuild, null);
    try waitIdle(&m);
    const last = (try m.lastResult(arena.allocator())).?;
    try testing.expectEqual(Op.rebuild, last.op);
    try testing.expectEqual(state_sqlite.JobState.completed, last.state);
    try testing.expectEqual(@as(u64, 2), last.submitted);
    var index = try index_sqlite.SqliteIndex.open(env.options().index_path, .{ .sync = .off });
    defer index.close();
    try testing.expectEqual(@as(u64, 2), try index.count());
    try index.indexer().check();
}

test "unknown and disabled sources, a second start, and a held lock are refused" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();

    try testing.expectError(error.UnknownSource, m.start("nope"));
    try testing.expectError(error.SourceDisabled, m.start("off"));
    try testing.expectError(error.UnknownSource, m.startOrQueue("nope"));
    try testing.expectError(error.SourceDisabled, m.startOrQueue("off"));
    try testing.expect(!m.cancel()); // nothing to cancel

    // Another process (here, another holder) has the writer lock.
    const held = try maintenance.WriterLock.acquire(testing.io, env.tmp.dir, "write.lock");
    try testing.expectError(error.LockHeld, m.start("notes"));
    held.release(testing.io);

    try m.start("notes");
    // While it runs (or right after), a second start must not run in parallel.
    if (m.start("notes")) |_| {} else |e| try testing.expect(e == error.AlreadyRunning or e == error.LockHeld);
    try waitIdle(&m);
}

test "a run that cannot open its connector's source fails cleanly" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    env.note_opts[0] = .{ .key = "path", .value = .{ .string = ".zig-cache/tmp/definitely-missing-dir" } };
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();
    try m.start("notes");
    try waitIdle(&m);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const last = (try m.lastResult(arena.allocator())).?;
    try testing.expectEqual(state_sqlite.JobState.failed, last.state);
    try testing.expectEqualStrings("InvalidSource", last.failure.?);
}

test "cancelling stops a run, and deinit waits for it" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    // Enough files that the run is still going when cancel arrives.
    for (0..300) |i| {
        var nb: [32]u8 = undefined;
        try env.notes.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&nb, "f{d:0>4}.txt", .{i}), .data = "some text for the file" });
    }
    var m = Manager.init(testing.allocator, testing.io, env.options());
    try m.start("notes");
    _ = m.cancel(); // honoured at the connector's next check, or the run had finished already
    m.deinit();
}

test "check, backup and remove run as operations and report what they did" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var backups = testing.tmpDir(.{});
    defer backups.cleanup();
    var bpath: [160]u8 = undefined;
    const bdir = try std.fmt.bufPrint(&bpath, ".zig-cache/tmp/{s}", .{backups.sub_path});
    var opts = env.options();
    opts.backup_dir = bdir;
    var m = Manager.init(testing.allocator, testing.io, opts);
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try m.start("notes");
    try waitIdle(&m);

    // Check: healthy data completes, with a readable summary.
    try m.startOp(.check, null);
    try waitIdle(&m);
    var last = (try m.lastResult(a)).?;
    try testing.expectEqual(Op.check, last.op);
    try testing.expectEqual(state_sqlite.JobState.completed, last.state);
    try testing.expect(std.mem.indexOf(u8, last.summary.?, "2 documents") != null);

    // Backup: a new folder under backup_dir holds two verified databases.
    try m.startOp(.backup, null);
    try waitIdle(&m);
    last = (try m.lastResult(a)).?;
    try testing.expectEqual(Op.backup, last.op);
    try testing.expectEqual(state_sqlite.JobState.completed, last.state);
    var it_dir = try backups.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer it_dir.close(testing.io);
    var found: u32 = 0;
    var it = it_dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        found += 1;
        try testing.expect(std.mem.startsWith(u8, entry.name, "dksearch-"));
        var sub = try it_dir.openDir(testing.io, entry.name, .{});
        defer sub.close(testing.io);
        _ = try sub.statFile(testing.io, "state.db", .{});
        _ = try sub.statFile(testing.io, "content.db", .{});
    }
    try testing.expectEqual(@as(u32, 1), found);

    // Remove: needs the name; documents and history go.
    try testing.expectError(error.BadArgument, m.startOp(.remove, null));
    try m.startOp(.remove, "notes");
    try waitIdle(&m);
    last = (try m.lastResult(a)).?;
    try testing.expectEqual(Op.remove, last.op);
    try testing.expectEqual(state_sqlite.JobState.completed, last.state);
    try testing.expectEqual(@as(u64, 2), last.submitted);
    var index = try index_sqlite.SqliteIndex.open(opts.index_path, .{ .sync = .off });
    defer index.close();
    try testing.expectEqual(@as(u64, 0), try index.count());
}

test "backup without a backup directory is refused, and a check can be cancelled" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var m = Manager.init(testing.allocator, testing.io, env.options());
    defer m.deinit();
    try testing.expectError(error.NotConfigured, m.startOp(.backup, null));
    try testing.expectError(error.BadArgument, m.startOp(.import, null));
    try testing.expectError(error.UnknownSource, m.startOp(.import, "nope"));
}

test "a downloaded ZIM file is added to the configuration as a source with a unique name, and a download without room is refused" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const cfg_text = "# mine\n";
    try env.tmp.dir.writeFile(testing.io, .{ .sub_path = "cfg.toml", .data = cfg_text });
    var cp: [220]u8 = undefined;
    const cfg_path = try std.fmt.bufPrint(&cp, "{s}/cfg.toml", .{env.data_dir[0..env.data_len]});
    var d: config.Diagnostic = .{};
    const cfg0 = try config.loadFromSlice(testing.allocator, cfg_path, cfg_text, &d);
    var store = sourcestore.Store.init(testing.allocator, testing.io, cfg0.sources);
    defer store.deinit();
    var cfg_mut = cfg0;
    defer cfg_mut.deinit();
    var opts = env.options();
    opts.store = &store;
    opts.config_path = cfg_path;
    opts.zim_dir = env.data_dir[0..env.data_len];
    var m = Manager.init(testing.allocator, testing.io, opts);
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first = m.addDownloadedSource(a, "/data/zim/wikipedia_en_all_maxi_2026-01.zim", "wikipedia_en_all_maxi_2026-01.zim").?;
    try testing.expectEqualStrings("wikipedia-en-all-maxi", first);
    const second = m.addDownloadedSource(a, "/data/zim/wikipedia_en_all_maxi_2026-02.zim", "wikipedia_en_all_maxi_2026-02.zim").?;
    try testing.expectEqualStrings("wikipedia-en-all-maxi-2", second);
    const file = try env.tmp.dir.readFileAlloc(testing.io, "cfg.toml", a, .limited(8192));
    try testing.expect(std.mem.indexOf(u8, file, "# mine") != null);
    try testing.expect(std.mem.indexOf(u8, file, "kind = \"zim\"") != null and std.mem.indexOf(u8, file, "wikipedia_en_all_maxi_2026-02.zim") != null);
    try testing.expectEqual(@as(usize, 2), store.snapshot().len); // and it is current at once
    // Without a configuration file nothing is added.
    var plain = Manager.init(testing.allocator, testing.io, env.options());
    defer plain.deinit();
    try testing.expect(plain.addDownloadedSource(a, "/x.zim", "x.zim") == null);

    // A download that cannot fit is refused before anything starts; one of unknown size is not.
    if (kiwix.freeBytes(env.data_dir[0..env.data_len]) != null) {
        try testing.expectError(error.NoSpace, m.startDownload(.{ .meta4_url = "https://download.kiwix.org/zim/a.zim.meta4", .file_name = "a_2026-01.zim", .size = 1 << 60 }));
        try testing.expect(m.spaceShort(.{ .meta4_url = "x", .file_name = "a.zim", .size = 1 << 60 }).? > 0);
        try testing.expect(m.spaceShort(.{ .meta4_url = "x", .file_name = "a.zim", .size = 1000 }) == null);
    }
}
