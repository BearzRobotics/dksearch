//! Writing a draft in the document server (docs/decisions/0124): the token that says which file a save is for, the
//! check that the save really comes from the document server, and where it may be fetched from. Nothing here touches
//! the disk or the network.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const docserver = @import("docserver.zig");

/// How long an editor page can go on saving. The token is fixed when the page is opened.
pub const token_ttl_seconds = 24 * 60 * 60;

const b64 = std.base64.url_safe_no_pad;

/// Which file of whose project a save is for. `user` is empty for the owner.
pub const Target = struct { user: []const u8, project: []const u8, file: u32, expires: i64 };

/// The key tokens are signed with. It comes from the document server's secret, so that a save still arrives after
/// dksearch has been restarted.
pub fn key(jwt_secret: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Hmac.create(&out, "dksearch drafts", jwt_secret);
    return out;
}

/// The key of the library panel's tokens: another than the one the document server's own requests are signed with.
pub fn libraryKey(jwt_secret: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Hmac.create(&out, "dksearch draft library", jwt_secret);
    return out;
}

/// The name the panel is known to the editor by.
pub const panel_guid = "asc.{6f0c1d3e-9a2b-4c57-8e41-7b2d5a90c1f4}";

fn encode(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, b64.Encoder.calcSize(bytes.len));
    return b64.Encoder.encode(out, bytes);
}

fn decode(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const n = b64.Decoder.calcSizeForSlice(text) catch return null;
    const out = try arena.alloc(u8, n);
    b64.Decoder.decode(out, text) catch return null;
    return out;
}

pub fn makeToken(arena: Allocator, secret: *const [32]u8, t: Target) Allocator.Error![]const u8 {
    const body = try std.fmt.allocPrint(arena, "{s}|{s}|{d}|{d}", .{ t.user, t.project, t.file, t.expires });
    var mac: [32]u8 = undefined;
    Hmac.create(&mac, body, secret);
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ try encode(arena, body), try encode(arena, &mac) });
}

fn sameMac(signed: []const u8, secret: []const u8, given: []const u8) bool {
    if (given.len != 32) return false;
    var want: [32]u8 = undefined;
    Hmac.create(&want, signed, secret);
    return std.crypto.timing_safe.eql([32]u8, want, given[0..32].*);
}

/// What a genuine token that has not run out is for.
pub fn checkToken(arena: Allocator, secret: *const [32]u8, token: []const u8, now: i64) Allocator.Error!?Target {
    if (token.len > 512) return null;
    const dot = std.mem.indexOfScalar(u8, token, '.') orelse return null;
    const body = try decode(arena, token[0..dot]) orelse return null;
    const mac = try decode(arena, token[dot + 1 ..]) orelse return null;
    if (!sameMac(body, secret, mac)) return null;
    var parts = std.mem.splitScalar(u8, body, '|');
    const user = parts.next() orelse return null;
    const project = parts.next() orelse return null;
    const file = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const expires = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    if (now > expires) return null;
    return .{ .user = user, .project = project, .file = file, .expires = expires };
}

/// The claims of a JWT signed (HS256) with `secret`. What the header says about the method is not asked.
pub fn verified(arena: Allocator, secret: []const u8, jwt: []const u8) Allocator.Error!?[]const u8 {
    const last = std.mem.lastIndexOfScalar(u8, jwt, '.') orelse return null;
    const first = std.mem.indexOfScalar(u8, jwt, '.') orelse return null;
    if (first == last) return null;
    const mac = try decode(arena, jwt[last + 1 ..]) orelse return null;
    if (!sameMac(jwt[0..last], secret, mac)) return null;
    return decode(arena, jwt[first + 1 .. last]);
}

/// What the document server says about a document being edited. `status` 2 (all editors have left) and 6 (saved
/// while still open) come with the file's address.
pub const Saved = struct { status: i64, key: []const u8 = "", url: []const u8 = "", filetype: []const u8 = "" };

/// The callback, taken only from a signed token: the one in the body, or else the one in the `Authorization` header
/// (which wraps the fields in `payload`). The unsigned fields beside it are never read.
pub fn callback(arena: Allocator, jwt_secret: []const u8, body: []const u8, authorization: ?[]const u8) Allocator.Error!?Saved {
    const Wrapper = struct { token: []const u8 = "" };
    var token: []const u8 = "";
    if (std.json.parseFromSliceLeaky(Wrapper, arena, body, .{ .ignore_unknown_fields = true })) |w| {
        token = w.token;
    } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    if (token.len == 0) {
        const header = authorization orelse return null;
        if (!std.mem.startsWith(u8, header, "Bearer ")) return null;
        token = header["Bearer ".len..];
    }
    const claims = try verified(arena, jwt_secret, token) orelse return null;
    const Claims = struct { status: ?i64 = null, key: []const u8 = "", url: []const u8 = "", filetype: []const u8 = "", payload: ?struct { status: ?i64 = null, key: []const u8 = "", url: []const u8 = "", filetype: []const u8 = "" } = null };
    const c = std.json.parseFromSliceLeaky(Claims, arena, claims, .{ .ignore_unknown_fields = true }) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    };
    if (c.payload) |p| return .{ .status = p.status orelse return null, .key = p.key, .url = p.url, .filetype = p.filetype };
    return .{ .status = c.status orelse return null, .key = c.key, .url = c.url, .filetype = c.filetype };
}

