// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! 7z archives, for `.cb7` comics. The layout is that of `7zFormat.txt` (7-Zip,
//! `DOC/`); the method identifiers are those of `Methods.txt`.
//!
//! Read: files stored, or compressed with LZMA, LZMA2, Deflate, BZip2 or PPMd,
//! with the Delta filter, the branch converters (BCJ, for x86, PowerPC, IA-64,
//! ARM, ARM-Thumb, SPARC, ARM64 and RISC-V) and BCJ2. Not read: encryption,
//! and the methods other programs have added; entries that use them fail when
//! read. Names that are encrypted make the whole archive unreadable. A split
//! archive is its volumes one after another: join them before `open`.
//!
//! One coder, with at most a Delta filter, is streamed, and only the wanted
//! bytes are held. Any other combination is undone stage by stage, each stage
//! whole in memory; together they may take twice `Limits.max_entry_bytes`.
//!
//! In a "solid" archive many files are compressed as one stream, and reading
//! one decompresses everything before it. The first read that has to go far
//! into such a block decompresses all of it and keeps it, up to
//! `Limits.max_solid_cache`; reads near the start keep nothing. Several threads
//! may read at once: the allocator given to `open` must allow that.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const lzma = @import("lzma.zig");
const zip = @import("zip.zig");
const bzip2 = @import("bzip2.zig");
const ppmd = @import("ppmd.zig");
const filters = @import("filters.zig");

const signature = "7z\xbc\xaf\x27\x1c";

/// The longest header, packed or not, that is read.
const max_header = 64 * 1024 * 1024;

/// A read that ends further into a block than this keeps the whole block.
const keep_beyond = 16 * 1024 * 1024;

/// The decompressed blocks of an archive, as they come to be needed.
const Cache = struct {
    gpa: mem.Allocator,
    blocks: []std.atomic.Value(?[*]u8),
    held: std.atomic.Value(u64),
};

pub fn is7z(bytes: []const u8) bool {
    return mem.startsWith(u8, bytes, signature);
}

pub const Entry = struct {
    /// UTF-8 and a safe relative path. A name that is neither is replaced by
    /// `entry<number>` with the same extension.
    name: []const u8,
    size: u64,
    encrypted: bool,
    folder: u32,
    /// Where the file starts in the folder's output.
    offset: u64,
    crc32: ?u32,
};

/// How a folder is undone: by one streaming decoder, or as a graph of coders.
const Method = enum { copy, lzma, lzma2, deflate, bzip2, ppmd, graph, encrypted, other };

/// One stream of compressed data and how to undo it.
const Folder = struct {
    method: Method = .other,
    props: []const u8 = &.{},
    /// The distance of a Delta filter, or 0.
    delta: u16 = 0,
    packed_offset: u64 = 0,
    packed_size: u64 = 0,
    size: u64 = 0,
    crc32: ?u32 = null,
    /// Only for `.graph`.
    coders: []const Coder = &.{},
    bonds: []const Bond = &.{},
    /// Which coder input each of the folder's pack streams feeds.
    packed_inputs: []const u64 = &.{},
    pack_offsets: []const u64 = &.{},
    pack_sizes: []const u64 = &.{},
    /// Where the data is in the archive's pack streams.
    first_stream: u64 = 0,
    streams: u64 = 1,
    outputs: u64 = 1,
    /// The output that is the folder's.
    final: u64 = 0,
};

/// A file's place in a folder.
const Part = struct { folder: u32, offset: u64, size: u64, crc32: ?u32 };

const Streams = struct {
    folders: []Folder = &.{},
    parts: []Part = &.{},
};

/// `TooMany` is for more things than the limits allow, `TooBig` for a size
/// that this platform cannot address.
const ParseError = error{ Bad, OutOfMemory, TooMany, TooBig };

const Cursor = struct {
    data: []const u8,

    fn take(c: *Cursor, n: u64) ParseError![]const u8 {
        if (n > c.data.len) return error.Bad;
        const out = c.data[0..@intCast(n)];
        c.data = c.data[@intCast(n)..];
        return out;
    }

    fn byte(c: *Cursor) ParseError!u8 {
        return (try c.take(1))[0];
    }

    /// 7z's variable-length number: the first byte's leading ones count the
    /// bytes that follow.
    fn number(c: *Cursor) ParseError!u64 {
        const first = try c.byte();
        var mask: u8 = 0x80;
        var value: u64 = 0;
        for (0..8) |i| {
            if (first & mask == 0) return value | @as(u64, first & (mask -% 1)) << @intCast(8 * i);
            value |= @as(u64, try c.byte()) << @intCast(8 * i);
            mask >>= 1;
        }
        return value;
    }

    /// A number of things, each of which takes at least a bit of what is left,
    /// so that a few bytes cannot ask for a great deal of memory.
    fn count(c: *Cursor, most: u64) ParseError!usize {
        const n = try c.number();
        if (n > most) return error.TooMany;
        if (n > c.data.len *| 8) return error.Bad;
        return @intCast(n);
    }

    /// Like `count`, for a number that the format itself bounds (7-Zip's
    /// readers refuse more than 64 coders and streams in a folder): more is a
    /// bad archive, not one over a limit.
    fn countOfFormat(c: *Cursor, most: u64) ParseError!usize {
        return c.count(most) catch |err| switch (err) {
            error.TooMany => error.Bad,
            else => err,
        };
    }

    fn bits(c: *Cursor, a: mem.Allocator, n: usize) ParseError![]bool {
        const raw = try c.take((n + 7) / 8);
        const out = try a.alloc(bool, n);
        for (out, 0..) |*b, i| b.* = raw[i / 8] & (@as(u8, 0x80) >> @intCast(i % 8)) != 0;
        return out;
    }

    /// A list of CRCs, some of which may be left out.
    fn digests(c: *Cursor, a: mem.Allocator, n: usize) ParseError![]?u32 {
        var defined: ?[]bool = null;
        if (try c.byte() == 0) defined = try c.bits(a, n);
        const out = try a.alloc(?u32, n);
        for (out, 0..) |*crc, i| {
            crc.* = if (defined == null or defined.?[i]) mem.readInt(u32, (try c.take(4))[0..4], .little) else null;
        }
        return out;
    }
};

const id = struct {
    const end = 0x00;
    const header = 0x01;
    const archive_properties = 0x02;
    const additional_streams = 0x03;
    const main_streams = 0x04;
    const files = 0x05;
    const pack_info = 0x06;
    const unpack_info = 0x07;
    const substreams = 0x08;
    const size = 0x09;
    const crc = 0x0a;
    const folder = 0x0b;
    const unpack_size = 0x0c;
    const num_unpack_stream = 0x0d;
    const empty_stream = 0x0e;
    const name = 0x11;
    const encoded_header = 0x17;
};

