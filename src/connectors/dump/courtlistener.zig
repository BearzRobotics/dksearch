//! CourtListener's bulk CSV files (docs/decisions/0092): one document per opinion, with its case's name, citations,
//! court, docket number and date. The files are tables of a database, so the reader first gathers what opinions refer
//! to (clusters, dockets, citations, courts) into a scratch SQLite database in `work_dir`, then streams the opinions.
//!
//! The CSV is PostgreSQL's: every value quoted, `\"` and `\\` inside quotes, an empty unquoted field for none.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const api = @import("../../connector.zig");
const doc = @import("../../document.zig");
const htmltext = @import("../../htmltext.zig");
const sqlite = @import("../../sqlite.zig");
const cap = @import("cap.zig");
const citations = @import("../../citations.zig");
/// The bzip2 decoder comes with the Wikipedia connector; without it only unpacked `.csv` files are read.
const have_bz2 = build_options.wikipedia;
const bz2 = if (have_bz2) @import("../wikipedia/bz2.zig") else struct {};

/// The longest value kept; a longer one is cut and its row refused.
const max_field_bytes = 16 * 1024 * 1024;
const buffer_bytes = 256 * 1024;
const checkpoint_every = 5000;
const max_columns = 80;

pub const Options = struct {
    root: []const u8,
    work_dir: []const u8,
    /// Comma-separated court ids (`mich,michctapp,scotus`); empty: every court.
    courts: []const u8 = "",
    /// Leave out opinions taken from the Caselaw Access Project, for an install that reads that collection itself.
    skip_harvard: bool = false,
    max_text: usize,
};

// ------------------------------------------------------------------ CSV

