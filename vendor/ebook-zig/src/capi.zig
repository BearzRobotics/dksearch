// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The C interface declared in include/ebook.h. Unstable (SPEC §9.1).
//! Built only with `zig build -Dcapi`.

const std = @import("std");
const mem = std.mem;
const ebook = @import("root.zig");

const gpa = std.heap.smp_allocator;
const limits: ebook.Limits = .{};

const Status = enum(c_int) { ok, out_of_memory, invalid, unsupported, unsafe, limit, not_found, bad_argument };

const Entry = extern struct {
    depth: u32,
    label: [*:0]const u8,
    resource: i64,
    fragment: [*:0]const u8,
};

const Handle = struct {
    arena: std.heap.ArenaAllocator,
    publication: ebook.Publication,
    format: [:0]const u8,
    title: [:0]const u8,
    creator: [:0]const u8,
    language: [:0]const u8,
    identifier: [:0]const u8,
    paths: []const [:0]const u8,
    media_types: []const [:0]const u8,
    toc: []const Entry,
};

fn statusOf(err: ebook.Error) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Unsupported, error.UnsupportedVersion => .unsupported,
        error.UnsafePath => .unsafe,
        error.EntryNotFound => .not_found,
        error.LimitExceeded => .limit,
        error.InvalidArchive, error.CorruptEntry, error.InvalidPublication, error.MalformedDocument => .invalid,
    };
}

fn say(out: ?[*]u8, size: usize, comptime format: []const u8, args: anytype) void {
    const buffer = (out orelse return)[0..size];
    if (size == 0) return;
    var w: std.Io.Writer = .fixed(buffer[0 .. size - 1]);
    // A message cut short is still a message, but not one that ends halfway
    // through a character.
    w.print(format, args) catch {
        w.end = ebook.Diagnostic.utf8Prefix(buffer[0..w.end]);
    };
    buffer[w.end] = 0;
}

export fn ebz_abi_version() u32 {
    return 0;
}

export fn ebz_open(data: ?[*]const u8, size: usize, out: ?*?*Handle, message: ?[*]u8, message_size: usize) Status {
    const result = out orelse return .bad_argument;
    result.* = null;
    const bytes = data orelse return .bad_argument;
    var diag: ebook.Diagnostic = .{};
    result.* = open(bytes[0..size], &diag) catch |err| {
        if (diag.code != null) say(message, message_size, "{f}", .{diag}) else say(message, message_size, "{t}", .{err});
        return statusOf(err);
    };
    say(message, message_size, "", .{});
    return .ok;
}

fn open(bytes: []const u8, diag: *ebook.Diagnostic) ebook.Error!*Handle {
    // Before the copy below, which would otherwise be made of anything.
    if (bytes.len > limits.max_archive_bytes) {
        ebook.Diagnostic.report(diag, .limit_archive_bytes, "", null);
        return error.LimitExceeded;
    }
    const h = try gpa.create(Handle);
    errdefer gpa.destroy(h);
    h.arena = .init(gpa);
    errdefer h.arena.deinit();
    const a = h.arena.allocator();

    h.publication = try ebook.Publication.open(gpa, try a.dupe(u8, bytes), limits, diag);
    errdefer h.publication.deinit();
    const p = &h.publication;
    const m = p.metadata;
    h.format = @tagName(p.format);
    h.title = try a.dupeSentinel(u8, if (m.titles.len != 0) m.titles[0] else "", 0);
    var creator: []const u8 = "";
    for (m.contributors) |c| if (c.creator) {
        creator = c.name;
        break;
    };
    h.creator = try a.dupeSentinel(u8, creator, 0);
    h.language = try a.dupeSentinel(u8, if (m.languages.len != 0) m.languages[0] else "", 0);
    h.identifier = try a.dupeSentinel(u8, m.identifier, 0);

    const paths = try a.alloc([:0]const u8, p.resources.len);
    const types = try a.alloc([:0]const u8, p.resources.len);
    for (p.resources, paths, types) |r, *path, *media_type| {
        path.* = try a.dupeSentinel(u8, r.path, 0);
        media_type.* = try a.dupeSentinel(u8, r.media_type, 0);
    }
    h.paths = paths;
    h.media_types = types;

    var toc: std.ArrayList(Entry) = .empty;
    var strings: Strings = .{ .a = a };
    try flatten(&strings, &toc, p.toc, 0);
    h.toc = toc.items;
    return h;
}