const Kind = union(enum) {
    copy,
    lzma,
    lzma2,
    deflate,
    bzip2,
    ppmd,
    delta,
    branch: filters.Branch,
    bcj2,
    encrypted,
    other,

    /// The decoder that streams it, if one does.
    fn streaming(k: Kind) ?Method {
        return switch (k) {
            .copy => .copy,
            .lzma => .lzma,
            .lzma2 => .lzma2,
            .deflate => .deflate,
            .bzip2 => .bzip2,
            .ppmd => .ppmd,
            else => null,
        };
    }
};

/// The method identifiers of `Methods.txt`.
fn kindOf(coder: []const u8) Kind {
    // Copy may be written with no identifier at all.
    if (coder.len == 0) return .copy;
    const known = [_]struct { []const u8, Kind }{
        .{ "\x00", .copy },                               .{ "\x21", .lzma2 },
        .{ "\x03\x01\x01", .lzma },                       .{ "\x03\x04\x01", .ppmd },
        .{ "\x04\x01\x08", .deflate },                    .{ "\x04\x02\x02", .bzip2 },
        .{ "\x06\xf1\x07\x01", .encrypted },              .{ "\x03", .delta },
        .{ "\x03\x03\x01\x1b", .bcj2 },
        // Each branch converter has a short and a long identifier.
                          .{ "\x04", .{ .branch = .x86 } },
        .{ "\x03\x03\x01\x03", .{ .branch = .x86 } },     .{ "\x05", .{ .branch = .powerpc } },
        .{ "\x03\x03\x02\x05", .{ .branch = .powerpc } }, .{ "\x06", .{ .branch = .ia64 } },
        .{ "\x03\x03\x04\x01", .{ .branch = .ia64 } },    .{ "\x07", .{ .branch = .arm } },
        .{ "\x03\x03\x05\x01", .{ .branch = .arm } },     .{ "\x08", .{ .branch = .armt } },
        .{ "\x03\x03\x07\x01", .{ .branch = .armt } },    .{ "\x09", .{ .branch = .sparc } },
        .{ "\x03\x03\x08\x05", .{ .branch = .sparc } },   .{ "\x0a", .{ .branch = .arm64 } },
        .{ "\x0b", .{ .branch = .riscv } },
    };
    for (known) |k| if (mem.eql(u8, coder, k[0])) return k[1];
    return .other;
}

const Coder = struct {
    kind: Kind,
    props: []const u8,
    inputs: u64,
    outputs: u64,
    /// Of its output.
    size: u64 = 0,
};

/// A coder's input fed by another's output.
const Bond = struct { in: u64, out: u64 };

/// Reads one folder's description: its coders and how they are joined.
/// `coders_left` is how many coders the folders still to come may hold in all:
/// a coder costs far more memory than the bytes that describe it.
fn parseFolder(a: mem.Allocator, c: *Cursor, coders_left: *u64) ParseError!Folder {
    var folder: Folder = .{};
    const n = try c.countOfFormat(64);
    if (n == 0) return error.Bad;
    if (n > coders_left.*) return error.TooMany;
    coders_left.* -= n;
    const coders = try a.alloc(Coder, n);
    var inputs: u64 = 0;
    var outputs: u64 = 0;
    for (coders) |*coder| {
        const flags = try c.byte();
        if (flags & 0x80 != 0) return error.Bad;
        coder.* = .{ .kind = kindOf(try c.take(flags & 0x0f)), .props = &.{}, .inputs = 1, .outputs = 1 };
        if (flags & 0x10 != 0) {
            coder.inputs = try c.countOfFormat(64);
            coder.outputs = try c.countOfFormat(64);
        }
        if (flags & 0x20 != 0) coder.props = try c.take(try c.number());
        inputs += coder.inputs;
        outputs += coder.outputs;
        // The streams of a folder are at most 64, which also bounds the bonds.
        if (inputs > 64 or outputs > 64) return error.Bad;
    }
    if (outputs == 0 or outputs - 1 > inputs) return error.Bad;
    const pairs = outputs - 1;
    const bonds = try a.alloc(Bond, @intCast(pairs));
    var used: u64 = 0;
    for (bonds) |*bond| {
        bond.in = try c.number();
        bond.out = try c.number();
        if (bond.in >= inputs or bond.out >= outputs or bond.out >= 64) return error.Bad;
        used |= @as(u64, 1) << @intCast(bond.out);
    }
    const streams = inputs - pairs;
    if (streams > 64) return error.Bad;
    const packed_inputs = try a.alloc(u64, @intCast(streams));
    if (streams == 1) {
        // The one input that no bond feeds.
        var in: u64 = 0;
        search: while (in < inputs) : (in += 1) {
            for (bonds) |bond| if (bond.in == in) continue :search;
            break;
        }
        packed_inputs[0] = in;
    } else for (packed_inputs) |*in| {
        in.* = try c.number();
    }
    folder.streams = streams;
    folder.outputs = outputs;
    // The output no coder takes is the folder's.
    while (folder.final < 63 and used & (@as(u64, 1) << @intCast(folder.final)) != 0) folder.final += 1;
    folder.coders = coders;
    folder.bonds = bonds;
    folder.packed_inputs = packed_inputs;

    folder.method = .graph;
    for (coders) |coder| {
        const wanted: u64 = if (coder.kind == .bcj2) 4 else 1;
        if (coder.kind == .encrypted) {
            folder.method = .encrypted;
            return folder;
        }
        if (coder.kind == .other or coder.inputs != wanted or coder.outputs != 1) folder.method = .other;
    }
    if (folder.method == .other) return folder;

    // What one decoder can stream.
    if (n == 1) {
        if (coders[0].kind.streaming()) |method| {
            folder.method = method;
            folder.props = coders[0].props;
        }
    } else if (n == 2 and streams == 1) {
        // The coder that takes the other's output is a filter on it.
        const filter: usize = @intCast(bonds[0].in);
        if (bonds[0].out == filter) return error.Bad;
        const f = coders[filter];
        const first = coders[1 - filter];
        if (f.kind == .delta and f.props.len == 1) {
            if (first.kind.streaming()) |method| {
                folder.method = method;
                folder.props = first.props;
                folder.delta = @as(u16, f.props[0]) + 1;
            }
        }
    }
    return folder;
}