/// Bytes of a file, unpacked when it is `.bz2`.
const Input = struct {
    io: Io,
    file: Io.File,
    size: u64,
    /// On the heap: libbz2 keeps a pointer to its stream, so it must not move.
    dec: ?*if (have_bz2) bz2.Decoder else void = null,
    offset: u64 = 0,
    buf: []u8,
    pos: usize = 0,
    len: usize = 0,

    fn open(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !Input {
        const file = try dir.openFile(io, name, .{});
        errdefer file.close(io);
        const size = (try file.stat(io)).size;
        const buf = try gpa.alloc(u8, buffer_bytes);
        errdefer gpa.free(buf);
        var in: Input = .{ .io = io, .file = file, .size = size, .buf = buf };
        if (std.mem.endsWith(u8, name, ".bz2")) {
            if (!have_bz2) return error.Unsupported;
            const d = try gpa.create(bz2.Decoder);
            errdefer gpa.destroy(d);
            d.* = try bz2.Decoder.init(gpa, io, file, 0);
            in.dec = d;
        }
        return in;
    }

    fn close(self: *Input, gpa: Allocator) void {
        if (have_bz2) {
            if (self.dec) |d| {
                d.deinit();
                gpa.destroy(d);
            }
        }
        self.file.close(self.io);
        gpa.free(self.buf);
    }

    /// How far into the file the reading is, in bytes of the file.
    fn consumed(self: *const Input) u64 {
        if (have_bz2) {
            if (self.dec) |d| return d.next_fetch;
        }
        return self.offset;
    }

    fn fill(self: *Input) !bool {
        self.pos = 0;
        self.len = 0;
        if (have_bz2) {
            if (self.dec) |d| {
                while (self.len == 0) {
                    self.len = try d.read(self.buf);
                    if (self.len == 0 and d.eof) return false;
                }
                return true;
            }
        }
        var bufs = [_][]u8{self.buf};
        self.len = try self.file.readPositional(self.io, &bufs, self.offset);
        self.offset += self.len;
        return self.len > 0;
    }

    fn byte(self: *Input) !?u8 {
        if (self.pos == self.len and !try self.fill()) return null;
        defer self.pos += 1;
        return self.buf[self.pos];
    }
};

/// Rows of a CSV with a header line. Only the columns asked for are kept.
const Table = struct {
    gpa: Allocator,
    in: Input,
    /// For each column of the file, which wanted value it holds.
    slots: [max_columns]?u8 = @splat(null),
    values: []std.ArrayList(u8),
    /// The last row had a value longer than the limit.
    cut: bool = false,

    fn open(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, wanted: []const []const u8) !Table {
        var in = try Input.open(gpa, io, dir, name);
        errdefer in.close(gpa);
        const values = try gpa.alloc(std.ArrayList(u8), wanted.len);
        @memset(values, .empty);
        var t: Table = .{ .gpa = gpa, .in = in, .values = values };
        errdefer gpa.free(values);
        // The header: plain names, comma-separated.
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        while (try t.in.byte()) |b| {
            if (b == '\n') break;
            if (line.items.len > 16 * 1024) return error.BadHeader;
            try line.append(gpa, b);
        }
        var names = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line.items, "\r"), ',');
        var found: usize = 0;
        var col: usize = 0;
        while (names.next()) |n| : (col += 1) {
            if (col == max_columns) return error.BadHeader;
            const bare = std.mem.trim(u8, n, "\"");
            for (wanted, 0..) |w, i| if (std.mem.eql(u8, bare, w)) {
                t.slots[col] = @intCast(i);
                found += 1;
            };
        }
        if (found != wanted.len) return error.BadHeader;
        return t;
    }

    fn deinit(self: *Table) void {
        for (self.values) |*v| v.deinit(self.gpa);
        self.gpa.free(self.values);
        self.in.close(self.gpa);
    }

    fn keep(self: *Table, col: usize, b: u8) Allocator.Error!void {
        const slot = if (col < max_columns) self.slots[col] orelse return else return;
        const v = &self.values[slot];
        if (v.items.len >= max_field_bytes) {
            self.cut = true;
            return;
        }
        try v.append(self.gpa, b);
    }

    fn value(self: *const Table, i: usize) []const u8 {
        return self.values[i].items;
    }

    /// Reads the next row; false at the end.
    fn next(self: *Table) !bool {
        for (self.values) |*v| v.clearRetainingCapacity();
        self.cut = false;
        var col: usize = 0;
        var quoted = false;
        var any = false;
        while (try self.in.byte()) |b| {
            any = true;
            if (quoted) {
                if (b == '\\') {
                    const n = (try self.in.byte()) orelse return error.Truncated;
                    if (n != '"' and n != '\\') try self.keep(col, '\\');
                    try self.keep(col, n);
                } else if (b == '"') {
                    quoted = false;
                } else try self.keep(col, b);
                continue;
            }
            switch (b) {
                '"' => quoted = true,
                ',' => col += 1,
                '\n' => return true,
                '\r' => {},
                else => try self.keep(col, b),
            }
        }
        if (quoted) return error.Truncated;
        return any;
    }
};

// ------------------------------------------------------------------ the files

const Names = struct { courts: []const u8, dockets: []const u8, clusters: []const u8, citations: []const u8, opinions: []const u8 };

/// The newest file of each table in the folder (the dates in the names sort).
fn findFiles(arena: Allocator, io: Io, dir: Io.Dir) !Names {
    const prefixes = [_][]const u8{ "courts-", "dockets-", "opinion-clusters-", "citations-", "opinions-" };
    var best: [prefixes.len]?[]const u8 = @splat(null);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".csv") and !std.mem.endsWith(u8, e.name, ".csv.bz2")) continue;
        for (prefixes, 0..) |p, i| {
            if (!std.mem.startsWith(u8, e.name, p) or e.name.len <= p.len or !std.ascii.isDigit(e.name[p.len])) continue;
            if (best[i] == null or std.mem.lessThan(u8, best[i].?, e.name)) best[i] = try arena.dupe(u8, e.name);
        }
    }
    return .{
        .courts = best[0] orelse return error.Missing,
        .dockets = best[1] orelse return error.Missing,
        .clusters = best[2] orelse return error.Missing,
        .citations = best[3] orelse return error.Missing,
        .opinions = best[4] orelse return error.Missing,
    };
}