/// NUL terminated copies of strings, one for each distinct text: MOBI and KF8
/// entries share their labels in `Publication`, and must not each cost a copy
/// here.
const Strings = struct {
    a: mem.Allocator,
    known: std.StringHashMapUnmanaged([:0]const u8) = .empty,

    fn get(s: *Strings, text: []const u8) mem.Allocator.Error![*:0]const u8 {
        const slot = try s.known.getOrPut(s.a, text);
        if (!slot.found_existing) {
            const copy = try s.a.dupeSentinel(u8, text, 0);
            slot.key_ptr.* = copy;
            slot.value_ptr.* = copy;
        }
        return slot.value_ptr.*.ptr;
    }
};

/// The depth is bounded by the XML depth limit.
fn flatten(strings: *Strings, out: *std.ArrayList(Entry), nodes: []const ebook.publication.Node, depth: u32) mem.Allocator.Error!void {
    for (nodes) |n| {
        try out.append(strings.a, .{
            .depth = depth,
            .label = try strings.get(n.label),
            .resource = if (n.target) |t| t.resource else -1,
            .fragment = try strings.get(if (n.target) |t| t.fragment else ""),
        });
        try flatten(strings, out, n.children, depth + 1);
    }
}

export fn ebz_close(handle: ?*Handle) void {
    const h = handle orelse return;
    h.publication.deinit();
    h.arena.deinit();
    gpa.destroy(h);
}

// A NULL handle is treated as a book with nothing in it: strings are "", counts
// are 0, lookups find nothing and the functions with a status give
// EBZ_BAD_ARGUMENT. Any other pointer must come from ebz_open and not have been
// closed; that cannot be checked.

export fn ebz_format(handle: ?*const Handle) [*:0]const u8 {
    return (handle orelse return "").format;
}
export fn ebz_title(handle: ?*const Handle) [*:0]const u8 {
    return (handle orelse return "").title;
}
export fn ebz_creator(handle: ?*const Handle) [*:0]const u8 {
    return (handle orelse return "").creator;
}
export fn ebz_language(handle: ?*const Handle) [*:0]const u8 {
    return (handle orelse return "").language;
}
export fn ebz_identifier(handle: ?*const Handle) [*:0]const u8 {
    return (handle orelse return "").identifier;
}

export fn ebz_resource_count(handle: ?*const Handle) usize {
    return (handle orelse return 0).paths.len;
}
export fn ebz_resource_path(handle: ?*const Handle, index: usize) ?[*:0]const u8 {
    const h = handle orelse return null;
    return if (index < h.paths.len) h.paths[index].ptr else null;
}
export fn ebz_resource_media_type(handle: ?*const Handle, index: usize) ?[*:0]const u8 {
    const h = handle orelse return null;
    return if (index < h.media_types.len) h.media_types[index].ptr else null;
}

export fn ebz_read(handle: ?*Handle, index: usize, data: ?*?[*]u8, size: ?*usize) Status {
    const out = data orelse return .bad_argument;
    const length = size orelse return .bad_argument;
    out.* = null;
    length.* = 0;
    const h = handle orelse return .bad_argument;
    if (index >= h.paths.len) return .not_found;
    const bytes = h.publication.read(gpa, @intCast(index), null) catch |err| return statusOf(err);
    out.* = bytes.ptr;
    length.* = bytes.len;
    return .ok;
}

export fn ebz_free(data: ?[*]u8, size: usize) void {
    if (data) |d| gpa.free(d[0..size]);
}

export fn ebz_section_count(handle: ?*const Handle) usize {
    return (handle orelse return 0).publication.sections.len;
}
export fn ebz_section_document(handle: ?*const Handle, index: usize) i64 {
    const h = handle orelse return -1;
    if (index >= h.publication.sections.len) return -1;
    return if (h.publication.sections[index].document) |d| d else -1;
}
export fn ebz_section_overlay(handle: ?*const Handle, index: usize) i64 {
    const h = handle orelse return -1;
    if (index >= h.publication.sections.len) return -1;
    return if (h.publication.sections[index].overlay) |o| o else -1;
}

