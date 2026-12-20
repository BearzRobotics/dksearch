//! Trying a source before importing from it (docs/decisions/0088): the real connector runs into a sink that keeps
//! nothing, stops after a few documents or a time limit, and says what it would have given. The index and the stored
//! data are not touched, and no writer lock is needed. A crawl still asks the sites for pages.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const api = @import("connector.zig");
const connectors = @import("connectors.zig");
const doc = @import("document.zig");

pub const Limits = struct {
    documents: usize = 5,
    seconds: u32 = 30,
};

pub const Sample = struct {
    source_id: []const u8,
    title: []const u8,
    url: []const u8,
    /// The first characters of the text.
    excerpt: []const u8,
    characters: usize,
};

pub const Verdict = enum {
    /// It gave documents.
    ok,
    /// It ran and gave none: a wrong folder or format, or nothing there.
    nothing,
    /// It could not run.
    failed,
};

pub const Report = struct {
    verdict: Verdict,
    /// What is wrong, in words, when something is.
    problems: []const []const u8,
    documents: []const Sample,
    /// Items the connector refused, and documents that would not be accepted.
    rejected: u64,
    /// "unreadable=3, network=1", or empty.
    reasons: []const u8,
    examples: []const api.Sample,
    /// Stopped at a limit: there is more.
    stopped_early: bool,
};

const excerpt_bytes = 240;

/// Takes documents, keeps a few, and stops the connector once it has them.
const Collect = struct {
    arena: Allocator,
    control: *api.Control,
    want: usize,
    docs: std.ArrayList(Sample) = .empty,
    invalid: u64 = 0,
    first_invalid: ?[]const u8 = null,

    fn submit(ptr: *anyopaque, d_in: doc.Document) api.Sink.Error!void {
        const self: *Collect = @ptrCast(@alignCast(ptr));
        if (self.docs.items.len >= self.want) return error.Stopped;
        d_in.validate() catch |e| {
            self.invalid += 1;
            if (self.first_invalid == null) self.first_invalid = @errorName(e);
            return error.Rejected;
        };
        const a = self.arena;
        const text = d_in.text orelse "";
        var end: usize = @min(text.len, excerpt_bytes);
        while (end < text.len and end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
        try self.docs.append(a, .{
            .source_id = try a.dupe(u8, d_in.source_id),
            .title = try a.dupe(u8, d_in.title orelse ""),
            .url = try a.dupe(u8, d_in.canonical_url orelse ""),
            .excerpt = try a.dupe(u8, text[0..end]),
            .characters = std.unicode.utf8CountCodepoints(text) catch text.len,
        });
        // Enough: the connector is asked to stop, so that it does not read on for nothing.
        if (self.docs.items.len >= self.want) self.control.cancel();
    }
};

/// Options that name a file or folder the source reads, checked first so that a wrong one is named.
const input_paths = [_][]const u8{ "path", "seeds_file", "ca_bundle", "render_command" };
/// Options of a crawl that write files or widen the run; a test leaves them out.
const crawl_dropped = [_][]const u8{ "validators_file", "report_file", "max_pages", "max_depth", "watch_seeds" };

/// The source as a test runs it.
fn forTest(a: Allocator, source: config.Source, limits: Limits) Allocator.Error!config.Source {
    var s = source;
    s.enabled = true;
    if (!std.mem.eql(u8, source.kind, "crawl")) return s;
    var opts: std.ArrayList(config.Option) = .empty;
    outer: for (source.options) |o| {
        for (crawl_dropped) |d| if (std.mem.eql(u8, o.key, d)) continue :outer;
        try opts.append(a, o);
    }
    try opts.append(a, .{ .key = "max_pages", .value = .{ .integer = @intCast(limits.documents * 2) } });
    try opts.append(a, .{ .key = "max_depth", .value = .{ .integer = 0 } });
    s.options = opts.items;
    return s;
}

fn watchdog(io: Io, control: *api.Control, seconds: u32, expired: *std.atomic.Value(bool)) void {
    io.sleep(.fromSeconds(seconds), .awake) catch return; // the run ended first
    expired.store(true, .release);
    control.cancel();
}

/// Runs the test. Everything in the report is allocated in `arena`.
pub fn run(gpa: Allocator, arena: Allocator, io: Io, source: config.Source, limits: Limits) Allocator.Error!Report {
    var problems: std.ArrayList([]const u8) = .empty;
    var report: Report = .{ .verdict = .failed, .problems = &.{}, .documents = &.{}, .rejected = 0, .reasons = "", .examples = &.{}, .stopped_early = false };

    var diag: config.Diagnostic = .{};
    connectors.validate(source, &diag) catch {
        try problems.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ diag.key(), diag.message() }));
        report.problems = problems.items;
        return report;
    };
    for (input_paths) |key| {
        const path = source.optionString(key) orelse continue;
        _ = Io.Dir.cwd().statFile(io, path, .{}) catch |e| {
            try problems.append(arena, try std.fmt.allocPrint(arena, "{s} = \"{s}\": {s}", .{ key, path, if (e == error.FileNotFound) "there is no such file or folder" else @errorName(e) }));
        };
    }
    if (problems.items.len > 0) {
        report.problems = problems.items;
        return report;
    }

    var inst = try connectors.create(gpa, io, try forTest(arena, source, limits));
    defer inst.deinit();
    var control: api.Control = .{};
    var collect: Collect = .{ .arena = arena, .control = &control, .want = limits.documents };
    const sink: api.Sink = .{ .ptr = &collect, .vtable = &.{ .submit = Collect.submit } };

    var expired: std.atomic.Value(bool) = .init(false);
    // Without a second task there is no time limit, only the document limit.
    var timer = io.concurrent(watchdog, .{ io, &control, limits.seconds, &expired }) catch null;
    var failure: ?[]const u8 = null;
    _ = inst.connector().run(sink, &control, null) catch |e| switch (e) {
        error.OutOfMemory => {
            if (timer) |*t| t.cancel(io);
            return error.OutOfMemory;
        },
        error.InvalidSource => failure = "the source cannot be read: check its path, address and settings (the server's error output may say more)",
        error.SourceFailed => failure = "reading the source failed (the server's error output may say more)",
        error.Offline => failure = "the source needs the network, and there is none",
    };
    if (timer) |*t| t.cancel(io);

    report.documents = collect.docs.items;
    report.rejected = control.rejected.load(.monotonic) + collect.invalid;
    var reasons: Io.Writer.Allocating = .init(arena);
    api.formatReasons(control.reasonCounts(), &reasons.writer) catch return error.OutOfMemory;
    report.reasons = reasons.written();
    report.examples = try control.samplesFrom(arena, 0);
    report.stopped_early = control.isCancelled();
    if (failure) |f| try problems.append(arena, f);
    if (collect.first_invalid) |n| try problems.append(arena, try std.fmt.allocPrint(arena, "some documents would not be accepted ({s})", .{n}));
    if (expired.load(.acquire)) try problems.append(arena, try std.fmt.allocPrint(arena, "stopped after {d} seconds", .{limits.seconds}));
    if (report.documents.len > 0) {
        report.verdict = .ok;
    } else if (failure == null) {
        report.verdict = .nothing;
        try problems.append(arena, "no documents: check that the folder holds files of the source's kind and format");
    }
    report.problems = problems.items;
    return report;
}

