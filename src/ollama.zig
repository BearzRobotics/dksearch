//! Talking to an Ollama server (docs/decisions/0042): finding it, listing the models it has, pulling and removing
//! models, and asking one to answer. Ollama is a separate program the administrator runs; dksearch never starts it,
//! never starts it silently and never pulls a model without being told to. Everything here is optional: without an
//! `[ollama]` table and with no Ollama at the default address, nothing in this file is used.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const connector = @import("connector.zig");

const have_http = build_options.crawler;
const fetch = if (have_http) @import("connectors/crawl/fetch.zig") else struct {};

pub const default_url = "http://127.0.0.1:11434";

pub const Error = error{ NotAvailable, Unreachable, Refused, BadAnswer, Cancelled, OutOfMemory };

pub const Model = struct {
    name: []const u8,
    size: u64,
    /// Unix seconds, 0 if unknown.
    modified: i64 = 0,
    family: []const u8 = "",
    parameters: []const u8 = "",
    quantization: []const u8 = "",
};

/// True if the name can be sent to Ollama safely: letters, digits and `. _ - : /` (`library/llama3.2:3b`,
/// `hf.co/org/repo:Q4_K_M`), at most 200 characters.
pub fn validModelName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == ':' or c == '/')) return false;
    return name[0] != '-' and name[0] != '/' and std.mem.indexOf(u8, name, "..") == null;
}

/// Takes an answer's words as the model writes them. An error stops the model (the reader has gone).
pub const Sink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, piece: []const u8) error{Gone}!void,
};

