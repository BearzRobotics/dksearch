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
            try writeSize(w, f.size);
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
pub fn writeFile(w: *Writer, id: []const u8, p: Project, f: dk.projects.File, kind: dk.projects.FileKind, words: []const u8, cites: []const []const u8, douay: bool, suggestions: []const dk.scripture.Suggestion, edit: ?Edit, paras: []const []const u8, can_write: bool) Writer.Error!void {
    try begin(w, f.name);
    try w.print("<p><a href=\"/projects?id={s}\">", .{id});
    try esc(w, p.title);
    try w.writeAll("</a></p><h2 class=\"doctitle\">");
    try esc(w, f.name);
    try w.print("</h2><p><a href=\"/projects/file?id={s}&amp;n={d}&amp;download=1\">Download</a> · <a href=\"/projects/file?id={s}&amp;n={d}\">Open</a> <span class=\"muted\">", .{ id, f.id, id, f.id });
    try writeSize(w, f.size);
    try w.writeAll("</span></p>");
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
    if (kind.isPicture()) try w.print("<p><img class=\"diagram\" style=\"max-width:100%;height:auto;background:#fff\" alt=\"\" src=\"/projects/file?id={s}&amp;n={d}\"></p>", .{ id, f.id });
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
        try writeMarked(w, id, f, paras);
    } else if (words.len > 0) {
        try w.writeAll("<details><summary>Its text</summary><pre style=\"white-space:pre-wrap\">");
        try esc(w, words);
        try w.writeAll("</pre></details>");
    }
    try formStart(w, id, "remove-file");
    try w.print("<input type=\"hidden\" name=\"file\" value=\"{d}\"><button type=\"submit\" class=\"btn\">Remove this file from the project</button></form>\n", .{f.id});
    try end(w);
}