// ------------------------------------------------------------------ the join

const Join = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    db: *sqlite.c.sqlite3,
    control: *api.Control,
    courts: []const u8,
    rows: u64 = 0,

    fn wantedCourt(self: *const Join, id: []const u8) bool {
        if (self.courts.len == 0) return true;
        var it = std.mem.tokenizeAny(u8, self.courts, ", ");
        while (it.next()) |c| if (std.mem.eql(u8, c, id)) return true;
        return false;
    }

    fn check(self: *Join) !void {
        self.rows += 1;
        if (self.rows % 1000 == 0 and self.control.isCancelled()) return error.Stopped;
    }

    fn exists(st: sqlite.Stmt, id: i64) !bool {
        _ = sqlite.c.sqlite3_reset(st.s);
        try st.int(1, id);
        const found = try st.step();
        _ = sqlite.c.sqlite3_reset(st.s);
        return found;
    }

    fn insert(st: sqlite.Stmt) !void {
        _ = try st.step();
        _ = sqlite.c.sqlite3_reset(st.s);
    }

    fn number(s: []const u8) ?i64 {
        return std.fmt.parseInt(i64, s, 10) catch null;
    }

    fn loadCourts(self: *Join, name: []const u8) !void {
        var t = try Table.open(self.gpa, self.io, self.dir, name, &.{ "id", "full_name" });
        defer t.deinit();
        const st = try sqlite.Stmt.prepare(self.db, "INSERT OR REPLACE INTO court VALUES (?1, ?2)");
        defer st.deinit();
        while (try t.next()) {
            try self.check();
            try st.text(1, t.value(0));
            try st.text(2, t.value(1));
            try insert(st);
        }
    }

    /// With courts chosen, their dockets; otherwise the dockets some cluster refers to.
    fn loadDockets(self: *Join, name: []const u8) !void {
        var t = try Table.open(self.gpa, self.io, self.dir, name, &.{ "id", "court_id", "docket_number" });
        defer t.deinit();
        const st = try sqlite.Stmt.prepare(self.db, "INSERT OR REPLACE INTO docket VALUES (?1, ?2, ?3)");
        defer st.deinit();
        const used = try sqlite.Stmt.prepare(self.db, "SELECT 1 FROM cluster WHERE docket = ?1 LIMIT 1");
        defer used.deinit();
        while (try t.next()) {
            try self.check();
            const id = number(t.value(0)) orelse continue;
            if (!self.wantedCourt(t.value(1))) continue;
            if (self.courts.len == 0 and !try exists(used, id)) continue;
            try st.int(1, id);
            try st.text(2, t.value(1));
            try st.text(3, t.value(2));
            try insert(st);
        }
    }

    fn loadClusters(self: *Join, name: []const u8) !void {
        var t = try Table.open(self.gpa, self.io, self.dir, name, &.{ "id", "case_name", "case_name_full", "date_filed", "precedential_status", "docket_id", "slug" });
        defer t.deinit();
        const st = try sqlite.Stmt.prepare(self.db, "INSERT OR REPLACE INTO cluster VALUES (?1, ?2, ?3, ?4, ?5, ?6)");
        defer st.deinit();
        const has = try sqlite.Stmt.prepare(self.db, "SELECT 1 FROM docket WHERE id = ?1");
        defer has.deinit();
        while (try t.next()) {
            try self.check();
            const id = number(t.value(0)) orelse continue;
            const docket = number(t.value(5));
            if (self.courts.len > 0 and (docket == null or !try exists(has, docket.?))) continue;
            try st.int(1, id);
            try st.text(2, if (t.value(1).len > 0) t.value(1) else t.value(2));
            try st.text(3, t.value(3));
            try st.text(4, t.value(4));
            try st.int(5, docket);
            try st.text(6, t.value(6));
            try insert(st);
        }
    }

    fn loadCitations(self: *Join, name: []const u8) !void {
        var t = try Table.open(self.gpa, self.io, self.dir, name, &.{ "cluster_id", "volume", "reporter", "page" });
        defer t.deinit();
        const st = try sqlite.Stmt.prepare(self.db, "INSERT INTO cite VALUES (?1, ?2)");
        defer st.deinit();
        const has = try sqlite.Stmt.prepare(self.db, "SELECT 1 FROM cluster WHERE id = ?1");
        defer has.deinit();
        var buf: [256]u8 = undefined;
        while (try t.next()) {
            try self.check();
            const id = number(t.value(0)) orelse continue;
            if (!try exists(has, id)) continue;
            const cite = std.fmt.bufPrint(&buf, "{s} {s} {s}", .{ t.value(1), t.value(2), t.value(3) }) catch continue;
            try st.int(1, id);
            try st.text(2, cite);
            try insert(st);
        }
    }

    fn build(self: *Join, names: Names) !void {
        try sqlite.execSql(self.db,
            \\DROP TABLE IF EXISTS court; DROP TABLE IF EXISTS docket; DROP TABLE IF EXISTS cluster;
            \\DROP TABLE IF EXISTS cite; DROP TABLE IF EXISTS done;
            \\CREATE TABLE court (id TEXT PRIMARY KEY, name TEXT) WITHOUT ROWID;
            \\CREATE TABLE docket (id INTEGER PRIMARY KEY, court TEXT, number TEXT);
            \\CREATE TABLE cluster (id INTEGER PRIMARY KEY, name TEXT, date TEXT, status TEXT, docket INTEGER, slug TEXT);
            \\CREATE TABLE cite (cluster INTEGER, text TEXT);
            \\CREATE TABLE done (stamp TEXT);
            \\BEGIN
        );
        try self.loadCourts(names.courts);
        if (self.courts.len > 0) {
            try self.loadDockets(names.dockets);
            try self.loadClusters(names.clusters);
        } else {
            try self.loadClusters(names.clusters);
            try sqlite.execSql(self.db, "CREATE INDEX cluster_docket ON cluster (docket)");
            try self.loadDockets(names.dockets);
        }
        try self.loadCitations(names.citations);
        try sqlite.execSql(self.db, "CREATE INDEX cite_cluster ON cite (cluster)");
    }
};

