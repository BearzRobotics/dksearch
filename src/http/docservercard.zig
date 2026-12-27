//! The Document server card of the Settings page: the `[docserver]` table as a form, the secret kept in a file of its
//! own and never shown again, and the button that tries the connection. It does not run the document server: the Docs
//! page says how to do that (docs/decisions/0113).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dk = @import("dksearch");
const html = @import("html.zig");
const query = @import("query.zig");
const docspage = @import("docspage.zig");

/// The file in the data directory that holds a secret typed here.
pub const secret_file = "docserver-secret";
pub const max_secret = 512;

const setup_section = "SETTING UP A DOCUMENT SERVER";

/// Writes the card. `text` is the configuration file; `running` is what the server is using now.
pub fn write(arena: Allocator, w: *Io.Writer, csrf: []const u8, text: []const u8, editable: bool, running: ?dk.docserver.Settings) !void {
    const kind = (try dk.sourceedit.settingText(arena, text, "docserver", "kind")) orelse "";
    const url = (try dk.sourceedit.settingText(arena, text, "docserver", "url")) orelse "";
    const public_url = (try dk.sourceedit.settingText(arena, text, "docserver", "public_url")) orelse "";
    const has_secret = (try dk.sourceedit.settingText(arena, text, "docserver", "jwt_secret_file")) != null or (try dk.sourceedit.settingText(arena, text, "docserver", "jwt_secret")) != null;
    const dis: []const u8 = if (editable) "" else " disabled";

    try w.writeAll("<section class=\"card\" id=\"docserver\"><h2>Document server</h2><p class=\"muted\">OnlyOffice or Collabora shows office files formatted, read-only. You run the server yourself; dksearch only connects to it.");
    const list = try docspage.sections(arena, docspage.books[0].text);
    for (list, 0..) |s, i| if (std.mem.eql(u8, s.title, setup_section)) {
        try w.print(" <a href=\"/docs?book={s}&amp;s={d}\">How to set one up</a>.", .{ docspage.books[0].key, i });
        break;
    };
    try w.writeAll("</p><form class=\"stack\" action=\"/actions/docserver\" method=\"post\"><input type=\"hidden\" name=\"csrf\" value=\"");
    try html.writeEscaped(w, csrf);
    try w.writeAll("\">");
    try w.print("<label>Kind <select name=\"kind\"{s}>", .{dis});
    for ([_][2][]const u8{ .{ "", "none" }, .{ "onlyoffice", "OnlyOffice" }, .{ "collabora", "Collabora" } }) |c| {
        try w.print("<option value=\"{s}\"{s}>{s}</option>", .{ c[0], if (std.mem.eql(u8, c[0], kind)) " selected" else "", c[1] });
    }
    try w.writeAll("</select></label>");
    const fields = [_]struct { name: []const u8, label: []const u8, value: []const u8, hint: []const u8, help: []const u8 }{
        .{ .name = "url", .label = "Its address", .value = url, .hint = "http://127.0.0.1:8000", .help = "The document server as your browser reaches it." },
        .{ .name = "public_url", .label = "This dksearch, as the server reaches it", .value = public_url, .hint = "http://172.17.0.1:8080", .help = "From a container, 127.0.0.1 is the container itself." },
    };
    for (fields) |f| {
        try w.print("<label>{s} <input type=\"text\" name=\"{s}\" maxlength=\"1000\" spellcheck=\"false\" autocomplete=\"off\" placeholder=\"{s}\"{s} value=\"", .{ f.label, f.name, f.hint, dis });
        try html.writeEscaped(w, f.value);
        try w.print("\"><small>{s}</small></label>", .{f.help});
    }
    try w.print("<label>JWT secret (OnlyOffice) <input type=\"password\" name=\"secret\" maxlength=\"{d}\" autocomplete=\"new-password\" spellcheck=\"false\"{s}><small>{s}</small></label>", .{ max_secret, dis, if (has_secret) "A secret is set. Leave empty to keep it. It is never shown." else "The same secret the server was started with. It is kept in a file only the server's user can read." });
    if (has_secret) try w.print("<label class=\"check\"><input type=\"checkbox\" name=\"no_secret\" value=\"1\"{s}> remove the secret</label>", .{dis});
    if (editable) try w.writeAll("<p><button type=\"submit\" class=\"btn\">Save</button></p>");
    try w.writeAll("</form>");

    const current = running != null and std.mem.eql(u8, @tagName(running.?.kind), kind) and std.mem.eql(u8, running.?.url, std.mem.trimEnd(u8, url, "/")) and std.mem.eql(u8, running.?.public_url, std.mem.trimEnd(u8, public_url, "/"));
    if (kind.len > 0 and !current) {
        try w.writeAll("<p class=\"notice\">What is saved is not what is running: restart dksearch, then test.</p>");
    } else if (running != null) {
        try w.writeAll("<form class=\"inline\" action=\"/actions/docserver-test\" method=\"post\"><input type=\"hidden\" name=\"csrf\" value=\"");
        try html.writeEscaped(w, csrf);
        try w.writeAll("\"><button type=\"submit\" class=\"btn secondary\">Test the connection</button></form>");
    }
    try w.writeAll("</section>");
}

