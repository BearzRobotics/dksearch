//! The pages of research projects: the list, one project with its groups and sources, and the form that saves a
//! document into one. Every change is a posted form; the caller has been checked before anything here is reached.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const dk = @import("dksearch");
const html = @import("html.zig");

const Project = dk.projects.Project;
const Listed = dk.projects.Listed;

fn esc(w: *Writer, s: []const u8) Writer.Error!void {
    return html.writeEscaped(w, s);
}

fn begin(w: *Writer, title: []const u8) Writer.Error!void {
    try html.writeHead(w, title);
    try w.writeAll("<body>");
    try html.writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage settings projects\">");
}

fn end(w: *Writer) Writer.Error!void {
    try html.writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

fn formStart(w: *Writer, id: []const u8, action: []const u8) Writer.Error!void {
    try w.writeAll("<form action=\"/projects\" method=\"post\"><input type=\"hidden\" name=\"id\" value=\"");
    try esc(w, id);
    try w.print("\"><input type=\"hidden\" name=\"action\" value=\"{s}\">", .{action});
}

fn writeSize(w: *Writer, size: u64) Writer.Error!void {
    if (size < 1024 * 1024) try w.print("{d} KB", .{(size + 1023) / 1024}) else try w.print("{d} MB", .{(size + 512 * 1024) / (1024 * 1024)});
}

/// A picture this small is shown on the project's own page; a larger one on its own.
const thumbnail_bytes = 4 * 1024 * 1024;

fn writeFiles(w: *Writer, id: []const u8, p: Project) Writer.Error!void {
    try w.writeAll("<h3>Files</h3>");
    if (p.files.len > 0) {
        try w.writeAll("<ul>");
        for (p.files) |f| {
            try w.print("<li><a href=\"/projects/file?id={s}&amp;n={d}&amp;view=1\">", .{ id, f.id });
            try esc(w, f.name);
            try w.writeAll("</a> <span class=\"muted\">");
            if (f.library.len > 0) try w.writeAll("from the library") else try writeSize(w, f.size);
            try w.writeAll("</span>");
            const kind = dk.projects.fileKind(f.name) orelse .txt;
            if (kind.isPicture() and f.size <= thumbnail_bytes) try w.print("<br><img class=\"diagram\" loading=\"lazy\" alt=\"\" src=\"/projects/file?id={s}&amp;n={d}\">", .{ id, f.id });
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul>");
    }
    try w.writeAll("<form action=\"/projects/file\" method=\"post\" enctype=\"multipart/form-data\"><input type=\"hidden\" name=\"id\" value=\"");
    try esc(w, id);
    try w.writeAll("\"><label>Add a file <input type=\"file\" name=\"file\" accept=\".gabc,.musicxml,.mscz,.byz,.byzx,.svg,.png,.jpg,.jpeg,.pdf,.md,.txt,.docx,.odt,.xlsx,.ods,.pptx,.odp,.xcf,.kra,.blend,.fcstd\" required></label> <button type=\"submit\" class=\"btn\">Add</button></form>\n");
}

pub const Edit = struct { url: []const u8, copy: []const u8, out: bool };

fn editForm(w: *Writer, id: []const u8, n: u32, action: []const u8, button: []const u8) Writer.Error!void {
    try formStart(w, id, action);
    try w.print("<input type=\"hidden\" name=\"n\" value=\"{d}\"><button type=\"submit\" class=\"btn small\">{s}</button></form>", .{ n, button });
}

/// One file: the picture, what it says, and the authorities it names, to add as sources.
/// The PDF reader: its bar, the pages (drawn by the script) and the list of highlights.
fn writeReader(w: *Writer, id: []const u8, p: Project, f: dk.projects.File, pages: u32) Writer.Error!void {
    if (pages == 0) return w.writeAll("<p class=\"notice\">This PDF cannot be shown here: it may be damaged or locked, no longer in the library or not open to you, or pdftoppm and pdfinfo (poppler-utils) are not installed.</p>");
    try w.print("<div class=\"pdf-reader\" data-id=\"{s}\" data-n=\"{d}\" data-pages=\"{d}\" data-name=\"", .{ id, f.id, pages });
    try esc(w, f.name);
    try w.print("\"><noscript><p>The reader needs script; <a href=\"/projects/file?id={s}&amp;n={d}\">open the PDF</a>.</p></noscript>", .{ id, f.id });
    try w.print("<div class=\"pdf-bar\"><label class=\"inline\">Page <input type=\"number\" class=\"pdf-number\" min=\"1\" max=\"{d}\" value=\"1\"></label> of {d} <button type=\"button\" class=\"btn secondary small pdf-out\" aria-label=\"Smaller\">&minus;</button><button type=\"button\" class=\"btn secondary small pdf-in\" aria-label=\"Larger\">+</button> <button type=\"button\" class=\"btn secondary small pdf-area\" aria-pressed=\"false\" title=\"Drag a box over a picture, a table or a scanned page\">&#9974; Area</button>", .{ pages, pages });
    try w.writeAll("<label class=\"inline\">&ldquo;To note&rdquo; adds to <select class=\"pdf-into\"><option value=\"0\">a new note</option>");
    for (p.notes) |n| {
        try w.print("<option value=\"{d}\">", .{n.id});
        try esc(w, n.title);
        try w.writeAll("</option>");
    }
    try w.writeAll("</select></label> <span class=\"pdf-said muted small\" role=\"status\"></span></div><div class=\"pdf-body\"><div class=\"pdf-pages\"></div><div class=\"pdf-marks\" aria-label=\"Highlights and notes\"></div></div></div>" ++ pdf_script);
}

/// Which project to read a library PDF in.
pub fn writeMarkChoice(w: *Writer, doc: []const u8, title: []const u8, page: u32, projects: []const dk.projects.Listed) Writer.Error!void {
    try begin(w, "Read and mark up");
    try w.writeAll("<h2 class=\"doctitle\">");
    try esc(w, title);
    try w.writeAll("</h2><p>Your highlights and notes are kept in a project. Which one?</p><form action=\"/projects\" method=\"post\"><input type=\"hidden\" name=\"action\" value=\"read-library\"><input type=\"hidden\" name=\"doc\" value=\"");
    try esc(w, doc);
    try w.print("\"><input type=\"hidden\" name=\"page\" value=\"{d}\"><label>Project <select name=\"id\">", .{page});
    for (projects) |p| {
        try w.print("<option value=\"{s}\">", .{&p.id});
        try esc(w, p.title);
        try w.writeAll("</option>");
    }
    try w.writeAll("<option value=\"\">A new project</option></select></label> <label>Name of a new one <input type=\"text\" name=\"title\" maxlength=\"200\"></label> <button type=\"submit\" class=\"btn\">Read it</button></form><p><a href=\"/doc/");
    try esc(w, doc);
    try w.writeAll("\">Back to the document</a></p>");
    try end(w);
}

pub fn writeFile(w: *Writer, id: []const u8, p: Project, f: dk.projects.File, kind: dk.projects.FileKind, words: []const u8, cites: []const []const u8, douay: bool, suggestions: []const dk.scripture.Suggestion, edit: ?Edit, paras: []const []const u8, can_write: bool, formatted: []const u8, dictionaries: bool, pdf_pages: u32) Writer.Error!void {
    try beginWorkspace(w, f.name, id, p, .{ .file = f.id, .dictionaries = dictionaries });
    try w.writeAll("<h2 class=\"doctitle\">");
    try esc(w, f.name);
    if (f.library.len > 0) {
        try w.writeAll("</h2><p><a href=\"/doc/");
        try esc(w, f.library);
        try w.writeAll("\">The document in the library</a> · <a href=\"/doc/");
        try esc(w, f.library);
        try w.writeAll("/pdf\">Open the PDF</a> <span class=\"muted small\">Your highlights are kept in this project; the book is not copied.</span></p>");
    } else {
    try w.print("</h2><p><a href=\"/projects/file?id={s}&amp;n={d}&amp;download=1\">Download</a> · <a href=\"/projects/file?id={s}&amp;n={d}\">Open</a> <span class=\"muted\">", .{ id, f.id, id, f.id });
    try writeSize(w, f.size);
    try w.writeAll("</span></p>");
    }
    if (kind.isWritable()) {
        if (can_write) try w.print("<p><a class=\"btn\" href=\"/projects/file?id={s}&amp;n={d}&amp;write=1\">Write in the document server</a></p>", .{ id, f.id });
        if (f.version > 0) {
            try w.writeAll("<p class=\"muted small\">Earlier versions:");
            var v = f.version -| dk.projects.max_versions;
            while (v < f.version) : (v += 1) try w.print(" <a href=\"/projects/file?id={s}&amp;n={d}&amp;v={d}\">{d}</a>", .{ id, f.id, v, v + 1 });
            try w.writeAll("</p>");
        }
    }
    if (edit) |e| {
        try w.writeAll("<fieldset><legend>Edit a copy</legend>");
        if (e.out) {
            try w.writeAll("<p>A copy is out as <code>");
            try esc(w, e.copy);
            try w.writeAll("</code> in the shared folder.");
            if (e.url.len > 0) {
                try w.writeAll(" <a href=\"");
                try esc(w, e.url);
                try w.writeAll("\" target=\"_blank\" rel=\"noopener\">Open the browser editor</a> (the folder is <code>/dksearch</code> there), or edit it from your own computer.");
            }
            try w.writeAll(" Save under the same name, then bring it back. Your original stays as it is.</p>");
            try editForm(w, id, f.id, "edit-back", "Bring it back");
            try editForm(w, id, f.id, "edit-drop", "Discard the copy");
        } else {
            try editForm(w, id, f.id, "edit-out", "Edit a copy");
        }
        try w.writeAll("</fieldset>");
    }
    if (kind == .pdf) try writeReader(w, id, p, f, pdf_pages);
    if (formatted.len > 0) {
        try w.writeAll("<div class=\"doctext rendered\">");
        try w.writeAll(formatted);
        try w.writeAll("</div>");
    }
    if (kind.isPicture()) try w.print("<p><img class=\"diagram\" alt=\"\" src=\"/projects/file?id={s}&amp;n={d}\"></p>", .{ id, f.id });
    if (suggestions.len > 0) {
        try w.writeAll("<h3>Worth a second look</h3><p class=\"muted small\">Suggestions only. Nothing in your file is changed, and translations word things differently, so read the passage before you act.</p><ul>");
        for (suggestions) |s| {
            try w.writeAll("<li><strong>");
            try esc(w, s.found);
            try w.writeAll("</strong>");
            if (s.suggest.len > 0) {
                try w.writeAll(": perhaps <a href=\"/quote?q=");
                for (s.suggest) |b| if (std.ascii.isAlphanumeric(b)) try w.writeByte(b) else try w.print("%{X:0>2}", .{b});
                if (douay and std.mem.startsWith(u8, s.suggest, "Psalm ")) try w.writeAll("%20Douay");
                try w.writeAll("\">");
                try esc(w, s.suggest);
                try w.writeAll("</a>");
            }
            try w.writeAll(". ");
            try esc(w, s.why);
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul>");
    }
    if (cites.len > 0) {
        try w.writeAll("<h3>Cited in it</h3>");
        try w.print("<p class=\"muted small\">Psalm and Kings numbers here are read as the {s}. <a href=\"/projects/file?id={s}&amp;n={d}&amp;view=1{s}\">Read them as the {s}</a></p>", .{ if (douay) "Douay-Rheims (and Orthodox) number them" else "King James numbers them", id, f.id, if (douay) "" else "&amp;num=douay", if (douay) "King James" else "Douay-Rheims" });
        try formStart(w, id, "add-cites");
        try w.writeAll("<ul>");
        for (cites) |c| {
            try w.writeAll("<li><label><input type=\"checkbox\" name=\"c\" value=\"");
            try esc(w, c);
            try w.writeAll("\"> ");
            try esc(w, c);
            try w.writeAll("</label> <a href=\"/cite?q=");
            for (c) |b| if (std.ascii.isAlphanumeric(b)) try w.writeByte(b) else try w.print("%{X:0>2}", .{b});
            try w.writeAll("\">read</a></li>");
        }
        try w.writeAll("</ul><button type=\"submit\" class=\"btn\">Add the ticked ones as sources</button></form>\n");
    }
    if (paras.len > 0) {
        // Under a formatted view the paragraphs for marking are folded away.
        if (formatted.len > 0) try w.writeAll("<details><summary>Mark passages and leave notes</summary>");
        try writeMarked(w, id, f, paras);
        if (formatted.len > 0) try w.writeAll("</details>");
    } else if (words.len > 0) {
        try w.writeAll("<details><summary>Its text</summary><pre class=\"wrap\">");
        try esc(w, words);
        try w.writeAll("</pre></details>");
    }
    try formStart(w, id, "remove-file");
    try w.print("<input type=\"hidden\" name=\"file\" value=\"{d}\"><button type=\"submit\" class=\"btn\">Remove this file from the project</button></form>\n", .{f.id});
    try endWorkspace(w);
}

/// A paragraph with the marked words highlighted: the whole of it when a mark names none.
fn writeParagraph(w: *Writer, f: dk.projects.File, n: u32, para: []const u8) Writer.Error!void {
    var whole = false;
    for (f.marks) |m| if (m.para == n and (m.words.len == 0 or std.mem.indexOf(u8, para, m.words) == null)) {
        whole = true;
    };
    try w.print("<p id=\"p{d}\" class=\"wrap\">", .{n});
    if (whole) try w.writeAll("<mark>");
    var at: usize = 0;
    while (at < para.len) {
        // The earliest marked words from here, the longest of those that start together.
        var from: usize = para.len;
        var len: usize = 0;
        for (f.marks) |m| {
            if (m.para != n or m.words.len == 0 or whole) continue;
            const found = std.mem.indexOfPos(u8, para, at, m.words) orelse continue;
            if (found < from or (found == from and m.words.len > len)) {
                from = found;
                len = m.words.len;
            }
        }
        try esc(w, para[at..from]);
        if (from == para.len) break;
        try w.writeAll("<mark>");
        try esc(w, para[from..][0..len]);
        try w.writeAll("</mark>");
        at = from + len;
    }
    if (whole) try w.writeAll("</mark>");
    try w.writeAll("</p>");
}

/// A text file as paragraphs that can be highlighted and noted on.
fn writeMarked(w: *Writer, id: []const u8, f: dk.projects.File, paras: []const []const u8) Writer.Error!void {
    try w.writeAll("<h3>Your copy</h3><p class=\"muted small\">Open ¶ beside a paragraph to highlight words of it, or all of it, and to leave a note. The text itself is not changed.</p>");
    for (paras, 1..) |para, i| {
        const n: u32 = @intCast(i);
        try writeParagraph(w, f, n, para);
        for (f.marks, 0..) |m, at| {
            if (m.para != n) continue;
            try w.writeAll("<blockquote class=\"small\">");
            try esc(w, if (m.note.len > 0) m.note else "Highlighted");
            try formStart(w, id, "unmark");
            try w.print("<input type=\"hidden\" name=\"n\" value=\"{d}\"><input type=\"hidden\" name=\"at\" value=\"{d}\"><button type=\"submit\" class=\"btn small\">Remove mark</button></form></blockquote>", .{ f.id, at });
        }
        try w.print("<details class=\"small\"><summary>¶{d}</summary>", .{n});
        try formStart(w, id, "mark");
        try w.print("<input type=\"hidden\" name=\"n\" value=\"{d}\"><input type=\"hidden\" name=\"para\" value=\"{d}\"><label>Words to highlight (empty: all of it) <input type=\"text\" name=\"words\" maxlength=\"1000\"></label><label>Note <textarea name=\"note\" rows=\"2\"></textarea></label><button type=\"submit\" class=\"btn small\">Mark</button></form></details>", .{ f.id, n });
    }
}

fn sourceName(w: *Writer, p: Project, id: u32) Writer.Error!void {
    const s = p.source(id) orelse return;
    try esc(w, if (s.cite.len > 0) s.cite else s.title);
}

fn sourceChoice(w: *Writer, p: Project, name: []const u8) Writer.Error!void {
    try w.print("<select name=\"{s}\">", .{name});
    for (p.sources) |s| {
        try w.print("<option value=\"{d}\">", .{s.id});
        try esc(w, if (s.cite.len > 0) s.cite else s.title);
        try w.writeAll("</option>");
    }
    try w.writeAll("</select>");
}

fn relateForm(w: *Writer, id: []const u8, action: []const u8, r: dk.projects.Relation, button: []const u8) Writer.Error!void {
    try formStart(w, id, action);
    try w.print("<input type=\"hidden\" name=\"from\" value=\"{d}\"><input type=\"hidden\" name=\"to\" value=\"{d}\"><input type=\"hidden\" name=\"label\" value=\"", .{ r.from, r.to });
    try esc(w, r.label);
    try w.print("\"><button type=\"submit\" class=\"btn small\">{s}</button></form>", .{button});
}

/// The chosen part as it goes in an address.
fn writePart(w: *Writer, part: dk.chart.Part) Writer.Error!void {
    try w.print("&amp;group={d}", .{part.group});
    for (part.trees) |n| try w.print("&amp;tree={d}", .{n});
    for (part.hidden) |n| try w.print("&amp;hide={d}", .{n});
}

/// The sources a tree can start from: those that lead to another.
fn writeTreeChoice(w: *Writer, p: Project, part: dk.chart.Part) Writer.Error!void {
    try w.print("<details{s}><summary>Trees: draw only what follows from chosen sources, each in its own colour (up to {d})</summary>", .{ if (part.trees.len > 0) " open" else "", dk.chart.max_trees });
    for (p.sources) |s| {
        const leads = for (p.relations) |r| {
            if (r.from == s.id) break true;
        } else false;
        if (!leads) continue;
        const chosen = std.mem.indexOfScalar(u32, part.trees, s.id);
        try w.print("<div><label><input type=\"checkbox\" name=\"tree\" value=\"{d}\"{s}> ", .{ s.id, if (chosen != null) " checked" else "" });
        try esc(w, if (s.title.len > 0) s.title else s.cite);
        try w.writeAll("</label>");
        if (chosen) |at| try w.print(" <span class=\"muted small\">tree {d}</span> <label class=\"small\"><input type=\"checkbox\" name=\"hide\" value=\"{d}\"{s}> hide</label>", .{ at + 1, s.id, if (std.mem.indexOfScalar(u32, part.hidden, s.id) != null) " checked" else "" });
        try w.writeAll("</div>");
    }
    try w.writeAll("</details>");
}

pub fn writeChart(w: *Writer, id: []const u8, p: Project, part: dk.chart.Part, drawn: bool, proposed: []const dk.projects.Relation) Writer.Error!void {
    try beginWorkspace(w, "Chart", id, p, .{ .view = "chart" });
    try w.writeAll("<h2 class=\"doctitle\">Relations</h2>");
    try w.print("<form action=\"/projects/chart\" method=\"get\"><input type=\"hidden\" name=\"id\" value=\"{s}\"><input type=\"hidden\" name=\"view\" value=\"1\"><label>Draw the group ", .{id});
    try writeGroupChoice(w, p, "group", part.group);
    try w.writeAll("</label>");
    try writeTreeChoice(w, p, part);
    try w.writeAll(" <button type=\"submit\" class=\"btn\">Draw</button></form>");
    if (drawn) {
        try w.print("<p><a href=\"/projects/chart?id={s}", .{id});
        try writePart(w, part);
        try w.print("&amp;download=1\">Download the chart (SVG)</a></p><p><img class=\"diagram\" alt=\"The chart\" src=\"/projects/chart?id={s}", .{id});
        try writePart(w, part);
        try w.writeAll("\"></p>");
    } else try w.writeAll("<p class=\"muted\">Nothing here is related to anything yet. Add a relation below.</p>");
    if (p.sources.len > 1) {
        try w.writeAll("<fieldset><legend>Add a relation</legend>");
        try formStart(w, id, "relate");
        try sourceChoice(w, p, "from");
        try w.writeAll(" <input type=\"text\" name=\"label\" maxlength=\"60\" value=\"relies on\" aria-label=\"How they are related\"> ");
        try sourceChoice(w, p, "to");
        try w.writeAll(" <button type=\"submit\" class=\"btn\">Add</button></form></fieldset>");
    }
    if (proposed.len > 0) {
        try w.writeAll("<h3>Proposed</h3><p class=\"muted small\">The first one's text holds the second one's citation. Add those that are right.</p><ul>");
        for (proposed) |r| {
            try w.writeAll("<li>");
            try sourceName(w, p, r.from);
            try w.writeAll(" cites ");
            try sourceName(w, p, r.to);
            try relateForm(w, id, "relate", r, "Add");
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul>");
    }
    if (p.relations.len > 0) {
        try w.writeAll("<h3>Relations</h3><ul>");
        for (p.relations) |r| {
            try w.writeAll("<li>");
            try sourceName(w, p, r.from);
            try w.writeAll(" <em>");
            try esc(w, r.label);
            try w.writeAll("</em> ");
            try sourceName(w, p, r.to);
            try relateForm(w, id, "unrelate", r, "Remove");
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul><h3>Arranging by hand</h3><p>Download the chart, move the boxes in Inkscape (move each box as a whole), save, and give it back here. The places are kept when the chart is drawn again; the arrows are redrawn.</p><form action=\"/projects/chart\" method=\"post\" enctype=\"multipart/form-data\"><input type=\"hidden\" name=\"id\" value=\"");
        try esc(w, id);
        try w.writeAll("\"><input type=\"file\" name=\"file\" accept=\".svg\" required> <button type=\"submit\" class=\"btn\">Keep these places</button></form>");
        try formStart(w, id, "unplace");
        try w.writeAll("<button type=\"submit\" class=\"btn\">Let the chart arrange itself again</button></form>");
    }
    try endWorkspace(w);
}

pub fn writeList(w: *Writer, projects: []const Listed) Writer.Error!void {
    try begin(w, "Projects");
    try w.writeAll("<h2 class=\"doctitle\">Projects</h2>\n<p class=\"row\"><a class=\"btn secondary small\" href=\"/quote\">Quote a passage</a> <a class=\"btn secondary small\" href=\"/authorities\">Table of authorities from a draft</a></p>\n");
    try formStart(w, "", "create");
    try w.writeAll("<div class=\"row\"><input type=\"text\" name=\"title\" maxlength=\"200\" required aria-label=\"New project\" placeholder=\"Name a new project\"> <button type=\"submit\" class=\"btn\">Start</button></div></form>\n");
    if (projects.len == 0) {
        try w.writeAll("<p class=\"muted\">No project yet. Start one here, or with <em>Save to a project</em> on a document.</p>");
    } else {
        try w.writeAll("<ul class=\"cards\">");
        for (projects) |p| {
            try w.print("<li><a href=\"/projects?id={s}\">", .{&p.id});
            try esc(w, p.title);
            try w.print("</a> <span class=\"muted small\">{d} {s}</span></li>", .{ p.sources, if (p.sources == 1) "source" else "sources" });
        }
        try w.writeAll("</ul>");
    }
    try end(w);
}

/// The groups as choices, each under the one it is in.
fn writeGroupOptions(w: *Writer, p: Project, parent: u32, depth: usize, chosen: u32) Writer.Error!void {
    if (depth > 20) return;
    for (p.groups) |g| {
        if (g.parent != parent) continue;
        try w.print("<option value=\"{d}\"{s}>", .{ g.id, if (g.id == chosen) " selected" else "" });
        for (0..depth) |_| try w.writeAll("&nbsp;&nbsp;");
        try esc(w, g.name);
        try w.writeAll("</option>");
        try writeGroupOptions(w, p, g.id, depth + 1, chosen);
    }
}

fn writeGroupChoice(w: *Writer, p: Project, name: []const u8, chosen: u32) Writer.Error!void {
    try w.print("<select name=\"{s}\"><option value=\"0\">(the project itself)</option>", .{name});
    try writeGroupOptions(w, p, 0, 0, chosen);
    try w.writeAll("</select>");
}

fn writeSource(w: *Writer, id: []const u8, p: Project, s: dk.projects.Source) Writer.Error!void {
    try w.writeAll("<li><strong>");
    if (s.href.len > 0) {
        try w.writeAll("<a href=\"");
        try esc(w, s.href);
        try w.writeAll("\" rel=\"noopener noreferrer\">");
    }
    try esc(w, if (s.cite.len > 0) s.cite else s.title);
    if (s.href.len > 0) try w.writeAll("</a>");
    try w.writeAll("</strong>");
    if (s.cite.len > 0 and !std.mem.eql(u8, s.cite, s.title)) {
        try w.writeByte(' ');
        try esc(w, s.title);
    }
    if (s.from.len > 0) {
        try w.writeAll(" <span class=\"muted small\">");
        try esc(w, s.from);
        try w.writeAll("</span>");
    }
    if (s.passage.len > 0) {
        try w.writeAll("<blockquote class=\"doctext\">");
        try esc(w, s.passage);
        try w.writeAll("</blockquote>");
    }
    if (s.note.len > 0) {
        try w.writeAll("<p>");
        try esc(w, s.note);
        try w.writeAll("</p>");
    }
    try w.writeAll("<details><summary class=\"muted small\">Change</summary>");
    try formStart(w, id, "edit-source");
    try w.print("<input type=\"hidden\" name=\"source\" value=\"{d}\"><label>Cited as <input type=\"text\" name=\"cite\" maxlength=\"200\" value=\"", .{s.id});
    try esc(w, s.cite);
    try w.writeAll("\"></label><label>Group ");
    try writeGroupChoice(w, p, "group", s.group);
    try w.writeAll("</label><label>Passage<textarea name=\"passage\" rows=\"6\">");
    try esc(w, s.passage);
    try w.writeAll("</textarea></label><label>Note<textarea name=\"note\" rows=\"3\">");
    try esc(w, s.note);
    try w.writeAll("</textarea></label><button type=\"submit\" class=\"btn\">Save</button></form>");
    if (std.mem.startsWith(u8, s.href, "/doc/")) {
        try formStart(w, id, "keep-copy");
        try w.print("<input type=\"hidden\" name=\"source\" value=\"{d}\"><button type=\"submit\" class=\"btn small\">Keep my own copy to mark up</button></form>", .{s.id});
    }
    try formStart(w, id, "remove-source");
    try w.print("<input type=\"hidden\" name=\"source\" value=\"{d}\"><button type=\"submit\" class=\"btn danger small\">Remove from the project</button></form></details></li>", .{s.id});
}

fn writeGroup(w: *Writer, id: []const u8, p: Project, group: u32, depth: usize) Writer.Error!void {
    if (depth > 20) return;
    try w.writeAll("<ul class=\"project-sources cards\">");
    for (p.sources) |s| if (s.group == group) try writeSource(w, id, p, s);
    try w.writeAll("</ul>");
    for (p.groups) |g| {
        if (g.parent != group) continue;
        try w.writeAll("<details open class=\"project-group\"><summary><strong>");
        try esc(w, g.name);
        try w.writeAll("</strong></summary>");
        try writeGroup(w, id, p, g.id, depth + 1);
        try w.writeAll("<details><summary class=\"muted small\">Rename or remove this group</summary>");
        try formStart(w, id, "rename-group");
        try w.print("<input type=\"hidden\" name=\"group\" value=\"{d}\"><input type=\"text\" name=\"title\" maxlength=\"200\" required aria-label=\"Group name\" value=\"", .{g.id});
        try esc(w, g.name);
        try w.writeAll("\"> <button type=\"submit\" class=\"btn\">Rename</button></form>");
        try formStart(w, id, "remove-group");
        try w.print("<input type=\"hidden\" name=\"group\" value=\"{d}\"><button type=\"submit\" class=\"btn danger small\">Remove the group (its sources are kept)</button></form></details></details>", .{g.id});
    }
}

pub const Found = struct { name: []const u8, href: []const u8, snippet: []const u8 };

/// The notes as formatted HTML (already made safe), in the order of `Project.notes`, and what the right side shows.
pub const Notes = struct {
    rendered: []const []const u8 = &.{},
    /// The note shown; 0 for none.
    open: u32 = 0,
    view: enum { note, new, sources, tools } = .sources,
    /// The note a new one goes under.
    parent: u32 = 0,
    editing: bool = false,
};

const pdf_script = "<script src=\"/assets/pdfread.js?v=" ++ html.pdfread_js_version ++ "\" defer></script>";
const notes_script = "<script src=\"/assets/notes.js?v=" ++ html.notes_js_version ++ "\" defer></script>";

/// What is marked in the left panel.
const Current = struct { note: u32 = 0, file: u32 = 0, view: []const u8 = "", dictionaries: bool = false };

fn writeLink(w: *Writer, on: bool) Writer.Error!void {
    if (on) try w.writeAll(" class=\"on\" aria-current=\"page\"");
}

fn writeTree(w: *Writer, id: []const u8, p: Project, parent: u32, current: u32, depth: usize) Writer.Error!void {
    if (depth > 20) return;
    var any = false;
    for (p.notes) |n| {
        if (n.parent != parent) continue;
        if (!any) try w.writeAll("<ul>");
        any = true;
        try w.print("<li><a href=\"/projects?id={s}&amp;note={d}\"", .{ id, n.id });
        try writeLink(w, n.id == current);
        try w.writeByte('>');
        try esc(w, n.title);
        try w.writeAll("</a>");
        try writeTree(w, id, p, n.id, current, depth + 1);
        try w.writeAll("</li>");
    }
    if (any) try w.writeAll("</ul>");
}

fn writeSourceTree(w: *Writer, id: []const u8, p: Project, group: u32, depth: usize) Writer.Error!void {
    if (depth > 20) return;
    try w.writeAll("<ul>");
    for (p.groups) |g| {
        if (g.parent != group) continue;
        try w.writeAll("<li><details open><summary>");
        try esc(w, g.name);
        try w.writeAll("</summary>");
        try writeSourceTree(w, id, p, g.id, depth + 1);
        try w.writeAll("</details></li>");
    }
    for (p.sources) |s| {
        if (s.group != group) continue;
        if (s.href.len > 0) {
            try w.writeAll("<li><a target=\"_blank\" rel=\"noopener noreferrer\" href=\"");
            try esc(w, s.href);
            try w.writeAll("\">");
        } else try w.print("<li><a href=\"/projects?id={s}&amp;view=sources\">", .{id});
        try esc(w, if (s.cite.len > 0) s.cite else s.title);
        try w.writeAll("</a></li>");
    }
    try w.writeAll("</ul>");
}

/// Everything the project holds, as folders.
fn writeExplorer(w: *Writer, id: []const u8, p: Project, current: Current) Writer.Error!void {
    try w.writeAll("<div class=\"pj-all\"><h3>Everything in this project</h3><details><summary>Notes</summary>");
    try writeTree(w, id, p, 0, current.note, 0);
    try w.writeAll("</details><details open><summary>Files</summary><ul>");
    for (p.files) |f| {
        try w.print("<li><a href=\"/projects/file?id={s}&amp;n={d}&amp;view=1\"", .{ id, f.id });
        try writeLink(w, f.id == current.file);
        try w.writeByte('>');
        try esc(w, f.name);
        try w.writeAll("</a>");
        if (f.version > 0) {
            try w.writeAll("<details><summary>Earlier versions</summary><ul>");
            var v = f.version -| dk.projects.max_versions;
            while (v < f.version) : (v += 1) try w.print("<li><a href=\"/projects/file?id={s}&amp;n={d}&amp;v={d}\">Version {d}</a></li>", .{ id, f.id, v, v + 1 });
            try w.writeAll("</ul></details>");
        }
        try w.writeAll("</li>");
    }
    try w.writeAll("</ul></details><details open><summary>Sources</summary>");
    try writeSourceTree(w, id, p, 0, 0);
    try w.writeAll("</details></div>");
}

/// The page's head, the left panel, and the start of the right side.
fn beginWorkspace(w: *Writer, title: []const u8, id: []const u8, p: Project, current: Current) Writer.Error!void {
    try begin(w, title);
    try w.writeAll("<div class=\"workspace\"><nav class=\"pj-tree\" aria-label=\"Project\"><div class=\"pj-top\"><p><a href=\"/projects\">&larr; Projects</a></p>");
    try w.print("<p class=\"pj-name\"><a href=\"/projects?id={s}\">", .{id});
    try esc(w, p.title);
    try w.print("</a></p><form action=\"/projects\" method=\"get\" role=\"search\"><input type=\"hidden\" name=\"id\" value=\"{s}\"><input type=\"search\" name=\"find\" maxlength=\"200\" aria-label=\"Search this project\" placeholder=\"Search this project\"></form>", .{id});
    if (current.dictionaries) try w.writeAll("<form class=\"pj-lookup\" action=\"/dictionary\" method=\"get\" target=\"_blank\" role=\"search\"><input type=\"search\" name=\"q\" maxlength=\"200\" aria-label=\"Word to look up\" placeholder=\"Look up a word\" required></form>");
    try w.writeAll("<h3>Notes</h3>");
    try writeTree(w, id, p, 0, current.note, 0);
    try w.print("<p><a href=\"/projects?id={s}&amp;view=new\">+ New note</a></p><h3>Research</h3><ul><li><a href=\"/projects?id={s}&amp;view=sources\"", .{ id, id });
    try writeLink(w, std.mem.eql(u8, current.view, "sources"));
    try w.print(">Sources ({d})</a></li>", .{p.sources.len});
    if (p.sources.len > 1) {
        try w.print("<li><a href=\"/projects/chart?id={s}&amp;view=1\"", .{id});
        try writeLink(w, std.mem.eql(u8, current.view, "chart"));
        try w.writeAll(">Relations and chart</a></li>");
    }
    try w.print("<li><a href=\"/projects?id={s}&amp;view=tools\"", .{id});
    try writeLink(w, std.mem.eql(u8, current.view, "tools"));
    try w.writeAll(">Add files and settings</a></li></ul></div>");
    try writeExplorer(w, id, p, current);
    try w.writeAll("</nav><section class=\"pj-pane\">");
}

fn endWorkspace(w: *Writer) Writer.Error!void {
    try w.writeAll("</section><aside class=\"pj-dict\" aria-label=\"Dictionary\" hidden></aside></div>" ++ notes_script);
    try end(w);
}

/// A note's title, words and place, with the buttons that write the Markdown (shown by the script).
fn noteForm(w: *Writer, id: []const u8, p: Project, action: []const u8, n: dk.projects.Note) Writer.Error!void {
    try w.writeAll("<form class=\"note-editor\" action=\"/projects\" method=\"post\"><input type=\"hidden\" name=\"id\" value=\"");
    try esc(w, id);
    try w.print("\"><input type=\"hidden\" name=\"action\" value=\"{s}\">", .{action});
    if (n.id != 0) try w.print("<input type=\"hidden\" name=\"note\" value=\"{d}\">", .{n.id});
    try w.print("<input type=\"text\" name=\"title\" maxlength=\"{d}\" aria-label=\"Title\" placeholder=\"Title (or the first line is used)\" value=\"", .{dk.projects.max_name_bytes});
    try esc(w, n.title);
    try w.writeAll("\" class=\"note-title\"><div class=\"editor\"><div class=\"md-bar\" role=\"toolbar\" aria-label=\"Formatting\" hidden>");
    for ([_][]const [3][]const u8{
        &.{ .{ "h1", "H1", "Heading" }, .{ "h2", "H2", "Subheading" }, .{ "h3", "H3", "Smaller heading" } },
        &.{ .{ "bold", "<b>B</b>", "Bold (Ctrl+B)" }, .{ "italic", "<i>I</i>", "Italic (Ctrl+I)" }, .{ "strike", "<s>S</s>", "Strike through" }, .{ "code", "&lt;/&gt;", "Code" } },
        &.{ .{ "bullets", "&bull; List", "Bulleted list" }, .{ "numbers", "1. List", "Numbered list" }, .{ "tasks", "&#9744;", "Check list" }, .{ "quote", "&ldquo;&rdquo;", "Quotation" } },
        &.{ .{ "table", "&#8862; Table", "Insert a table" }, .{ "link", "&#128279; Link", "Link (Ctrl+K)" }, .{ "citation", "&sect; Cite", "Link a citation" }, .{ "footnote", "x&sup1;", "Footnote" }, .{ "rule", "&#8213;", "Dividing line" } },
    }) |group| {
        try w.writeAll("<span class=\"md-group\">");
        for (group) |b| try w.print("<button type=\"button\" data-md=\"{s}\" title=\"{s}\" aria-label=\"{s}\">{s}</button>", .{ b[0], b[2], b[2], b[1] });
        try w.writeAll("</span>");
    }
    try w.writeAll("<span class=\"md-group md-table\" hidden><button type=\"button\" data-md=\"row\">+ Row</button><button type=\"button\" data-md=\"col\">+ Column</button><button type=\"button\" data-md=\"norow\">&minus; Row</button><button type=\"button\" data-md=\"nocol\">&minus; Column</button></span>");
    // Links are relative, so they hold wherever the server is reached from.
    if (p.notes.len > 0) {
        try w.writeAll("<select aria-label=\"Link to a note\"><option value=\"\">Link a note&hellip;</option>");
        for (p.notes) |other| {
            if (other.id == n.id) continue;
            try w.print("<option value=\"?id={s}&amp;note={d}\">", .{ id, other.id });
            try esc(w, other.title);
            try w.writeAll("</option>");
        }
        try w.writeAll("</select>");
    }
    if (p.sources.len > 0) {
        try w.writeAll("<select aria-label=\"Cite a source of this project\"><option value=\"\">Cite a source&hellip;</option>");
        for (p.sources) |source| {
            if (source.href.len == 0) continue;
            try w.writeAll("<option value=\"");
            // `/doc/…` written relative to this page.
            try esc(w, if (std.mem.startsWith(u8, source.href, "/")) source.href[1..] else source.href);
            try w.writeAll("\">");
            try esc(w, if (source.cite.len > 0) source.cite else source.title);
            try w.writeAll("</option>");
        }
        try w.writeAll("</select>");
    }
    // The first line break of a text box's content is dropped by the browser, so one is given to drop.
    try w.print("<span class=\"md-group md-modes\"><button type=\"button\" data-view=\"write\">Write</button><button type=\"button\" data-view=\"split\">Split</button><button type=\"button\" data-view=\"preview\">Preview</button></span><button type=\"submit\" class=\"btn small md-save\" title=\"Ctrl+S\">Save</button></div><div class=\"md-split\" data-view=\"split\"><textarea class=\"note-source\" name=\"text\" rows=\"24\" maxlength=\"{d}\" aria-label=\"Note\" placeholder=\"Write here; the buttons above add headings, tables, links and citations\">\n", .{dk.projects.max_note_bytes});
    try esc(w, n.text);
    try w.writeAll("</textarea><div class=\"md-preview doctext rendered\" aria-label=\"Preview\" aria-live=\"polite\"></div></div></div>");
    try w.writeAll("<label>Under <select name=\"parent\"><option value=\"0\">(nothing)</option>");
    for (p.notes) |other| {
        if (other.id == n.id) continue;
        try w.print("<option value=\"{d}\"{s}>", .{ other.id, if (other.id == n.parent) " selected" else "" });
        try esc(w, other.title);
        try w.writeAll("</option>");
    }
    try w.writeAll("</select></label> <button type=\"submit\" class=\"btn\">Save note</button></form>");
}

fn writeNotePane(w: *Writer, id: []const u8, p: Project, notes: Notes, n: dk.projects.Note, html_of: []const u8) Writer.Error!void {
    // Where it is.
    var chain: [20]u32 = undefined;
    var depth: usize = 0;
    var up = n.parent;
    while (up != 0 and depth < chain.len) : (depth += 1) {
        chain[depth] = up;
        up = (p.note(up) orelse break).parent;
    }
    if (depth > 0) {
        try w.writeAll("<p class=\"muted small\">");
        while (depth > 0) {
            depth -= 1;
            const above = p.note(chain[depth]) orelse continue;
            try w.print("<a href=\"/projects?id={s}&amp;note={d}\">", .{ id, above.id });
            try esc(w, above.title);
            try w.writeAll("</a> / ");
        }
        try w.writeAll("</p>");
    }
    try w.print("<h2 class=\"doctitle\" id=\"note-{d}\">", .{n.id});
    try esc(w, n.title);
    try w.writeAll("</h2>");
    if (notes.editing) {
        try w.print("<p><a href=\"/projects?id={s}&amp;note={d}\">Done editing</a></p>", .{ id, n.id });
        try noteForm(w, id, p, "edit-note", n);
        try formStart(w, id, "remove-note");
        try w.print("<input type=\"hidden\" name=\"note\" value=\"{d}\"><details><summary class=\"muted small\">Remove this note</summary><label><input type=\"checkbox\" required> Remove it (those under it move up)</label><button type=\"submit\" class=\"btn danger small\">Remove</button></details></form>", .{n.id});
        return;
    }
    try w.print("<p class=\"row\"><a class=\"btn small\" href=\"/projects?id={s}&amp;note={d}&amp;edit=1\">Edit</a> <a class=\"btn secondary small\" href=\"/projects?id={s}&amp;view=new&amp;parent={d}\">Add a note under this one</a></p><div class=\"doctext rendered\">", .{ id, n.id, id, n.id });
    try w.writeAll(html_of);
    try w.writeAll("</div><details><summary class=\"muted small\">Raw Markdown</summary><pre class=\"doctext\">\n");
    try esc(w, n.text);
    try w.writeAll("</pre></details>");
}

pub fn writeProject(w: *Writer, id: []const u8, p: Project, notes: Notes, dictionaries: bool, notice: ?[]const u8, find: []const u8, found: []const Found) Writer.Error!void {
    const finding = find.len > 0;
    try beginWorkspace(w, p.title, id, p, .{ .note = if (!finding and notes.view == .note) notes.open else 0, .view = if (finding) "" else @tagName(notes.view), .dictionaries = dictionaries });
    if (notice) |n| {
        try w.writeAll("<p class=\"notice\">");
        try esc(w, n);
        try w.writeAll("</p>");
    }
    if (finding) {
        try w.writeAll("<h2 class=\"doctitle\">Found for &ldquo;");
        try esc(w, find);
        try w.writeAll("&rdquo;</h2>");
        if (found.len == 0) try w.writeAll("<p class=\"muted\">Nothing in this project holds all those words.</p>") else {
            try w.writeAll("<ul>");
            for (found) |f| {
                try w.writeAll("<li><a href=\"");
                try esc(w, f.href);
                try w.writeAll("\">");
                try esc(w, f.name);
                try w.writeAll("</a> <span class=\"muted small\">");
                try esc(w, f.snippet);
                try w.writeAll("</span></li>");
            }
            try w.writeAll("</ul>");
        }
    } else switch (notes.view) {
        .note => for (p.notes, 0..) |n, i| {
            if (n.id != notes.open) continue;
            try writeNotePane(w, id, p, notes, n, if (i < notes.rendered.len) notes.rendered[i] else "");
        },
        .new => {
            try w.writeAll("<h2 class=\"doctitle\">New note</h2>");
            try noteForm(w, id, p, "add-note", .{ .id = 0, .title = "", .parent = notes.parent });
        },
        .sources => {
            try w.writeAll("<h2 class=\"doctitle\">Sources</h2>");
            try formStart(w, id, "add-cite");
            try w.writeAll("<div class=\"row\"><input type=\"text\" name=\"cite\" maxlength=\"200\" aria-label=\"Citation\" placeholder=\"Add a source: MCL 566.108, John 3:16, or any citation\" required> <button type=\"submit\" class=\"btn\">Add</button></div>" ++
                "<details><summary class=\"muted small\">Group and note</summary><label>Group ");
            try writeGroupChoice(w, p, "group", 0);
            try w.writeAll("</label><label>Note<textarea name=\"note\" rows=\"2\"></textarea></label>" ++
                "<p class=\"muted small\">A citation that is found here or at a peer is linked. One that is not (a book on your shelf) is kept as you typed it.</p></details></form>");
            try writeGroup(w, id, p, 0, 0);
            try w.writeAll("<details><summary>Add a group</summary>");
            try formStart(w, id, "add-group");
            try w.writeAll("<div class=\"row\"><input type=\"text\" name=\"title\" maxlength=\"200\" aria-label=\"Name\" placeholder=\"Group name\" required><label class=\"inline\">Inside ");
            try writeGroupChoice(w, p, "parent", 0);
            try w.writeAll("</label><button type=\"submit\" class=\"btn\">Add group</button></div></form></details>");
        },
        .tools => {
            try w.print("<h2 class=\"doctitle\">Add files and settings</h2><p class=\"row\"><a class=\"btn\" href=\"/templates?id={s}\">Add from templates</a> <span class=\"muted small\">Documents, presentations, service booklets and music.</span></p>", .{id});
            try writeFiles(w, id, p);
            try w.print("<details><summary>Import a Dia chart</summary><p class=\"muted small\">Each box becomes a source in a new group and each line between two boxes a relation, pointing the way the arrow does. Check the direction and the citations afterwards.</p><form action=\"/projects/chart\" method=\"post\" enctype=\"multipart/form-data\"><input type=\"hidden\" name=\"id\" value=\"{s}\"><input type=\"hidden\" name=\"what\" value=\"dia\"><label>Name the group <input type=\"text\" name=\"name\" maxlength=\"200\"></label><input type=\"file\" name=\"file\" accept=\".dia\" required> <button type=\"submit\" class=\"btn\">Import</button></form></details>", .{id});
            try w.print("<p><a class=\"btn secondary small\" href=\"/projects?id={s}&amp;format=md\">Download the project as text (Markdown)</a></p>", .{id});
            try w.writeAll("<details><summary class=\"muted small\">Rename or delete this project</summary>");
            try formStart(w, id, "rename");
            try w.writeAll("<input type=\"text\" name=\"title\" maxlength=\"200\" required aria-label=\"Project name\" value=\"");
            try esc(w, p.title);
            try w.writeAll("\"> <button type=\"submit\" class=\"btn\">Rename</button></form>");
            try formStart(w, id, "delete");
            try w.writeAll("<label><input type=\"checkbox\" name=\"sure\" value=\"1\" required> Delete the project and everything saved in it</label><button type=\"submit\" class=\"btn danger small\">Delete</button></form></details>");
        },
    }
    try endWorkspace(w);
}

pub const Template = struct { key: []const u8, title: []const u8, group: []const u8, file: []const u8, added: enum { no, mine, system } = .no };

/// Every template, grouped, with a box to search them, to tick and add to a project.
pub fn writeTemplates(w: *Writer, projects: []const Listed, chosen: []const u8, templates: []const Template, search: []const u8, can_system: bool, notice: ?[]const u8) Writer.Error!void {
    try begin(w, "Templates");
    try w.writeAll("<p><a href=\"/projects\">&larr; Projects</a></p><h2 class=\"doctitle\">Templates</h2>\n");
    if (notice) |n| {
        try w.writeAll("<p class=\"notice\">");
        try esc(w, n);
        try w.writeAll("</p>");
    }
    try w.writeAll("<form action=\"/templates\" method=\"get\" role=\"search\"><input type=\"hidden\" name=\"id\" value=\"");
    try esc(w, chosen);
    try w.writeAll("\"><div class=\"row\"><input type=\"search\" name=\"q\" maxlength=\"100\" data-filter aria-label=\"Search the templates\" placeholder=\"Search the templates\" value=\"");
    try esc(w, search);
    try w.writeAll("\"> <button type=\"submit\" class=\"btn secondary\">Search</button></div></form>\n");
    try w.writeAll("<form action=\"/templates\" method=\"post\"><div class=\"row\"><label class=\"inline\">Add to <select name=\"id\">");
    for (projects) |p| {
        try w.print("<option value=\"{s}\"{s}>", .{ &p.id, if (std.mem.eql(u8, &p.id, chosen)) " selected" else "" });
        try esc(w, p.title);
        try w.writeAll("</option>");
    }
    try w.writeAll("</select></label> <button type=\"submit\" class=\"btn\">Add the ticked ones</button></div>");
    if (projects.len == 0) try w.writeAll("<p class=\"muted small\">There is no project yet: <a href=\"/projects\">start one</a> first. Templates can still be downloaded.</p>");
    var group: []const u8 = "";
    for (templates) |t| {
        // Every word of the search is in the title or the group.
        var words = std.mem.tokenizeScalar(u8, search, ' ');
        const found = while (words.next()) |word| {
            if (std.ascii.findIgnoreCase(t.title, word) == null and std.ascii.findIgnoreCase(t.group, word) == null) break false;
        } else true;
        if (!found) continue;
        if (!std.mem.eql(u8, group, t.group)) {
            if (group.len > 0) try w.writeAll("</ul></section>");
            group = t.group;
            try w.print("<section><h3>{s}</h3><ul class=\"cards templates\">", .{group});
        }
        try w.writeAll("<li data-name=\"");
        try esc(w, t.title);
        try w.writeByte(' ');
        try esc(w, t.group);
        try w.writeAll("\"><label><input type=\"checkbox\" name=\"t-");
        try esc(w, t.key);
        try w.writeAll("\" value=\"1\"> ");
        try esc(w, t.title);
        try w.writeAll("</label> <a class=\"muted small\" href=\"/templates?id=");
        try esc(w, chosen);
        try w.writeAll("&amp;get=");
        try writeQueryValue(w, t.key);
        try w.writeAll("\">Download</a>");
        if (t.added == .mine or (t.added == .system and can_system)) {
            try w.writeAll(" <button type=\"submit\" class=\"btn danger small\" name=\"remove\" value=\"");
            try esc(w, t.key);
            try w.writeAll("\">Remove</button>");
        }
        try w.writeAll("</li>");
    }
    if (group.len > 0) try w.writeAll("</ul></section>") else try w.writeAll("<p class=\"muted\">No template matches.</p>");
    try w.writeAll("</form>\n<details><summary>Add a template of your own</summary><form action=\"/templates\" method=\"post\" enctype=\"multipart/form-data\"><input type=\"hidden\" name=\"id\" value=\"");
    try esc(w, chosen);
    try w.writeAll("\"><div class=\"row\"><input type=\"file\" name=\"file\" required aria-label=\"Template file\">");
    if (can_system) try w.writeAll("<label class=\"inline\">For <select name=\"scope\"><option value=\"mine\">me</option><option value=\"system\">everyone</option></select></label>");
    try w.writeAll("<button type=\"submit\" class=\"btn\">Add</button></div><p class=\"muted small\">Word, spreadsheet, presentation, chant (.gabc), Byzantine chant (.byz, .byzx), MuseScore (.mscz, .musicxml) or any other file a project takes, up to 20 MB.</p></form></details>\n");
    try end(w);
}

fn writeQueryValue(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
}

/// What the save form starts with.
pub const Draft = struct {
    /// The document, as hex, and the place in it.
    doc: []const u8,
    at: usize,
    title: []const u8,
    cite: []const u8,
    passage: []const u8,
};

pub fn writeSave(w: *Writer, draft: Draft, projects: []const Listed, chosen: ?Project, chosen_id: []const u8) Writer.Error!void {
    try begin(w, "Save to a project");
    try w.writeAll("<h2 class=\"doctitle\">Save to a project</h2>\n<p><a href=\"/doc/");
    try esc(w, draft.doc);
    if (draft.at > 0) try w.print("?at={d}", .{draft.at});
    try w.writeAll("\">");
    try esc(w, draft.title);
    try w.writeAll("</a></p>\n");
    // Choosing a project first shows its groups.
    if (projects.len > 0) {
        try w.print("<form action=\"/projects\" method=\"get\"><input type=\"hidden\" name=\"doc\" value=\"{s}\"><input type=\"hidden\" name=\"at\" value=\"{d}\"><label>Project <select name=\"id\">", .{ draft.doc, draft.at });
        for (projects) |p| {
            try w.print("<option value=\"{s}\"{s}>", .{ &p.id, if (std.mem.eql(u8, &p.id, chosen_id)) " selected" else "" });
            try esc(w, p.title);
            try w.writeAll("</option>");
        }
        try w.writeAll("</select></label> <button type=\"submit\" class=\"btn secondary\">Show its groups</button></form>\n");
    }
    try formStart(w, chosen_id, "save");
    try w.print("<input type=\"hidden\" name=\"doc\" value=\"{s}\"><input type=\"hidden\" name=\"at\" value=\"{d}\">", .{ draft.doc, draft.at });
    if (chosen) |p| {
        try w.writeAll("<p>Into <strong>");
        try esc(w, p.title);
        try w.writeAll("</strong></p><label>Group ");
        try writeGroupChoice(w, p, "group", 0);
        try w.writeAll("</label>");
    } else try w.writeAll("<label>New project <input type=\"text\" name=\"title\" maxlength=\"200\" required></label>");
    try w.writeAll("<label>Cited as <input type=\"text\" name=\"cite\" maxlength=\"200\" value=\"");
    try esc(w, draft.cite);
    try w.writeAll("\"></label><label>Passage (cut it to what matters)<textarea name=\"passage\" rows=\"10\">");
    try esc(w, draft.passage);
    try w.writeAll("</textarea></label><label>Note<textarea name=\"note\" rows=\"3\"></textarea></label><button type=\"submit\" class=\"btn\">Save</button></form>\n");
    try end(w);
}