/// What the scratch database was made from: the files, their sizes and the courts.
fn stampOf(arena: Allocator, io: Io, dir: Io.Dir, names: Names, courts: []const u8) !u64 {
    var all: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ names.courts, names.dockets, names.clusters, names.citations, names.opinions }) |n| {
        try all.print(arena, "{s} {d}\n", .{ n, (try dir.statFile(io, n, .{})).size });
    }
    try all.appendSlice(arena, courts);
    return std.hash.Wyhash.hash(0, all.items);
}

// ------------------------------------------------------------------ opinions

const opinion_columns = [_][]const u8{ "id", "cluster_id", "type", "author_str", "html_with_citations", "plain_text", "html_columbia", "html_lawbox", "html", "html_anon_2020", "xml_harvard" };

fn opinionKind(code: []const u8) []const u8 {
    const kinds = [_][2][]const u8{ .{ "015", "unanimous opinion" }, .{ "020", "lead opinion" }, .{ "025", "plurality opinion" }, .{ "030", "concurrence" }, .{ "035", "concurrence in part" }, .{ "040", "dissent" }, .{ "050", "addendum" }, .{ "060", "remittitur" }, .{ "070", "rehearing" }, .{ "080", "on the merits" }, .{ "090", "on motion to strike" } };
    for (kinds) |k| if (std.mem.startsWith(u8, code, k[0])) return k[1];
    return "opinion";
}

