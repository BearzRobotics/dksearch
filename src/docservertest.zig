//! Trying the connection to a document server from the administration interface: does dksearch reach it, does it
//! accept the secret, and can it fetch a file back. Nothing is stored there but what its own cache keeps of the small
//! test file.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const docserver = @import("docserver.zig");
const drafts = @import("drafts.zig");
const doc = @import("document.zig");

const have_http = build_options.crawler;
const fetch = if (have_http) @import("connectors/crawl/fetch.zig") else struct {};
const cabundle = if (have_http) @import("connectors/crawl/cabundle.zig") else struct {};

/// The name of the test file the server is asked to fetch: `/wopi/files/probe/contents`, with a token made for
/// `probe_id`, which is no document's.
pub const probe_name = "probe";
pub const probe_id: doc.Id = @splat(0);
pub const probe_text = "dksearch document server test\n";

pub const Check = struct { name: []const u8, ok: bool, detail: []const u8 };

const timeout_s = 20;

/// Runs the checks for `service`, the document server the running server is set up with. `fetched` counts the times the
/// test file was asked for, so that a server which answers without fetching is not taken at its word.
pub fn run(gpa: Allocator, io: Io, arena: Allocator, service: *const docserver.Service, fetched: *const std.atomic.Value(u32)) Allocator.Error![]const Check {
    var out: std.ArrayList(Check) = .empty;
    if (!have_http) {
        try out.append(arena, .{ .name = "Connection", .ok = false, .detail = "this build has no web client" });
        return out.items;
    }
    const s = service.settings;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    cabundle.load(&client.ca_bundle, gpa, io, .builtin) catch {};
    client.now = Io.Clock.real.now(io);

    const reach = "dksearch reaches the document server";
    const health = try std.fmt.allocPrint(arena, "{s}{s}", .{ s.url, if (s.kind == .onlyoffice) "/healthcheck" else "/hosting/discovery" });
    const first = ask(&client, arena, health, null) catch |e| {
        try out.append(arena, .{ .name = reach, .ok = false, .detail = try std.fmt.allocPrint(arena, "{s} did not answer ({t}). Is it running, and is the address right?", .{ health, e }) });
        return out.items;
    };
    const healthy = first.status == 200 and std.mem.indexOf(u8, first.body, if (s.kind == .onlyoffice) "true" else "wopi-discovery") != null;
    try out.append(arena, .{ .name = reach, .ok = healthy, .detail = if (healthy) health else try std.fmt.allocPrint(arena, "{s} answered HTTP {d}, not what a healthy server says", .{ health, first.status }) });
    if (!healthy) return out.items;
    if (s.kind == .collabora) {
        try out.append(arena, .{ .name = "The server can fetch files from dksearch", .ok = true, .detail = "Not checked for Collabora: open an office file from its page to try it." });
        return out.items;
    }

    const trusted = "The document server accepts the secret";
    const command = try signed(arena, s.jwt_secret, "{\"c\":\"version\"}");
    const second = ask(&client, arena, try std.fmt.allocPrint(arena, "{s}/coauthoring/CommandService.ashx", .{s.url}), command) catch |e| {
        try out.append(arena, .{ .name = trusted, .ok = false, .detail = try std.fmt.allocPrint(arena, "no answer ({t})", .{e}) });
        return out.items;
    };
    const code = errorOf(second.body);
    try out.append(arena, .{ .name = trusted, .ok = code == 0, .detail = if (code == 0)
        if (s.jwt_secret == null) "The server asks for no secret. Anyone who can reach it can use it: turn its JWT on." else "Yes."
    else if (code == 6)
        "No: the secret here is not the server's (or one is needed and none is set)."
    else
        try std.fmt.allocPrint(arena, "Unexpected answer (HTTP {d}, error {d}).", .{ second.status, code orelse -99 }) });
    if (code != 0) return out.items;

    const fetching = "The document server can fetch files from dksearch";
    var token_buf: [docserver.token_len]u8 = undefined;
    const token = docserver.makeToken(&service.secret, probe_id, service.now() + 120, &token_buf);
    // A new key each time, or the server answers from its cache without fetching.
    var key: [8]u8 = undefined;
    io.random(&key);
    const address = try std.fmt.allocPrint(arena, "{s}/wopi/files/{s}/contents?access_token={s}", .{ s.public_url, probe_name, token });
    const convert = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .async = false, .filetype = "txt", .outputtype = "docx", .key = &std.fmt.bytesToHex(key, .lower), .title = "test.txt", .url = address }, .{})});
    const before = fetched.load(.monotonic);
    const third = ask(&client, arena, try std.fmt.allocPrint(arena, "{s}/ConvertService.ashx", .{s.url}), try signed(arena, s.jwt_secret, convert)) catch |e| {
        try out.append(arena, .{ .name = fetching, .ok = false, .detail = try std.fmt.allocPrint(arena, "the server did not finish in {d} seconds ({t})", .{ timeout_s, e }) });
        return out.items;
    };
    const came = fetched.load(.monotonic) != before;
    const converted = std.mem.indexOf(u8, third.body, "\"endConvert\":true") != null or std.mem.indexOf(u8, third.body, "<EndConvert>True") != null;
    try out.append(arena, .{ .name = fetching, .ok = came and converted, .detail = if (came and converted)
        "Yes: it fetched a test file and converted it."
    else if (came)
        try std.fmt.allocPrint(arena, "It fetched the test file but could not convert it (error {d}); look at the server's log.", .{errorOf(third.body) orelse -99})
    else
        try std.fmt.allocPrint(arena, "It never asked dksearch for the file at {s}/wopi/... (error {d}). Check that dksearch listens on an address the server can reach, that no firewall is in the way, and that the server may fetch from private addresses.", .{ s.public_url, errorOf(third.body) orelse -99 }) });
    return out.items;
}