export fn ebz_toc_count(handle: ?*const Handle) usize {
    return (handle orelse return 0).toc.len;
}
export fn ebz_toc_get(handle: ?*const Handle, index: usize, out: ?*Entry) Status {
    const entry = out orelse return .bad_argument;
    const h = handle orelse return .bad_argument;
    if (index >= h.toc.len) return .not_found;
    entry.* = h.toc[index];
    return .ok;
}

const Place = extern struct { resource: u32, section: i64, offset: u32, quality: c_int };

export fn ebz_text(handle: ?*Handle, index: usize, data: ?*?[*]u8, size: ?*usize) Status {
    const out = data orelse return .bad_argument;
    const length = size orelse return .bad_argument;
    out.* = null;
    length.* = 0;
    const h = handle orelse return .bad_argument;
    if (index >= h.paths.len) return .not_found;
    var doc = h.publication.blocks(gpa, @intCast(index), null) catch |err| return statusOf(err);
    defer doc.deinit();
    const bytes = gpa.dupe(u8, doc.text) catch return .out_of_memory;
    out.* = bytes.ptr;
    length.* = bytes.len;
    return .ok;
}

export fn ebz_position_save(handle: ?*Handle, index: usize, offset: u32, backward: c_int, saved: ?[*]u8, saved_size: usize, needed: ?*usize) Status {
    if (needed) |n| n.* = 0;
    const h = handle orelse return .bad_argument;
    if (index >= h.paths.len) return .not_found;
    var doc = h.publication.blocks(gpa, @intCast(index), null) catch |err| return statusOf(err);
    defer doc.deinit();
    var point = ebook.position.capture(gpa, &h.publication, @intCast(index), &doc, offset, if (backward != 0) .backward else .forward) catch return .out_of_memory;
    defer point.deinit(gpa);
    const line = point.encode(gpa) catch return .out_of_memory;
    defer gpa.free(line);
    if (needed) |n| n.* = line.len + 1;
    const buffer = saved orelse return .limit;
    if (saved_size <= line.len) return .limit;
    @memcpy(buffer[0..line.len], line);
    buffer[line.len] = 0;
    return .ok;
}

export fn ebz_position_resolve(handle: ?*Handle, saved: ?[*:0]const u8, place: ?*Place) Status {
    const out = place orelse return .bad_argument;
    const h = handle orelse return .bad_argument;
    const line = saved orelse return .bad_argument;
    var point = ebook.position.Point.parse(gpa, mem.span(line)) catch |err| return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.InvalidPosition => .invalid,
    };
    defer point.deinit(gpa);
    const found = (ebook.position.resolve(gpa, &h.publication, point) catch |err| return statusOf(err)) orelse return .not_found;
    out.* = .{
        .resource = found.resource,
        .section = if (found.section) |s| s else -1,
        .offset = found.offset,
        .quality = @backingInt(found.quality),
    };
    return .ok;
}

const FindingFn = *const fn (?*anyopaque, [*:0]const u8, c_int, [*:0]const u8) callconv(.c) void;

export fn ebz_validate(data: ?[*]const u8, size: usize, report: ?FindingFn, context: ?*anyopaque, errors: ?*usize, warnings: ?*usize) Status {
    const bytes = data orelse return .bad_argument;
    var found = ebook.validate.validate(gpa, bytes[0..size], limits) catch return .out_of_memory;
    defer found.deinit();
    if (errors) |n| n.* = found.count(.@"error");
    if (warnings) |n| n.* = found.count(.warning);
    const call = report orelse return .ok;
    const a = found.arena.allocator();
    for (found.findings) |f| {
        const info = f.rule.info();
        const id = a.dupeSentinel(u8, info.id, 0) catch return .out_of_memory;
        const text = std.fmt.allocPrintSentinel(a, "{f}", .{f}, 0) catch return .out_of_memory;
        call(context, id, @intFromBool(info.severity == .@"error"), text);
    }
    return .ok;
}
