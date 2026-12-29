//! Chant (.gabc) and scores MuseScore opens, as SVG in one column or several, for `dksearch score`
//! (docs/decisions/0133). Chant is engraved by Gregorio and LuaLaTeX, other scores by MuseScore; the columns are
//! placed side by side by LuaLaTeX and `pdftocairo` writes the SVG. All of these are programs that must be installed.
//! A .gabc file can hold TeX of its own, which is run: use files you trust (shell escape is off).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const gabc = @import("gabc.zig");

pub const Error = error{ Failed, Missing, NoMuseScore, NotAScore, OutOfMemory, Io };

pub const Paper = struct { width: f32, height: f32 };
pub fn paper(wanted: []const u8) ?Paper {
    if (std.mem.eql(u8, wanted, "letter")) return .{ .width = 8.5, .height = 11 };
    if (std.mem.eql(u8, wanted, "half")) return .{ .width = 5.5, .height = 8.5 };
    if (std.mem.eql(u8, wanted, "a4")) return .{ .width = 8.27, .height = 11.69 };
    return null;
}

const margin = 0.5;
const gutter = 0.3;

pub const Options = struct {
    columns: u8 = 1,
    paper: Paper = .{ .width = 8.5, .height = 11 },
    out_dir: []const u8 = ".",
    /// An empty folder to work in; the caller makes and removes it.
    work_dir: []const u8,
    home: ?[]const u8 = null,
    /// Without a display MuseScore is run under `xvfb-run`.
    display: bool = false,
    /// What the program that failed printed.
    said: *[]const u8,
};

/// The size of one column of the music, in inches.
pub fn column(o: Options) Paper {
    const n: f32 = @floatFromInt(o.columns);
    return .{ .width = (o.paper.width - 2 * margin - (n - 1) * gutter) / n, .height = o.paper.height - 2 * margin - 0.2 };
}

fn run(a: Allocator, io: Io, o: Options, argv: []const []const u8) Error![]const u8 {
    const r = std.process.run(a, io, .{
        .argv = argv,
        .cwd = .{ .path = o.work_dir },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(600), .clock = .awake } },
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => blk: {
            o.said.* = argv[0];
            break :blk error.Missing;
        },
        else => error.Failed,
    };
    if (r.term == .exited and r.term.exited == 0) return r.stdout;
    // LaTeX says what went wrong at the end of its standard output.
    const both = try std.mem.concat(a, u8, &.{ r.stdout, r.stderr });
    o.said.* = both[both.len -| 1500..];
    return error.Failed;
}

fn pages(a: Allocator, io: Io, o: Options, pdf: []const u8) Error!u32 {
    const info = try run(a, io, o, &.{ "pdfinfo", pdf });
    var it = std.mem.splitScalar(u8, info, '\n');
    while (it.next()) |line| if (std.mem.startsWith(u8, line, "Pages:"))
        return std.fmt.parseInt(u32, std.mem.trim(u8, line["Pages:".len..], " \r"), 10) catch error.Failed;
    return error.Failed;
}

fn latex(a: Allocator, io: Io, o: Options, file: []const u8) Error!void {
    _ = try run(a, io, o, &.{ "lualatex", "--no-shell-escape", "--interaction=nonstopmode", "--halt-on-error", file });
}

fn put(a: Allocator, io: Io, o: Options, file: []const u8, data: []const u8) Error!void {
    const path = try std.fs.path.join(a, &.{ o.work_dir, file });
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch return error.Io;
}

