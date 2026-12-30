//! Accounts for people other than the owner (docs/decisions/0100). The administrator makes them; each has a password,
//! the sources it may see, and limits on saved chats. They are kept in `users.json` in the data directory, readable by
//! the server's user alone, with only an Argon2 hash of each password. The file is read for every request that needs
//! it, so a change on the Users page applies at once.
//!
//! The sign-in is a cookie with the name, an expiry and an HMAC of both keyed by the password hash, so nothing is held
//! on the server, and changing the password, disabling or removing the account ends it.

const std = @import("std");
const tries = @import("tries.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const secrets = @import("secrets.zig");
const chats = @import("chats.zig");
const projects = @import("projects.zig");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const file_name = "users.json";
pub const cookie_name = "dks_user";
pub const max_users = 100;
pub const max_name = 32;
/// Every source, in `User.sources`.
pub const all_sources = "*";
const max_file_bytes = 512 * 1024;
const mac_hex = 64;

pub const User = struct {
    name: []const u8,
    hash: []const u8,
    enabled: bool = true,
    /// Source names, or `*`.
    sources: []const []const u8 = &.{},
    /// Safe search does not apply.
    adult: bool = false,
    max_chats: u32 = 50,
    /// The most questions in one chat.
    max_turns: u32 = 50,
    /// Registered and not yet let in.
    pending: bool = false,
    /// May ask the chat questions, and may ask for fuller answers.
    chat: bool = true,
    fuller: bool = true,
    /// May attach files to a chat.
    upload: bool = true,
    /// May mark results and answers good or bad; the marks are what the search is scored against.
    feedback: bool = false,
    /// Most attached files kept, and the megabytes they may take together.
    max_files: u32 = 200,
    max_mb: u32 = 100,
    /// The answer modes this account may use besides fuller (above), and the one a new chat starts in (empty: strict).
    strict: bool = true,
    balanced: bool = true,
    general: bool = false,
    against: bool = false,
    default_mode: []const u8 = "",
    /// Parts of the administration interface: everything; imports and downloads; safe search; ordinary accounts.
    admin: bool = false,
    library: bool = false,
    safety: bool = false,
    people: bool = false,

    /// Whether it may sign in to the administration interface.
    pub fn manages(self: User) bool {
        return self.admin or self.library or self.safety or self.people;
    }

    pub fn allSources(self: User) bool {
        for (self.sources) |s| if (std.mem.eql(u8, s, all_sources)) return true;
        return false;
    }
};

/// Whether people may make their own account, and whether it works before the administrator has seen it.
pub const Registration = enum { off, approval, open };

pub const Settings = struct {
    /// The shortest password of an account, and of the owner.
    min_password: u32 = 8,
    registration: Registration = .off,
    /// What an account made by registering may see and keep.
    new_sources: []const []const u8 = &.{},
    new_max_chats: u32 = 50,
    new_max_turns: u32 = 50,
};

pub const Data = struct {
    /// Visitors who are not logged in see nothing.
    require_login: bool = false,
    settings: Settings = .{},
    users: []const User = &.{},

    pub fn find(self: Data, name: []const u8) ?User {
        for (self.users) |u| if (std.mem.eql(u8, u.name, name)) return u;
        return null;
    }
};

/// A name is also a directory name, so it is kept to lower-case letters, digits, `-` and `_`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name or name[0] == '-' or name[0] == '_') return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

/// What someone typed as a name, in the form a name takes: "Uncle Bill" is `uncle-bill`.
pub fn normalName(arena: Allocator, typed: []const u8) Allocator.Error![]const u8 {
    const out = try std.ascii.allocLowerString(arena, std.mem.trim(u8, typed, " \t"));
    std.mem.replaceScalar(u8, out, ' ', '-');
    return out;
}

pub const Login = union(enum) { ok: struct { value: []const u8, max_age: u32 }, wrong, throttled };

pub const max_password = 128;
pub const Error = error{ Io, OutOfMemory, BadName, BadPassword, TooMany, NoSuchUser, Taken, Closed, Throttled };

pub const Store = struct {
    io: Io,
    data_dir: []const u8,
    /// How long a login lasts.
    days: u32 = 30,
    /// Guards changes to the file and the counts of wrong passwords.
    mutex: Io.Mutex = .init,
    /// Shared by every account's chat store.
    chat_mutex: Io.Mutex = .init,
    /// Wrong passwords, by visitor and by name and visitor.
    tries: tries.Tries = .{},
    clients: tries.Tries = .{},
    register_window_end: i64 = 0,
    registered: u32 = 0,

    fn path(self: *const Store, arena: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.data_dir, file_name });
    }

    /// No file means no accounts. A file that cannot be read or understood lets nobody in, and visitors see nothing.
    pub fn load(self: *Store, arena: Allocator) Allocator.Error!Data {
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, try self.path(arena), arena, .limited(max_file_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return .{},
            else => return .{ .require_login = true },
        };
        return std.json.parseFromSliceLeaky(Data, arena, bytes, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .require_login = true },
        };
    }

    /// Whether the file is absent or can be read: an unreadable one holds accounts that a change would destroy.
    pub fn readable(self: *Store, arena: Allocator) Allocator.Error!bool {
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, try self.path(arena), arena, .limited(max_file_bytes)) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => true,
            else => false,
        };
        _ = std.json.parseFromSliceLeaky(Data, arena, bytes, .{ .ignore_unknown_fields = true }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => false,
        };
        return true;
    }

    fn save(self: *Store, arena: Allocator, data: Data) Error!void {
        // What `load` returns for a damaged file is empty: saving a change to it would lose every account.
        if (!try self.readable(arena)) return error.Io;
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, self.data_dir) catch return error.Io;
        const to = try self.path(arena);
        const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{to});
        const bytes = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(data, .{ .whitespace = .indent_1 })});
        {
            const f = cwd.createFile(self.io, tmp, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
            defer f.close(self.io);
            f.setPermissions(self.io, Io.File.Permissions.fromMode(0o600)) catch return error.Io;
            f.writePositionalAll(self.io, bytes, 0) catch return error.Io;
        }
        cwd.rename(tmp, cwd, to, self.io) catch return error.Io;
    }

    /// Makes the account `user.name`, or changes it. `password` empty keeps the one it has; `user.hash` is not read.
    pub fn put(self: *Store, gpa: Allocator, arena: Allocator, user: User, password: []const u8) Error!void {
        return self.write(gpa, arena, user, password, false);
    }

    /// An account a person makes for themselves, as the settings say. It never changes one that exists. Five a minute
    /// for the whole server. Returns whether it may be used at once.
    pub fn register(self: *Store, gpa: Allocator, arena: Allocator, typed: []const u8, password: []const u8) Error!bool {
        const name = try normalName(arena, typed);
        const s = (try self.load(arena)).settings;
        if (s.registration == .off) return error.Closed;
        if (!validName(name)) return error.BadName;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const t = self.now();
            if (t >= self.register_window_end) {
                self.register_window_end = t + 60;
                self.registered = 0;
            }
            if (self.registered >= 5) return error.Throttled;
            self.registered += 1;
        }
        const open = s.registration == .open;
        try self.write(gpa, arena, .{ .name = name, .hash = "", .enabled = open, .pending = !open, .sources = s.new_sources, .max_chats = s.new_max_chats, .max_turns = s.new_max_turns }, password, true);
        return open;
    }

    fn write(self: *Store, gpa: Allocator, arena: Allocator, user: User, password: []const u8, only_new: bool) Error!void {
        if (!validName(user.name)) return error.BadName;
        var new = user;
        var fresh: secrets.Secrets = .{};
        defer fresh.deinit(gpa);
        if (password.len > 0) {
            const least = (try self.load(arena)).settings.min_password;
            if (password.len < least or password.len > max_password) return error.BadPassword;
            fresh.setPassword(gpa, self.io, password) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.BadPassword,
            };
        } else if (only_new) return error.BadPassword;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var data = try self.load(arena);
        const old = data.find(user.name);
        if (only_new and old != null) return error.Taken;
        new.hash = fresh.password_hash orelse (old orelse return error.BadPassword).hash;
        var list: std.ArrayList(User) = .empty;
        for (data.users) |u| try list.append(arena, if (std.mem.eql(u8, u.name, new.name)) new else u);
        if (old == null) {
            if (list.items.len >= max_users) return error.TooMany;
            // Chats left under this name belong to someone who was removed.
            self.removeChats(arena, new.name);
            try list.append(arena, new);
        }
        data.users = list.items;
        try self.save(arena, data);
    }

    pub fn setSettings(self: *Store, arena: Allocator, settings: Settings) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var data = try self.load(arena);
        data.settings = settings;
        try self.save(arena, data);
    }

    /// Removes the account and its saved chats.
    pub fn remove(self: *Store, arena: Allocator, name: []const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var data = try self.load(arena);
        if (data.find(name) == null) return error.NoSuchUser;
        var list: std.ArrayList(User) = .empty;
        for (data.users) |u| if (!std.mem.eql(u8, u.name, name)) try list.append(arena, u);
        data.users = list.items;
        try self.save(arena, data);
        self.removeChats(arena, name);
    }

    pub fn setRequireLogin(self: *Store, arena: Allocator, require: bool) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var data = try self.load(arena);
        data.require_login = require;
        try self.save(arena, data);
    }

    fn chatDir(self: *const Store, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}/users/{s}", .{ self.data_dir, chats.dir_name, name });
    }

    fn removeChats(self: *Store, arena: Allocator, name: []const u8) void {
        if (!validName(name)) return;
        const dir = self.chatDir(arena, name) catch return;
        Io.Dir.cwd().deleteTree(self.io, dir) catch {};
        Io.Dir.cwd().deleteTree(self.io, self.projectDir(arena, name) catch return) catch {};
        Io.Dir.cwd().deleteTree(self.io, std.fmt.allocPrint(arena, "{s}.files", .{dir}) catch return) catch {};
        Io.Dir.cwd().deleteFile(self.io, std.fmt.allocPrint(arena, "{s}.profile.toml", .{dir}) catch return) catch {};
    }

    fn projectDir(self: *const Store, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}/users/{s}", .{ self.data_dir, projects.dir_name, name });
    }

    /// Where the research projects of `user` are kept.
    pub fn projectStore(self: *Store, arena: Allocator, user: User) Allocator.Error!*projects.Store {
        const store = try arena.create(projects.Store);
        store.* = .{ .io = self.io, .dir = try self.projectDir(arena, user.name), .shared = &self.chat_mutex };
        return store;
    }

    /// Where the chats of `user` are kept.
    pub fn chatStore(self: *Store, arena: Allocator, user: User) Allocator.Error!*chats.Store {
        const store = try arena.create(chats.Store);
        store.* = .{ .io = self.io, .dir = try self.chatDir(arena, user.name), .max = user.max_chats, .turns = user.max_turns, .shared = &self.chat_mutex };
        return store;
    }

    fn now(self: *const Store) i64 {
        return Io.Clock.real.now(self.io).toSeconds();
    }

    fn mac(hash: []const u8, name: []const u8, expiry: i64) [mac_hex]u8 {
        var key: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(hash, &key, .{});
        var h = Hmac.init(&key);
        h.update("user:");
        h.update(name);
        var buf: [24]u8 = undefined;
        h.update(std.fmt.bufPrint(&buf, ":{d}", .{expiry}) catch unreachable);
        var out: [32]u8 = undefined;
        h.final(&out);
        return std.fmt.bytesToHex(out, .lower);
    }

    /// A visitor may try five wrong passwords a minute for a name and twenty in all, and everyone together two hundred;
    /// further tries are not checked.
    pub fn tryLogin(self: *Store, gpa: Allocator, arena: Allocator, typed: []const u8, password: []const u8, client: u64) Allocator.Error!Login {
        const name = try normalName(arena, typed);
        const key = std.hash.Wyhash.hash(client, name) | 1;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const t = self.now();
            // Counted before the slow check, so that requests sent at once cannot all get past the limit.
            if (!self.clients.take(t, client, 20, 200, false) or !self.tries.take(t, key, 5, 200, false)) return .throttled;
        }
        const data = try self.load(arena);
        const found = if (data.find(name)) |u| (if (u.enabled) u else null) else null;
        // An unknown name costs as much as a wrong password, so the time does not tell which names exist.
        const dummy = "$argon2id$v=19$m=19456,t=2,p=1$c29tZXNhbHRzb21lc2FsdA$iWh06vD8Fy27wf9npn6FXWiCX4K6pW6Ue1Bnzz07Z8A";
        const stored: secrets.Secrets = .{ .password_hash = try arena.dupe(u8, if (found) |u| u.hash else dummy) };
        const right = stored.verifyPassword(gpa, self.io, password);
        const u = found orelse return .wrong;
        if (!right) return .wrong;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.tries.right(key);
        self.clients.right(client);
        const max_age = self.days * 86400;
        const expiry = self.now() + max_age;
        return .{ .ok = .{ .value = try std.fmt.allocPrint(arena, "{s}.{d}.{s}", .{ u.name, expiry, mac(u.hash, u.name, expiry) }), .max_age = max_age } };
    }

    /// The account a cookie value signs in, if it is still good.
    pub fn userOf(self: *Store, arena: Allocator, value: []const u8) Allocator.Error!?User {
        var parts = std.mem.splitScalar(u8, value, '.');
        const name = parts.first();
        const expiry = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
        const given = parts.next() orelse return null;
        if (given.len != mac_hex or !validName(name) or expiry < self.now()) return null;
        const u = (try self.load(arena)).find(name) orelse return null;
        if (!u.enabled) return null;
        const want = mac(u.hash, u.name, expiry);
        return if (std.crypto.timing_safe.eql([mac_hex]u8, want, given[0..mac_hex].*)) u else null;
    }
};