/// The document of the opinion in `t`, or null when its case is not wanted.
fn opinionDoc(a: Allocator, t: *const Table, find: sqlite.Stmt, cites_of: sqlite.Stmt) !?doc.Document {
    const id = t.value(0);
    const cluster = std.fmt.parseInt(i64, t.value(1), 10) catch return null;
    _ = sqlite.c.sqlite3_reset(find.s);
    try find.int(1, cluster);
    if (!try find.step()) return null;
    const name = try a.dupe(u8, find.colText(0) orelse "");
    const date = try a.dupe(u8, find.colText(1) orelse "");
    const status = try a.dupe(u8, find.colText(2) orelse "");
    const slug = try a.dupe(u8, find.colText(3) orelse "");
    const court_id = try a.dupe(u8, find.colText(4) orelse "");
    const docket = try a.dupe(u8, find.colText(5) orelse "");
    const court = try a.dupe(u8, find.colText(6) orelse "");
    _ = sqlite.c.sqlite3_reset(find.s);

    var extra: std.ArrayList(doc.Extra) = .empty;
    try extra.append(a, .{ .key = "domain_limit", .value = "none" });
    var cites: std.ArrayList([]const u8) = .empty;
    _ = sqlite.c.sqlite3_reset(cites_of.s);
    try cites_of.int(1, cluster);
    while (cites.items.len < 20 and try cites_of.step()) {
        const c = try a.dupe(u8, cites_of.colText(0) orelse continue);
        try cites.append(a, c);
        try extra.append(a, .{ .key = "cite", .value = c });
    }
    _ = sqlite.c.sqlite3_reset(cites_of.s);
    const kind = opinionKind(t.value(2));
    const fields = [_]struct { []const u8, []const u8 }{ .{ "court", court }, .{ "court_id", court_id }, .{ "docket", docket }, .{ "decision_date", date }, .{ "status", status }, .{ "opinion_type", kind } };
    for (fields) |f| if (f[1].len > 0) try extra.append(a, .{ .key = f[0], .value = f[1] });

    // The marked-up text first: it is the one CourtListener keeps current.
    var body: []const u8 = "";
    for ([_]usize{ 4, 5, 6, 7, 8, 9, 10 }) |i| {
        const raw = t.value(i);
        if (raw.len == 0) continue;
        body = if (i == 5) raw else try htmltext.toText(a, raw);
        body = std.mem.trim(u8, body, " \t\r\n");
        if (body.len > 0) break;
    }
    var cited: citations.Found = .{ .arena = a };
    try cited.scan(body);
    try cited.appendTo(&extra);
    var out: std.ArrayList(u8) = .empty;
    if (name.len > 0) try out.print(a, "{s}\n\n", .{name});
    for (cites.items) |c| try out.print(a, "{s}\n\n", .{c});
    if (court.len > 0) try out.print(a, "{s}\n\n", .{court});
    if (date.len > 0) try out.print(a, "Decided {s}\n\n", .{date});
    if (docket.len > 0) try out.print(a, "Docket {s}\n\n", .{docket});
    try out.print(a, "## {c}{s}", .{ std.ascii.toUpper(kind[0]), kind[1..] });
    const author = t.value(3);
    if (author.len > 0) try out.print(a, ", {s}", .{author});
    try out.appendSlice(a, "\n\n");
    const header = out.items.len;
    try out.appendSlice(a, body);

    var title: std.ArrayList(u8) = .empty;
    try title.appendSlice(a, name);
    if (cites.items.len > 0) try title.print(a, "{s}{s}", .{ if (name.len > 0) ", " else "", cites.items[0] });
    if (cap.decisionTime(date) != null) try title.print(a, " ({s})", .{date[0..4]});
    if (std.mem.eql(u8, kind, "dissent") or std.mem.startsWith(u8, kind, "concurrence")) try title.print(a, ", {s}", .{kind});

    return .{
        .connector = "",
        .source_id = try std.fmt.allocPrint(a, "courtlistener:{s}", .{id}),
        .source_dataset = "CourtListener",
        .canonical_url = try std.fmt.allocPrint(a, "https://www.courtlistener.com/opinion/{d}/{s}/", .{ cluster, slug }),
        .title = if (title.items.len > 0) title.items else null,
        // Empty when there was no text; the caller refuses it.
        .text = if (out.items.len == header) "" else out.items,
        .author = if (author.len > 0) try a.dupe(u8, author) else null,
        .content_type = "text/plain",
        .published_at = cap.decisionTime(date),
        .extra = extra.items,
    };
}

