#!/bin/sh
# BUG-080: the module this package exports must not carry an optimize mode (or a target) of its
# own, or a program that imports it is built ReleaseFast with a Debug parser.
# tests/consumer.sh ZIG (run by `zig build test`): configures a small consumer of this package,
# which asks the imported module what it was given.
zig=$1
[ -n "$zig" ] || { echo "usage: consumer.sh ZIG" >&2; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd) || exit 1
mkdir -p "$repo/.zig-cache" || exit 1
dir=$(mktemp -d "$repo/.zig-cache/consumer.XXXXXX") || exit 1
trap 'rm -rf "$dir"' EXIT
# BUG-081: the scripts the documentation sends a reader to are part of the package.
grep -q '"scripts"' "$repo/build.zig.zon" || { echo "build.zig.zon: .paths lacks scripts" >&2; exit 1; }
cat >"$dir/build.zig.zon" <<'EOF'
.{
    .name = .consumer,
    .fingerprint = 0x705b3727f2550d0e,
    .version = "0.0.0",
    .dependencies = .{ .xml = .{ .path = "../.." } },
    .paths = .{ "build.zig", "build.zig.zon" },
}
EOF
cat >"$dir/build.zig" <<'EOF'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const mod = b.dependency("xml", .{}).module("xml");
    if (mod.optimize != null) {
        std.debug.print("the xml module sets its own optimize mode: a consumer's mode is ignored\n", .{});
        std.process.exit(1);
    }
    if (mod.resolved_target != null) {
        std.debug.print("the xml module sets its own target\n", .{});
        std.process.exit(1);
    }
}
EOF
cd "$dir" && "$zig" build --cache-dir "$dir/cache" 2>&1