/// A paragraph with the marked words highlighted: the whole of it when a mark names none.
fn writeParagraph(w: *Writer, f: dk.projects.File, n: u32, para: []const u8) Writer.Error!void {
    var whole = false;
    for (f.marks) |m| if (m.para == n and (m.words.len == 0 or std.mem.indexOf(u8, para, m.words) == null)) {
        whole = true;
    };
    try w.print("<p id=\"p{d}\" style=\"white-space:pre-wrap\">", .{n});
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
    try begin(w, "Chart");
    try w.print("<p><a href=\"/projects?id={s}\">", .{id});
    try esc(w, p.title);
    try w.writeAll("</a></p><h2 class=\"doctitle\">Relations</h2>");
    try w.print("<form action=\"/projects/chart\" method=\"get\"><input type=\"hidden\" name=\"id\" value=\"{s}\"><input type=\"hidden\" name=\"view\" value=\"1\"><label>Draw the group ", .{id});
    try writeGroupChoice(w, p, "group", part.group);
    try w.writeAll("</label>");
    try writeTreeChoice(w, p, part);
    try w.writeAll(" <button type=\"submit\" class=\"btn\">Draw</button></form>");
    if (drawn) {
        try w.print("<p><a href=\"/projects/chart?id={s}", .{id});
        try writePart(w, part);
        try w.print("&amp;download=1\">Download the chart (SVG)</a></p><p><img class=\"diagram\" style=\"max-width:100%;height:auto;background:#fff\" alt=\"The chart\" src=\"/projects/chart?id={s}", .{id});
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
    try end(w);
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

/// The notes as formatted HTML (already made safe), in the order of `Project.notes`, and the one to show open.
pub const Notes = struct { rendered: []const []const u8 = &.{}, open: u32 = 0 };

fn noteForm(w: *Writer, id: []const u8, p: Project, action: []const u8, n: dk.projects.Note, parent_choice: bool) Writer.Error!void {
    try formStart(w, id, action);
    if (n.id != 0) try w.print("<input type=\"hidden\" name=\"note\" value=\"{d}\">", .{n.id});
    try w.print("<input type=\"text\" name=\"title\" maxlength=\"{d}\" aria-label=\"Title\" placeholder=\"Title (or the first line is used)\" value=\"", .{dk.projects.max_name_bytes});
    try esc(w, n.title);
    // The first line break of a text box's content is dropped by the browser, so one is given to drop.
    try w.print("\"><textarea class=\"note-source\" name=\"text\" rows=\"14\" maxlength=\"{d}\" aria-label=\"Note, in Markdown\" placeholder=\"Write in Markdown\">\n", .{dk.projects.max_note_bytes});
    try esc(w, n.text);
    try w.writeAll("</textarea>");
    if (parent_choice) {
        try w.writeAll("<label>Under <select name=\"parent\"><option value=\"0\">(nothing)</option>");
        for (p.notes) |other| {
            if (other.id == n.id) continue;
            try w.print("<option value=\"{d}\"{s}>", .{ other.id, if (other.id == n.parent) " selected" else "" });
            try esc(w, other.title);
            try w.writeAll("</option>");
        }
        try w.writeAll("</select></label>");
    } else try w.print("<input type=\"hidden\" name=\"parent\" value=\"{d}\">", .{n.parent});
    try w.writeAll("<button type=\"submit\" class=\"btn\">Save note</button></form>");
}

/// Whether `open` is `n` or a note under it.
fn holdsNote(p: Project, n: u32, open: u32) bool {
    var at = open;
    for (0..p.notes.len + 1) |_| {
        if (at == n) return true;
        at = (p.note(at) orelse return false).parent;
    }
    return false;
}

fn writeNotes(w: *Writer, id: []const u8, p: Project, notes: Notes, parent: u32, depth: usize) Writer.Error!void {
    if (depth > 20) return;
    for (p.notes, 0..) |n, i| {
        if (n.parent != parent) continue;
        try w.print("<details class=\"note\" id=\"note-{d}\"{s}><summary><strong>", .{ n.id, if (holdsNote(p, n.id, notes.open)) " open" else "" });
        try esc(w, n.title);
        try w.writeAll("</strong></summary><div class=\"doctext rendered\">");
        if (i < notes.rendered.len) try w.writeAll(notes.rendered[i]);
        try w.writeAll("</div><details><summary class=\"muted small\">Raw Markdown</summary><pre class=\"doctext\">\n");
        try esc(w, n.text);
        try w.writeAll("</pre></details><details><summary class=\"muted small\">Edit</summary>");
        try noteForm(w, id, p, "edit-note", n, true);
        try formStart(w, id, "remove-note");
        try w.print("<input type=\"hidden\" name=\"note\" value=\"{d}\"><label><input type=\"checkbox\" required> Remove this note (those under it move up)</label><button type=\"submit\" class=\"btn danger small\">Remove</button></form></details>", .{n.id});
        try w.writeAll("<details><summary class=\"muted small\">Add a note under this one</summary>");
        try noteForm(w, id, p, "add-note", .{ .id = 0, .title = "", .parent = n.id }, false);
        try w.writeAll("</details>");
        try writeNotes(w, id, p, notes, n.id, depth + 1);
        try w.writeAll("</details>");
    }
}

pub fn writeProject(w: *Writer, id: []const u8, p: Project, notes: Notes, dictionaries: bool, notice: ?[]const u8, find: []const u8, found: []const Found) Writer.Error!void {
    try begin(w, p.title);
    try w.writeAll("<p><a href=\"/projects\">&larr; Projects</a></p><h2 class=\"doctitle\">");
    try esc(w, p.title);
    try w.print("</h2>\n<p class=\"row\"><a class=\"btn secondary small\" href=\"/projects?id={s}&amp;format=md\">Download as text (Markdown)</a>", .{id});
    if (p.sources.len > 1) try w.print(" <a class=\"btn secondary small\" href=\"/projects/chart?id={s}&amp;view=1\">Relations and chart</a>", .{id});
    try w.writeAll("</p>\n");
    if (notice) |n| {
        try w.writeAll("<p class=\"notice\">");
        try esc(w, n);
        try w.writeAll("</p>");
    }
    if (dictionaries) try w.writeAll("<form action=\"/dictionary\" method=\"get\" target=\"_blank\" role=\"search\"><div class=\"row\"><input type=\"search\" name=\"q\" maxlength=\"200\" aria-label=\"Word to look up\" placeholder=\"Look a word up in your dictionaries\" required> <button type=\"submit\" class=\"btn secondary\">Look up</button></div></form>");
    try w.writeAll("<h3>Notes</h3>");
    try writeNotes(w, id, p, notes, 0, 0);
    try w.writeAll("<details><summary>New note</summary>");
    try noteForm(w, id, p, "add-note", .{ .id = 0, .title = "" }, true);
    try w.writeAll("</details><h3>Sources</h3>");
    try formStart(w, id, "add-cite");
    try w.writeAll("<div class=\"row\"><input type=\"text\" name=\"cite\" maxlength=\"200\" aria-label=\"Citation\" placeholder=\"Add a source: MCL 566.108, John 3:16, or any citation\" required> <button type=\"submit\" class=\"btn\">Add</button></div>" ++
        "<details><summary class=\"muted small\">Group and note</summary><label>Group ");
    try writeGroupChoice(w, p, "group", 0);
    try w.writeAll("</label><label>Note<textarea name=\"note\" rows=\"2\"></textarea></label>" ++
        "<p class=\"muted small\">A citation that is found here or at a peer is linked. One that is not (a book on your shelf) is kept as you typed it.</p></details></form>");
    try w.print("<form action=\"/projects\" method=\"get\" role=\"search\"><input type=\"hidden\" name=\"id\" value=\"{s}\"><div class=\"row\"><input type=\"search\" name=\"find\" maxlength=\"200\" aria-label=\"Search this project\" placeholder=\"Search this project\" value=\"", .{id});
    try esc(w, find);
    try w.writeAll("\"> <button type=\"submit\" class=\"btn secondary\">Search</button></div></form>");
    if (find.len > 0) {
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
    }
    try writeGroup(w, id, p, 0, 0);
    try w.writeAll("<details><summary>Add a group</summary>");
    try formStart(w, id, "add-group");
    try w.writeAll("<div class=\"row\"><input type=\"text\" name=\"title\" maxlength=\"200\" aria-label=\"Name\" placeholder=\"Group name\" required><label class=\"inline\">Inside ");
    try writeGroupChoice(w, p, "parent", 0);
    try w.writeAll("</label><button type=\"submit\" class=\"btn\">Add group</button></div></form></details>");

    try w.print("<h3>Write</h3><p class=\"row\"><a class=\"btn\" href=\"/templates?id={s}\">Add from templates</a> <span class=\"muted small\">Documents, presentations, service booklets and music.</span></p>", .{id});
    try writeFiles(w, id, p);
    try w.print("<details><summary>Import a Dia chart</summary><p class=\"muted small\">Each box becomes a source in a new group and each line between two boxes a relation, pointing the way the arrow does. Check the direction and the citations afterwards.</p><form action=\"/projects/chart\" method=\"post\" enctype=\"multipart/form-data\"><input type=\"hidden\" name=\"id\" value=\"{s}\"><input type=\"hidden\" name=\"what\" value=\"dia\"><label>Name the group <input type=\"text\" name=\"name\" maxlength=\"200\"></label><input type=\"file\" name=\"file\" accept=\".dia\" required> <button type=\"submit\" class=\"btn\">Import</button></form></details>", .{id});
    try w.writeAll("<details><summary class=\"muted small\">Rename or delete this project</summary>");
    try formStart(w, id, "rename");
    try w.writeAll("<input type=\"text\" name=\"title\" maxlength=\"200\" required aria-label=\"Project name\" value=\"");
    try esc(w, p.title);
    try w.writeAll("\"> <button type=\"submit\" class=\"btn\">Rename</button></form>");
    try formStart(w, id, "delete");
    try w.writeAll("<label><input type=\"checkbox\" name=\"sure\" value=\"1\" required> Delete the project and everything saved in it</label><button type=\"submit\" class=\"btn danger small\">Delete</button></form></details>");
    try end(w);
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