pub const Result = struct { interrupted: bool = false };

pub const Error = error{ Missing, BadFiles, Unsupported, OutOfMemory, SourceFailed };

/// Where documents go; `dump` fills in its own name, language and rights.
pub const Emit = struct {
    ptr: *anyopaque,
    /// False to stop.
    submit: *const fn (ptr: *anyopaque, a: Allocator, d: doc.Document) Allocator.Error!bool,
};

/// Reads the files under `opts.root`. `checkpoint` receives and is given the position, `stamp:rows`.
pub fn run(gpa: Allocator, io: Io, opts: Options, emit: Emit, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8, position: *std.ArrayList(u8)) Error!Result {
    return runInner(gpa, io, opts, emit, sink, control, resume_from, position) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Missing => error.Missing,
        error.Stopped => .{ .interrupted = true },
        error.BadHeader, error.Truncated, error.Corrupt => error.BadFiles,
        // Named in the set only in a build without bzip2.
        else => if (std.mem.eql(u8, @errorName(e), "Unsupported")) error.Unsupported else error.SourceFailed,
    };
}

fn runInner(gpa: Allocator, io: Io, opts: Options, emit: Emit, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8, position: *std.ArrayList(u8)) !Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = Io.Dir.cwd().openDir(io, opts.root, .{ .iterate = true }) catch return error.Missing;
    defer dir.close(io);
    const names = try findFiles(arena, io, dir);
    const stamp = try stampOf(arena, io, dir, names, opts.courts);

    Io.Dir.cwd().createDirPath(io, opts.work_dir) catch return error.SourceFailed;
    const db_path = try std.fmt.allocPrintSentinel(arena, "{s}/courtlistener-join.db", .{opts.work_dir}, 0);
    const db = try sqlite.open(db_path);
    defer _ = sqlite.c.sqlite3_close(db);
    // Scratch data, rebuilt when lost.
    try sqlite.execSql(db, "PRAGMA synchronous = OFF; PRAGMA journal_mode = MEMORY; CREATE TABLE IF NOT EXISTS done (stamp TEXT)");

    const stamp_text = try std.fmt.allocPrintSentinel(arena, "{x}", .{stamp}, 0);
    const built = blk: {
        const st = try sqlite.Stmt.prepare(db, "SELECT 1 FROM done WHERE stamp = ?1");
        defer st.deinit();
        try st.text(1, stamp_text);
        break :blk try st.step();
    };
    var join: Join = .{ .gpa = gpa, .io = io, .dir = dir, .db = db, .control = control, .courts = opts.courts };
    if (!built) {
        try join.build(names);
        const st = try sqlite.Stmt.prepare(db, "INSERT INTO done VALUES (?1)");
        defer st.deinit();
        try st.text(1, stamp_text);
        try Join.insert(st);
        try sqlite.execSql(db, "COMMIT");
    }

    var skip: u64 = 0;
    if (resume_from) |r| {
        var parts = std.mem.splitScalar(u8, r, ':');
        if (std.mem.eql(u8, parts.next() orelse "", stamp_text)) skip = std.fmt.parseInt(u64, parts.next() orelse "", 10) catch 0;
    }

    const find = try sqlite.Stmt.prepare(db, "SELECT c.name, c.date, c.status, c.slug, d.court, d.number, k.name FROM cluster c LEFT JOIN docket d ON d.id = c.docket LEFT JOIN court k ON k.id = d.court WHERE c.id = ?1");
    defer find.deinit();
    const cites_of = try sqlite.Stmt.prepare(db, "SELECT text FROM cite WHERE cluster = ?1");
    defer cites_of.deinit();

    var t = try Table.open(gpa, io, dir, names.opinions, &opinion_columns);
    defer t.deinit();
    var rows: u64 = 0;
    var stopped = false;
    while (!stopped and try t.next()) {
        rows += 1;
        if (rows <= skip) {
            if (rows % 1000 == 0 and control.isCancelled()) return error.Stopped;
            continue;
        }
        if (control.isCancelled()) {
            stopped = true;
            rows -= 1;
            break;
        }
        if (rows % 1000 == 0) control.setProgress(t.in.consumed() / 1024, t.in.size / 1024);
        var one = std.heap.ArenaAllocator.init(gpa);
        defer one.deinit();
        const a = one.allocator();
        if (opts.skip_harvard and t.value(10).len > 0) continue;
        const d = try opinionDoc(a, &t, find, cites_of) orelse continue;
        const text = d.text orelse "";
        if (t.cut or text.len > opts.max_text) {
            control.rejectAt(.too_large, d.source_id);
        } else if (text.len == 0) {
            control.rejectAt(.no_text, d.source_id);
        } else if (!std.unicode.utf8ValidateSlice(text)) {
            control.rejectAt(.encoding, d.source_id);
        } else if (!try emit.submit(emit.ptr, a, d)) {
            stopped = true;
            rows -= 1;
            break;
        }
        if (rows % checkpoint_every == 0) {
            position.clearRetainingCapacity();
            try position.print(gpa, "{s}:{d}", .{ stamp_text, rows });
            sink.checkpoint(position.items) catch |e| switch (e) {
                error.Stopped => stopped = true,
                else => return error.SourceFailed,
            };
        }
    }
    if (!stopped) return .{};
    position.clearRetainingCapacity();
    try position.print(gpa, "{s}:{d}", .{ stamp_text, rows });
    return .{ .interrupted = true };
}

