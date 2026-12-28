//! The Drawing editor card of the Settings page: the `[editor]` table as a form, the command that starts Inkscape in
//! a container, and whether the shared folder can be written. dksearch does not run the container
//! (docs/decisions/0122).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dk = @import("dksearch");
const html = @import("html.zig");
const query = @import("query.zig");

pub const default_folder = "editing";

pub fn write(io: Io, arena: Allocator, w: *Io.Writer, csrf: []const u8, text: []const u8, editable: bool, data_dir: []const u8) !void {
    const url = (try dk.sourceedit.settingText(arena, text, "editor", "url")) orelse "";
    const set = (try dk.sourceedit.settingText(arena, text, "editor", "folder")) orelse "";
    const folder = if (set.len > 0) set else try std.fmt.allocPrint(arena, "{s}/" ++ default_folder, .{std.mem.trimEnd(u8, data_dir, "/")});
    const dis: []const u8 = if (editable) "" else " disabled";
    // Made now, before anyone starts the container: Docker would otherwise make it, owned by root.
    const usable = if (Io.Dir.cwd().createDirPath(io, folder)) |_| if (Io.Dir.cwd().access(io, folder, .{ .write = true })) |_| true else |_| false else |_| false;
    try w.writeAll("<section class=\"card\" id=\"editor\"><h2>Editing files</h2><p class=\"muted\">Lets the owner and admins edit a copy of a project's file through a folder. Share the folder with your own computer (see <em>Editing with your own programs</em> in the Docs), or run Inkscape in a container that shows in the browser. The container's desktop has a terminal with full rights inside it: keep it on your own machine or home network, never the internet, and give it a password.</p>");
    try w.writeAll("<form class=\"stack\" action=\"/actions/editor\" method=\"post\"><input type=\"hidden\" name=\"csrf\" value=\"");
    try html.writeEscaped(w, csrf);
    try w.print("\"><label>Address of a browser editor <input type=\"text\" name=\"url\" maxlength=\"1000\" spellcheck=\"false\" placeholder=\"https://127.0.0.1:3001\"{s} value=\"", .{dis});
    try html.writeEscaped(w, url);
    try w.print("\"><small>Optional. As your browser reaches it; it must be https.</small></label><label>Shared folder <input type=\"text\" name=\"folder\" maxlength=\"1000\" spellcheck=\"false\"{s} value=\"", .{dis});
    try html.writeEscaped(w, set);
    try w.writeAll("\"><small>Empty: <code>");
    try html.writeEscaped(w, folder);
    try w.writeAll("</code></small></label>");
    try w.print("<label class=\"check\"><input type=\"checkbox\" name=\"folder_only\" value=\"1\"{s}{s}> Offer <em>Edit a copy</em> with no browser editor, through the shared folder only</label>", .{ if (url.len == 0 and set.len > 0) " checked" else "", dis });
    if (editable) try w.writeAll("<p><button type=\"submit\" class=\"btn\">Save</button></p>");
    try w.writeAll("</form>");
    if (url.len > 0 or set.len > 0) {
        try w.writeAll(if (usable) "<p>Folder: <strong>OK</strong>, dksearch can write it. " else "<p class=\"notice\">dksearch cannot write the shared folder. ");
        if (url.len > 0) {
            try w.writeAll("<a href=\"");
            try html.writeEscaped(w, url);
            try w.writeAll("\" target=\"_blank\" rel=\"noopener\">Open the editor</a> to see that your browser reaches it. ");
        }
        try w.writeAll("Changes here take effect after a restart.</p>");
    }
    try w.writeAll("<p>Start it (change the name and password; run as the user dksearch runs as):</p><pre>docker run -d --name=dksearch-inkscape \\\n  -e PUID=$(id -u) -e PGID=$(id -g) \\\n  -e CUSTOM_USER=you -e PASSWORD='choose-one' \\\n  -p 127.0.0.1:3001:3001 --shm-size=1gb \\\n  -v dksearch-inkscape:/config \\\n  -v '");
    try html.writeEscaped(w, folder);
    try w.writeAll("':/dksearch \\\n  --restart unless-stopped lscr.io/linuxserver/inkscape:latest</pre><p class=\"muted small\">In Inkscape, the working copies are in <code>/dksearch</code>. To use it from another computer at home, replace 127.0.0.1 with this machine's address there.</p></section>");
}

pub const Saved = union(enum) { ok: []const u8, refused: []const u8 };

pub fn change(arena: Allocator, text: []const u8, params: query.Params, data_dir: []const u8) Allocator.Error!Saved {
    const url = std.mem.trim(u8, params.get("url") orelse "", " \t\r\n");
    const folder = std.mem.trim(u8, params.get("folder") orelse "", " \t\r\n");
    var folder_value = folder;
    // The folder is what says editing is on when there is no address.
    if (url.len == 0 and params.get("folder_only") != null and folder.len == 0) folder_value = try std.fmt.allocPrint(arena, "{s}/" ++ default_folder, .{std.mem.trimEnd(u8, data_dir, "/")});
    if (url.len == 0 and params.get("folder_only") == null) folder_value = "";
    var problem: dk.sourceedit.Problem = .{};
    const out = dk.sourceedit.applySettings(arena, text, &.{
        .{ .table = "editor", .key = "url", .value = if (url.len == 0) null else .{ .string = url } },
        .{ .table = "editor", .key = "folder", .value = if (folder_value.len == 0) null else .{ .string = folder_value } },
    }, &problem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .refused = try arena.dupe(u8, problem.message()) },
    };
    return .{ .ok = out };
}

test "the form becomes the [editor] table, and an empty address removes it" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = "[storage]\ndata_dir = \"data\"\n";
    const set = (try change(a, base, try query.parseForm(a, "url=https%3A%2F%2F127.0.0.1%3A3001&folder="), "data")).ok;
    try std.testing.expect(std.mem.indexOf(u8, set, "https://127.0.0.1:3001") != null);
    const none = (try change(a, set, try query.parseForm(a, "url="), "data")).ok;
    try std.testing.expect(std.mem.indexOf(u8, none, "editor") == null);
    try std.testing.expect((try change(a, base, try query.parseForm(a, "url=javascript%3Aalert(1)"), "data")) == .refused);
    const only = (try change(a, base, try query.parseForm(a, "url=&folder=&folder_only=1"), "data")).ok;
    try std.testing.expect(std.mem.indexOf(u8, only, "folder = \"data/editing\"") != null and std.mem.indexOf(u8, only, "url") == null);
}