fn parseStreams(a: mem.Allocator, c: *Cursor, limits: Limits) ParseError!Streams {
    var out: Streams = .{};
    var offsets: []u64 = &.{};
    var sizes: []u64 = &.{};
    var next = try c.byte();

    if (next == id.pack_info) {
        var at = try c.number();
        const n = try c.count(limits.max_archive_entries);
        offsets = try a.alloc(u64, n);
        sizes = try a.alloc(u64, n);
        next = try c.byte();
        if (next == id.size) {
            for (offsets, sizes) |*offset, *size| {
                offset.* = at;
                size.* = try c.number();
                at = std.math.add(u64, at, size.*) catch return error.Bad;
            }
            next = try c.byte();
        } else if (n != 0) return error.Bad;
        if (next == id.crc) {
            _ = try c.digests(a, n);
            next = try c.byte();
        }
        if (next != id.end) return error.Bad;
        next = try c.byte();
    }

    if (next == id.unpack_info) {
        if (try c.byte() != id.folder) return error.Bad;
        const n = try c.count(limits.max_archive_entries);
        // Folders kept elsewhere are not read.
        if (try c.byte() != 0) return error.Bad;
        out.folders = try a.alloc(Folder, n);
        var pack_stream: u64 = 0;
        // Real folders have one coder to four; this is far above that.
        var coders_left: u64 = @as(u64, limits.max_archive_entries) * 4;
        for (out.folders) |*folder| {
            folder.* = try parseFolder(a, c, &coders_left);
            if (pack_stream >= offsets.len or folder.streams > offsets.len - pack_stream) return error.Bad;
            folder.first_stream = pack_stream;
            folder.packed_offset = offsets[@intCast(pack_stream)];
            folder.packed_size = sizes[@intCast(pack_stream)];
            folder.pack_offsets = offsets[@intCast(pack_stream)..][0..@intCast(folder.streams)];
            folder.pack_sizes = sizes[@intCast(pack_stream)..][0..@intCast(folder.streams)];
            switch (folder.method) {
                .graph, .encrypted, .other => {},
                else => if (folder.streams != 1) return error.Bad,
            }
            pack_stream += folder.streams;
        }
        if (try c.byte() != id.unpack_size) return error.Bad;
        for (out.folders) |*folder| {
            for (0..@intCast(folder.outputs)) |i| {
                const size = try c.number();
                // Sizes are made into `usize` all over; none may be wider.
                if (size > std.math.maxInt(usize)) return error.TooBig;
                if (i == folder.final) folder.size = size;
                // For a graph, where each coder has one output.
                if (folder.method == .graph) @constCast(folder.coders)[i].size = size;
            }
        }
        next = try c.byte();
        if (next == id.crc) {
            for (out.folders, try c.digests(a, n)) |*folder, crc| folder.crc32 = crc;
            next = try c.byte();
        }
        if (next != id.end) return error.Bad;
        next = try c.byte();
    }

    // How many files each folder holds, and their sizes.
    const counts = try a.alloc(u64, out.folders.len);
    @memset(counts, 1);
    var total: u64 = out.folders.len;
    const has_substreams = next == id.substreams;
    if (has_substreams) {
        next = try c.byte();
        if (next == id.num_unpack_stream) {
            total = 0;
            for (counts) |*n| {
                n.* = try c.number();
                total = std.math.add(u64, total, n.*) catch return error.TooMany;
            }
            next = try c.byte();
        }
    }
    if (total > limits.max_archive_entries) return error.TooMany;
    out.parts = try a.alloc(Part, @intCast(total));
    var index: usize = 0;
    const has_sizes = has_substreams and next == id.size;
    for (out.folders, counts, 0..) |folder, n, f| {
        var offset: u64 = 0;
        for (0..@intCast(n)) |i| {
            var size = folder.size - offset;
            // Every size but the last of a folder is written.
            if (i + 1 < n) {
                if (!has_sizes) return error.Bad;
                size = try c.number();
                if (size > folder.size - offset) return error.Bad;
            }
            out.parts[index] = .{ .folder = @intCast(f), .offset = offset, .size = size, .crc32 = null };
            offset += size;
            index += 1;
        }
    }
    if (has_substreams) {
        if (has_sizes) next = try c.byte();
        // A folder of one file with its own CRC has none here.
        var unknown: usize = 0;
        for (out.folders, counts) |folder, n| {
            if (n != 1 or folder.crc32 == null) unknown += @intCast(n);
        }
        var listed: []?u32 = &.{};
        if (next == id.crc) {
            listed = try c.digests(a, unknown);
            next = try c.byte();
        }
        var used: usize = 0;
        for (out.parts) |*part| {
            const folder = out.folders[part.folder];
            if (counts[part.folder] == 1 and folder.crc32 != null) {
                part.crc32 = folder.crc32;
            } else if (used < listed.len) {
                part.crc32 = listed[used];
                used += 1;
            }
        }
        if (next != id.end) return error.Bad;
        next = try c.byte();
    } else for (out.parts) |*part| {
        part.crc32 = out.folders[part.folder].crc32;
    }
    if (next != id.end) return error.Bad;
    return out;
}

const UnpackError = lzma.Error || error{ Unsupported, Encrypted };

/// The pack stream `number` of the folder.
fn packStream(bytes: []const u8, folder: Folder, number: usize) error{Corrupt}![]const u8 {
    // Pack positions count from the end of the 32-byte signature header.
    const start = std.math.add(u64, 32, folder.pack_offsets[number]) catch return error.Corrupt;
    const size = folder.pack_sizes[number];
    if (start > bytes.len or size > bytes.len - start) return error.Corrupt;
    return bytes[@intCast(start)..][0..@intCast(size)];
}

/// Runs one streaming decoder over `input`, which unpacks to `total` bytes,
/// until `sink` has what it wants.
fn stream(gpa: mem.Allocator, method: Method, props: []const u8, input: []const u8, total: u64, max_window: u64, sink: *lzma.Sink) UnpackError!void {
    switch (method) {
        .copy => {
            if (input.len != total) return error.Corrupt;
            sink.write(input);
        },
        .lzma => try lzma.decompress(gpa, props, input, total, max_window, sink),
        .lzma2 => try lzma.decompress2(gpa, props, input, total, max_window, sink),
        .deflate => {
            var reader: std.Io.Reader = .fixed(input);
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var inflate: std.compress.flate.Decompress = .init(&reader, .raw, window);
            while (!sink.full()) {
                const byte = inflate.reader.takeByte() catch return error.Corrupt;
                sink.write(&.{byte});
            }
        },
        .bzip2 => {
            const Out = struct {
                sink: *lzma.Sink,
                pub fn write(o: @This(), data: []const u8) bzip2.Error!void {
                    o.sink.write(data);
                }
                pub fn full(o: @This()) bool {
                    return o.sink.full();
                }
            };
            try bzip2.decompress(gpa, input, Out{ .sink = sink });
        },
        .ppmd => try ppmd.decompress(gpa, props, input, total, max_window, sink),
        .graph, .encrypted, .other => unreachable,
    }
    if (!sink.full()) return error.Corrupt;
}

