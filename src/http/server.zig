//! Connection handling for the HTTP adapter, built on `std.http.Server`.
//!
//! The standard library parses and writes messages but leaves connection
//! policy to the caller, so this file supplies it:
//!
//!   * a hard cap on simultaneous connections (extra ones are closed at once);
//!   * a header-size limit (the read buffer is the limit; larger gets 431);
//!   * a hard deadline for receiving each request head, which also serves as
//!     the keep-alive idle timeout, and one for sending each response. A
//!     sweeper task enforces both by shutting the socket down, so a client
//!     that trickles one byte at a time cannot hold a connection open (a
//!     per-read socket timeout would not stop that);
//!   * a cap on requests per connection;
//!   * no request bodies: every route is GET/HEAD, so a body is refused and
//!     the connection closed instead of being read;
//!   * graceful stop: when `Control.stop` is set the listener closes, idle
//!     connections are dropped, requests in flight get `shutdown_grace_ms` to
//!     finish, and only then is anything cut off.
//!
//! Handlers run in `Io.Group` tasks; cancelling `serve` stops everything.

const std = @import("std");
const tries = @import("dksearch").tries;
const Io = std.Io;
const net = Io.net;
const http = std.http;
const Allocator = std.mem.Allocator;
const dk = @import("dksearch");
const handler = @import("handler.zig");
const accesslog = @import("accesslog.zig");

pub const AccessLog = accesslog.AccessLog;

pub const Limits = struct {
    /// Largest request head (request line plus headers) accepted.
    max_header_bytes: u32 = 8192,
    /// Time allowed from the end of one response (or from accept) to a
    /// complete next request head. Doubles as the keep-alive idle timeout.
    request_head_timeout_ms: u32 = 10_000,
    /// Time allowed to send one response.
    write_timeout_ms: u32 = 10_000,
    max_connections: u32 = 256,
    max_requests_per_connection: u32 = 100,
    /// Largest request body accepted. Zero (the public interface) refuses
    /// every body without reading it; the admin interface allows a few KiB
    /// for its login form. Chunked bodies are never accepted.
    max_body_bytes: u32 = 0,
    /// Largest body of the chat's file upload or recording, taken only with a cookie; the handler decides whose it is. Zero: none.
    upload_max_bytes: u32 = 0,
    /// Largest body a document server may send to say a draft was saved. It has no cookie: the handler checks its token
    /// and signature. Zero: none.
    draft_max_bytes: u32 = 0,
    /// The most a Collabora server may send to `/wopi/drafts/`; 0 when none writes here.
    wopi_max_bytes: u32 = 0,
    /// On a graceful stop, how long requests already being handled may take.
    shutdown_grace_ms: u32 = 5_000,
};

/// Lets another thread, or a signal handler, ask `serve` to stop. Setting
/// the flag is async-signal-safe.
pub const Control = struct {
    stop: std.atomic.Value(bool) = .init(false),

    pub fn requestStop(self: *Control) void {
        self.stop.store(true, .release);
    }
};

/// Counters for operators and tests. All fields are atomic.
pub const Stats = struct {
    accepted: std.atomic.Value(u64) = .init(0),
    /// Connections closed at accept time because `max_connections` was reached.
    refused_busy: std.atomic.Value(u64) = .init(0),
    /// Connections cut off by a deadline.
    timed_out: std.atomic.Value(u64) = .init(0),
    requests: std.atomic.Value(u64) = .init(0),
    /// Responses by status class: index 2 counts 2xx, and so on (0, 1 unused).
    by_class: [6]std.atomic.Value(u64) = @splat(.init(0)),
    /// Request-to-response time in buckets: <= 10 ms, <= 50, <= 250, <= 1000, slower.
    latency: [5]std.atomic.Value(u64) = @splat(.init(0)),

    pub const latency_bounds_ms = [_]u64{ 10, 50, 250, 1000 };

    fn record(self: *Stats, status: u16, duration_ms: u64) void {
        const class: usize = @min(status / 100, 5);
        _ = self.by_class[class].fetchAdd(1, .monotonic);
        var bucket: usize = latency_bounds_ms.len;
        for (latency_bounds_ms, 0..) |b, i| if (duration_ms <= b) {
            bucket = i;
            break;
        };
        _ = self.latency[bucket].fetchAdd(1, .monotonic);
    }
};

/// What a dispatcher sees of a request. Strings live in the request's arena.
pub const Request = struct {
    method: http.Method,
    /// Request target: path and query.
    target: []const u8,
    /// The `Authorization` header, if any.
    authorization: ?[]const u8 = null,
    /// The `Cookie` header, if any.
    cookie: ?[]const u8 = null,
    /// The `Content-Type` header, if any (for a multipart form's boundary).
    content_type: ?[]const u8 = null,
    /// The `Host` header, if any.
    host: ?[]const u8 = null,
    /// The `Accept-Language` header, if any (the languages the person reads).
    accept_language: ?[]const u8 = null,
    /// A peer's signature headers (`dk-node`, `dk-time`, `dk-nonce`, `dk-sig`), if all four came.
    signed: ?dk.identity.Signed = null,
    /// The browser says another site sent it here.
    cross_site: bool = false,
    /// Who is asking, for counting wrong passwords (`tries.keyOf`).
    client: u64 = 0,
    /// A `dk-nonce` sent without a signature: the caller wants the answer signed.
    nonce_only: ?[]const u8 = null,
    /// The body (at most `Limits.max_body_bytes`), empty if none.
    body: []const u8 = "",
};

/// The application behind a listener: turns requests into responses.
pub const Dispatcher = struct {
    ptr: *anyopaque,
    handle: *const fn (ptr: *anyopaque, arena: Allocator, req: Request) handler.Response,
    /// A short fixed label for the request, for the access log: never the URL.
    label: *const fn (target: []const u8) []const u8,
};

const PublicApp = struct {
    searcher: dk.search.Searcher,
    services: handler.Services = .{},

    fn handle(ptr: *anyopaque, arena: Allocator, req: Request) handler.Response {
        const self: *PublicApp = @ptrCast(@alignCast(ptr));
        return handler.handleSigned(arena, self.searcher, self.services, req.method, req.target, req.authorization, .{ .cookie = req.cookie, .body = req.body, .content_type = req.content_type, .host = req.host, .accept_language = req.accept_language, .signed = req.signed, .nonce_only = req.nonce_only, .cross_site = req.cross_site, .client = req.client });
    }

    var dummy_for_tests: PublicApp = .{ .searcher = FixedSearch.searcher() };
    fn handleForTests(_: *anyopaque, arena: Allocator, req: Request) handler.Response {
        return handler.handle(arena, FixedSearch.searcher(), req.method, req.target);
    }

    fn label(target: []const u8) []const u8 {
        const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;
        for ([_][]const u8{ "/", "/search", "/api/v1/search", "/api/v1/retrieve", "/api/v1/health", "/assets/style.css" }) |known| {
            if (std.mem.eql(u8, path, known)) return known;
        }
        return "other";
    }
};