/// The most of a streamed answer that is kept, as for one that is not streamed.
const max_answer_bytes = 64 * 1024;

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    base: []const u8,
    http: if (have_http) std.http.Client else void,
    /// Seconds a model stays in memory after a chat request; 0 leaves it to Ollama's own setting.
    keep_alive_s: std.atomic.Value(u32) = .init(0),

    fn keepAlive(self: *const Client) ?u32 {
        const s = self.keep_alive_s.load(.acquire);
        return if (s == 0) null else s;
    }

    /// Asks Ollama to drop `model` from memory.
    pub fn unload(self: *Client, arena: Allocator, model: []const u8) Error!void {
        if (!validModelName(model)) return error.Refused;
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .model = model, .keep_alive = @as(u32, 0) }, .{})});
        _ = try self.call(arena, "/api/generate", .{ .body = body });
    }

    pub fn init(gpa: Allocator, io: Io, url: []const u8) !*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .base = try gpa.dupe(u8, std.mem.trimEnd(u8, url, "/")), .http = undefined };
        if (have_http) {
            self.http = .{ .allocator = gpa, .io = io };
            self.http.now = Io.Clock.real.now(io);
        }
        return self;
    }

    pub fn deinit(self: *Client) void {
        if (have_http) self.http.deinit();
        self.gpa.free(self.base);
        self.gpa.destroy(self);
    }

    const Call = struct { method: ?std.http.Method = null, body: ?[]const u8 = null, content_type: []const u8 = "application/json", timeout_s: u32 = 5, max_bytes: usize = 4 * 1024 * 1024 };

    fn call(self: *Client, arena: Allocator, path: []const u8, c: Call) Error![]const u8 {
        if (!have_http) return error.NotAvailable;
        const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ self.base, path });
        const resp = fetch.get(&self.http, arena, .{
            .url = url,
            .user_agent = "dksearch-ollama/0.1",
            .accept = "application/json",
            .max_body_bytes = c.max_bytes,
            .body = c.body,
            .content_type = c.content_type,
            .method = c.method,
        }, .fromSeconds(c.timeout_s)) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Cancelled,
            else => error.Unreachable,
        };
        if (resp.status != 200) return error.Refused;
        return resp.body;
    }

    /// The words spoken in `wav`, for a model that takes sound.
    pub fn transcribe(self: *Client, arena: Allocator, model: []const u8, wav: []const u8, timeout_s: u32) Error![]const u8 {
        if (!validModelName(model)) return error.Refused;
        const boundary = "dksearch-sound-7f3a9c1e5b2d";
        const body = try std.fmt.allocPrint(arena, "--{0s}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n{1s}\r\n--{0s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"said.wav\"\r\nContent-Type: audio/wav\r\n\r\n{2s}\r\n--{0s}--\r\n", .{ boundary, model, wav });
        const answer = try self.call(arena, "/v1/audio/transcriptions", .{ .body = body, .content_type = "multipart/form-data; boundary=" ++ boundary, .timeout_s = timeout_s, .max_bytes = 1024 * 1024 });
        const said = std.json.parseFromSliceLeaky(struct { text: []const u8 }, arena, answer, .{ .ignore_unknown_fields = true }) catch return error.BadAnswer;
        return std.mem.trim(u8, said.text, " \t\r\n");
    }

    /// The server's version, or null if nothing answers at the address.
    pub fn version(self: *Client, arena: Allocator) ?[]const u8 {
        const body = self.call(arena, "/api/version", .{ .timeout_s = 2 }) catch return null;
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return null;
        const obj = switch (root) {
            .object => |o| o,
            else => return null,
        };
        return switch (obj.get("version") orelse return null) {
            .string => |s| arena.dupe(u8, s[0..@min(s.len, 40)]) catch null,
            else => null,
        };
    }

    pub fn list(self: *Client, arena: Allocator) Error![]const Model {
        const body = try self.call(arena, "/api/tags", .{});
        return parseTags(arena, body);
    }

    /// Pulls `name` (downloads the model into Ollama). Blocks until it is done, fails or `control` is cancelled.
    pub fn pull(self: *Client, arena: Allocator, name: []const u8, control: ?*connector.Control) Error!void {
        if (!validModelName(name)) return error.Refused;
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .model = name, .name = name, .stream = false }, .{})});
        if (control) |ctl| {
            var buffer: [2]PullTask = undefined;
            var select: Io.Select(PullTask) = .init(self.io, &buffer);
            select.concurrent(.done, pullCall, .{ self, arena, body }) catch return error.Unreachable;
            select.concurrent(.watch, watchCancel, .{ self.io, ctl }) catch {
                select.cancelDiscard();
                return error.Unreachable;
            };
            const first = select.await() catch {
                select.cancelDiscard();
                return error.Cancelled;
            };
            select.cancelDiscard();
            return switch (first) {
                .done => |r| r,
                .watch => error.Cancelled,
            };
        }
        return pullCall(self, arena, body);
    }

    const PullTask = union(enum) { done: Error!void, watch: void };

    fn pullCall(self: *Client, arena: Allocator, body: []const u8) Error!void {
        // A model is gigabytes: the request may take hours. The answer is a small JSON status.
        const answer = try self.call(arena, "/api/pull", .{ .body = body, .timeout_s = 4 * 3600, .max_bytes = 1024 * 1024 });
        if (std.mem.indexOf(u8, answer, "\"error\"") != null and std.mem.indexOf(u8, answer, "\"success\"") == null) return error.Refused;
    }

    fn watchCancel(io: Io, control: *connector.Control) void {
        while (!control.isCancelled()) io.sleep(.{ .nanoseconds = 500 * std.time.ns_per_ms }, .awake) catch return;
    }

    pub fn remove(self: *Client, arena: Allocator, name: []const u8) Error!void {
        if (!validModelName(name)) return error.Refused;
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .model = name, .name = name }, .{})});
        _ = try self.call(arena, "/api/delete", .{ .method = .DELETE, .body = body });
    }

    /// Ollama's own default context (4096 tokens on a card under 24 GB) silently cuts off the passages of a long
    /// question.
    const answer_context_tokens: u32 = 8192;

    /// One answer from `model` to the `system` and `user` messages, without streaming.
    pub fn chat(self: *Client, arena: Allocator, model: []const u8, system: []const u8, user: []const u8, timeout_s: u32) Error![]const u8 {
        return self.chatWith(arena, model, system, user, &.{}, timeout_s);
    }

    /// `chat` with pictures (base64) the model is to look at.
    pub fn chatWith(self: *Client, arena: Allocator, model: []const u8, system: []const u8, user: []const u8, images: []const []const u8, timeout_s: u32) Error![]const u8 {
        if (!validModelName(model)) return error.Refused;
        const Msg = struct { role: []const u8, content: []const u8, images: ?[]const []const u8 = null };
        const msgs = [_]Msg{ .{ .role = "system", .content = system }, .{ .role = "user", .content = user, .images = if (images.len > 0) images else null } };
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .model = model, .messages = &msgs, .stream = false, .think = false, .keep_alive = self.keepAlive(), .options = .{ .temperature = 0.2, .num_ctx = answer_context_tokens } }, .{ .emit_null_optional_fields = false })});
        const answer = try self.call(arena, "/api/chat", .{ .body = body, .timeout_s = timeout_s, .max_bytes = 4 * 1024 * 1024 });
        return parseChat(arena, answer);
    }

    /// Like `chat`, but the words are given to `sink` as they come. `timeout_s` is for the whole answer.
    pub fn chatStream(self: *Client, arena: Allocator, model: []const u8, system: []const u8, user: []const u8, timeout_s: u32, sink: Sink) Error![]const u8 {
        return self.chatStreamWith(arena, model, system, user, &.{}, timeout_s, sink);
    }

    /// `chatStream` with pictures (base64) the model is to look at.
    pub fn chatStreamWith(self: *Client, arena: Allocator, model: []const u8, system: []const u8, user: []const u8, images: []const []const u8, timeout_s: u32, sink: Sink) Error![]const u8 {
        if (!have_http) return error.NotAvailable;
        if (!validModelName(model)) return error.Refused;
        const Msg = struct { role: []const u8, content: []const u8, images: ?[]const []const u8 = null };
        const msgs = [_]Msg{ .{ .role = "system", .content = system }, .{ .role = "user", .content = user, .images = if (images.len > 0) images else null } };
        const body = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .model = model, .messages = &msgs, .stream = true, .think = false, .keep_alive = self.keepAlive(), .options = .{ .temperature = 0.2, .num_ctx = answer_context_tokens } }, .{ .emit_null_optional_fields = false })});
        var buffer: [2]StreamTask = undefined;
        var select: Io.Select(StreamTask) = .init(self.io, &buffer);
        select.concurrent(.done, streamCall, .{ self, arena, body, sink }) catch return error.Unreachable;
        select.concurrent(.timeout, wait, .{ self.io, timeout_s }) catch {
            select.cancelDiscard();
            return error.Unreachable;
        };
        const first = select.await() catch {
            select.cancelDiscard();
            return error.Cancelled;
        };
        select.cancelDiscard();
        return switch (first) {
            .done => |r| r,
            .timeout => error.Unreachable,
        };
    }

    const StreamTask = union(enum) { done: Error![]const u8, timeout: void };

    fn wait(io: Io, seconds: u32) void {
        io.sleep(.fromSeconds(seconds), .awake) catch {};
    }

    fn streamCall(self: *Client, arena: Allocator, body: []const u8, sink: Sink) Error![]const u8 {
        const url = try std.fmt.allocPrint(arena, "{s}/api/chat", .{self.base});
        const uri = std.Uri.parse(url) catch return error.Unreachable;
        var request = self.http.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .user_agent = .{ .override = "dksearch-ollama/0.1" }, .content_type = .{ .override = "application/json" }, .accept_encoding = .{ .override = "identity" } },
        }) catch return error.Unreachable;
        defer request.deinit();
        const sent = try arena.dupe(u8, body);
        request.sendBodyComplete(sent) catch return error.Unreachable;
        var response = request.receiveHead(&.{}) catch return error.Unreachable;
        if (response.head.status != .ok) return error.Refused;
        // A line is one small object, but the last carries the whole context.
        const transfer = try arena.alloc(u8, 256 * 1024);
        return readStream(arena, response.reader(transfer), sink);
    }
};