const Graph = struct {
    gpa: mem.Allocator,
    bytes: []const u8,
    folder: Folder,
    max_window: u64,
    /// Coders whose output has been asked for: each is used once.
    visited: [64]bool = @splat(false),

    /// The whole output of coder `number`, which the caller frees.
    fn output(g: *Graph, number: usize) UnpackError![]u8 {
        if (number >= g.folder.coders.len or g.visited[number]) return error.Corrupt;
        g.visited[number] = true;
        const coder = g.folder.coders[number];
        var first: u64 = 0;
        for (g.folder.coders[0..number]) |before| first += before.inputs;

        var inputs: [4][]const u8 = undefined;
        var owned: [4]?[]u8 = @splat(null);
        defer for (owned) |buffer| if (buffer) |b| g.gpa.free(b);
        for (0..@intCast(coder.inputs)) |k| {
            const at = first + k;
            inputs[k] = for (g.folder.bonds) |bond| {
                if (bond.in != at) continue;
                owned[k] = try g.output(@intCast(bond.out));
                break owned[k].?;
            } else for (g.folder.packed_inputs, 0..) |in, j| {
                if (in == at) break try packStream(g.bytes, g.folder, j);
            } else return error.Corrupt;
        }

        switch (coder.kind) {
            .delta, .branch => {
                if (inputs[0].len != coder.size) return error.Corrupt;
                // Filtered where it is, if it is already ours.
                const out = owned[0] orelse try g.gpa.dupe(u8, inputs[0]);
                owned[0] = null;
                errdefer g.gpa.free(out);
                switch (coder.kind) {
                    .delta => {
                        if (coder.props.len != 1) return error.Corrupt;
                        const distance = @as(usize, coder.props[0]) + 1;
                        if (out.len > distance) {
                            for (distance..out.len) |i| out[i] +%= out[i - distance];
                        }
                    },
                    .branch => |kind| {
                        // Where the program starts, if not at 0.
                        const ip: u32 = switch (coder.props.len) {
                            0 => 0,
                            4 => mem.readInt(u32, coder.props[0..4], .little),
                            else => return error.Corrupt,
                        };
                        filters.branch(kind, out, ip);
                    },
                    else => unreachable,
                }
                return out;
            },
            .bcj2 => {
                const out = try g.gpa.alloc(u8, @intCast(coder.size));
                errdefer g.gpa.free(out);
                try filters.bcj2(out, inputs[0], inputs[1], inputs[2], inputs[3]);
                return out;
            },
            .encrypted, .other => return error.Unsupported,
            else => {
                const out = try g.gpa.alloc(u8, @intCast(coder.size));
                errdefer g.gpa.free(out);
                if (out.len == 0) return out;
                var sink: lzma.Sink = .{ .out = out, .skip = 0 };
                try stream(g.gpa, coder.kind.streaming().?, coder.props, inputs[0], coder.size, g.max_window, &sink);
                return out;
            },
        }
    }
};

/// What decoding a graph folder produces in all, every stage included.
fn stageTotal(folder: Folder) u64 {
    var total: u64 = 0;
    for (folder.coders) |coder| total +|= coder.size;
    return total;
}

/// Decompresses `size` bytes at `offset` of a folder's output into a new
/// slice.
fn unpack(gpa: mem.Allocator, bytes: []const u8, folder: Folder, offset: u64, size: u64, max_window: u64) UnpackError![]u8 {
    switch (folder.method) {
        .encrypted => return error.Encrypted,
        .other => return error.Unsupported,
        else => {},
    }
    if (offset > folder.size or size > folder.size - offset) return error.Corrupt;
    if (folder.method == .graph) {
        // Every stage is held whole, so their sum is limited.
        if (stageTotal(folder) > max_window *| 2) return error.TooLarge;
        var graph: Graph = .{ .gpa = gpa, .bytes = bytes, .folder = folder, .max_window = max_window };
        const whole = try graph.output(@intCast(folder.final));
        if (offset == 0 and size == whole.len) return whole;
        defer gpa.free(whole);
        return gpa.dupe(u8, whole[@intCast(offset)..][0..@intCast(size)]);
    }
    const input = try packStream(bytes, folder, 0);

    const out = try gpa.alloc(u8, @intCast(size));
    errdefer gpa.free(out);
    var sink: lzma.Sink = .{ .out = out, .skip = offset, .delta = folder.delta };
    if (size == 0) return out;
    if (folder.method == .copy and folder.delta == 0) {
        // The file is there as it is.
        if (input.len != folder.size) return error.Corrupt;
        @memcpy(out, input[@intCast(offset)..][0..out.len]);
    } else try stream(gpa, folder.method, folder.props, input, folder.size, max_window, &sink);
    return out;
}

fn fail(diag: ?*Diagnostic, code: diagnostics.Code, name: []const u8, err: Error) Error {
    Diagnostic.report(diag, code, name, null);
    return err;
}

