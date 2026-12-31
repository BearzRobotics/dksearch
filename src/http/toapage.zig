//! The pages of the table of authorities (docs/decisions/0117): give it the draft, look over what was found, take
//! the Word file. The draft is not kept.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const dk = @import("dksearch");
const html = @import("html.zig");
const toa = dk.toa;

fn esc(w: *Writer, s: []const u8) Writer.Error!void {
    return html.writeEscaped(w, s);
}

fn begin(w: *Writer) Writer.Error!void {
    try html.writeHead(w, "Table of authorities");
    try w.writeAll("<body>");
    try html.writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage settings\"><h2 class=\"doctitle\">Table of authorities</h2>\n<p><a href=\"/projects\">Projects</a> · <a href=\"/authorities\">A new table</a></p>");
}

fn end(w: *Writer) Writer.Error!void {
    try html.writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

fn writeStyleChoice(w: *Writer, own: []const []const u8, chosen: []const u8) Writer.Error!void {
    try w.writeAll("<select name=\"style\">");
    for (toa.builtins) |b| {
        try w.print("<option value=\"{s}\"{s}>{s}</option>", .{ b.id, if (std.mem.eql(u8, chosen, b.id)) " selected" else "", if (std.mem.eql(u8, b.id, "michigan")) "Michigan" else "Indigo Book" });
    }
    for (own) |name| {
        const selected = std.mem.startsWith(u8, chosen, "own:") and std.mem.eql(u8, chosen[4..], name);
        try w.writeAll("<option value=\"own:");
        try esc(w, name);
        try w.writeAll(if (selected) "\" selected>" else "\">");
        try esc(w, name);
        try w.writeAll("</option>");
    }
    try w.writeAll("</select>");
}

/// The upload form, and the style `chosen` as text to copy and change.
pub fn writeStart(w: *Writer, converts: bool, own: []const []const u8, chosen: []const u8, style_text: []const u8, notice: ?[]const u8) Writer.Error!void {
    try begin(w);
    if (notice) |n| {
        try w.writeAll("<p class=\"notice\"><strong>");
        try esc(w, n);
        try w.writeAll("</strong></p>");
    }
    try w.writeAll("<p>Give your draft as a <strong>Word file</strong> to get it back with its citations marked and a Table of Authorities " ++
        "in it, or as a PDF to look the table over first and get it on its own. Nothing is kept.</p>\n" ++
        "<form action=\"/authorities\" method=\"post\" enctype=\"multipart/form-data\">" ++
        "<p><label>Draft (.docx or .pdf) <input type=\"file\" name=\"file\" accept=\".docx,.pdf\" required></label></p>");
    try w.writeAll(if (converts)
        "<p><label>PDF of a Word draft (optional) <input type=\"file\" name=\"pdf\" accept=\".pdf\"></label><br><span class=\"muted\">Without one the document server makes it, and its page breaks may differ from your word processor's.</span></p>"
    else
        "<p><label>PDF of a Word draft <input type=\"file\" name=\"pdf\" accept=\".pdf\"></label><br><span class=\"muted\">Needed with a Word file, for the page numbers: save it from your word processor.</span></p>");
    try w.writeAll("<p class=\"muted\">Put a line holding only <code>[[TOA]]</code> where the table should go; a table already there is replaced.</p><p><label>Style ");
    try writeStyleChoice(w, own, chosen);
    try w.writeAll("</label></p><p><label>Page 1 of the brief is sheet <input type=\"number\" name=\"first\" value=\"1\" min=\"1\" max=\"999\"> of the PDF</label><br>" ++
        "<span class=\"muted\">Sheets before it (cover, contents, an old table) are not read.</span></p>" ++
        "<p><button type=\"submit\" class=\"btn\">Find the authorities</button></p></form>\n");
    try w.writeAll("<details");
    if (notice != null or !std.mem.eql(u8, chosen, "michigan")) try w.writeAll(" open");
    try w.writeAll("><summary>Styles of your own</summary><form action=\"/authorities\" method=\"get\"><p><label>Start from ");
    try writeStyleChoice(w, own, chosen);
    try w.writeAll("</label> <button type=\"submit\" class=\"btn\">Show</button></p></form>" ++
        "<form action=\"/authorities\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"save-style\">" ++
        "<p><textarea name=\"toml\" rows=\"24\" cols=\"80\" spellcheck=\"false\">");
    try esc(w, style_text);
    try w.writeAll("</textarea></p><p><label>Save as <input type=\"text\" name=\"name\" maxlength=\"40\" required value=\"");
    if (std.mem.startsWith(u8, chosen, "own:")) try esc(w, chosen[4..]);
    try w.writeAll("\"></label> <button type=\"submit\" class=\"btn\">Save</button></p></form>");
    if (std.mem.startsWith(u8, chosen, "own:")) {
        try w.writeAll("<form action=\"/authorities\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"delete-style\"><input type=\"hidden\" name=\"name\" value=\"");
        try esc(w, chosen[4..]);
        try w.writeAll("\"><button type=\"submit\" class=\"btn\">Delete this style</button></form>");
    }
    try w.writeAll("</details>\n");
    try end(w);
}

/// What `/cite` is asked for an entry: a case by its first reporter citation, anything else as written.
fn lookFor(text: []const u8) []const u8 {
    const name = toa.nameLength(text);
    if (name == 0) return text;
    var rest = text[name + 2 ..];
    if (std.mem.indexOfAny(u8, rest, ";(")) |at| rest = rest[0..at];
    return std.mem.trim(u8, rest, " ");
}

fn writeQuery(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-') try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}

/// What was found, each with a link to read it, and the table as text to correct.
pub fn writeReview(w: *Writer, arena: Allocator, style: toa.Style, style_id: []const u8, entries: []const toa.Entry, draft: []const u8) (Writer.Error || Allocator.Error)!void {
    try begin(w);
    if (entries.len == 0) {
        try w.writeAll("<p class=\"notice\">No citation was found. Check that the PDF holds text (not a scan) and the sheet given for page 1.</p>");
        return end(w);
    }
    try w.print("<p>{d} {s} found. Citations are found by their form, so some may be missed or read wrongly: compare them with your draft.</p><ul>", .{ entries.len, if (entries.len == 1) "authority" else "authorities" });
    for (entries) |e| {
        try w.writeAll("<li><a target=\"_blank\" href=\"/cite?q=");
        try writeQuery(w, lookFor(e.text));
        try w.writeAll("\">");
        try esc(w, e.text);
        try w.writeAll("</a> <span class=\"muted\">");
        try esc(w, try toa.pageList(arena, style, e.pages));
        try w.writeAll("</span></li>");
    }
    try w.writeAll("</ul><h3>The table</h3><p class=\"muted\">One entry a line, its pages after <code>|</code>, under a <code># Section</code> line. Correct, remove or add lines.</p>" ++
        "<form action=\"/authorities\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"make\"><input type=\"hidden\" name=\"style\" value=\"");
    try esc(w, style_id);
    try w.print("\"><p><textarea name=\"table\" rows=\"{d}\" cols=\"100\" spellcheck=\"false\">", .{@min(40, entries.len + 12)});
    try esc(w, draft);
    try w.writeAll("</textarea></p><p><button type=\"submit\" class=\"btn\">Make the Word file</button></p></form>\n");
    try end(w);
}
