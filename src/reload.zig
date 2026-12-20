//! What a reload of the configuration file has to do (docs/decisions/0090). The file is taken whole or not at all:
//! when only the sources differ they are swapped in while the server runs, and anything else needs a restart, which
//! reads the whole file again. Pure: two loaded configurations in, a decision out.

const std = @import("std");
const config = @import("config.zig");

pub const Plan = enum {
    /// Nothing differs from what is running.
    unchanged,
    /// Only sources that can be changed while running differ.
    sources,
    /// Something that is read only at start differs.
    restart,
};

/// `running` is what the process started with; `current` the sources in use now (edits may have replaced them).
pub fn plan(running: *const config.Config, current: []const config.Source, next: *const config.Config) Plan {
    inline for (@typeInfo(config.Config).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "arena") or std.mem.eql(u8, name, "sources")) continue;
        if (!deepEql(@FieldType(config.Config, name), @field(running, name), @field(next, name))) return .restart;
    }
    // Sources that services were set up for at start: their folders and archives are opened then.
    if (!sameBound(running.sources, next.sources)) return .restart;
    return if (deepEql([]const config.Source, current, next.sources)) .unchanged else .sources;
}

fn boundAtStart(s: config.Source) bool {
    if (std.mem.eql(u8, s.kind, "zim")) return true;
    return s.optionBool("serve_originals") orelse false;
}

fn sameBound(a: []const config.Source, b: []const config.Source) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and !boundAtStart(a[i])) i += 1;
        while (j < b.len and !boundAtStart(b[j])) j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (!deepEql(config.Source, a[i], b[j])) return false;
        i += 1;
        j += 1;
    }
}

/// Equality by value: slices and pointers are followed.
fn deepEql(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .one) return deepEql(p.child, a.*, b.*);
            if (a.len != b.len) return false;
            for (a, b) |x, y| if (!deepEql(p.child, x, y)) return false;
            return true;
        },
        .array => |info| {
            for (a, b) |x, y| if (!deepEql(info.child, x, y)) return false;
            return true;
        },
        .optional => |o| {
            const x = a orelse return b == null;
            const y = b orelse return false;
            return deepEql(o.child, x, y);
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| if (!deepEql(@FieldType(T, name), @field(a, name), @field(b, name))) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |x, tag| return deepEql(@TypeOf(x), x, @field(b, @tagName(tag))),
            }
        },
        else => return a == b,
    }
}

const testing = std.testing;

test "only a change of ordinary sources is applied while running" {
    var d: config.Diagnostic = .{};
    const base = "[search]\ntitle_weight = 3\n[[source]]\nname = \"a\"\nkind = \"files\"\npath = \"/x\"\n";
    const cases = [_]struct { text: []const u8, want: Plan }{
        .{ .text = "# a comment\n" ++ base, .want = .unchanged },
        .{ .text = base ++ "[[source]]\nname = \"b\"\nkind = \"files\"\npath = \"/y\"\n", .want = .sources },
        .{ .text = base ++ "boost = 200\n", .want = .sources },
        .{ .text = "[search]\ntitle_weight = 4\n[[source]]\nname = \"a\"\nkind = \"files\"\npath = \"/x\"\n", .want = .restart },
        .{ .text = base ++ "serve_originals = true\n", .want = .restart },
        .{ .text = base ++ "[[source]]\nname = \"z\"\nkind = \"zim\"\npath = \"/z\"\n", .want = .restart },
    };
    var running = try config.loadFromSlice(testing.allocator, "t", base, &d);
    defer running.deinit();
    for (cases) |c| {
        var next = try config.loadFromSlice(testing.allocator, "t", c.text, &d);
        defer next.deinit();
        try testing.expectEqual(c.want, plan(&running, running.sources, &next));
    }
}