const testing = std.testing;

test "an account signs in with its password; changing, disabling or removing it ends the sign-in" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: Store = .{ .io = testing.io, .data_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };

    try testing.expectError(error.BadName, store.put(testing.allocator, a, .{ .name = "../x", .hash = "" }, "long enough"));
    try testing.expectError(error.BadPassword, store.put(testing.allocator, a, .{ .name = "tyler", .hash = "" }, "short"));
    try store.put(testing.allocator, a, .{ .name = "tyler", .hash = "", .sources = &.{"books"} }, "long enough");
    try testing.expect(try store.tryLogin(testing.allocator, a, "tyler", "wrong password", 0) == .wrong);
    try testing.expect(try store.tryLogin(testing.allocator, a, "nobody", "long enough", 0) == .wrong);
    const in = try store.tryLogin(testing.allocator, a, "tyler", "long enough", 0);
    try testing.expectEqualStrings("books", (try store.userOf(a, in.ok.value)).?.sources[0]);
    try testing.expect(try store.userOf(a, "tyler.9999999999.0000") == null);

    // No password given: the account keeps it, and the sign-in.
    try store.put(testing.allocator, a, .{ .name = "tyler", .hash = "", .max_chats = 3 }, "");
    try testing.expectEqual(@as(u32, 3), (try store.userOf(a, in.ok.value)).?.max_chats);
    try store.put(testing.allocator, a, .{ .name = "tyler", .hash = "", .enabled = false }, "");
    try testing.expect(try store.userOf(a, in.ok.value) == null);
    try testing.expect(try store.tryLogin(testing.allocator, a, "tyler", "long enough", 0) == .wrong);
    try store.put(testing.allocator, a, .{ .name = "tyler", .hash = "" }, "another password");
    try testing.expect(try store.userOf(a, in.ok.value) == null);

    // Removing takes the chats with it.
    const talks = try store.chatStore(a, (try store.load(a)).find("tyler").?);
    _ = try talks.add(a, null, .{ .question = "q?", .answer = "x" }, 1);
    try testing.expectEqual(@as(usize, 1), (try talks.list(a)).len);
    try store.remove(a, "tyler");
    try testing.expectEqual(@as(usize, 0), (try talks.list(a)).len);
    try testing.expectError(error.NoSuchUser, store.remove(a, "tyler"));

    // Five wrong tries and the sixth is not checked.
    var i: u32 = 0;
    while (i < 5) : (i += 1) _ = try store.tryLogin(testing.allocator, a, "bill", "nope nope", 0);
    try testing.expect(try store.tryLogin(testing.allocator, a, "bill", "nope nope", 0) == .throttled);
}