/// How long a conversion may take.
const convert_timeout_s = 120;

/// `docx` as a PDF made by the document server, or null when it did not make one. OnlyOffice fetches the file from
/// dksearch (at `public_url`); Collabora is sent it.
pub fn toPdf(arena: Allocator, io: Io, service: *docserver.Service, docx: []const u8) Allocator.Error!?[]const u8 {
    if (!have_http) return null;
    const s = service.settings;
    var client: std.http.Client = .{ .allocator = std.heap.smp_allocator, .io = io };
    defer client.deinit();
    cabundle.load(&client.ca_bundle, std.heap.smp_allocator, io, .builtin) catch {};
    client.now = Io.Clock.real.now(io);
    if (s.kind == .collabora) {
        var mark: [12]u8 = undefined;
        io.random(&mark);
        const edge = try std.fmt.allocPrint(arena, "dk{s}", .{&std.fmt.bytesToHex(mark, .lower)});
        const body = try std.fmt.allocPrint(arena, "--{s}\r\nContent-Disposition: form-data; name=\"data\"; filename=\"draft.docx\"\r\nContent-Type: application/octet-stream\r\n\r\n{s}\r\n--{s}--\r\n", .{ edge, docx, edge });
        const got = fetch.get(&client, arena, .{ .url = try std.fmt.allocPrint(arena, "{s}/cool/convert-to/pdf", .{s.url}), .user_agent = "dksearch-docserver/0.1", .accept = "application/pdf", .max_body_bytes = max_saved_bytes, .body = body, .content_type = try std.fmt.allocPrint(arena, "multipart/form-data; boundary={s}", .{edge}) }, .fromSeconds(convert_timeout_s)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
        return if (got.status == 200 and std.mem.startsWith(u8, got.body, "%PDF-")) got.body else null;
    }
    const id = service.hold(docx) orelse return null;
    defer service.release(id);
    var token_buf: [docserver.token_len]u8 = undefined;
    const token = docserver.makeToken(&service.secret, id, service.now() + convert_timeout_s, &token_buf);
    const hex = std.fmt.bytesToHex(id, .lower);
    const address = try std.fmt.allocPrint(arena, "{s}/wopi/files/{s}/contents?access_token={s}", .{ s.public_url, &hex, token });
    const request = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .async = false, .filetype = "docx", .outputtype = "pdf", .key = &hex, .title = "draft.docx", .url = address }, .{})});
    const got = fetch.get(&client, arena, .{ .url = try std.fmt.allocPrint(arena, "{s}/ConvertService.ashx", .{s.url}), .user_agent = "dksearch-docserver/0.1", .accept = "application/json", .max_body_bytes = 256 * 1024, .body = try signed(arena, s.jwt_secret, request) }, .fromSeconds(convert_timeout_s)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const Reply = struct { fileUrl: []const u8 = "", endConvert: bool = false };
    const reply = std.json.parseFromSliceLeaky(Reply, arena, got.body, .{ .ignore_unknown_fields = true }) catch return null;
    if (!reply.endConvert) return null;
    // Only ever fetched from the configured server, whatever address the answer names.
    const url = try drafts.rebase(arena, s.url, reply.fileUrl) orelse return null;
    const pdf = try fetchSaved(arena, io, url) orelse return null;
    return if (std.mem.startsWith(u8, pdf, "%PDF-")) pdf else null;
}

