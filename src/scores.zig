//! The music templates that come with dksearch: chant for Gregorio, with invented melodies to replace, and a four-part
//! hymn for MuseScore.
pub const Score = struct { name: []const u8, title: []const u8, data: []const u8 };

pub const all = [_]Score{
    .{ .name = "antiphon.gabc", .title = "Chant: antiphon", .data = @embedFile("scores/antiphon.gabc") },
    .{ .name = "psalm-verses.gabc", .title = "Chant: psalm verses", .data = @embedFile("scores/psalm-verses.gabc") },
    .{ .name = "hymn.gabc", .title = "Chant: hymn", .data = @embedFile("scores/hymn.gabc") },
    .{ .name = "hymn-four-parts.musicxml", .title = "Modern notation: hymn in four parts", .data = @embedFile("scores/hymn-four-parts.musicxml") },
};