pub const Archive = struct {
    arena: std.heap.ArenaAllocator,
    /// Borrowed.
    bytes: []const u8,
    limits: Limits,
    /// The files that have contents, in archive order.
    entries: []const Entry,
    folders: []const Folder,
    cache: *Cache,

    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Archive {
        if (bytes.len > limits.max_archive_bytes) return fail(diag, .limit_archive_bytes, "", error.LimitExceeded);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var out: Archive = .{ .arena = undefined, .bytes = bytes, .limits = limits, .entries = &.{}, .folders = &.{}, .cache = undefined };
        parse(gpa, arena.allocator(), &out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Bad => return fail(diag, .sevenz_invalid, "", error.InvalidPublication),
            error.TooMany => return fail(diag, .limit_archive_entries, "", error.LimitExceeded),
            error.TooBig => return fail(diag, .limit_entry_bytes, "", error.LimitExceeded),
            error.Encrypted => return fail(diag, .sevenz_encrypted, "", error.Unsupported),
            error.NameTooLong => return fail(diag, .limit_name_bytes, "", error.LimitExceeded),
        };
        const cache = try arena.allocator().create(Cache);
        const blocks = try arena.allocator().alloc(std.atomic.Value(?[*]u8), out.folders.len);
        @memset(blocks, .init(null));
        cache.* = .{ .gpa = gpa, .blocks = blocks, .held = .init(0) };
        out.cache = cache;
        // Copied last: it must hold everything allocated from it.
        out.arena = arena;
        return out;
    }

    fn parse(gpa: mem.Allocator, a: mem.Allocator, out: *Archive) (ParseError || error{ Encrypted, NameTooLong })!void {
        const bytes = out.bytes;
        const limits = out.limits;
        if (bytes.len < 32 or !is7z(bytes) or bytes[6] != 0) return error.Bad;
        if (std.hash.Crc32.hash(bytes[12..32]) != mem.readInt(u32, bytes[8..12], .little)) return error.Bad;
        const offset = mem.readInt(u64, bytes[12..20], .little);
        const size = mem.readInt(u64, bytes[20..28], .little);
        // An empty archive.
        if (size == 0) return;
        if (size > max_header or offset > bytes.len - 32 or size > bytes.len - 32 - offset) return error.Bad;
        var header: []const u8 = bytes[@intCast(32 + offset)..][0..@intCast(size)];
        if (std.hash.Crc32.hash(header) != mem.readInt(u32, bytes[28..32], .little)) return error.Bad;

        var c: Cursor = .{ .data = header };
        var kind = try c.byte();
        if (kind == id.encoded_header) {
            const streams = try parseStreams(a, &c, limits);
            if (streams.folders.len != 1) return error.Bad;
            const folder = streams.folders[0];
            if (folder.size > max_header) return error.Bad;
            header = unpack(a, bytes, folder, 0, folder.size, max_header) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Encrypted => return error.Encrypted,
                else => return error.Bad,
            };
            if (folder.crc32) |crc| if (std.hash.Crc32.hash(header) != crc) return error.Bad;
            c = .{ .data = header };
            kind = try c.byte();
        }
        if (kind != id.header) return error.Bad;

        var streams: Streams = .{};
        var next = try c.byte();
        if (next == id.archive_properties) {
            while (true) {
                if (try c.byte() == id.end) break;
                _ = try c.take(try c.number());
            }
            next = try c.byte();
        }
        if (next == id.additional_streams) return error.Bad;
        if (next == id.main_streams) {
            streams = try parseStreams(a, &c, limits);
            next = try c.byte();
        }
        out.folders = streams.folders;
        if (next == id.end) return;
        if (next != id.files) return error.Bad;

        const count = try c.count(limits.max_archive_entries);
        const empty = try a.alloc(bool, count);
        @memset(empty, false);
        var names: []const u8 = &.{};
        // Each of these costs memory for every file, whatever its size in the
        // header, so a second one is refused: many of them are the way to ask
        // for a great deal of memory with few bytes.
        var had_empty = false;
        var had_names = false;
        while (true) {
            const property = try c.byte();
            if (property == id.end) break;
            var body: Cursor = .{ .data = try c.take(try c.number()) };
            switch (property) {
                id.empty_stream => {
                    if (had_empty) return error.Bad;
                    had_empty = true;
                    @memcpy(empty, try body.bits(a, count));
                },
                id.name => {
                    if (had_names or try body.byte() != 0) return error.Bad;
                    had_names = true;
                    names = body.data;
                },
                else => {},
            }
        }

        var entries: std.ArrayList(Entry) = .empty;
        var units: std.ArrayList(u16) = .empty;
        defer units.deinit(gpa);
        var part: usize = 0;
        var at: usize = 0;
        for (empty, 0..) |is_empty, number| {
            // UTF-16LE, ended by a zero.
            units.clearRetainingCapacity();
            while (at + 2 <= names.len) {
                const unit = mem.readInt(u16, names[at..][0..2], .little);
                at += 2;
                if (unit == 0) break;
                if (units.items.len == limits.max_name_bytes) return error.NameTooLong;
                try units.append(gpa, mem.nativeToLittle(u16, unit));
            }
            // Directories and empty files have no stream.
            if (is_empty) continue;
            if (part >= streams.parts.len) return error.Bad;
            const p = streams.parts[part];
            part += 1;
            var name: []const u8 = std.unicode.utf16LeToUtf8Alloc(a, units.items) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
            if (name.len > limits.max_name_bytes) name = "";
            name = try zip.safeName(a, name, number);
            try entries.append(a, .{
                .name = name,
                .size = p.size,
                .encrypted = streams.folders[p.folder].method == .encrypted,
                .folder = p.folder,
                .offset = p.offset,
                .crc32 = p.crc32,
            });
        }
        out.entries = entries.items;
    }

    pub fn deinit(a: *Archive) void {
        for (a.cache.blocks, a.folders) |*kept, folder| {
            if (kept.load(.acquire)) |data| a.cache.gpa.free(data[0..@intCast(folder.size)]);
        }
        a.arena.deinit();
        a.* = undefined;
    }

    /// The bytes of `entry`, which the caller frees with `gpa`. Bounded by
    /// `Limits.max_entry_bytes`; the checksum is checked.
    pub fn read(a: *const Archive, gpa: mem.Allocator, entry: *const Entry, diag: ?*Diagnostic) Error![]u8 {
        const name = entry.name;
        if (entry.size > a.limits.max_entry_bytes) return fail(diag, .limit_entry_bytes, name, error.LimitExceeded);
        // What comes before it in a solid folder is decompressed too.
        if (entry.offset +| entry.size > a.limits.max_inflated_bytes) return fail(diag, .limit_inflated_bytes, name, error.LimitExceeded);
        const folder = a.folders[entry.folder];
        // A graph folder is decoded whole, every stage of it, however little is wanted.
        if (folder.method == .graph and stageTotal(folder) > a.limits.max_inflated_bytes)
            return fail(diag, .limit_inflated_bytes, name, error.LimitExceeded);
        const data = if (a.keptBlock(entry)) |whole|
            try gpa.dupe(u8, whole[@intCast(entry.offset)..][0..@intCast(entry.size)])
        else
            unpack(gpa, a.bytes, folder, entry.offset, entry.size, a.limits.max_entry_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Corrupt => return fail(diag, .sevenz_invalid, name, error.CorruptEntry),
                error.TooLarge => return fail(diag, .limit_entry_bytes, name, error.LimitExceeded),
                error.Unsupported => return fail(diag, .sevenz_invalid, name, error.Unsupported),
                error.Encrypted => return fail(diag, .sevenz_encrypted, name, error.Unsupported),
            };
        errdefer gpa.free(data);
        if (entry.crc32) |crc| {
            if (std.hash.Crc32.hash(data) != crc) return fail(diag, .sevenz_invalid, name, error.CorruptEntry);
        }
        return data;
    }

    /// The whole block that holds `entry`, if it is or can now be kept.
    fn keptBlock(a: *const Archive, entry: *const Entry) ?[]const u8 {
        const folder = a.folders[entry.folder];
        const slot = &a.cache.blocks[entry.folder];
        if (slot.load(.acquire)) |data| return data[0..@intCast(folder.size)];
        // Stored data needs no keeping.
        if (folder.method == .copy and folder.delta == 0) return null;
        // A filtered block is decoded whole however little is wanted.
        if (folder.method != .graph and entry.offset + entry.size <= keep_beyond) return null;
        if (folder.size > a.limits.max_inflated_bytes) return null;
        // Room first, so that several blocks stay within the limit together.
        if (a.cache.held.fetchAdd(folder.size, .monotonic) +| folder.size > a.limits.max_solid_cache) {
            _ = a.cache.held.fetchSub(folder.size, .monotonic);
            return null;
        }
        // A failure here is left to the read of the one file, which may still
        // succeed: the damage can lie after it.
        const whole = unpack(a.cache.gpa, a.bytes, folder, 0, folder.size, a.limits.max_entry_bytes) catch {
            _ = a.cache.held.fetchSub(folder.size, .monotonic);
            return null;
        };
        if (slot.cmpxchgStrong(null, whole.ptr, .acq_rel, .acquire)) |first| {
            // Another thread was quicker.
            a.cache.gpa.free(whole);
            _ = a.cache.held.fetchSub(folder.size, .monotonic);
            return first.?[0..@intCast(folder.size)];
        }
        return whole;
    }
};

