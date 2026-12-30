//! The music templates that come with dksearch: chant for Gregorio, with invented melodies to replace, and a four-part
//! hymn for MuseScore, and a starting score in each of the eight Byzantine modes for Neanes.
pub const Score = struct { name: []const u8, title: []const u8, data: []const u8 };

pub const all = [_]Score{
    .{ .name = "antiphon.gabc", .title = "Chant: antiphon", .data = @embedFile("scores/antiphon.gabc") },
    .{ .name = "psalm-verses.gabc", .title = "Chant: psalm verses", .data = @embedFile("scores/psalm-verses.gabc") },
    .{ .name = "hymn.gabc", .title = "Chant: hymn", .data = @embedFile("scores/hymn.gabc") },
    .{ .name = "hymn-four-parts.musicxml", .title = "Modern notation: hymn in four parts", .data = @embedFile("scores/hymn-four-parts.musicxml") },
    .{ .name = "byzantine-mode-1.byzx", .title = "Byzantine chant: First Mode", .data = @embedFile("scores/byzantine-mode-1.byzx") },
    .{ .name = "byzantine-mode-2.byzx", .title = "Byzantine chant: Second Mode", .data = @embedFile("scores/byzantine-mode-2.byzx") },
    .{ .name = "byzantine-mode-3.byzx", .title = "Byzantine chant: Third Mode", .data = @embedFile("scores/byzantine-mode-3.byzx") },
    .{ .name = "byzantine-mode-4.byzx", .title = "Byzantine chant: Fourth Mode", .data = @embedFile("scores/byzantine-mode-4.byzx") },
    .{ .name = "byzantine-mode-5.byzx", .title = "Byzantine chant: Plagal of the First Mode", .data = @embedFile("scores/byzantine-mode-5.byzx") },
    .{ .name = "byzantine-mode-6.byzx", .title = "Byzantine chant: Plagal of the Second Mode", .data = @embedFile("scores/byzantine-mode-6.byzx") },
    .{ .name = "byzantine-mode-7.byzx", .title = "Byzantine chant: Grave Mode", .data = @embedFile("scores/byzantine-mode-7.byzx") },
    .{ .name = "byzantine-mode-8.byzx", .title = "Byzantine chant: Plagal of the Fourth Mode", .data = @embedFile("scores/byzantine-mode-8.byzx") },
};

test "the Byzantine scores are read as scores, each in its own mode" {
    const std = @import("std");
    const byzantine = @import("byzantine.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var seen: u8 = 0;
    for (all) |score| {
        if (!std.mem.endsWith(u8, score.name, ".byzx")) continue;
        seen += 1;
        const words = try byzantine.words(arena.allocator(), score.data);
        try std.testing.expect(std.mem.indexOf(u8, words, "Words to be replaced; the melody too.") != null);
        const parsed = try std.json.parseFromSliceLeaky(struct { staff: struct { elements: []const struct { elementType: []const u8, mode: u8 = 0 } } }, arena.allocator(), score.data, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(seen, parsed.staff.elements[1].mode);
    }
    try std.testing.expectEqual(@as(u8, 8), seen);
}