const testing = std.testing;

test "a test shows a few documents and stores nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |n| try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "Lanterns by the harbour.\n" });
    var pb: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = [_]config.Option{.{ .key = "path", .value = .{ .string = path } }};
    const got = try run(testing.allocator, a, testing.io, .{ .name = "notes", .kind = "files", .enabled = false, .options = &opts }, .{ .documents = 2 });
    try testing.expectEqual(Verdict.ok, got.verdict);
    try testing.expectEqual(@as(usize, 2), got.documents.len);
    try testing.expect(got.stopped_early);
    try testing.expect(std.mem.indexOf(u8, got.documents[0].excerpt, "Lanterns") != null);
    try testing.expectEqual(@as(usize, 0), got.problems.len);

    // A folder with nothing of the kind, a path that is not there, and settings that are wrong.
    const zips = [_]config.Option{ .{ .key = "path", .value = .{ .string = path } }, .{ .key = "format", .value = .{ .string = "zip" } } };
    const none = try run(testing.allocator, a, testing.io, .{ .name = "d", .kind = "dump", .options = &zips }, .{});
    try testing.expectEqual(Verdict.nothing, none.verdict);
    const gone = [_]config.Option{.{ .key = "path", .value = .{ .string = "/nonexistent/dk" } }};
    const missing = try run(testing.allocator, a, testing.io, .{ .name = "g", .kind = "files", .options = &gone }, .{});
    try testing.expectEqual(Verdict.failed, missing.verdict);
    try testing.expect(std.mem.indexOf(u8, missing.problems[0], "no such file or folder") != null);
    const bad = try run(testing.allocator, a, testing.io, .{ .name = "x", .kind = "files" }, .{});
    try testing.expectEqual(Verdict.failed, bad.verdict);
    try testing.expect(std.mem.indexOf(u8, bad.problems[0], "path") != null);
}
