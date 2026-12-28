//! `/quote` (docs/decisions/0119): a passage of Scripture by its reference, or by its words, in each Bible; and a
//! passage of any work in the library by a phrase, with its citation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const dk = @import("dksearch");
const html = @import("html.zig");

fn esc(w: *Writer, s: []const u8) Writer.Error!void {
    return html.writeEscaped(w, s);
}

/// One passage found, ready to copy or keep.
pub const Item = struct {
    heading: []const u8,
    text: []const u8,
    /// The citation as written after the quotation.
    cite: []const u8,
    /// Where it is read; empty when the words come from a Bible file and not a document.
    href: []const u8 = "",
    note: []const u8 = "",
};

pub const Page = struct {
    ref: []const u8 = "",
    words: []const u8 = "",
    works: bool = false,
    style: dk.quoting.Style = .chicago,
    items: []const Item = &.{},
    notice: []const u8 = "",
    /// The projects a passage may be saved to; empty when the visitor keeps none.
    projects: []const dk.projects.Listed = &.{},
};

pub fn write(w: *Writer, p: Page) Writer.Error!void {
    try html.writeHead(w, "Quote");
    try w.writeAll("<body>");
    try html.writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage settings\"><h2 class=\"doctitle\">Quote</h2>\n" ++
        "<form action=\"/quote\" method=\"get\"><label>Scripture by reference <input type=\"text\" name=\"q\" maxlength=\"100\" placeholder=\"Ps 50:9, John 3:16-17, Ps 51:7 (King James)\" value=\"");
    try esc(w, p.ref);
    try w.writeAll("\"></label> <button type=\"submit\" class=\"btn\">Quote</button></form>\n" ++
        "<form action=\"/quote\" method=\"get\"><label>By its words <input type=\"text\" name=\"w\" maxlength=\"200\" value=\"");
    try esc(w, p.words);
    try w.writeAll("\"></label><label><input type=\"radio\" name=\"in\" value=\"bible\"");
    if (!p.works) try w.writeAll(" checked");
    try w.writeAll("> in Scripture</label> <label><input type=\"radio\" name=\"in\" value=\"works\"");
    if (p.works) try w.writeAll(" checked");
    try w.writeAll("> in any work</label> <label>Citation style <select name=\"style\">");
    for ([_]dk.quoting.Style{ .chicago, .mla, .indigo }) |s| {
        try w.print("<option value=\"{t}\"{s}>{s}</option>", .{ s, if (s == p.style) " selected" else "", switch (s) {
            .chicago => "Chicago",
            .mla => "MLA",
            .indigo => "Indigo Book",
        } });
    }
    try w.writeAll("</select></label> <button type=\"submit\" class=\"btn\">Find</button></form>\n");
    if (p.notice.len > 0) {
        try w.writeAll("<p class=\"notice\">");
        try esc(w, p.notice);
        try w.writeAll("</p>");
    }
    for (p.items) |item| {
        try w.writeAll("<h3>");
        if (item.href.len > 0) {
            try w.writeAll("<a href=\"");
            try esc(w, item.href);
            try w.writeAll("\">");
            try esc(w, item.heading);
            try w.writeAll("</a>");
        } else try esc(w, item.heading);
        try w.writeAll("</h3><blockquote>");
        try esc(w, item.text);
        try w.writeAll("</blockquote>");
        if (item.note.len > 0) {
            try w.writeAll("<p class=\"muted small\">");
            try esc(w, item.note);
            try w.writeAll("</p>");
        }
        // Whole, to select and copy.
        try w.writeAll("<p><textarea readonly rows=\"3\" cols=\"80\" aria-label=\"To copy\">\u{201c}");
        try esc(w, item.text);
        try w.writeAll("\u{201d} ");
        try esc(w, item.cite);
        try w.writeAll("</textarea></p>");
        if (p.projects.len == 0) continue;
        try w.writeAll("<form action=\"/projects\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"add-passage\"><input type=\"hidden\" name=\"title\" value=\"");
        try esc(w, item.heading);
        try w.writeAll("\"><input type=\"hidden\" name=\"cite\" value=\"");
        try esc(w, item.cite);
        try w.writeAll("\"><input type=\"hidden\" name=\"href\" value=\"");
        try esc(w, item.href);
        try w.writeAll("\"><input type=\"hidden\" name=\"passage\" value=\"");
        try esc(w, item.text);
        try w.writeAll("\"><label>Save to <select name=\"id\">");
        for (p.projects) |project| {
            try w.print("<option value=\"{s}\">", .{&project.id});
            try esc(w, project.title);
            try w.writeAll("</option>");
        }
        try w.writeAll("</select></label> <button type=\"submit\" class=\"btn\">Save</button></form>");
    }
    try html.writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}