/// A 7z archive of stored files in one solid folder, for tests; the caller
/// frees it. Names are ASCII.
pub fn testArchive(gpa: mem.Allocator, files: []const [2][]const u8) ![]u8 {
    return testArchiveProps(gpa, files, "");
}

/// Like `testArchive`, with the bytes `props` (file properties: an identifier,
/// a size, the body) before the names.
fn testArchiveProps(gpa: mem.Allocator, files: []const [2][]const u8, props: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, 32);
    var total: usize = 0;
    for (files) |file| {
        try out.appendSlice(gpa, file[1]);
        total += file[1].len;
    }
    var h: std.ArrayList(u8) = .empty;
    defer h.deinit(gpa);
    try h.appendSlice(gpa, &.{ id.header, id.main_streams, id.pack_info, 0, 1, id.size });
    try testNumber(gpa, &h, total);
    try h.appendSlice(gpa, &.{ id.end, id.unpack_info, id.folder, 1, 0, 1, 1, 0, id.unpack_size });
    try testNumber(gpa, &h, total);
    try h.appendSlice(gpa, &.{ id.end, id.substreams, id.num_unpack_stream });
    try testNumber(gpa, &h, files.len);
    if (files.len > 1) {
        try h.append(gpa, id.size);
        for (files[0 .. files.len - 1]) |file| try testNumber(gpa, &h, file[1].len);
    }
    try h.appendSlice(gpa, &.{ id.crc, 1 });
    for (files) |file| try testInt(gpa, &h, u32, std.hash.Crc32.hash(file[1]));
    try h.appendSlice(gpa, &.{ id.end, id.end, id.files });
    try testNumber(gpa, &h, files.len);
    var length: usize = 1;
    for (files) |file| length += 2 * (file[0].len + 1);
    try h.appendSlice(gpa, props);
    try h.append(gpa, id.name);
    try testNumber(gpa, &h, length);
    try h.append(gpa, 0);
    for (files) |file| {
        for (file[0]) |c| try h.appendSlice(gpa, &.{ c, 0 });
        try h.appendSlice(gpa, &.{ 0, 0 });
    }
    try h.appendSlice(gpa, &.{ id.end, id.end });

    const offset = out.items.len - 32;
    try out.appendSlice(gpa, h.items);
    out.items[0..8].* = (signature ++ "\x00\x04").*;
    mem.writeInt(u64, out.items[12..20], offset, .little);
    mem.writeInt(u64, out.items[20..28], h.items.len, .little);
    mem.writeInt(u32, out.items[28..32], std.hash.Crc32.hash(h.items), .little);
    mem.writeInt(u32, out.items[8..12], std.hash.Crc32.hash(out.items[12..32]), .little);
    return out.toOwnedSlice(gpa);
}

fn testInt(gpa: mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(gpa, &bytes);
}

fn testNumber(gpa: mem.Allocator, out: *std.ArrayList(u8), value: usize) !void {
    try out.append(gpa, 0xff);
    try testInt(gpa, out, u64, value);
}

const testing = std.testing;

test "a coder with no identifier is Copy" {
    try testing.expectEqual(Kind.copy, kindOf(""));
    try testing.expectEqual(Kind.copy, kindOf("\x00"));
}

test "a block read far in is decompressed once and kept, within its limit" {
    const gpa = testing.allocator;
    const big = try gpa.alloc(u8, keep_beyond + 100);
    defer gpa.free(big);
    var prng = std.Random.DefaultPrng.init(9);
    prng.random().bytes(big);
    // Stored data is never kept; a Delta filter of nothing makes it count.
    const file = try testArchive(gpa, &.{ .{ "a", big }, .{ "b", "the end" } });
    defer gpa.free(file);
    for ([_]u64{ 0, 1 << 30 }) |cache| {
        var a = try Archive.open(gpa, file, .{ .max_solid_cache = cache }, null);
        defer a.deinit();
        for (0..2) |_| {
            const got = try a.read(gpa, &a.entries[1], null);
            defer gpa.free(got);
            try testing.expectEqualStrings("the end", got);
        }
        try testing.expectEqual(0, a.cache.held.load(.monotonic));
        // The same bytes through the Delta filter.
        const folders = try gpa.dupe(Folder, a.folders);
        defer gpa.free(folders);
        folders[0].delta = 1;
        const plain = a.folders;
        a.folders = folders;
        defer a.folders = plain;
        var entry = a.entries[1];
        entry.crc32 = null;
        var first: [7]u8 = undefined;
        for (0..2) |round| {
            const got = try a.read(gpa, &entry, null);
            defer gpa.free(got);
            if (round == 0) first = got[0..7].* else try testing.expectEqualStrings(&first, got);
        }
        try testing.expectEqual(if (cache == 0) 0 else folders[0].size, a.cache.held.load(.monotonic));
    }
}