const testing = std.testing;
const nettest = @import("../nettest.zig");

const test_files = [_][2][]const u8{
    .{ "courts-2026-09-30.csv", "id,full_name,jurisdiction\n\"mich\",\"Michigan Supreme Court\",\"S\"\n\"ohio\",\"Ohio Supreme Court\",\"S\"\n" },
    .{ "dockets-2026-09-30.csv", "id,court_id,docket_number\n\"1\",\"mich\",\"No. 12\"\n\"2\",\"ohio\",\"7\"\n" },
    .{ "opinion-clusters-2026-09-30.csv", "id,date_filed,slug,case_name,case_name_full,precedential_status,docket_id,syllabus\n\"10\",\"1847-03-01\",\"may-v-rumney\",\"May v. Rumney\",\"\",\"Published\",\"1\",\"A \\\"lamp\\\", kept\nlit.\"\n\"20\",\"1900-01-01\",\"a-v-b\",\"A v. B\",\"\",\"Published\",\"2\",\n" },
    .{ "citations-2026-09-30.csv", "id,volume,reporter,page,cluster_id\n\"5\",\"1\",\"Mich.\",\"1\",\"10\"\n" },
    .{ "opinions-2026-09-30.csv", "id,cluster_id,type,author_str,html_with_citations,plain_text,html_columbia,html_lawbox,html,html_anon_2020,xml_harvard\n\"100\",\"10\",\"020lead\",\"Ransom\",\"<p class=\\\"x\\\">The keeper must trim the lamp.</p>\",,,,,,\n\"101\",\"10\",\"040dissent\",\"\",,\"A path C:\\\\lamps\",,,,,\"<opinion>scan</opinion>\"\n\"102\",\"20\",\"010combined\",\"\",,\"Ohio matter.\",,,,,\n\"103\",\"10\",\"020lead\",\"\",,,,,,,\n" },
};