const Slot = struct {
    used: bool = false,
    /// True while a request is being handled (head received, response not yet
    /// written). Idle connections are dropped first when draining.
    busy: bool = false,
    stream: net.Stream = undefined,
    /// Monotonic nanoseconds; null while no deadline applies.
    deadline_ns: ?i96 = null,
};

const State = struct {
    gpa: Allocator,
    io: Io,
    dispatcher: Dispatcher,
    access_log: ?*AccessLog,
    limits: Limits,
    stats: *Stats,
    listener: *net.Server,
    control: *Control,
    /// Set once a stop was requested: no new work is accepted.
    draining: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    slots: []Slot,

    fn nowNs(self: *State) i96 {
        return Io.Clock.awake.now(self.io).nanoseconds;
    }

    /// Reserves a slot for `stream`, or returns null if the server is full.
    fn acquire(self: *State, stream: net.Stream) ?usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots, 0..) |*s, i| if (!s.used) {
            s.* = .{ .used = true, .stream = stream, .deadline_ns = null };
            return i;
        };
        return null;
    }

    /// Frees the slot. Must happen before the stream is closed, so the
    /// sweeper can never shut down a descriptor that has been reused.
    fn release(self: *State, i: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.slots[i].used = false;
    }

    fn setBusy(self: *State, i: usize, busy: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.slots[i].busy = busy;
    }

    fn activeCount(self: *State) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var n: usize = 0;
        for (self.slots) |s| {
            if (s.used) n += 1;
        }
        return n;
    }

    fn setDeadline(self: *State, i: usize, ms: u32) void {
        const at = self.nowNs() + @as(i96, ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.slots[i].deadline_ns = at;
    }

    fn clearDeadline(self: *State, i: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.slots[i].deadline_ns = null;
    }
};

pub const ServeError = Allocator.Error || Io.Cancelable || error{ConcurrencyUnavailable};

/// Binds a listener. The returned server's `socket.address` holds the actual
/// port when `address` asked for port 0.
pub fn listen(io: Io, address: net.IpAddress) net.IpAddress.ListenError!net.Server {
    // `reuse_address` also lets a second process bind the same port on Linux, and the kernel then splits connections
    // between the two (a stale server keeps answering some requests, and sign-ins seem to vanish). So a port that
    // already has a listener is refused here instead.
    if (address.getPort() != 0 and somethingListens(io, address)) return error.AddressInUse;
    return address.listen(io, .{ .reuse_address = true });
}