/// `given`'s path and query on the configured document server: whatever host it names, nothing else is asked.
pub fn rebase(arena: Allocator, configured: []const u8, given: []const u8) Allocator.Error!?[]const u8 {
    const origin = originOf(configured) orelse return null;
    const theirs = originOf(given) orelse return null;
    const rest = given[theirs.len..];
    if (rest.len == 0 or rest[0] != '/') return null;
    for (rest) |c| if (c <= ' ' or c == 0x7f or c == '\\') return null;
    return try std.fmt.allocPrint(arena, "{s}{s}", .{ origin, rest });
}

pub fn originOf(url: []const u8) ?[]const u8 {
    const scheme: usize = if (std.mem.startsWith(u8, url, "http://")) 7 else if (std.mem.startsWith(u8, url, "https://")) 8 else return null;
    const end = std.mem.indexOfAnyPos(u8, url, scheme, "/?#") orelse url.len;
    return if (end == scheme) null else url[0..end];
}

/// The name one editing session of a file goes by. It stays the same while the file is open, however often it is
/// saved, and is new once everybody has left.
pub fn sessionKey(arena: Allocator, user: []const u8, project: []const u8, file: u32, added: i64, round: u32) Allocator.Error![]const u8 {
    const all = try std.fmt.allocPrint(arena, "{s}|{s}|{d}|{d}|{d}", .{ user, project, file, added, round });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(all, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    return std.fmt.allocPrint(arena, "draft-{s}", .{&hex});
}

/// The editor page: OnlyOffice in edit mode, told where to fetch the draft and where to send it back.
pub fn editorPage(arena: Allocator, s: docserver.Settings, file_url: []const u8, callback_url: []const u8, session: []const u8, name: []const u8, user: []const u8, panel: []const u8) Allocator.Error!docserver.EditorPage {
    const format = docserver.formatOf(name) orelse docserver.formats[0];
    const who = if (user.len > 0) user else "owner";
    const cfg = .{
        .document = .{
            .fileType = format.ext,
            .key = session,
            .title = name,
            .url = file_url,
            .permissions = .{ .edit = true, .download = true, .print = true, .copy = true, .comment = true },
        },
        .documentType = format.doc_type,
        .editorConfig = .{ .mode = "edit", .lang = "en", .callbackUrl = callback_url, .user = .{ .id = who, .name = who }, .customization = .{ .compactHeader = true, .forcesave = true } },
        .width = "100%",
        .height = "100%",
    };
    // The panel's address is on this server as the browser knows it, which only the page itself can say.
    const setup = try std.fmt.allocPrint(arena, "c.editorConfig.plugins={{autostart:[\"{s}\"],pluginsData:[location.origin+\"{s}\"]}};", .{ panel_guid, panel });
    return docserver.onlyofficePageWith(arena, s, try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(cfg, .{})}), name, setup);
}

