//! Speech in a recording as time-marked text (docs/decisions/0139): **ffmpeg** makes the sound a 16 kHz WAV and
//! **whisper.cpp** writes it as `.srt`, kept in the transcript folder so that it is made once and may be corrected.
//! Both programs then read files of the source: keep them updated.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Settings = struct {
    command: []const u8 = "whisper-cli",
    model: []const u8,
    dir: []const u8,
    /// A two-letter code, or "auto".
    language: []const u8 = "auto",
};

const min_timeout_s = 600;
const max_timeout_s = 24 * 3600;
const max_transcript_bytes = 8 * 1024 * 1024;

pub const Error = error{ OutOfMemory, Failed };

/// The `.srt` of the recording at `path` (absolute), called `rel` in its source and changed at `modified_ns`. The one
/// kept is used unless the recording has changed since.
pub fn transcript(arena: Allocator, io: Io, s: Settings, path: []const u8, rel: []const u8, modified_ns: i96, duration_s: ?u64) Error![]const u8 {
    const cwd = Io.Dir.cwd();
    const kept = try std.fmt.allocPrint(arena, "{s}/{s}.srt", .{ s.dir, rel });
    if (cwd.statFile(io, kept, .{})) |st| {
        if (st.mtime.nanoseconds >= modified_ns)
            return cwd.readFileAlloc(io, kept, arena, .limited(max_transcript_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
    } else |_| {}
    if (std.fs.path.dirname(kept)) |parent| cwd.createDirPath(io, parent) catch return error.Failed;

    // Under other names until whole, so that an interrupted run leaves nothing that looks finished.
    const wav = try std.fmt.allocPrint(arena, "{s}.part.wav", .{kept});
    const stem = try std.fmt.allocPrint(arena, "{s}.part", .{kept});
    const made = try std.fmt.allocPrint(arena, "{s}.srt", .{stem});
    defer cwd.deleteFile(io, wav) catch {};
    const limit: u32 = @intCast(std.math.clamp((duration_s orelse 4 * 3600) *| 6, min_timeout_s, max_timeout_s));
    // Only the file itself is opened: a playlist under a media name cannot make ffmpeg fetch addresses.
    try run(arena, io, &.{ "ffmpeg", "-nostdin", "-v", "error", "-y", "-protocol_whitelist", "file", "-i", path, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav }, limit);
    try run(arena, io, &.{ s.command, "-m", s.model, "-l", s.language, "-np", "-osrt", "-of", stem, "-f", wav }, limit);
    cwd.rename(made, cwd, kept, io) catch return error.Failed;
    return cwd.readFileAlloc(io, kept, arena, .limited(max_transcript_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
}

/// Whether both programs start and the model is there.
pub fn works(gpa: Allocator, io: Io, s: Settings) bool {
    _ = Io.Dir.cwd().statFile(io, s.model, .{}) catch return false;
    for ([_][]const []const u8{ &.{ "ffmpeg", "-version" }, &.{ s.command, "--help" } }) |argv| {
        const r = std.process.run(gpa, io, .{ .argv = argv, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024) }) catch return false;
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
    return true;
}

fn run(arena: Allocator, io: Io, argv: []const []const u8, timeout_s: u32) Error!void {
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_transcript_bytes),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Failed;
    if (!result.term.success()) return error.Failed;
}

/// The seconds at the start of a cue's time line, "00:01:02,500 --> ...".
fn startOf(line: []const u8) ?u64 {
    if (std.mem.indexOf(u8, line, "-->") == null) return null;
    var parts = std.mem.splitScalar(u8, line[0 .. std.mem.indexOfAny(u8, line, ",.") orelse return null], ':');
    var total: u64 = 0;
    var n: u8 = 0;
    while (parts.next()) |p| : (n += 1) {
        const v = std.fmt.parseInt(u32, std.mem.trim(u8, p, " "), 10) catch return null;
        total = total *| 60 +| v;
    }
    return if (n == 2 or n == 3) total else null;
}

/// The words of an `.srt`, a paragraph to about a minute, each opening with its time, so a passage says where in the
/// recording it is.
pub fn timed(arena: Allocator, srt: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, srt, '\n');
    var start: ?u64 = null;
    var marked: ?u64 = null;
    var speaking = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) {
            speaking = false;
        } else if (startOf(line)) |at| {
            start = at;
            speaking = true;
        } else if (speaking and std.unicode.utf8ValidateSlice(line)) {
            const at = start.?;
            if (marked == null or at >= marked.? +| 60) {
                if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
                try out.print(arena, "[{d}:{d:0>2}:{d:0>2}]", .{ at / 3600, at / 60 % 60, at % 60 });
                marked = at;
            }
            try out.append(arena, ' ');
            try out.appendSlice(arena, line);
        }
    }
    return out.items;
}

test "cues become paragraphs marked with their time, about a minute each" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("[0:00:01] The lamp is lit. It is late.\n\n[1:02:03] 42", try timed(a, "1\r\n00:00:01,000 --> 00:00:03,000\r\nThe lamp is lit.\r\n\r\n2\n00:00:30,000 --> 00:00:31,000\nIt is late.\n\n3\n01:02:03,000 --> 01:02:04,000\n42\n"));
    for ([_][]const u8{ "", "no cues here", "1\n--> \nwords", "1\nxx:yy,0 --> 1\nwords" }) |bad| try std.testing.expectEqualStrings("", try timed(a, bad));
}

test "a kept transcript is used without running anything, unless the recording is newer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(std.testing.io, "out/talks");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "out/talks/a.mp3.srt", .data = "kept" });
    const s: Settings = .{ .command = "dksearch-no-such-program", .model = "none", .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/out", .{tmp.sub_path}) };
    try std.testing.expectEqualStrings("kept", try transcript(a, std.testing.io, s, "/nonexistent/a.mp3", "talks/a.mp3", 0, 5));
    try std.testing.expectError(error.Failed, transcript(a, std.testing.io, s, "/nonexistent/a.mp3", "talks/a.mp3", std.math.maxInt(i96), 5));
}