/// Whether a connection to `address` (its loopback when it is the unspecified address) is accepted.
fn somethingListens(io: Io, address: net.IpAddress) bool {
    var probe = address;
    switch (probe) {
        .ip4 => |*a| if (std.mem.allEqual(u8, &a.bytes, 0)) {
            a.bytes = .{ 127, 0, 0, 1 };
        },
        .ip6 => |*a| if (std.mem.allEqual(u8, &a.bytes, 0)) {
            a.bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        },
    }
    const stream = probe.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

/// Accepts connections until `control` asks to stop (a graceful drain, then
/// a normal return) or the task is cancelled (immediate; returns
/// `error.Canceled`).
pub fn serve(gpa: Allocator, io: Io, listener: *net.Server, searcher: dk.search.Searcher, limits: Limits, stats: *Stats, control: *Control) ServeError!void {
    return servePublic(gpa, io, listener, searcher, .{}, null, limits, stats, control);
}

/// Whether `referer` is a page of the host asked.
fn sameHost(referer: []const u8, host: ?[]const u8) bool {
    const at = std.mem.indexOf(u8, referer, "://") orelse return false;
    const rest = referer[at + 3 ..];
    const named = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    return std.ascii.eqlIgnoreCase(named, host orelse return false);
}

test "only a referer of the host asked marks a request as our own" {
    try std.testing.expect(sameHost("http://search.lan:8096/chat?q=a", "search.lan:8096"));
    try std.testing.expect(!sameHost("https://evil.example/page", "search.lan:8096"));
    try std.testing.expect(!sameHost("", "search.lan:8096"));
}

/// The body the public listener accepts: the safe-search PIN form is the only thing posted to it (the handler refuses a
/// POST to any other address).
pub const public_form_body_bytes: u32 = 1024;

/// What a form of someone signed in may hold beyond that: the handler decides whose cookie it is.
fn signedBodyBytes(lim: Limits, target: []const u8) u32 {
    if (lim.upload_max_bytes == 0) return 0;
    if (std.mem.eql(u8, target, "/chat/attach") or std.mem.eql(u8, target, "/chat/dictate")) return lim.upload_max_bytes;
    // A full profile (40 lines of 300 bytes, percent-encoded), or a mark with its question and the start of an answer.
    if (std.mem.eql(u8, target, "/settings") or std.mem.eql(u8, target, "/feedback")) return 48 * 1024;
    // A source of a project: a passage and a note, percent-encoded.
    if (std.mem.eql(u8, target, "/projects")) return 192 * 1024;
    // A poster or a chart added to a project.
    if (std.mem.eql(u8, target, "/projects/file")) return dk.projects.max_file_upload + 64 * 1024;
    if (std.mem.eql(u8, target, "/templates")) return dk.templatestore.max_bytes + 64 * 1024;
    // A draft to make a table of authorities from, and the table sent back to be made.
    if (std.mem.eql(u8, target, "/authorities")) return lim.upload_max_bytes;
    // A chart moved about and brought back.
    if (std.mem.eql(u8, target, "/projects/chart")) return lim.upload_max_bytes;
    return 0;
}

const large_body_bytes = 2 * 1024 * 1024;
const max_large_bodies = 8;
var large_bodies: std.atomic.Value(u32) = .init(0);
/// Fewer still of the very large, so that they cannot fill the memory.
const huge_body_bytes = 16 * 1024 * 1024;
const max_huge_bodies = 2;
var huge_bodies: std.atomic.Value(u32) = .init(0);

test "only the few forms of someone signed in may be large" {
    const lim: Limits = .{ .upload_max_bytes = 1 << 20 };
    try std.testing.expectEqual(@as(u32, 48 * 1024), signedBodyBytes(lim, "/settings"));
    try std.testing.expectEqual(@as(u32, 1 << 20), signedBodyBytes(lim, "/chat/attach"));
    try std.testing.expectEqual(@as(u32, 0), signedBodyBytes(lim, "/login"));
    try std.testing.expectEqual(@as(u32, 0), signedBodyBytes(.{}, "/feedback"));
}

/// The public search interface, with an optional regular-expression service
/// and an optional access log.
pub fn servePublic(gpa: Allocator, io: Io, listener: *net.Server, searcher: dk.search.Searcher, services: handler.Services, access_log: ?*AccessLog, limits: Limits, stats: *Stats, control: *Control) ServeError!void {
    var app: PublicApp = .{ .searcher = searcher, .services = services };
    const d: Dispatcher = .{ .ptr = &app, .handle = PublicApp.handle, .label = PublicApp.label };
    return serveWith(gpa, io, listener, d, access_log, limits, stats, control);
}

/// Like `serve`, for any application behind a `Dispatcher`, with an optional
/// access log.
pub fn serveWith(gpa: Allocator, io: Io, listener: *net.Server, dispatcher: Dispatcher, access_log: ?*AccessLog, limits: Limits, stats: *Stats, control: *Control) ServeError!void {
    const slots = try gpa.alloc(Slot, limits.max_connections);
    defer gpa.free(slots);
    @memset(slots, .{});

    var state: State = .{ .gpa = gpa, .io = io, .dispatcher = dispatcher, .access_log = access_log, .limits = limits, .stats = stats, .listener = listener, .control = control, .slots = slots };

    var group: Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, sweep, .{&state}) catch return error.ConcurrencyUnavailable;

    while (true) {
        const stream = listener.accept(io) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            // The sweeper shut the listener down: a stop was requested.
            error.SocketNotListening => break,
            // Transient trouble (descriptor limits, aborted connections):
            // back off briefly instead of spinning.
            else => {
                try io.sleep(.fromMilliseconds(50), .awake);
                continue;
            },
        };
        _ = stats.accepted.fetchAdd(1, .monotonic);
        const slot = state.acquire(stream) orelse {
            _ = stats.refused_busy.fetchAdd(1, .monotonic);
            stream.close(io);
            continue;
        };
        group.concurrent(io, connection, .{ &state, slot, stream }) catch {
            state.release(slot);
            stream.close(io);
        };
    }

    // Drain: idle connections are dropped by the sweeper; give requests that
    // are already being handled a bounded time to finish.
    state.draining.store(true, .release);
    const give_up = state.nowNs() + @as(i96, limits.shutdown_grace_ms) * std.time.ns_per_ms;
    while (state.activeCount() > 0 and state.nowNs() < give_up) {
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

/// Background duties, every 50 ms: notice a stop request, drop idle
/// connections while draining, and cut off connections past their deadline.
fn sweep(state: *State) Io.Cancelable!void {
    var listener_closed = false;
    while (true) {
        try state.io.sleep(.fromMilliseconds(50), .awake);
        if (!listener_closed and state.control.stop.load(.acquire)) {
            listener_closed = true;
            // Wakes the blocked accept(); see Server.AcceptError.SocketNotListening.
            const as_stream: net.Stream = .{ .socket = state.listener.socket };
            as_stream.shutdown(state.io, .both) catch {};
        }
        const draining = state.draining.load(.acquire);
        const now = state.nowNs();
        state.mutex.lockUncancelable(state.io);
        defer state.mutex.unlock(state.io);
        for (state.slots) |*s| {
            if (draining and s.used and !s.busy) {
                s.stream.shutdown(state.io, .both) catch {};
                continue;
            }
            const d = s.deadline_ns orelse continue;
            if (!s.used or now < d) continue;
            s.deadline_ns = null;
            // Count before cutting the connection, so anyone who sees the
            // connection end can already see the counter.
            _ = state.stats.timed_out.fetchAdd(1, .release);
            s.stream.shutdown(state.io, .both) catch {};
        }
    }
}

fn connection(state: *State, slot: usize, stream: net.Stream) Io.Cancelable!void {
    defer {
        state.release(slot);
        stream.close(state.io);
    }
    const io = state.io;
    const lim = state.limits;

    const rbuf = state.gpa.alloc(u8, lim.max_header_bytes) catch return;
    defer state.gpa.free(rbuf);
    var wbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, rbuf);
    var writer = stream.writer(io, &wbuf);
    var srv = http.Server.init(&reader.interface, &writer.interface);

    const peer = stream.socket.address;
    var served: u32 = 0;
    while (served < lim.max_requests_per_connection) {
        state.setDeadline(slot, lim.request_head_timeout_ms);
        var req = srv.receiveHead() catch |e| {
            switch (e) {
                error.HttpHeadersOversize => {
                    refuse(&writer.interface, "431 Request Header Fields Too Large");
                    linger(state, slot, stream, &reader.interface);
                },
                error.HttpHeadersInvalid => {
                    refuse(&writer.interface, "400 Bad Request");
                    linger(state, slot, stream, &reader.interface);
                },
                else => {}, // client went away, or the deadline fired
            }
            return;
        };
        served += 1;
        _ = state.stats.requests.fetchAdd(1, .monotonic);
        state.setBusy(slot, true);
        defer state.setBusy(slot, false);
        state.setDeadline(slot, lim.write_timeout_ms);
        const started = state.nowNs();

        var arena = std.heap.ArenaAllocator.init(state.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        // Chunked bodies, `Expect: 100-continue`, and bodies larger than this
        // listener allows are refused unread; the public listener allows none.
        const clen = req.head.content_length orelse 0;
        var most = lim.max_body_bytes;
        if (req.head.method == .POST) {
            var sent = req.iterateHeaders();
            while (sent.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "cookie")) {
                most = @max(most, signedBodyBytes(lim, req.head.target));
            };
            if (std.mem.startsWith(u8, req.head.target, "/draft-server?")) most = @max(most, lim.draft_max_bytes);
            // Collabora sends the whole file it saves; the token in the address is what the handler checks.
            if (std.mem.startsWith(u8, req.head.target, "/wopi/drafts/")) most = @max(most, lim.wopi_max_bytes);
        }
        const too_big = clen > most or req.head.transfer_encoding != .none or req.head.expect != null;
        if (too_big) {
            req.respond("request body not accepted\n", .{
                .status = if (lim.max_body_bytes == 0) .bad_request else .payload_too_large,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            }) catch {};
            linger(state, slot, stream, &reader.interface);
            return;
        }

        // A large body is read before the handler knows who sent it: only a few are held at once.
        const large = clen > large_body_bytes;
        if (large and large_bodies.fetchAdd(1, .acquire) >= max_large_bodies) {
            _ = large_bodies.fetchSub(1, .release);
            req.respond("busy; try again shortly\n", .{ .status = .service_unavailable, .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }} }) catch {};
            linger(state, slot, stream, &reader.interface);
            return;
        }
        defer if (large) {
            _ = large_bodies.fetchSub(1, .release);
        };
        const huge = clen > huge_body_bytes;
        if (huge and huge_bodies.fetchAdd(1, .acquire) >= max_huge_bodies) {
            _ = huge_bodies.fetchSub(1, .release);
            req.respond("busy; try again shortly\n", .{ .status = .service_unavailable, .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }} }) catch {};
            linger(state, slot, stream, &reader.interface);
            return;
        }
        defer if (huge) {
            _ = huge_bodies.fetchSub(1, .release);
        };

        // Copy what the dispatcher needs before reading the body, which
        // invalidates the head's strings.
        var dreq: Request = .{ .method = req.head.method, .target = a.dupe(u8, req.head.target) catch return };
        var hdrs = req.iterateHeaders();
        dreq.client = tries.keyOf(peer);
        var sig_node: ?[]const u8 = null;
        var fetch_site = false;
        var referer: []const u8 = "";
        var sig_time: ?[]const u8 = null;
        var sig_nonce: ?[]const u8 = null;
        var sig_sig: ?[]const u8 = null;
        var range: ?[]const u8 = null;
        while (hdrs.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "range") and h.value.len <= 100) {
                range = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                dreq.authorization = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site")) {
                fetch_site = true;
                dreq.cross_site = std.ascii.eqlIgnoreCase(h.value, "cross-site");
            } else if (std.ascii.eqlIgnoreCase(h.name, "referer") and h.value.len <= 2000) {
                referer = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "x-forwarded-for") and tries.isLoopback(peer)) {
                // A proxy on this machine names who it speaks for; the last entry is the one it added itself.
                const last = std.mem.trim(u8, h.value[if (std.mem.lastIndexOfScalar(u8, h.value, ',')) |at| at + 1 else 0..], " ");
                if (net.IpAddress.parse(last, 0)) |named| {
                    dreq.client = tries.keyOf(named);
                } else |_| {}
            } else if (std.ascii.eqlIgnoreCase(h.name, "cookie")) {
                dreq.cookie = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type") and h.value.len <= 200) {
                dreq.content_type = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "accept-language") and h.value.len <= 400) {
                dreq.accept_language = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "host") and h.value.len <= 300) {
                dreq.host = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "dk-node") and h.value.len <= 64) {
                sig_node = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "dk-time") and h.value.len <= 24) {
                sig_time = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "dk-nonce") and h.value.len <= 40) {
                sig_nonce = a.dupe(u8, h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "dk-sig") and h.value.len <= 120) {
                sig_sig = a.dupe(u8, h.value) catch return;
            }
        }
        // Older browsers send no Sec-Fetch-Site. Our own pages name themselves in Referer (`same-origin`), so a
        // request without that is taken to come from elsewhere: it is answered, but asks and saves nothing by itself.
        if (!fetch_site) dreq.cross_site = !sameHost(referer, dreq.host);
        // A request is "signed" when it has all four; a bare nonce asks only for a signed answer.
        if (sig_node != null and sig_time != null and sig_nonce != null and sig_sig != null) dreq.signed = .{ .node = sig_node.?, .time = sig_time.?, .nonce = sig_nonce.?, .sig = sig_sig.? };
        dreq.nonce_only = if (dreq.signed == null) sig_nonce else null;
        if (clen > 0) {
            var bbuf: [512]u8 = undefined;
            const br = req.readerExpectNone(&bbuf);
            dreq.body = br.readAlloc(a, @intCast(clen)) catch return;
        }

        // No deadline while the answer is being made: the sweeper would cut off a slow one (a model writing an answer
        // takes longer than the time allowed for sending). The work has time limits of its own.
        state.clearDeadline(slot);
        const resp = state.dispatcher.handle(state.dispatcher.ptr, a, dreq);
        state.setDeadline(slot, lim.write_timeout_ms);
        const headers = a.alloc(http.Header, resp.headers.len + 1) catch return;
        headers[0] = .{ .name = "content-type", .value = resp.content_type };
        @memcpy(headers[1..], resp.headers);

        const keep = req.head.keep_alive and served < lim.max_requests_per_connection and
            !state.draining.load(.acquire);
        var options: http.Server.Request.RespondOptions = .{ .status = resp.status, .keep_alive = keep, .extra_headers = headers };
        if (resp.file) |f| {
            defer f.file.close(f.io);
            var from: u64 = 0;
            var len: u64 = f.size;
            if (resp.status == .ok) {
                var more: std.ArrayList(http.Header) = .empty;
                more.appendSlice(a, headers) catch return;
                more.append(a, .{ .name = "accept-ranges", .value = "bytes" }) catch return;
                switch (byteRange(range, f.size)) {
                    .whole => {},
                    .part => |p| {
                        from = p.from;
                        len = p.len;
                        options.status = .partial_content;
                        more.append(a, .{ .name = "content-range", .value = std.fmt.allocPrint(a, "bytes {d}-{d}/{d}", .{ p.from, p.from + p.len - 1, f.size }) catch return }) catch return;
                    },
                    .outside => {
                        len = 0;
                        options.status = .range_not_satisfiable;
                        more.append(a, .{ .name = "content-range", .value = std.fmt.allocPrint(a, "bytes */{d}", .{f.size}) catch return }) catch return;
                    },
                }
                options.extra_headers = more.items;
            }
            sendFile(&req, f, from, len, options) catch return;
        } else if (resp.live) |live| {
            sendLive(state, slot, &req, live, options) catch return;
        } else req.respond(resp.body, options) catch return;
        const elapsed_ms: u64 = @intCast(@divFloor(@max(state.nowNs() - started, 0), std.time.ns_per_ms));
        state.stats.record(@backingInt(resp.status), elapsed_ms);
        if (state.access_log) |log| {
            const body_len: u64 = if (req.head.method == .HEAD) 0 else if (resp.file) |f| f.size else resp.body.len;
            log.record(@tagName(dreq.method), state.dispatcher.label(dreq.target), @backingInt(resp.status), elapsed_ms, body_len);
        }
        if (!keep) return;
    }
}