test "a file whose bytes do not match its CRC-32 is an error, and the others read" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{ .{ "a.jpg", "first" }, .{ "b.jpg", "second" } });
    defer gpa.free(file);
    // The stored data follows the 32-byte header.
    file[32] ^= 1;
    var a = try Archive.open(gpa, file, .{}, null);
    defer a.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.CorruptEntry, a.read(gpa, &a.entries[0], &diag));
    try testing.expectEqual(diagnostics.Code.sevenz_invalid, diag.code.?);
    const second = try a.read(gpa, &a.entries[1], null);
    defer gpa.free(second);
    try testing.expectEqualStrings("second", second);
}

test "what a read decompresses is bounded by max_inflated_bytes, exactly" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{ .{ "a.jpg", "first" }, .{ "b.jpg", "second" } });
    defer gpa.free(file);
    // The second file lies behind the first: reading it decompresses 11 bytes.
    var diag: Diagnostic = .{};
    {
        var a = try Archive.open(gpa, file, .{ .max_inflated_bytes = 11 }, null);
        defer a.deinit();
        const got = try a.read(gpa, &a.entries[1], null);
        gpa.free(got);
    }
    var a = try Archive.open(gpa, file, .{ .max_inflated_bytes = 10 }, null);
    defer a.deinit();
    try testing.expectError(error.LimitExceeded, a.read(gpa, &a.entries[1], &diag));
    try testing.expectEqual(diagnostics.Code.limit_inflated_bytes, diag.code.?);
    const got = try a.read(gpa, &a.entries[0], null);
    gpa.free(got);

    // A folder of stages (here BCJ2, with four inputs) is decoded whole, every
    // stage of it, however little is wanted.
    const graph = @embedFile("testdata/f_bcj2.cb7");
    var g = try Archive.open(gpa, graph, .{}, null);
    defer g.deinit();
    try testing.expectEqual(Method.graph, g.folders[0].method);
    const stages = stageTotal(g.folders[0]);
    try testing.expect(stages > g.entries[0].offset + g.entries[0].size);
    {
        var inside = try Archive.open(gpa, graph, .{ .max_inflated_bytes = stages }, null);
        defer inside.deinit();
        const data = try inside.read(gpa, &inside.entries[0], null);
        gpa.free(data);
    }
    var outside = try Archive.open(gpa, graph, .{ .max_inflated_bytes = stages - 1 }, null);
    defer outside.deinit();
    try testing.expectError(error.LimitExceeded, outside.read(gpa, &outside.entries[0], &diag));
    try testing.expectEqual(diagnostics.Code.limit_inflated_bytes, diag.code.?);
}

test "names: the length limit, in characters of the archive" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{.{ "abcd.jpg", "x" }});
    defer gpa.free(file);
    var diag: Diagnostic = .{};
    try testing.expectError(error.LimitExceeded, Archive.open(gpa, file, .{ .max_name_bytes = 7 }, &diag));
    try testing.expectEqual(diagnostics.Code.limit_name_bytes, diag.code.?);
    var a = try Archive.open(gpa, file, .{ .max_name_bytes = 8 }, null);
    defer a.deinit();
    try testing.expectEqualStrings("abcd.jpg", a.entries[0].name);
}

test "file properties that cost memory for every file may come once" {
    const gpa = testing.allocator;
    // "Empty stream" for one file: not empty. Once is fine.
    const once = [_]u8{ id.empty_stream, 1, 0x00 };
    const good = try testArchiveProps(gpa, &.{.{ "a.jpg", "x" }}, &once);
    defer gpa.free(good);
    var a = try Archive.open(gpa, good, .{}, null);
    a.deinit();
    // A second one, and a third, are how a small header asks for a great
    // deal of memory (one array of every file's size each).
    var diag: Diagnostic = .{};
    for ([_][]const u8{ &(once ++ once), &(once ++ once ++ once) }) |props| {
        const bad = try testArchiveProps(gpa, &.{.{ "a.jpg", "x" }}, props);
        defer gpa.free(bad);
        try testing.expectError(error.InvalidPublication, Archive.open(gpa, bad, .{}, &diag));
        try testing.expectEqual(diagnostics.Code.sevenz_invalid, diag.code.?);
    }
    // Names also come once.
    const names = [_]u8{ id.name, 3, 0, 0x61, 0 };
    const twice = try testArchiveProps(gpa, &.{.{ "a.jpg", "x" }}, &names);
    defer gpa.free(twice);
    try testing.expectError(error.InvalidPublication, Archive.open(gpa, twice, .{}, &diag));
}

test "a folder's coders are bounded by the format and by the limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 65 coders: more than the format allows, so a bad archive, not a limit.
    var c: Cursor = .{ .data = &.{ 65, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    var left: u64 = 1000;
    try testing.expectError(error.Bad, parseFolder(a, &c, &left));
    // The limits allow fewer in all than the count asks for.
    c = .{ .data = &.{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    left = 3;
    try testing.expectError(error.TooMany, parseFolder(a, &c, &left));
    // 64 inputs and one more are more streams than a folder has.
    c = .{ .data = &.{ 2, 0x11, 0, 64, 1, 0x01, 0, 0, 0, 0, 0, 0, 0, 0 } };
    left = 1000;
    try testing.expectError(error.Bad, parseFolder(a, &c, &left));
    // One Copy coder is a folder; the budget is spent as it is read.
    c = .{ .data = &.{ 1, 0x01, 0, 0, 0, 0, 0, 0, 0, 0 } };
    left = 5;
    const folder = try parseFolder(a, &c, &left);
    try testing.expectEqual(Method.copy, folder.method);
    try testing.expectEqual(4, left);
}

// Written by 7-Zip 26.00 from text and from bytes full of the instructions the
// branch converters change. Every file has its CRC-32 in the archive, which
// `read` checks, so a read that succeeds gave the right bytes.
const written_by_7zip = [_][]const u8{
    @embedFile("testdata/bzip2.cb7"),   @embedFile("testdata/ppmdmem.cb7"),
    @embedFile("testdata/f_bcj.cb7"),   @embedFile("testdata/f_ppc.cb7"),
    @embedFile("testdata/f_ia64.cb7"),  @embedFile("testdata/f_arm.cb7"),
    @embedFile("testdata/f_armt.cb7"),  @embedFile("testdata/f_sparc.cb7"),
    @embedFile("testdata/f_arm64.cb7"), @embedFile("testdata/f_riscv.cb7"),
    @embedFile("testdata/f_bcj2.cb7"),
};

fn readAll(gpa: mem.Allocator, file: []const u8, limits: Limits) !void {
    var a = try Archive.open(gpa, file, limits, null);
    defer a.deinit();
    for (a.entries) |*e| {
        const data = try a.read(gpa, e, null);
        gpa.free(data);
    }
}

test "BZip2, PPMd, the branch converters and BCJ2 from 7-Zip" {
    for (written_by_7zip) |file| {
        try readAll(testing.allocator, file, .{});
        try readAll(testing.allocator, file, .{ .max_solid_cache = 0 });
    }
}

test "those archives, damaged: a read gives the right bytes or fails" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7a);
    const random = prng.random();
    var copy: [8192]u8 = undefined;
    var failed: usize = 0;
    for (written_by_7zip) |file| {
        var whole = try Archive.open(gpa, file, .{}, null);
        defer whole.deinit();
        var right: std.ArrayList([]u8) = .empty;
        defer {
            for (right.items) |d| gpa.free(d);
            right.deinit(gpa);
        }
        for (whole.entries) |*e| try right.append(gpa, try whole.read(gpa, e, null));

        for (0..300) |_| {
            @memcpy(copy[0..file.len], file);
            // The packed data, which the header's checksum does not cover.
            const header = 32 + mem.readInt(u64, file[12..20], .little);
            for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                copy[random.intRangeLessThan(usize, 32, @intCast(header))] ^= random.int(u8);
            }
            // The header may be packed too, in which case it is damaged as well.
            var a = Archive.open(gpa, copy[0..file.len], .{ .max_entry_bytes = 1 << 20 }, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    failed += 1;
                    continue;
                },
            };
            defer a.deinit();
            try testing.expectEqual(whole.entries.len, a.entries.len);
            for (a.entries, right.items) |*e, want| {
                const got = a.read(gpa, e, null) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        failed += 1;
                        continue;
                    },
                };
                defer gpa.free(got);
                // The archive's CRC-32 is what makes this so.
                try testing.expectEqualSlices(u8, want, got);
            }
        }
    }
    // Most changes of the packed data are noticed; some fall on bytes that do not matter.
    try testing.expect(failed > 500);
}