const Kept = struct {
    got: nettest.Collect = .{},
    cites: usize = 0,
    fn submit(ptr: *anyopaque, _: Allocator, d: doc.Document) Allocator.Error!bool {
        const self: *Kept = @ptrCast(@alignCast(ptr));
        for (d.extra) |x| if (std.mem.eql(u8, x.key, "cite")) {
            self.cites += 1;
        };
        nettest.Collect.submit(&self.got, d) catch return error.OutOfMemory;
        return true;
    }
};

test "opinions get their case's name, citation, court and date; courts and Harvard can be left out" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (test_files) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
    var pb: [128]u8 = undefined;
    var wb: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const work = try std.fmt.bufPrint(&wb, ".zig-cache/tmp/{s}/work", .{tmp.sub_path});
    var position: std.ArrayList(u8) = .empty;
    defer position.deinit(testing.allocator);
    const null_sink: api.Sink = .{ .ptr = undefined, .vtable = &.{ .submit = undefined } };

    const cases = [_]struct { courts: []const u8, harvard: bool, want: usize }{
        .{ .courts = "", .harvard = false, .want = 3 },
        .{ .courts = "mich", .harvard = false, .want = 2 },
        .{ .courts = "mich", .harvard = true, .want = 1 },
    };
    for (cases) |c| {
        var kept: Kept = .{};
        defer kept.got.deinit();
        var ctl: api.Control = .{};
        const r = try run(testing.allocator, testing.io, .{ .root = root, .work_dir = work, .courts = c.courts, .skip_harvard = c.harvard, .max_text = 1 << 20 }, .{ .ptr = &kept, .submit = Kept.submit }, null_sink, &ctl, null, &position);
        try testing.expect(!r.interrupted);
        try testing.expectEqual(c.want, kept.got.ids.items.len);
        try testing.expectEqualStrings("courtlistener:100", kept.got.ids.items[0]);
        try testing.expectEqualStrings("May v. Rumney, 1 Mich. 1 (1847)", kept.got.titles.items[0]);
        const text = kept.got.texts.items[0];
        try testing.expect(std.mem.indexOf(u8, text, "Michigan Supreme Court") != null);
        try testing.expect(std.mem.indexOf(u8, text, "## Lead opinion, Ransom") != null);
        try testing.expect(std.mem.indexOf(u8, text, "trim the lamp") != null);
        try testing.expect(std.mem.indexOf(u8, text, "class=") == null);
        if (c.want > 1) {
            try testing.expectEqualStrings("May v. Rumney, 1 Mich. 1 (1847), dissent", kept.got.titles.items[1]);
            try testing.expect(std.mem.indexOf(u8, kept.got.texts.items[1], "C:\\lamps") != null);
        }
        try testing.expect(ctl.rejected.load(.monotonic) == 1); // the opinion without text
    }
}

test "a packed file is read like a plain one" {
    if (!have_bz2) return;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (test_files[0..4]) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = f[1] });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "opinions-2026-09-30.csv.bz2", .data = @embedFile("../../testdata/dump/courtlistener-opinions.csv.bz2") });
    var pb: [128]u8 = undefined;
    var wb: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const work = try std.fmt.bufPrint(&wb, ".zig-cache/tmp/{s}/work", .{tmp.sub_path});
    var position: std.ArrayList(u8) = .empty;
    defer position.deinit(testing.allocator);
    var kept: Kept = .{};
    defer kept.got.deinit();
    var ctl: api.Control = .{};
    const null_sink: api.Sink = .{ .ptr = undefined, .vtable = &.{ .submit = undefined } };
    _ = try run(testing.allocator, testing.io, .{ .root = root, .work_dir = work, .max_text = 1 << 20 }, .{ .ptr = &kept, .submit = Kept.submit }, null_sink, &ctl, null, &position);
    try testing.expect(std.mem.indexOf(u8, kept.got.texts.items[0], "Packed text.") != null);
}