const ByteRange = union(enum) { whole, part: struct { from: u64, len: u64 }, outside };

/// What a `Range` header asks of a file of `size` bytes. One range only; anything not understood is the whole file.
fn byteRange(header: ?[]const u8, size: u64) ByteRange {
    const value = header orelse return .whole;
    if (!std.mem.startsWith(u8, value, "bytes=") or std.mem.indexOfScalar(u8, value, ',') != null) return .whole;
    const spec = std.mem.trim(u8, value["bytes=".len..], " ");
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return .whole;
    const last: ?u64 = if (dash + 1 == spec.len) null else std.fmt.parseInt(u64, spec[dash + 1 ..], 10) catch return .whole;
    if (dash == 0) {
        // `-n`: the last n bytes.
        const n = @min(last orelse return .whole, size);
        return if (n == 0) .outside else .{ .part = .{ .from = size - n, .len = n } };
    }
    const from = std.fmt.parseInt(u64, spec[0..dash], 10) catch return .whole;
    if (from >= size) return .outside;
    const to = @min(last orelse size - 1, size - 1);
    if (to < from) return .whole;
    return .{ .part = .{ .from = from, .len = to - from + 1 } };
}

/// Sends `f` as it is read. A file that has become shorter since its size was taken ends the connection.
fn sendFile(req: *http.Server.Request, f: handler.FileBody, from: u64, len: u64, options: http.Server.Request.RespondOptions) !void {
    var buf: [4096]u8 = undefined;
    var body = try req.respondStreaming(&buf, .{ .content_length = len, .respond_options = options });
    var chunk: [64 * 1024]u8 = undefined;
    var at: u64 = from;
    const end = from + len;
    // A HEAD has the headers alone; `end` would insist that the whole length had been written.
    if (req.head.method == .HEAD) return body.flush();
    while (at < end) {
        var into = [_][]u8{chunk[0..@intCast(@min(chunk.len, end - at))]};
        const n = try f.file.readPositional(f.io, &into, at);
        if (n == 0) return error.Truncated;
        try body.writer.writeAll(chunk[0..n]);
        at += n;
    }
    try body.end();
}