/// Reads Ollama's streamed reply, one JSON object a line, handing each piece to `sink`. Returns the whole text.
pub fn readStream(arena: Allocator, reader: *Io.Reader, sink: Sink) Error![]const u8 {
    var whole: std.ArrayList(u8) = .empty;
    var line_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer line_arena.deinit();
    while (true) {
        const line = reader.takeDelimiter('\n') catch return error.BadAnswer;
        const text = std.mem.trim(u8, line orelse return error.BadAnswer, " \r");
        if (text.len == 0) continue;
        _ = line_arena.reset(.retain_capacity);
        const root = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), text, .{}) catch return error.BadAnswer;
        const obj = switch (root) {
            .object => |x| x,
            else => return error.BadAnswer,
        };
        if (obj.get("error") != null) return error.Refused;
        if (obj.get("message")) |m| if (m == .object) if (m.object.get("content")) |c| if (c == .string and c.string.len > 0) {
            if (whole.items.len + c.string.len > max_answer_bytes) {
                try whole.appendSlice(arena, cut_note);
                return whole.items;
            }
            try whole.appendSlice(arena, c.string);
            sink.write(sink.ctx, c.string) catch return error.Cancelled;
        };
        if (obj.get("done")) |d| if (d == .bool and d.bool) {
            if (cutShort(obj)) {
                try whole.appendSlice(arena, cut_note);
                sink.write(sink.ctx, cut_note) catch return error.Cancelled;
            }
            return whole.items;
        };
    }
}