/// `body` with the signature OnlyOffice wants beside it, when there is a secret.
fn signed(arena: Allocator, secret: ?[]const u8, body: []const u8) Allocator.Error![]const u8 {
    const key = secret orelse return body;
    const token = try docserver.jwt(arena, key, body);
    return std.fmt.allocPrint(arena, "{s},\"token\":\"{s}\"}}", .{ body[0 .. body.len - 1], token });
}

/// A saved draft, fetched from the document server at `url` (which the caller has pinned to the configured server).
/// Redirects are not followed. Null when it did not arrive whole.
pub fn fetchSaved(arena: Allocator, io: Io, url: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!have_http) return null;
    const gpa = std.heap.smp_allocator;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    cabundle.load(&client.ca_bundle, gpa, io, .builtin) catch {};
    client.now = Io.Clock.real.now(io);
    const got = fetch.get(&client, arena, .{ .url = url, .user_agent = "dksearch-docserver/0.1", .accept = "*/*", .max_body_bytes = max_saved_bytes }, .fromSeconds(60)) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    };
    return if (got.status == 200) got.body else null;
}

const max_saved_bytes = 100 * 1024 * 1024;

fn ask(client: *std.http.Client, arena: Allocator, url: []const u8, body: ?[]const u8) !if (have_http) fetch.Response else void {
    if (!have_http) return error.NotAvailable;
    return fetch.get(client, arena, .{ .url = url, .user_agent = "dksearch-docserver/0.1", .accept = "application/json", .max_body_bytes = 256 * 1024, .body = body }, .fromSeconds(timeout_s));
}

/// The `error` number of an answer in JSON or XML; 0 when it reports success without one.
fn errorOf(body: []const u8) ?i64 {
    for ([_][]const u8{ "\"error\":", "<Error>" }) |mark| {
        const at = std.mem.indexOf(u8, body, mark) orelse continue;
        const rest = std.mem.trimStart(u8, body[at + mark.len ..], " ");
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isDigit(rest[end]) or (end == 0 and rest[end] == '-'))) end += 1;
        return std.fmt.parseInt(i64, rest[0..end], 10) catch null;
    }
    return if (std.mem.indexOf(u8, body, "\"endConvert\":true") != null) 0 else null;
}

const testing = std.testing;

test "error numbers are read from either form of answer, and requests are signed only with a secret" {
    try testing.expectEqual(@as(?i64, 6), errorOf("{\"error\": 6}"));
    try testing.expectEqual(@as(?i64, -4), errorOf("<FileResult><Error>-4</Error></FileResult>"));
    try testing.expectEqual(@as(?i64, 0), errorOf("{\"endConvert\":true,\"percent\":100}"));
    try testing.expectEqual(@as(?i64, null), errorOf("<html>"));
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("{\"c\":\"version\"}", try signed(a, null, "{\"c\":\"version\"}"));
    const with = try signed(a, "secret", "{\"c\":\"version\"}");
    try testing.expect(std.mem.startsWith(u8, with, "{\"c\":\"version\",\"token\":\"") and std.mem.endsWith(u8, with, "\"}"));
}

test "a Word file is converted by the server, and the result is fetched from that server only" {
    const nettest = @import("connectors/nettest.zig");
    var srv: nettest.TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/ConvertService.ashx", .content_type = "application/json", .body = "{\"endConvert\":true,\"fileUrl\":\"http://elsewhere.invalid/cache/out.pdf\"}" },
        .{ .path = "/cache/out.pdf", .content_type = "application/pdf", .body = "%PDF-1.4 made" },
    });
    defer srv.stop();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ub: [64]u8 = undefined;
    var service = try docserver.Service.init(std.testing.io, .{ .kind = .onlyoffice, .url = std.mem.trimEnd(u8, srv.url(&ub, "/"), "/"), .public_url = "http://127.0.0.1:9", .jwt_secret = "s3cret" });
    const pdf = (try toPdf(arena.allocator(), std.testing.io, &service, "PK word")).?;
    try std.testing.expectEqualStrings("%PDF-1.4 made", pdf);
    // Nothing is left to be fetched afterwards.
    for (service.held) |slot| try std.testing.expect(slot == null);
}