/// The LaTeX that sets a chant to the width of a column.
fn chantTex(a: Allocator, source: []const u8, size: Paper) Allocator.Error![]const u8 {
    const split = std.mem.indexOf(u8, source, "%%") orelse source.len;
    var heading: []const u8 = "";
    if (gabc.name(source[0..split])) |title| {
        const safe = try a.dupe(u8, title);
        for (safe) |*c| if (std.mem.indexOfScalar(u8, "\\{}$&#^_%~", c.*) != null) {
            c.* = ' ';
        };
        if (safe.len > 0) heading = try std.fmt.allocPrint(a, "\\begin{{center}}\\large {s}\\end{{center}}\n", .{safe});
    }
    // A score that opens with a verse number gets no large initial.
    var rest = std.mem.trimStart(u8, source[@min(split + 2, source.len)..], " \t\r\n");
    while (rest.len > 0 and rest[0] == '(') {
        const end = std.mem.indexOfScalar(u8, rest, ')') orelse break;
        rest = std.mem.trimStart(u8, rest[end + 1 ..], " \t\r\n");
    }
    const no_initial = if (rest.len > 0 and std.ascii.isDigit(rest[0])) "\\gresetinitiallines{0}\n" else "";
    return std.fmt.allocPrint(a,
        \\\documentclass{{article}}
        \\\usepackage[paperwidth={d:.3}in,paperheight={d:.3}in,left=0.05in,right=0.12in,top=0.05in,bottom=0.05in]{{geometry}}
        \\\usepackage{{fontspec}}
        \\\usepackage{{gregoriotex}}
        \\\pagestyle{{empty}}
        \\\parindent=0pt
        \\\begin{{document}}
        \\{s}{s}\input{{score.gtex}}
        \\\end{{document}}
        \\
    , .{ size.width, size.height, heading, no_initial });
}

/// The LaTeX that places the column-sized pages side by side on the paper.
fn sheetsTex(a: Allocator, total: u32, o: Options) Allocator.Error![]const u8 {
    const size = column(o);
    var body: std.ArrayList(u8) = .empty;
    var first: u32 = 1;
    while (first <= total) : (first += o.columns) {
        if (first > 1) try body.appendSlice(a, "\\newpage\n");
        try body.appendSlice(a, "\\noindent ");
        for (0..o.columns) |k| {
            if (k > 0) try body.print(a, "\\hspace{{{d}in}}", .{@as(f32, gutter)});
            const page = first + k;
            if (page <= total) {
                try body.print(a, "\\includegraphics[page={d},width={d:.3}in]{{column.pdf}}", .{ page, size.width });
            } else try body.print(a, "\\hspace{{{d:.3}in}}", .{size.width});
        }
        try body.append(a, '\n');
    }
    return std.fmt.allocPrint(a,
        \\\documentclass{{article}}
        \\\usepackage[paperwidth={d}in,paperheight={d}in,margin={d}in]{{geometry}}
        \\\usepackage{{graphicx}}
        \\\pagestyle{{empty}}
        \\\topskip=0pt
        \\\begin{{document}}
        \\{s}\end{{document}}
        \\
    , .{ o.paper.width, o.paper.height, @as(f32, margin), body.items });
}

/// A MuseScore style for a page the size of a column: no page numbers or indent, and room between syllables.
fn style(a: Allocator, size: Paper) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<museScore version="4.70"><Style><pageWidth>{d:.3}</pageWidth><pageHeight>{d:.3}</pageHeight><pagePrintableWidth>{d:.3}</pagePrintableWidth><showPageNumber>0</showPageNumber><enableIndentationOnFirstSystem>0</enableIndentationOnFirstSystem><lyricsMinTopDistance>2</lyricsMinTopDistance><lyricsDashMinLength>0.6</lyricsDashMinLength><minNoteDistance>1.0</minNoteDistance><pageEvenLeftMargin>0.05</pageEvenLeftMargin><pageEvenTopMargin>0.05</pageEvenTopMargin><pageEvenBottomMargin>0.05</pageEvenBottomMargin><pageOddLeftMargin>0.05</pageOddLeftMargin><pageOddTopMargin>0.05</pageOddTopMargin><pageOddBottomMargin>0.05</pageOddBottomMargin></Style></museScore>
        \\
    , .{ size.width, size.height, size.width - 0.1 });
}

