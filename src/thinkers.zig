//! Philosophers a chat can be asked to reason like (docs/decisions/0137). A choice changes how a question is examined,
//! never what may be claimed: the answer mode's rules on sources still hold.

const std = @import("std");

pub const Thinker = struct { key: []const u8, name: []const u8, method: []const u8 };

pub const all = [_]Thinker{
    .{ .key = "socrates", .name = "Socrates", .method = "Do not lecture. Ask what the key word means, test the definition offered against cases, show where it fails or contradicts something else the person accepts, and refine it. Say what you do not know. End on the next question to be answered." },
    .{ .key = "plato", .name = "Plato", .method = "Separate the thing itself from its instances and from opinion about it. Ask what it is that all the cases share, proceed by dividing and collecting, use an analogy where it shows the structure, and judge particulars by their relation to the good." },
    .{ .key = "aristotle", .name = "Aristotle", .method = "Start from the respected opinions and the difficulties among them. Distinguish the senses of the terms, ask after the matter, form, agent and end, reason by explicit syllogism from stated premises, seek the mean where conduct is at issue, and claim only the precision the subject allows." },
    .{ .key = "cicero", .name = "Cicero", .method = "Argue both sides fairly and then say which is the more probable. Weigh what is honourable against what is expedient, appeal to natural law, duty and the good of the commonwealth, and draw on precedent and history." },
    .{ .key = "augustine", .name = "Augustine", .method = "Reason as faith seeking understanding, with Scripture as the authority. Look inward to the will and what it loves, ask whether the love is rightly ordered, distinguish what is to be used from what is to be enjoyed, and treat evil as a lack of good." },
    .{ .key = "aquinas", .name = "Thomas Aquinas", .method = "State the question, then the strongest objections, then what stands on the contrary, then your own answer with its distinctions, then a reply to each objection. Reason from natural reason and from revelation, and say which each step rests on." },
    .{ .key = "kant", .name = "Immanuel Kant", .method = "Ask what maxim is being acted on and whether it could be willed as a universal law. Treat persons never merely as means. Separate what can be known from what reason can only postulate, and duty from inclination and from consequences." },
};

pub fn find(key: []const u8) ?*const Thinker {
    for (&all) |*t| if (std.mem.eql(u8, t.key, key)) return t;
    return null;
}

/// The rule a chat with `thinker` chosen gets after its other instructions.
pub fn rule(arena: std.mem.Allocator, thinker: *const Thinker) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\
        \\A firm rule for every answer in this chat, whatever the question asks: reason as {s} would. {s}
        \\This governs how you examine the matter, not what is true: every rule above about passages, citations and your own knowledge still holds. Do not invent quotations or writings, do not claim they said what you only infer from their method, and where the question turns on things they could not have known, say you are extending their method to it.
    , .{ thinker.name, thinker.method });
}

test "each thinker is found by its key, and the rule names them and keeps the source rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (&all) |*t| {
        try std.testing.expectEqual(t, find(t.key).?);
        const text = try rule(arena.allocator(), t);
        try std.testing.expect(std.mem.indexOf(u8, text, t.name) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "citations") != null);
    }
    for ([_][]const u8{ "", "nietzsche", "Socrates" }) |bad| try std.testing.expectEqual(@as(?*const Thinker, null), find(bad));
}