test "registering follows the settings and never changes an account" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: Store = .{ .io = testing.io, .data_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };

    try testing.expectError(error.Closed, store.register(testing.allocator, a, "ann", "long enough"));
    try store.setSettings(a, .{ .registration = .approval, .min_password = 3, .new_sources = &.{"books"} });
    try testing.expectError(error.BadPassword, store.register(testing.allocator, a, "ann", "ab"));
    try testing.expect(!try store.register(testing.allocator, a, "ann", "abc"));
    const made = (try store.load(a)).find("ann").?;
    try testing.expect(made.pending and !made.enabled);
    try testing.expectEqualStrings("books", made.sources[0]);
    try testing.expect(try store.tryLogin(testing.allocator, a, "ann", "abc", 0) == .wrong);
    try testing.expectError(error.Taken, store.register(testing.allocator, a, "ann", "another"));
    try store.setSettings(a, .{ .registration = .open });
    try testing.expect(try store.register(testing.allocator, a, "ben", "long enough"));
    _ = store.register(testing.allocator, a, "cat", "long enough") catch {};
    try testing.expectError(error.Throttled, store.register(testing.allocator, a, "dee", "long enough"));
}

test "a name is taken as it is meant" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expectEqualStrings("uncle-bill", try normalName(ar.allocator(), " Uncle Bill "));
    try std.testing.expect(validName(try normalName(ar.allocator(), "Tyler")));
}

test "a damaged accounts file is never written over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = "{ \"users\": [ oops" });
    var store: Store = .{ .io = std.testing.io, .data_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    try std.testing.expectError(error.Io, store.setRequireLogin(a, false));
    try std.testing.expectError(error.Io, store.setSettings(a, .{}));
    try std.testing.expectEqualStrings("{ \"users\": [ oops", try tmp.dir.readFileAlloc(std.testing.io, file_name, a, .limited(1024)));
}