const cut_note = "\n\n(The answer was cut off at the model's length limit.)";

fn cutShort(obj: std.json.ObjectMap) bool {
    const why = obj.get("done_reason") orelse return false;
    return why == .string and std.mem.eql(u8, why.string, "length");
}

pub fn parseTags(arena: Allocator, body: []const u8) Error![]const Model {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.BadAnswer;
    const obj = switch (root) {
        .object => |o| o,
        else => return error.BadAnswer,
    };
    const arr = switch (obj.get("models") orelse return error.BadAnswer) {
        .array => |a| a,
        .null => return &.{},
        else => return error.BadAnswer,
    };
    var out: std.ArrayList(Model) = .empty;
    for (arr.items) |item| {
        if (out.items.len >= 500) break;
        const o = switch (item) {
            .object => |x| x,
            else => continue,
        };
        const name = switch (o.get("name") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!validModelName(name)) continue;
        var m: Model = .{ .name = try arena.dupe(u8, name), .size = 0 };
        if (o.get("size")) |s| switch (s) {
            .integer => |n| m.size = if (n > 0) @intCast(n) else 0,
            else => {},
        };
        if (o.get("details")) |d| switch (d) {
            .object => |dd| {
                inline for (.{ .{ "family", &m.family }, .{ "parameter_size", &m.parameters }, .{ "quantization_level", &m.quantization } }) |f| {
                    if (dd.get(f[0])) |v| switch (v) {
                        .string => |s| f[1].* = try arena.dupe(u8, s[0..@min(s.len, 40)]),
                        else => {},
                    };
                }
            },
            else => {},
        };
        try out.append(arena, m);
    }
    return out.items;
}

pub fn parseChat(arena: Allocator, body: []const u8) Error![]const u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.BadAnswer;
    const obj = switch (root) {
        .object => |o| o,
        else => return error.BadAnswer,
    };
    const msg = switch (obj.get("message") orelse return error.BadAnswer) {
        .object => |m| m,
        else => return error.BadAnswer,
    };
    const text = switch (msg.get("content") orelse return error.BadAnswer) {
        .string => |s| s,
        else => return error.BadAnswer,
    };
    if (cutShort(obj) or text.len > 64 * 1024) return std.mem.concat(arena, u8, &.{ text[0..@min(text.len, 64 * 1024)], cut_note });
    return arena.dupe(u8, text);
}

const testing = std.testing;
const nettest = if (have_http) @import("connectors/nettest.zig") else struct {};

test "model names are checked, and answers are read within bounds" {
    for ([_][]const u8{ "llama3.2:3b", "library/nomic-embed-text", "hf.co/org/repo:Q4_K_M", "qwen2.5-0.5b-instruct:latest" }) |n| try testing.expect(validModelName(n));
    for ([_][]const u8{ "", "-rf", "/etc", "a b", "a\"b", "a;b", "../x", "x\\y" }) |n| try testing.expect(!validModelName(n));
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const tags = try parseTags(a, "{\"models\":[{\"name\":\"llama3.2:3b\",\"size\":2019393189,\"details\":{\"family\":\"llama\",\"parameter_size\":\"3.2B\",\"quantization_level\":\"Q4_K_M\"}},{\"name\":\"bad name\",\"size\":1},{\"size\":5},7]}");
    try testing.expectEqual(@as(usize, 1), tags.len);
    try testing.expectEqual(@as(u64, 2019393189), tags[0].size);
    try testing.expectEqualStrings("3.2B", tags[0].parameters);
    try testing.expectEqual(@as(usize, 0), (try parseTags(a, "{\"models\":null}")).len);
    for ([_][]const u8{ "", "[]", "{}", "{\"models\":5}" }) |bad| try testing.expectError(error.BadAnswer, parseTags(a, bad));
    try testing.expectEqualStrings("Hi", try parseChat(a, "{\"message\":{\"role\":\"assistant\",\"content\":\"Hi\"}}"));
    try testing.expectError(error.BadAnswer, parseChat(a, "{\"message\":{}}"));
}

