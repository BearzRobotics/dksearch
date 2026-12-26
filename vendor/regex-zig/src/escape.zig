// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Turning text into a pattern that matches exactly that text.

const std = @import("std");
const Dialect = @import("parse.zig").Dialect;

/// The characters that are special outside a bracket expression.
fn special(dialect: Dialect) []const u8 {
    return switch (dialect) {
        // In BRE `( ) { } + ? |` are ordinary and a backslash makes them special.
        .posix_bre => "\\.*[]^$",
        .posix_ere => "\\.+*?()|[]{}^$",
        // `#` and white space matter under the `x` flag.
        .perl, .oniguruma, .pcre, .rust => "\\.+*?()|[]{}^$#",
    };
}

/// A pattern in `dialect` that matches `text` and nothing else, under any of
/// the `ignore_case`, `multi_line`, `dot_all` and `extended` options (the last
/// two POSIX dialects have no `extended`). The caller owns the result.
pub fn escape(gpa: std.mem.Allocator, text: []const u8, dialect: Dialect) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const extended = dialect != .posix_bre and dialect != .posix_ere;
    for (text) |c| {
        if (extended and std.ascii.isWhitespace(c)) {
            // A backslash before a newline or tab is not a literal everywhere.
            var buf: [4]u8 = undefined;
            try out.appendSlice(gpa, std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{c}) catch unreachable);
            continue;
        }
        if (std.mem.indexOfScalar(u8, special(dialect), c) != null) try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}