test "those archives under allocation failure" {
    // One of each way of decoding: streamed, and by stages.
    for ([_]usize{ 0, 1, 2, written_by_7zip.len - 1 }) |i| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: mem.Allocator, file: []const u8) !void {
                try readAll(gpa, file, .{});
            }
        }.run, .{written_by_7zip[i]});
    }
}

/// What 7-Zip 26.00 packed, with the name, size and CRC-32 of what is in it.
const Known = struct { file: []const u8, name: []const u8, size: u64, crc: u32 };

const known_files = [_]Known{
    // 60,000 bytes of text with a 64 KiB model of order 12: it fills up and
    // restarts many times.
    .{ .file = @embedFile("testdata/ppmd_restart.cb7"), .name = "ppmd_in.txt", .size = 60000, .crc = 0xddd937f2 },
    // 20,000 bytes with a 4 KiB dictionary (the window wraps), with the
    // literal and position parameters at their extremes and in between.
    .{ .file = @embedFile("testdata/lzma_lc0lp0pb0.cb7"), .name = "lz_in.txt", .size = 20000, .crc = 0xe23cab00 },
    .{ .file = @embedFile("testdata/lzma_lc8lp4pb4.cb7"), .name = "lz_in.txt", .size = 20000, .crc = 0xe23cab00 },
    .{ .file = @embedFile("testdata/lzma_lc1lp3pb1.cb7"), .name = "lz_in.txt", .size = 20000, .crc = 0xe23cab00 },
    // 6,000,000 bytes in six LZMA2 chunks, each of which resets the dictionary.
    .{ .file = @embedFile("testdata/lzma2_resets.cb7"), .name = "lz2_in.bin", .size = 6000000, .crc = 0x39c3a5a7 },
};

test "the decoders give the bytes that 7-Zip packed" {
    const gpa = testing.allocator;
    for (known_files) |k| {
        var a = try Archive.open(gpa, k.file, .{}, null);
        defer a.deinit();
        try testing.expectEqual(1, a.entries.len);
        try testing.expectEqualStrings(k.name, a.entries[0].name);
        try testing.expectEqual(k.size, a.entries[0].size);
        const data = try a.read(gpa, &a.entries[0], null);
        defer gpa.free(data);
        // Not only the archive's own CRC-32, which `read` has checked.
        try testing.expectEqual(k.crc, std.hash.Crc32.hash(data));
    }
}

test "PPMd and LZMA output depends on the packed stream, from its first bytes on" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x51);
    const random = prng.random();
    for ([_]Known{ known_files[0], known_files[2] }) |k| {
        var a = try Archive.open(gpa, k.file, .{}, null);
        defer a.deinit();
        const folder = a.folders[0];
        const packed_bytes = try gpa.dupe(u8, try packStream(k.file, folder, 0));
        defer gpa.free(packed_bytes);
        const out = try gpa.alloc(u8, @intCast(k.size));
        defer gpa.free(out);
        for (0..300) |round| {
            const at = if (round < 150) 5 + round else random.uintLessThan(usize, packed_bytes.len);
            const bit = @as(u8, 1) << @intCast(random.uintLessThan(u4, 8));
            packed_bytes[at] ^= bit;
            defer packed_bytes[at] ^= bit;
            var sink: lzma.Sink = .{ .out = out, .skip = 0 };
            check: {
                stream(gpa, folder.method, folder.props, packed_bytes, folder.size, 1 << 20, &sink) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => break :check,
                };
                // It decoded: then not to the same bytes (a flipped bit of the
                // last few bytes of the stream may make no difference).
                if (at + 8 < packed_bytes.len) try testing.expect(std.hash.Crc32.hash(out) != k.crc);
            }
        }
    }
}

test "a part from the middle of a block that outgrows its window" {
    const gpa = testing.allocator;
    // PPMd, LZMA with a 4 KiB dictionary, and LZMA2 with a reset every MiB.
    for ([_]usize{ 0, 2, 4 }) |i| {
        const k = known_files[i];
        var a = try Archive.open(gpa, k.file, .{}, null);
        defer a.deinit();
        const folder = a.folders[0];
        const whole = try unpack(gpa, k.file, folder, 0, folder.size, 1 << 28);
        defer gpa.free(whole);
        for ([_][2]u64{ .{ 1, 100 }, .{ 4095, 3 }, .{ 4096, 4097 }, .{ 12345, 5000 }, .{ 1048575, 3 }, .{ 2097151, 2 }, .{ folder.size - 7, 7 } }) |part| {
            if (part[0] + part[1] > folder.size) continue;
            const got = try unpack(gpa, k.file, folder, part[0], part[1], 1 << 28);
            defer gpa.free(got);
            try testing.expectEqualSlices(u8, whole[@intCast(part[0])..][0..@intCast(part[1])], got);
        }
    }
}