/// Sends a response that is made while it is sent. The write deadline covers each piece, not the time between them.
fn sendLive(state: *State, slot: usize, req: *http.Server.Request, live: handler.Live, options: http.Server.Request.RespondOptions) !void {
    var opts = options;
    // HTTP/1.0 (some proxies) has no chunks: the end of the connection ends the body.
    if (req.head.version == .@"HTTP/1.0") {
        opts.transfer_encoding = .none;
        opts.keep_alive = false;
    }
    var buf: [2048]u8 = undefined;
    var body = try req.respondStreaming(&buf, .{ .respond_options = opts });
    try body.flush();
    if (req.head.method == .HEAD) return;
    const Out = struct {
        state: *State,
        slot: usize,
        body: *http.BodyWriter,
        gone: bool = false,

        fn send(ctx: *anyopaque, bytes: []const u8) error{Gone}!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.gone) return error.Gone;
            self.state.setDeadline(self.slot, self.state.limits.write_timeout_ms);
            defer self.state.clearDeadline(self.slot);
            self.write(bytes) catch {
                self.gone = true;
                return error.Gone;
            };
        }

        fn write(self: *@This(), bytes: []const u8) !void {
            try self.body.writer.writeAll(bytes);
            try self.body.writer.flush();
            try self.body.flush();
        }
    };
    var out: Out = .{ .state = state, .slot = slot, .body = &body };
    state.clearDeadline(slot);
    live.run(live.ctx, .{ .ctx = &out, .send = Out.send });
    state.setDeadline(slot, state.limits.write_timeout_ms);
    if (out.gone) return error.Gone;
    try body.end();
}

/// Closes politely after an early refusal. If the client still has request
/// bytes in flight, closing at once makes the kernel send a reset, which can
/// destroy our response before the client reads it. So: finish sending, then
/// discard a bounded amount of what the client is still sending, for a
/// bounded time (the sweeper enforces the deadline).
fn linger(state: *State, slot: usize, stream: net.Stream, r: *Io.Reader) void {
    stream.shutdown(state.io, .send) catch return;
    state.setDeadline(slot, 1000);
    _ = r.discard(.limited(64 * 1024)) catch {};
}