/// The editor page for Collabora: the library panel beside its editor, and between them a script that hands what the
/// panel is asked to insert to the editor, by the messages Collabora takes from the page around it.
pub fn collaboraPage(arena: Allocator, s: docserver.Settings, file_id: []const u8, token: []const u8, panel: []const u8, name: []const u8) Allocator.Error!docserver.EditorPage {
    const origin = originOf(s.url) orelse s.url;
    const script = try std.fmt.allocPrint(arena,
        \\var office={f},editor=document.getElementById("editor"),panel=document.getElementById("panel");
        \\var source={f}+"?origin="+encodeURIComponent(location.origin);
        \\editor.src={f}+"/browser/dist/cool.html?WOPISrc="+encodeURIComponent(source)+"&access_token="+{f}+"&permission=edit";
        \\function send(id,values){{editor.contentWindow.postMessage(JSON.stringify({{MessageId:id,SendTime:Date.now(),Values:values}}),office)}}
        \\function write(text){{send("Action_Paste",{{Mimetype:"text/plain;charset=utf-8",Data:text}})}}
        \\addEventListener("message",function(e){{
        \\if(e.source===editor.contentWindow&&e.origin===office){{var m;try{{m=JSON.parse(e.data)}}catch(x){{return}}
        \\if(m.MessageId==="App_LoadingStatus")send("Host_PostmessageReady",{{}})}}
        \\else if(e.source===panel.contentWindow&&e.origin===location.origin&&e.data&&typeof e.data.text==="string"){{
        \\if(e.data.dk==="insert")write(e.data.text);
        \\if(e.data.dk==="footnote"){{send("Send_UNO_Command",{{Command:".uno:InsertFootnote"}});setTimeout(function(){{write(e.data.text)}},500)}}}}}});
    , .{
        std.json.fmt(origin, .{}),
        std.json.fmt(try std.fmt.allocPrint(arena, "{s}/wopi/drafts/{s}", .{ s.public_url, file_id }), .{}),
        std.json.fmt(s.url, .{}),
        std.json.fmt(token, .{}),
    });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(script, &digest, .{});
    var hash: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&hash, &digest);
    var title: std.ArrayList(u8) = .empty;
    for (name) |c| if (c != '<' and c != '&') try title.append(arena, c);
    // The token and the panel's address are of this server's making: nothing in them can end an attribute.
    const html = try std.fmt.allocPrint(arena, "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>{s}</title><style>html,body{{height:100%;margin:0}}body{{display:flex}}iframe{{border:0;height:100%}}#panel{{width:300px;border-right:1px solid #ccc}}#editor{{flex:1}}</style></head><body><iframe id=\"panel\" title=\"Library\" src=\"{s}\"></iframe><iframe id=\"editor\" title=\"Editor\" allow=\"clipboard-read; clipboard-write; fullscreen\"></iframe><script>{s}</script></body></html>\n", .{ title.items, panel, script });
    const policy = try std.fmt.allocPrint(arena, "default-src 'none'; script-src 'sha256-{s}'; frame-src 'self' {s}; style-src 'unsafe-inline'; base-uri 'none'", .{ hash, origin });
    return .{ .html = html, .csp = policy };
}

const testing = std.testing;

test "a token names one file until it runs out, and no other secret will do" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = key("s3cret");
    const token = try makeToken(a, &k, .{ .user = "ann", .project = "0123456789abcdef", .file = 4, .expires = 100 });
    const got = (try checkToken(a, &k, token, 100)).?;
    try testing.expectEqualStrings("ann", got.user);
    try testing.expectEqualStrings("0123456789abcdef", got.project);
    try testing.expectEqual(@as(u32, 4), got.file);
    try testing.expect(try checkToken(a, &k, token, 101) == null);
    const other = key("guess");
    try testing.expect(try checkToken(a, &other, token, 1) == null);
    try testing.expect(try checkToken(a, &k, "nonsense", 1) == null);
    try testing.expect(try checkToken(a, &k, token[0 .. token.len - 2], 1) == null);
}

test "a save is believed only when signed, and only what is signed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signed = try docserver.jwt(a, "s3cret", "{\"status\":2,\"key\":\"k\",\"url\":\"http://x/y\",\"filetype\":\"docx\"}");
    const body = try std.fmt.allocPrint(a, "{{\"status\":6,\"url\":\"http://evil/\",\"token\":\"{s}\"}}", .{signed});
    const in_body = (try callback(a, "s3cret", body, null)).?;
    try testing.expectEqual(@as(i64, 2), in_body.status);
    try testing.expectEqualStrings("http://x/y", in_body.url);
    const wrapped = try docserver.jwt(a, "s3cret", "{\"payload\":{\"status\":6,\"url\":\"http://x/z\"}}");
    const header = try std.fmt.allocPrint(a, "Bearer {s}", .{wrapped});
    try testing.expectEqual(@as(i64, 6), (try callback(a, "s3cret", "{\"status\":2}", header)).?.status);
    try testing.expect(try callback(a, "s3cret", "{\"status\":2,\"url\":\"http://x/y\"}", null) == null);
    try testing.expect(try callback(a, "other", body, null) == null);
    // A token signed for something else, such as an editor's setup, is no save.
    const config = try docserver.jwt(a, "s3cret", "{\"document\":{\"key\":\"k\"}}");
    try testing.expect(try callback(a, "s3cret", "{}", try std.fmt.allocPrint(a, "Bearer {s}", .{config})) == null);
}

test "a saved file is fetched from the configured server only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("http://127.0.0.1:8090/cache/f?md5=1", (try rebase(a, "http://127.0.0.1:8090", "http://elsewhere:9/cache/f?md5=1")).?);
    try testing.expectEqualStrings("https://docs.example/cache/f", (try rebase(a, "https://docs.example/office", "http://10.0.0.1/cache/f")).?);
    try testing.expect(try rebase(a, "http://d", "file:///etc/passwd") == null);
    try testing.expect(try rebase(a, "http://d", "http://x") == null);
    try testing.expect(try rebase(a, "http://d", "http://x/a b") == null);
    try testing.expect(!std.mem.eql(u8, try sessionKey(a, "ann", "p", 1, 5, 0), try sessionKey(a, "ann", "p", 1, 5, 1)));
}
