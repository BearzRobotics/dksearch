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
        "in it, or as a PDF to get the table on its own. You look the entries over first. A PDF is not kept; a Word draft is held " ++
        "here only until its file is made or you give another.</p>\n" ++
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
pub fn lookFor(text: []const u8) []const u8 {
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

/// Whether an authority is in the library here: `unchecked` when it is not a citation that can be looked up (a book,
/// an article) or there were too many to look up.
pub const Check = struct { state: enum { found, missing, unchecked } = .unchecked, href: []const u8 = "" };

fn writeCheck(w: *Writer, c: Check) Writer.Error!void {
    switch (c.state) {
        .found => {
            try w.writeAll("<a target=\"_blank\" rel=\"noopener noreferrer\" href=\"");
            try esc(w, c.href);
            try w.writeAll("\">in your library</a>");
        },
        .missing => try w.writeAll("<strong>not found</strong>"),
        .unchecked => try w.writeAll("<span class=\"muted\">not checked</span>"),
    }
}

fn writeCheckNote(w: *Writer, checks: []const Check) Writer.Error!void {
    var missing: usize = 0;
    for (checks) |c| missing += @intFromBool(c.state == .missing);
    if (missing > 0) try w.print("<p class=\"notice\">{d} not found in your library.</p>", .{missing});
    try w.writeAll("<p class=\"muted\">The check looks only in your own library, by citation. <em>Not found</em> does not mean the authority does not exist, " ++
        "and <em>in your library</em> does not mean it is still good law or says what your draft says.</p>");
}

/// What was found, each with a link to read it, and the table as text to correct.
pub fn writeReview(w: *Writer, arena: Allocator, style: toa.Style, style_id: []const u8, entries: []const toa.Entry, checks: []const Check, draft: []const u8) (Writer.Error || Allocator.Error)!void {
    try begin(w);
    if (entries.len == 0) {
        try w.writeAll("<p class=\"notice\">No citation was found. Check that the PDF holds text (not a scan) and the sheet given for page 1.</p>");
        return end(w);
    }
    try w.print("<p>{d} {s} found. Citations are found by their form, so some may be missed or read wrongly: compare them with your draft.</p>", .{ entries.len, if (entries.len == 1) "authority" else "authorities" });
    try writeCheckNote(w, checks);
    try w.writeAll("<ul>");
    for (entries, checks) |e, c| {
        try w.writeAll("<li><a target=\"_blank\" href=\"/cite?q=");
        try writeQuery(w, lookFor(e.text));
        try w.writeAll("\">");
        try esc(w, e.text);
        try w.writeAll("</a> <span class=\"muted\">");
        try esc(w, try toa.pageList(arena, style, e.pages));
        try w.writeAll("</span> &middot; ");
        try writeCheck(w, c);
        try w.writeAll("</li>");
    }
    try w.writeAll("</ul><h3>The table</h3><p class=\"muted\">One entry a line, its pages after <code>|</code>, under a <code># Section</code> line. Correct, remove or add lines.</p>" ++
        "<form action=\"/authorities\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"make\"><input type=\"hidden\" name=\"style\" value=\"");
    try esc(w, style_id);
    try w.print("\"><p><textarea name=\"table\" rows=\"{d}\" cols=\"100\" spellcheck=\"false\">", .{@min(40, entries.len + 12)});
    try esc(w, draft);
    try w.writeAll("</textarea></p><p><button type=\"submit\" class=\"btn\">Make the Word file</button></p></form>\n");
    try end(w);
}

/// The rows of a Word draft's table, to keep, correct, move or add to before the file is made.
pub fn writeWordReview(w: *Writer, style: toa.Style, style_id: []const u8, token: []const u8, rows: []const toa.Row, checks: []const Check) Writer.Error!void {
    try begin(w);
    try w.print("<p>{d} {s} found. Compare them with your draft: untick what does not belong, correct what was read wrongly, and add what was missed.</p>", .{ rows.len, if (rows.len == 1) "authority" else "authorities" });
    try writeCheckNote(w, checks);
    try w.writeAll("<form action=\"/authorities\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"make-word\"><input type=\"hidden\" name=\"style\" value=\"");
    try esc(w, style_id);
    try w.print("\"><input type=\"hidden\" name=\"token\" value=\"{s}\"><input type=\"hidden\" name=\"rows\" value=\"{d}\">", .{ token, rows.len });
    for (rows, checks, 0..) |row, c, i| {
        try w.print("<div class=\"toa-row\"><input type=\"checkbox\" name=\"keep{d}\" value=\"1\" checked aria-label=\"Keep\"><input type=\"hidden\" name=\"found{d}\" value=\"", .{ i, i });
        try esc(w, row.text);
        try w.print("\"><input type=\"text\" class=\"toa-text\" name=\"text{d}\" aria-label=\"Authority\" required value=\"", .{i});
        try esc(w, row.text);
        try w.print("\"><select name=\"section{d}\" aria-label=\"Section\">", .{i});
        for (style.sections, 0..) |section, n| {
            try w.print("<option value=\"{d}\"{s}>", .{ n, if (n == row.section) " selected" else "" });
            try esc(w, section.title);
            try w.writeAll("</option>");
        }
        try w.print("</select><input type=\"text\" class=\"toa-pages\" name=\"pages{d}\" aria-label=\"Pages\" value=\"", .{i});
        try esc(w, row.pages);
        try w.writeAll("\"> ");
        try writeCheck(w, c);
        try w.writeAll("</div>");
    }
    try w.writeAll("<h3>Add what was missed</h3><p class=\"muted\">Under a <code># Section</code> line, one a line with its pages after <code>|</code>. " ++
        "Written as your draft writes it, it is marked there too.</p><p><textarea name=\"added\" rows=\"5\" cols=\"100\" spellcheck=\"false\">\n# ");
    try esc(w, style.sections[style.sections.len - 1].title);
    try w.writeAll("\n</textarea></p><p><button type=\"submit\" class=\"btn\">Make the Word file</button></p></form>\n");
    try end(w);
}