/// Minimal error reply for requests that never parsed into a `Request`.
fn refuse(w: *Io.Writer, status_line: []const u8) void {
    w.print("HTTP/1.1 {s}\r\ncontent-length: 0\r\nconnection: close\r\nx-content-type-options: nosniff\r\n\r\n", .{status_line}) catch return;
    w.flush() catch {};
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const FixedSearch = struct {
    fn search(_: *anyopaque, _: Allocator, _: dk.search.Query) dk.search.Error!dk.search.Page {
        return .{ .hits = &.{}, .has_more = false };
    }
    var dummy: u8 = 0;
    fn searcher() dk.search.Searcher {
        return .{ .ptr = &dummy, .vtable = &.{ .search = search } };
    }
};

/// A searcher that takes a while, to keep a request in flight.
const SlowSearch = struct {
    fn search(_: *anyopaque, _: Allocator, _: dk.search.Query) dk.search.Error!dk.search.Page {
        testing.io.sleep(.fromMilliseconds(400), .awake) catch {};
        return .{ .hits = &.{}, .has_more = false };
    }
    var dummy: u8 = 0;
    fn searcher() dk.search.Searcher {
        return .{ .ptr = &dummy, .vtable = &.{ .search = search } };
    }
};

const Harness = struct {
    listener: net.Server,
    stats: Stats = .{},
    control: Control = .{},
    future: Io.Future(ServeError!void),
    port: u16,

    fn start(h: *Harness, limits: Limits) !void {
        return h.startWith(FixedSearch.searcher(), limits);
    }

    fn startWith(h: *Harness, searcher: dk.search.Searcher, limits: Limits) !void {
        h.listener = try listen(testing.io, try net.IpAddress.parseIp4("127.0.0.1", 0));
        h.stats = .{};
        h.control = .{};
        h.port = h.listener.socket.address.getPort();
        h.future = try testing.io.concurrent(serve, .{ testing.allocator, testing.io, &h.listener, searcher, limits, &h.stats, &h.control });
    }

    fn startDispatch(h: *Harness, d: Dispatcher, log: ?*AccessLog, limits: Limits) !void {
        h.listener = try listen(testing.io, try net.IpAddress.parseIp4("127.0.0.1", 0));
        h.stats = .{};
        h.control = .{};
        h.port = h.listener.socket.address.getPort();
        h.future = try testing.io.concurrent(serveWith, .{ testing.allocator, testing.io, &h.listener, d, log, limits, &h.stats, &h.control });
    }

    fn stop(h: *Harness) void {
        _ = h.future.cancel(testing.io) catch {};
        h.listener.deinit(testing.io);
    }

    fn connect(h: *Harness) !net.Stream {
        const addr = try net.IpAddress.parseIp4("127.0.0.1", h.port);
        return addr.connect(testing.io, .{ .mode = .stream });
    }

    /// Sends `bytes`, then reads until the server closes. Caller frees.
    fn exchange(h: *Harness, bytes: []const u8) ![]u8 {
        const s = try h.connect();
        defer s.close(testing.io);
        var wbuf: [256]u8 = undefined;
        var w = s.writer(testing.io, &wbuf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
        var rbuf: [1024]u8 = undefined;
        var r = s.reader(testing.io, &rbuf);
        return r.interface.allocRemaining(testing.allocator, .limited(1 << 20)) catch |e| switch (e) {
            error.ReadFailed => try testing.allocator.dupe(u8, ""),
            else => |x| return x,
        };
    }
};

test "serves a request over a real socket with security headers" {
    var h: Harness = undefined;
    try h.start(.{});
    defer h.stop();

    const out = try h.exchange("GET /api/v1/health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.indexOf(u8, out, "x-content-type-options: nosniff") != null);
    try testing.expect(std.mem.indexOf(u8, out, "content-type: application/json") != null);
    try testing.expect(std.mem.endsWith(u8, out, "{\"status\":\"ok\"}\n"));
}

test "HEAD sends headers but no body" {
    var h: Harness = undefined;
    try h.start(.{});
    defer h.stop();
    const out = try h.exchange("HEAD /api/v1/health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.indexOf(u8, out, "{\"status\"") == null);
}

test "malformed and oversized requests are refused, not crashed on" {
    var h: Harness = undefined;
    try h.start(.{ .max_header_bytes = 512 });
    defer h.stop();

    const pad: [2000]u8 = @splat('a');
    const big = try std.fmt.allocPrint(testing.allocator, "GET / HTTP/1.1\r\nHost: x\r\nX-Pad: {s}\r\n\r\n", .{&pad});
    defer testing.allocator.free(big);
    const over = try h.exchange(big);
    defer testing.allocator.free(over);
    try testing.expect(std.mem.startsWith(u8, over, "HTTP/1.1 431"));

    const bad = try h.exchange("NONSENSE\r\n\r\n");
    defer testing.allocator.free(bad);
    try testing.expect(std.mem.startsWith(u8, bad, "HTTP/1.1 400"));

    const nl = try h.exchange("GET /a\x00b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(nl);
    try testing.expect(nl.len == 0 or std.mem.startsWith(u8, nl, "HTTP/1.1 400"));

    // The server is still healthy afterwards.
    const ok = try h.exchange("GET /api/v1/health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
}

test "request bodies are refused and the connection closed" {
    var h: Harness = undefined;
    try h.start(.{});
    defer h.stop();
    const out = try h.exchange("POST /api/v1/search HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 400"));
}

test "keep-alive serves several requests on one connection, capped" {
    var h: Harness = undefined;
    try h.start(.{ .max_requests_per_connection = 2 });
    defer h.stop();

    const out = try h.exchange(
        "GET /api/v1/health HTTP/1.1\r\nHost: x\r\n\r\n" ++
            "GET /api/v1/health HTTP/1.1\r\nHost: x\r\n\r\n" ++
            "GET /api/v1/health HTTP/1.1\r\nHost: x\r\n\r\n",
    );
    defer testing.allocator.free(out);
    // Exactly two responses; the connection closes after the cap.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "HTTP/1.1 200 OK"));
}

test "a client that stalls mid-request is cut off by the deadline" {
    var h: Harness = undefined;
    try h.start(.{ .request_head_timeout_ms = 300 });
    defer h.stop();

    const s = try h.connect();
    defer s.close(testing.io);
    var wbuf: [64]u8 = undefined;
    var w = s.writer(testing.io, &wbuf);
    try w.interface.writeAll("GET /api/v1/health HTTP/1.1\r\nHost: x\r\n"); // never finishes the head
    try w.interface.flush();

    // Trickling one byte at a time must not extend the deadline.
    for (0..40) |_| {
        try testing.io.sleep(.fromMilliseconds(50), .awake);
        w.interface.writeAll("X") catch break;
        w.interface.flush() catch break;
        if (h.stats.timed_out.load(.monotonic) > 0) break;
    }
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expect(h.stats.timed_out.load(.monotonic) >= 1);

    var rbuf: [64]u8 = undefined;
    var r = s.reader(testing.io, &rbuf);
    const got = r.interface.allocRemaining(testing.allocator, .limited(1024)) catch try testing.allocator.dupe(u8, "");
    defer testing.allocator.free(got);
    try testing.expect(!std.mem.startsWith(u8, got, "HTTP/1.1 200"));
}

test "an answer that takes longer to make than to send is not cut off" {
    var h: Harness = undefined;
    try h.startWith(SlowSearch.searcher(), .{ .write_timeout_ms = 100 });
    defer h.stop();
    const out = try h.exchange("GET /api/v1/search?q=x HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK\r\n"));
}

test "idle keep-alive connections are closed after the timeout" {
    var h: Harness = undefined;
    try h.start(.{ .request_head_timeout_ms = 250 });
    defer h.stop();

    const s = try h.connect();
    defer s.close(testing.io);
    var wbuf: [128]u8 = undefined;
    var w = s.writer(testing.io, &wbuf);
    try w.interface.writeAll("GET /api/v1/health HTTP/1.1\r\nHost: x\r\n\r\n");
    try w.interface.flush();

    var rbuf: [1024]u8 = undefined;
    var r = s.reader(testing.io, &rbuf);
    // First response arrives; then the server should close after ~250 ms of idleness.
    const got = r.interface.allocRemaining(testing.allocator, .limited(1 << 16)) catch try testing.allocator.dupe(u8, "");
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK"));
    var waited: u32 = 0;
    while (h.stats.timed_out.load(.acquire) < 1 and waited < 200) : (waited += 1) try testing.io.sleep(.fromMilliseconds(10), .awake);
    try testing.expect(h.stats.timed_out.load(.acquire) >= 1);
}

test "connections beyond max_connections are refused immediately" {
    var h: Harness = undefined;
    try h.start(.{ .max_connections = 1, .request_head_timeout_ms = 5000 });
    defer h.stop();

    const hold = try h.connect(); // occupies the only slot; sends nothing
    defer hold.close(testing.io);
    // Let the server accept it before the second client arrives.
    for (0..100) |_| {
        if (h.stats.accepted.load(.monotonic) >= 1) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    const out = try h.exchange("GET /api/v1/health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 0), out.len);
    try testing.expect(h.stats.refused_busy.load(.monotonic) >= 1);
}

test "graceful stop: serve returns normally and the port stops answering" {
    var h: Harness = undefined;
    try h.start(.{});
    const ok = try h.exchange("GET /api/v1/health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    testing.allocator.free(ok);

    h.control.requestStop();
    // Returns on its own (no cancellation) within a short time.
    const r = h.future.await(testing.io);
    try r;
    h.listener.deinit(testing.io);
}

test "graceful stop drops idle keep-alive connections at once" {
    var h: Harness = undefined;
    try h.start(.{ .request_head_timeout_ms = 60_000, .shutdown_grace_ms = 5000 });

    const s = try h.connect(); // idle: sends nothing
    defer s.close(testing.io);
    for (0..100) |_| {
        if (h.stats.accepted.load(.monotonic) >= 1) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    const t0 = Io.Clock.awake.now(testing.io).nanoseconds;
    h.control.requestStop();
    try h.future.await(testing.io);
    const took_ms = @divFloor(Io.Clock.awake.now(testing.io).nanoseconds - t0, std.time.ns_per_ms);
    h.listener.deinit(testing.io);
    // Far below both the 60 s idle timeout and the 5 s grace period.
    try testing.expect(took_ms < 2000);
    try testing.expectEqual(@as(u64, 0), h.stats.timed_out.load(.monotonic));
}

test "graceful stop lets a request already in flight finish" {
    var h: Harness = undefined;
    try h.startWith(SlowSearch.searcher(), .{ .shutdown_grace_ms = 5000 });

    const s = try h.connect();
    defer s.close(testing.io);
    var wbuf: [256]u8 = undefined;
    var w = s.writer(testing.io, &wbuf);
    try w.interface.writeAll("GET /api/v1/search?q=x HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    try w.interface.flush();

    // Wait until the server has the request and is inside the slow search.
    for (0..200) |_| {
        if (h.stats.requests.load(.monotonic) >= 1) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(h.stats.requests.load(.monotonic) >= 1);
    h.control.requestStop();

    var rbuf: [1024]u8 = undefined;
    var r = s.reader(testing.io, &rbuf);
    const got = try r.interface.allocRemaining(testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 OK"));
    try testing.expect(std.mem.indexOf(u8, got, "\"hits\":[]") != null);

    try h.future.await(testing.io);
    h.listener.deinit(testing.io);
}

/// A dispatcher that reports what it was given.
const EchoApp = struct {
    fn handle(_: *anyopaque, arena: Allocator, req: Request) handler.Response {
        const text = std.fmt.allocPrint(arena, "method={s} target={s} auth={s} cookie={s} body={s}", .{
            @tagName(req.method), req.target, req.authorization orelse "-", req.cookie orelse "-", req.body,
        }) catch return handler.plain(.service_unavailable, "oom");
        return handler.plain(.ok, text);
    }
    fn label(target: []const u8) []const u8 {
        return if (std.mem.startsWith(u8, target, "/echo")) "/echo" else "other";
    }
    var dummy: u8 = 0;
    fn dispatcher() Dispatcher {
        return .{ .ptr = &dummy, .handle = handle, .label = label };
    }
};

test "a file is sent from the disk, and a HEAD gets its length alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data: []const u8 = &@as([200 * 1024]u8, @splat('x'));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.bin", .data = data });
    const FileApp = struct {
        dir: std.Io.Dir,
        fn handle(ptr: *anyopaque, _: Allocator, _: Request) handler.Response {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const file = self.dir.openFile(testing.io, "big.bin", .{}) catch return handler.plain(.not_found, "gone");
            return .{ .status = .ok, .content_type = "application/octet-stream", .body = "", .file = .{ .io = testing.io, .file = file, .size = 200 * 1024 } };
        }
    };
    var app: FileApp = .{ .dir = tmp.dir };
    var h: Harness = undefined;
    try h.startDispatch(.{ .ptr = &app, .handle = FileApp.handle, .label = EchoApp.label }, null, .{});
    defer h.stop();
    const got = try h.exchange("GET /f HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "content-length: 204800\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, got, data));
    const head = try h.exchange("HEAD /f HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(head);
    try testing.expect(std.mem.indexOf(u8, head, "content-length: 204800\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));
}

test "a live response arrives in chunks, each as it is made" {
    const LiveApp = struct {
        fn handle(_: *anyopaque, _: Allocator, _: Request) handler.Response {
            return .{ .status = .ok, .content_type = "text/plain", .body = "", .live = .{ .ctx = &EchoApp.dummy, .run = run } };
        }
        fn run(_: *anyopaque, out: handler.LiveOut) void {
            out.send(out.ctx, "first\n") catch return;
            out.send(out.ctx, "second\n") catch return;
        }
    };
    var h: Harness = undefined;
    try h.startDispatch(.{ .ptr = &EchoApp.dummy, .handle = LiveApp.handle, .label = EchoApp.label }, null, .{});
    defer h.stop();
    const got = try h.exchange("GET /l HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "transfer-encoding: chunked") != null);
    for ([_][]const u8{ "first\n", "second\n", "0\r\n\r\n" }) |want| try testing.expect(std.mem.indexOf(u8, got, want) != null);
    // HTTP/1.0 has no chunks: the body ends with the connection.
    const old = try h.exchange("GET /l HTTP/1.0\r\nHost: x\r\n\r\n");
    defer testing.allocator.free(old);
    try testing.expect(std.mem.endsWith(u8, old, "\r\n\r\nfirst\nsecond\n"));
}

test "a dispatcher sees the method, target, credentials headers and a small body" {
    var h: Harness = undefined;
    try h.startDispatch(EchoApp.dispatcher(), null, .{ .max_body_bytes = 64 });
    defer h.stop();
    const out = try h.exchange("POST /echo?x=1 HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer abc\r\nCookie: a=b\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK"));
    try testing.expect(std.mem.indexOf(u8, out, "method=POST target=/echo?x=1 auth=Bearer abc cookie=a=b body=hello") != null);
}

test "bodies over the limit, chunked bodies and Expect are refused unread" {
    var h: Harness = undefined;
    try h.startDispatch(EchoApp.dispatcher(), null, .{ .max_body_bytes = 8 });
    defer h.stop();
    const big = try h.exchange("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\nConnection: close\r\n\r\n123456789");
    defer testing.allocator.free(big);
    try testing.expect(std.mem.startsWith(u8, big, "HTTP/1.1 413"));
    const chunked = try h.exchange("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n1\r\nx\r\n0\r\n\r\n");
    defer testing.allocator.free(chunked);
    try testing.expect(std.mem.startsWith(u8, chunked, "HTTP/1.1 413"));
    const expect = try h.exchange("POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi");
    defer testing.allocator.free(expect);
    // The standard library may announce "100 Continue" before the refusal; the
    // final status is what matters, and the body is never read.
    try testing.expect(std.mem.indexOf(u8, expect, "HTTP/1.1 413") != null);
    // Within the limit still works on the same listener.
    const ok = try h.exchange("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 8\r\nConnection: close\r\n\r\n12345678");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
}

test "counters by status class and latency, and an access log that leaves out everything private" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [200]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/access.log", .{tmp.sub_path});
    var log = try AccessLog.open(testing.io, path);
    defer log.close();

    var h: Harness = undefined;
    try h.startDispatch(.{ .ptr = &PublicApp.dummy_for_tests, .handle = PublicApp.handleForTests, .label = PublicApp.label }, &log, .{});
    defer h.stop();

    const ok = try h.exchange("GET /api/v1/health?token=SECRETQUERY HTTP/1.1\r\nHost: x\r\nCookie: dks_session=SECRETCOOKIE\r\nAuthorization: Bearer SECRETBEARER\r\nUser-Agent: SECRETAGENT\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    const missing = try h.exchange("GET /nowhere/SECRETPATH HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(missing);
    try testing.expect(std.mem.startsWith(u8, missing, "HTTP/1.1 404"));

    // The server records after responding: give it a moment.
    var waited: u32 = 0;
    while (h.stats.by_class[4].load(.acquire) < 1 and waited < 200) : (waited += 1) try testing.io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(u64, 1), h.stats.by_class[2].load(.acquire));
    try testing.expectEqual(@as(u64, 1), h.stats.by_class[4].load(.acquire));
    var total_latency: u64 = 0;
    for (&h.stats.latency) |*l| total_latency += l.load(.acquire);
    try testing.expectEqual(@as(u64, 2), total_latency);

    const text = try tmp.dir.readFileAlloc(testing.io, "access.log", testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "GET /api/v1/health 200 ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "GET other 404 ") != null);
    for ([_][]const u8{ "SECRET", "127.0.0.1", "token", "dks_session", "Bearer", "x=" }) |forbidden| {
        try testing.expect(std.mem.indexOf(u8, text, forbidden) == null);
    }
}

test "a port that already has a listener is refused, a free one is not" {
    var first = try listen(testing.io, try net.IpAddress.parse("127.0.0.1", 0));
    defer first.deinit(testing.io);
    const port = first.socket.address.getPort();
    try testing.expectError(error.AddressInUse, listen(testing.io, try net.IpAddress.parse("127.0.0.1", port)));
    var other = try listen(testing.io, try net.IpAddress.parse("127.0.0.1", 0));
    other.deinit(testing.io);
}

test "the public listener accepts the small PIN form body, and the handler answers it (not 'request body not accepted')" {
    const post = "POST /unlock HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 8\r\nConnection: close\r\n\r\npin=3239";
    const d: Dispatcher = .{ .ptr = &PublicApp.dummy_for_tests, .handle = PublicApp.handleForTests, .label = PublicApp.label };
    var closed: Harness = undefined;
    try closed.startDispatch(d, null, .{});
    defer closed.stop();
    const refused = try closed.exchange(post);
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "request body not accepted") != null);
    var open: Harness = undefined;
    try open.startDispatch(d, null, .{ .max_body_bytes = public_form_body_bytes });
    defer open.stop();
    const got = try open.exchange(post);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "request body not accepted") == null);
    // Bigger than the form needs: still refused.
    const big = try open.exchange("POST /unlock HTTP/1.1\r\nHost: x\r\nContent-Length: 2000\r\nConnection: close\r\n\r\n");
    defer testing.allocator.free(big);
    try testing.expect(std.mem.startsWith(u8, big, "HTTP/1.1 413"));
}

test "a range header picks a part of a file" {
    const t = std.testing;
    try t.expectEqual(ByteRange{ .part = .{ .from = 0, .len = 100 } }, byteRange("bytes=0-99", 1000));
    try t.expectEqual(ByteRange{ .part = .{ .from = 900, .len = 100 } }, byteRange("bytes=900-", 1000));
    try t.expectEqual(ByteRange{ .part = .{ .from = 990, .len = 10 } }, byteRange("bytes=-10", 1000));
    try t.expectEqual(ByteRange{ .part = .{ .from = 500, .len = 500 } }, byteRange("bytes=500-99999", 1000));
    try t.expectEqual(ByteRange.outside, byteRange("bytes=1000-", 1000));
    try t.expectEqual(ByteRange.outside, byteRange("bytes=0-", 0));
    for ([_]?[]const u8{ null, "bytes=1-2,4-5", "items=0-1", "bytes=a-", "bytes=9-3" }) |v| try t.expectEqual(ByteRange.whole, byteRange(v, 1000));
}

test "a draft's save is read without a cookie, on its own path only" {
    var h: Harness = undefined;
    try h.startDispatch(EchoApp.dispatcher(), null, .{ .max_body_bytes = 8, .draft_max_bytes = 64 });
    defer h.stop();
    const saved = try h.exchange("POST /draft-server?t=a HTTP/1.1\r\nHost: x\r\nContent-Length: 20\r\nConnection: close\r\n\r\n12345678901234567890");
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.indexOf(u8, saved, "413") == null);
    const other = try h.exchange("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 20\r\nConnection: close\r\n\r\n12345678901234567890");
    defer testing.allocator.free(other);
    try testing.expect(std.mem.startsWith(u8, other, "HTTP/1.1 413"));
}