test "the client lists models, pulls and removes one, and says when nothing answers" {
    if (!have_http) return error.SkipZigTest;
    var srv: nettest.TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/api/version", .content_type = "application/json", .body = "{\"version\":\"0.9.9\"}" },
        .{ .path = "/api/tags", .content_type = "application/json", .body = "{\"models\":[{\"name\":\"m1:latest\",\"size\":100}]}" },
        .{ .path = "/api/pull", .content_type = "application/json", .body = "{\"status\":\"success\"}" },
        .{ .path = "/api/delete", .content_type = "application/json", .body = "" },
        .{ .path = "/api/chat", .content_type = "application/json", .body = "{\"message\":{\"content\":\"The ravens.\"}}" },
        .{ .path = "/v1/audio/transcriptions", .content_type = "application/json", .body = "{\"text\":\" Who flew? \"}" },
    });
    defer srv.stop();
    var ub: [64]u8 = undefined;
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c = try Client.init(testing.allocator, testing.io, srv.url(&ub, ""));
    defer c.deinit();
    try testing.expectEqualStrings("0.9.9", c.version(a).?);
    const models = try c.list(a);
    try testing.expectEqualStrings("m1:latest", models[0].name);
    try c.pull(a, "nomic-embed-text", null);
    var ctl: connector.Control = .{};
    try c.pull(a, "nomic-embed-text", &ctl); // with the cancel watcher
    try c.remove(a, "nomic-embed-text");
    try testing.expectEqualStrings("The ravens.", try c.chat(a, "m1", "be brief", "who flew?", 5));
    try testing.expectEqualStrings("Who flew?", try c.transcribe(a, "m1", "RIFF....WAVE", 5));
    try testing.expectError(error.Refused, c.pull(a, "bad name; rm", null));
    const gone = try Client.init(testing.allocator, testing.io, "http://127.0.0.1:1");
    defer gone.deinit();
    try testing.expect(gone.version(a) == null);
    try testing.expectError(error.Unreachable, gone.list(a));
    // A cancelled pull stops waiting.
    var slow: nettest.TestServer = undefined;
    try slow.start(&.{.{ .path = "/api/pull", .content_type = "application/json", .body = "{\"status\":\"success\"}", .stall_ms = 5000 }});
    defer slow.stop();
    var ub2: [64]u8 = undefined;
    const c2 = try Client.init(testing.allocator, testing.io, slow.url(&ub2, ""));
    defer c2.deinit();
    var cancelled: connector.Control = .{};
    cancelled.cancelled.store(true, .monotonic);
    try testing.expectError(error.Cancelled, c2.pull(a, "m", &cancelled));
}

test "a streamed reply is handed on piece by piece and put together" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Got = struct {
        text: std.ArrayList(u8) = .empty,
        arena: Allocator,
        fn take(ctx: *anyopaque, piece: []const u8) error{Gone}!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text.print(self.arena, "{s}|", .{piece}) catch return error.Gone;
        }
    };
    var got: Got = .{ .arena = a };
    var reader: Io.Reader = .fixed("{\"message\":{\"content\":\"The \"},\"done\":false}\n{\"message\":{\"content\":\"ravens.\"}}\n{\"done\":true}\n");
    try testing.expectEqualStrings("The ravens.", try readStream(a, &reader, .{ .ctx = &got, .write = Got.take }));
    try testing.expectEqualStrings("The |ravens.|", got.text.items);
    // Cut off before the end is not an answer.
    var cut: Io.Reader = .fixed("{\"message\":{\"content\":\"The \"}}\n");
    try testing.expectError(error.BadAnswer, readStream(a, &cut, .{ .ctx = &got, .write = Got.take }));
}
