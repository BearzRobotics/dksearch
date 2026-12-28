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
    try w.writeAll("<main class=\"docpage settings\">");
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

pub fn writeList(w: *Writer, projects: []const Listed) Writer.Error!void {
    try begin(w, "Projects");
    try w.writeAll("<h2 class=\"doctitle\">Projects</h2>\n<p><a href=\"/authorities\">Table of authorities</a> from a draft</p>\n");
    if (projects.len == 0) {
        try w.writeAll("<p class=\"muted\">No project yet. Start one here, or with <em>Save to a project</em> on a document.</p>");
    } else {
        try w.writeAll("<ul>");
        for (projects) |p| {
            try w.print("<li><a href=\"/projects?id={s}\">", .{&p.id});
            try esc(w, p.title);
            try w.print("</a> <span class=\"muted\">{d} {s}</span></li>", .{ p.sources, if (p.sources == 1) "source" else "sources" });
        }
        try w.writeAll("</ul>");
    }
    try formStart(w, "", "create");
    try w.writeAll("<label>New project <input type=\"text\" name=\"title\" maxlength=\"200\" required></label> <button type=\"submit\" class=\"btn\">Start</button></form>\n");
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
    try formStart(w, id, "remove-source");
    try w.print("<input type=\"hidden\" name=\"source\" value=\"{d}\"><button type=\"submit\" class=\"btn danger small\">Remove from the project</button></form></details></li>", .{s.id});
}

fn writeGroup(w: *Writer, id: []const u8, p: Project, group: u32, depth: usize) Writer.Error!void {
    if (depth > 20) return;
    try w.writeAll("<ul class=\"project-sources\">");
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

pub fn writeProject(w: *Writer, id: []const u8, p: Project, notice: ?[]const u8) Writer.Error!void {
    try begin(w, p.title);
    try w.writeAll("<p><a href=\"/projects\">&larr; Projects</a></p><h2 class=\"doctitle\">");
    try esc(w, p.title);
    try w.print("</h2>\n<p><a class=\"button\" href=\"/projects?id={s}&amp;format=md\">Download as text (Markdown)</a></p>\n", .{id});
    if (notice) |n| {
        try w.writeAll("<p class=\"notice\">");
        try esc(w, n);
        try w.writeAll("</p>");
    }
    try writeGroup(w, id, p, 0, 0);

    try w.writeAll("<fieldset><legend>Add a source</legend>");
    try formStart(w, id, "add-cite");
    try w.writeAll("<label>Citation <input type=\"text\" name=\"cite\" maxlength=\"200\" placeholder=\"MCL 566.108, John 3:16, or any citation\" required></label><label>Group ");
    try writeGroupChoice(w, p, "group", 0);
    try w.writeAll("</label><label>Note<textarea name=\"note\" rows=\"2\"></textarea></label><button type=\"submit\" class=\"btn\">Add</button></form>" ++
        "<p class=\"muted small\">A citation that is found here or at a peer is linked. One that is not (a book on your shelf) is kept as you typed it.</p></fieldset>");

    try w.writeAll("<fieldset><legend>Add a group</legend>");
    try formStart(w, id, "add-group");
    try w.writeAll("<label>Name <input type=\"text\" name=\"title\" maxlength=\"200\" required></label><label>Inside ");
    try writeGroupChoice(w, p, "parent", 0);
    try w.writeAll("</label><button type=\"submit\" class=\"btn\">Add group</button></form></fieldset>");

    try w.writeAll("<details><summary class=\"muted small\">Rename or delete this project</summary>");
    try formStart(w, id, "rename");
    try w.writeAll("<input type=\"text\" name=\"title\" maxlength=\"200\" required aria-label=\"Project name\" value=\"");
    try esc(w, p.title);
    try w.writeAll("\"> <button type=\"submit\" class=\"btn\">Rename</button></form>");
    try formStart(w, id, "delete");
    try w.writeAll("<label><input type=\"checkbox\" name=\"sure\" value=\"1\" required> Delete the project and everything saved in it</label><button type=\"submit\" class=\"btn danger small\">Delete</button></form></details>");
    try end(w);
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