/// The newest `MuseScore*.AppImage` in the home folder, or `mscore` on the path.
fn museScore(a: Allocator, io: Io, o: Options) Error![]const u8 {
    var found: []const u8 = "";
    if (o.home) |home| if (Io.Dir.cwd().openDir(io, home, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "MuseScore") or !std.mem.endsWith(u8, entry.name, ".AppImage")) continue;
            const path = try std.fs.path.join(a, &.{ home, entry.name });
            if (std.mem.order(u8, path, found) == .gt) found = path;
        }
    } else |_| {};
    return if (found.len > 0) found else "mscore";
}

/// Engraves the score in `source` (whose name ends in `extension`) and writes `STEM.pdf` and `STEM-n.svg` into the
/// output folder. Returns how many sheets.
pub fn engrave(a: Allocator, io: Io, source: []const u8, stem: []const u8, extension: []const u8, o: Options) Error!u32 {
    if (std.ascii.eqlIgnoreCase(extension, ".gabc")) {
        try put(a, io, o, "score.gabc", source);
        _ = try run(a, io, o, &.{ "gregorio", "-o", "score.gtex", "score.gabc" });
        try put(a, io, o, "column.tex", try chantTex(a, source, column(o)));
        // Twice: GregorioTeX measures its line heights on the first pass.
        try latex(a, io, o, "column.tex");
        try latex(a, io, o, "column.tex");
    } else {
        const known = for ([_][]const u8{ ".musicxml", ".xml", ".mxl", ".mscz" }) |e| {
            if (std.ascii.eqlIgnoreCase(extension, e)) break e;
        } else return error.NotAScore;
        const copy = try std.mem.concat(a, u8, &.{ "score", known });
        try put(a, io, o, copy, source);
        try put(a, io, o, "column.mss", try style(a, column(o)));
        const program = try museScore(a, io, o);
        const all = [_][]const u8{ "xvfb-run", "-a", program, "-S", "column.mss", "-o", "column.pdf", copy };
        _ = run(a, io, o, all[if (o.display) 2 else 0..]) catch |e| return if (e == error.Missing and std.mem.eql(u8, o.said.*, "mscore")) error.NoMuseScore else e;
    }
    try put(a, io, o, "sheets.tex", try sheetsTex(a, try pages(a, io, o, "column.pdf"), o));
    try latex(a, io, o, "sheets.tex");
    const total = try pages(a, io, o, "sheets.pdf");

    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, o.out_dir) catch return error.Io;
    const pdf = try std.fmt.allocPrint(a, "{s}/{s}.pdf", .{ o.out_dir, stem });
    const made = try std.fs.path.join(a, &.{ o.work_dir, "sheets.pdf" });
    cwd.copyFile(made, cwd, pdf, io, .{}) catch return error.Io;
    var n: u32 = 1;
    while (n <= total) : (n += 1) {
        const number = try std.fmt.allocPrint(a, "{d}", .{n});
        _ = try run(a, io, o, &.{ "pdftocairo", "-svg", "-f", number, "-l", number, "sheets.pdf", "sheet.svg" });
        const svg = try std.fmt.allocPrint(a, "{s}/{s}-{d}.svg", .{ o.out_dir, stem, n });
        cwd.copyFile(try std.fs.path.join(a, &.{ o.work_dir, "sheet.svg" }), cwd, svg, io, .{}) catch return error.Io;
    }
    return total;
}

const testing = std.testing;

test "columns share the paper, and a sheet is filled from the left" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var said: []const u8 = "";
    const o: Options = .{ .columns = 2, .work_dir = "w", .said = &said };
    try testing.expectApproxEqAbs(@as(f32, 3.6), column(o).width, 0.001);
    const tex = try sheetsTex(a, 3, o);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, tex, "\\includegraphics"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tex, "\\newpage"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tex, "\\hspace{3.600in}"));
}

test "a chant's title cannot add TeX, and a verse number gets no initial" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const tex = try chantTex(a, "name: A\\input{x};\n%%\n(c4) 1. La(g)", .{ .width = 3, .height = 9 });
    try testing.expect(std.mem.indexOf(u8, tex, "\\large A input x \\end{center}") != null);
    try testing.expect(std.mem.indexOf(u8, tex, "\\gresetinitiallines{0}") != null);
    try testing.expect(paper("half") != null and paper("foolscap") == null);
}