pub const Saved = union(enum) {
    /// The new configuration text; `secret` is to be written to the secret file first.
    ok: struct { text: []const u8, secret: ?[]const u8 },
    refused: []const u8,
};

/// The configuration with the form's values. Checked as at start, so that nothing is saved that would not load.
pub fn change(arena: Allocator, text: []const u8, params: query.Params, data_dir: []const u8) Allocator.Error!Saved {
    const trim = struct {
        fn of(p: query.Params, name: []const u8) []const u8 {
            return std.mem.trim(u8, p.get(name) orelse "", " \t\r\n");
        }
    }.of;
    const kind = trim(params, "kind");
    const secret = trim(params, "secret");
    if (secret.len > max_secret) return .{ .refused = "The secret is too long." };
    const onlyoffice = std.mem.eql(u8, kind, "onlyoffice");
    var changes: std.ArrayList(dk.sourceedit.Setting) = .empty;
    const off = kind.len == 0;
    for ([_][2][]const u8{ .{ "kind", kind }, .{ "url", trim(params, "url") }, .{ "public_url", trim(params, "public_url") } }) |f| {
        if (!off and f[1].len == 0) return .{ .refused = "Both addresses are needed." };
        try changes.append(arena, .{ .table = "docserver", .key = f[0], .value = if (off) null else .{ .string = f[1] } });
    }
    const store = onlyoffice and secret.len > 0 and params.get("no_secret") == null;
    const drop = !onlyoffice or params.get("no_secret") != null;
    if (store) {
        try changes.append(arena, .{ .table = "docserver", .key = "jwt_secret", .value = null });
        try changes.append(arena, .{ .table = "docserver", .key = "jwt_secret_file", .value = .{ .string = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, data_dir, "/"), secret_file }) } });
    } else if (drop) {
        try changes.append(arena, .{ .table = "docserver", .key = "jwt_secret", .value = null });
        try changes.append(arena, .{ .table = "docserver", .key = "jwt_secret_file", .value = null });
    }
    var problem: dk.sourceedit.Problem = .{};
    const out = dk.sourceedit.applySettings(arena, text, changes.items, &problem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .refused = try arena.dupe(u8, problem.message()) },
    };
    return .{ .ok = .{ .text = out, .secret = if (store) secret else null } };
}

/// Writes the secret where only the server's user can read it.
pub fn writeSecret(io: Io, arena: Allocator, data_dir: []const u8, secret: []const u8) !void {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, data_dir, "/"), secret_file });
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) });
    defer f.close(io);
    try f.setPermissions(io, Io.File.Permissions.fromMode(0o600));
    try f.writePositionalAll(io, secret, 0);
}

pub fn writeChecks(w: *Io.Writer, checks: []const dk.docservertest.Check) !void {
    try w.writeAll("<section class=\"card\"><h2>Document server test</h2><ul>");
    for (checks) |c| {
        try w.print("<li><strong>{s}</strong> {s}: ", .{ if (c.ok) "OK" else "Failed", c.name });
        try html.writeEscaped(w, c.detail);
        try w.writeAll("</li>");
    }
    try w.writeAll("</ul><p><a class=\"btn secondary\" href=\"/settings#docserver\">Back to Settings</a></p></section>");
}

const testing = std.testing;

test "the form becomes the [docserver] table, the secret goes to a file, and none removes it all" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = "[storage]\ndata_dir = \"data\"\n";
    const set = try query.parseForm(a, "kind=onlyoffice&url=http%3A%2F%2F127.0.0.1%3A8000&public_url=http%3A%2F%2F172.17.0.1%3A8080&secret=abc123");
    const saved = (try change(a, base, set, "data")).ok;
    try testing.expectEqualStrings("abc123", saved.secret.?);
    try testing.expect(std.mem.indexOf(u8, saved.text, "jwt_secret_file = \"data/docserver-secret\"") != null);
    try testing.expect(std.mem.indexOf(u8, saved.text, "abc123") == null);
    // An empty secret keeps the one there is.
    const again = (try change(a, saved.text, try query.parseForm(a, "kind=onlyoffice&url=http%3A%2F%2F127.0.0.1%3A8001&public_url=http%3A%2F%2F172.17.0.1%3A8080"), "data")).ok;
    try testing.expect(again.secret == null and std.mem.indexOf(u8, again.text, "jwt_secret_file") != null);
    const none = (try change(a, again.text, try query.parseForm(a, "kind="), "data")).ok;
    try testing.expect(std.mem.indexOf(u8, none.text, "docserver") == null);
    try testing.expect((try change(a, base, try query.parseForm(a, "kind=onlyoffice&url=nonsense&public_url=x"), "data")) == .refused);
}
