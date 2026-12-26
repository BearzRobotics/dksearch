// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Compiled program for the backtracking VM, and the compiler from the AST.

const std = @import("std");
const ast = @import("ast.zig");
const parse = @import("parse.zig");
const ByteSet = @import("byteset.zig").ByteSet;
const utf8 = @import("utf8.zig");
const unicode = @import("unicode.zig");

pub const unset = std.math.maxInt(usize);
const unresolved = std.math.maxInt(u32);

/// A set that needs more byte sequences than this is matched with `cp_class`
/// instead (see ADR 0001, section 10).
const max_inline_sequences = 16;

/// Bounds the compiler's own work. A counted repeat compiles its body once per
/// copy, and a body can hold many nodes that emit nothing, so the limit on
/// emitted instructions does not by itself bound compile time.
const work_per_instruction = 16;
const min_work = 1 << 18;

pub const VerbKind = enum { commit, prune, skip, then, mark };

pub const Inst = union(enum) {
    byte: u8,
    any, // any byte except '\n'
    any_nl, // any byte
    set: u32, // index into Program.sets
    /// utf8 mode: decode one scalar value and test it against Program.cp_sets[n].
    /// Used for sets too large to be worth lowering to byte sequences.
    cp_class: u32,
    /// Try `first`; on failure resume at `second`.
    split: struct { first: u32, second: u32 },
    jmp: u32,
    /// regs[n] = current position (restored on backtrack).
    save: u32,
    /// Backtracker only: capture group `group` closes. Publishes the start held
    /// in regs[pending] and the current position together, so a
    /// back-reference inside the group still sees the previous capture.
    close_group: struct { group: u32, pending: u32 },
    assertion: ast.Assertion,
    backref: struct { index: u32, ignore_case: bool },
    /// Push a barrier; the body runs as an atomic unit.
    atomic_start,
    atomic_end,
    /// Look-around body. For negative looks `end` is where matching resumes
    /// when the body fails; `cond` makes `end` the branch for a condition that
    /// does not hold.
    look_start: struct { negate: bool, end: u32, cond: bool = false },
    look_end,
    /// Move back `n` bytes (look-behind of fixed width), failing at text start.
    back: u32,
    /// Loop guard for bodies that can match empty: regs[slot] = position.
    mark: u32,
    /// If no progress since `mark`, fall through to the loop exit; else jump.
    loop_end: struct { slot: u32, target: u32 },
    match,
    // The rest serve the .pcre dialect only.
    /// `split` between two branches of alternation `alt`, which holds a (*THEN).
    split_alt: struct { first: u32, second: u32, alt: u32 },
    /// Entry of such an alternation.
    alt_mark: u32,
    /// Acts when backtracked to. `id` is the alternation for THEN, the name
    /// (0 = none) for MARK and SKIP.
    verb: struct { kind: VerbKind, id: u32 = 0 },
    /// (*ACCEPT), after the open groups have been closed.
    accept,
    /// Run the code at `target` until group `group` closes, then come back.
    call: struct { target: u32, group: u32 },
    /// Entry of a non-atomic assertion.
    na_look_start,
    /// Go on if one of the groups in lists[list] is set, else to `other`.
    cond_group: struct { list: u32, other: u32 },
    /// Go on inside a call (of a group in lists[list], if any), else to `other`.
    cond_call: struct { list: u32, other: u32 },
    /// Step back this many characters (look-behind).
    back_chars: u32,
    /// Step back between `min` and `max` characters, longest first.
    back_range: struct { min: u32, max: u32 },
    /// Fail unless the position is the one `mark`ed in regs[n].
    at_mark: u32,
    /// Return to the position `mark`ed in regs[n].
    goto_mark: u32,
    /// Fail unless what was matched since regs[n] is a script run.
    script_check: u32,
    /// Match what follows against a group of lists[list], whose end becomes
    /// the end of the text. regs[slot] and [slot+1] keep where to come back to.
    scan_start: struct { list: u32, slot: u32 },
    scan_end: u32,
};

/// Which matching engine runs a pattern (docs/decisions/0002-matching-engines.md).
pub const Engine = enum {
    /// Pike VM when the pattern allows it, otherwise the backtracker.
    auto,
    backtrack,
    pike,
    /// Lazy DFA for the match span, Pike VM for captures. Only patterns whose
    /// assertions a DFA can evaluate qualify (see dfaEligible).
    dfa,
};

/// What the compiler needs beyond the AST.
pub const Settings = struct {
    utf8: bool = false,
    unicode: bool = false,
    /// Leftmost-longest instead of leftmost-first (POSIX syntaxes).
    longest: bool = false,
    engine: Engine = .auto,
};

/// The byte-at-a-time program for the Pike VM: only `byte`, `any`, `any_nl`,
/// `set`, `split`, `jmp`, `save`, `assertion` and `match` instructions.
pub const Nfa = struct {
    insts: []const Inst,
    sets: []const ByteSet,

    /// How many instructions can hold a thread: the consuming ones and
    /// `match`. Each is in a thread list at most once.
    pub fn threadSlots(n: Nfa) usize {
        var count: usize = 0;
        for (n.insts) |i| switch (i) {
            .byte, .any, .any_nl, .set, .match => count += 1,
            else => {},
        };
        return count;
    }

    pub fn deinit(n: Nfa, gpa: std.mem.Allocator) void {
        gpa.free(n.insts);
        gpa.free(n.sets);
    }
};

pub const Program = struct {
    insts: []const Inst,
    /// Bytes a match can start with, or null when the pattern can match the
    /// empty string (or the set cannot be bounded). Used to skip start
    /// positions without running the VM.
    first_bytes: ?ByteSet,
    sets: []const ByteSet,
    cp_sets: []const []const utf8.CpRange,
    group_count: u32,
    reg_count: u32,
    names: []const parse.Name,
    /// Matching is over UTF-8: start positions inside a character are skipped.
    utf8: bool,
    /// `\b` and case-insensitive back-references follow Unicode.
    unicode: bool,
    longest: bool,
    /// The engine `find` uses: .backtrack, .pike or .dfa, never .auto.
    engine: Engine,
    nfa: ?Nfa,
    /// The same pattern compiled right to left, for the DFA that finds where
    /// a match starts. Set exactly when engine is .dfa.
    reverse_nfa: ?Nfa,
    /// Bytes every match starts with (a case-sensitive literal prefix), or
    /// empty. Lets the DFA jump to the next occurrence with a substring search.
    literal_prefix: []const u8,
    /// The pattern contains `$` or `\Z`, which match before a final newline.
    /// The DFA treats them as end of text, so a haystack that ends in a
    /// newline is searched with the Pike VM instead.
    final_newline_assertion: bool,
    /// Group lists of the conditions and scans.
    lists: []const []const u32 = &.{},
    has_calls: bool = false,
    has_scan: bool = false,
    not_empty: bool = false,
    not_empty_at_start: bool = false,

    pub fn deinit(prog: Program, gpa: std.mem.Allocator) void {
        freeLists(gpa, prog.lists);
        if (prog.nfa) |n| n.deinit(gpa);
        if (prog.reverse_nfa) |n| n.deinit(gpa);
        gpa.free(prog.literal_prefix);
        gpa.free(prog.insts);
        gpa.free(prog.sets);
        for (prog.cp_sets) |s| gpa.free(s);
        gpa.free(prog.cp_sets);
        for (prog.names) |n| gpa.free(n.name);
        gpa.free(prog.names);
    }
};

fn freeLists(gpa: std.mem.Allocator, lists: []const []const u32) void {
    for (lists) |l| gpa.free(l);
    gpa.free(lists);
}

/// What the compiler keeps for the .pcre constructs.
const Extra = struct {
    info: parse.PcreInfo,
    lists: std.ArrayList([]const u32) = .empty,
    /// Where each group's code starts, once it has been emitted.
    group_pc: []u32,
    /// Call instructions waiting for their target.
    calls: std.ArrayList(u32) = .empty,
    /// The names of MARK and SKIP; a name's id is its index plus one.
    names: std.ArrayList([]const u8) = .empty,
    /// The alternation a (*THEN) here belongs to (0 = none).
    alt: u32 = 0,
    alts: u32 = 0,
    /// Set inside an assertion: the jumps (*ACCEPT) makes to its end.
    accepts: ?*std.ArrayList(u32) = null,
    has_scan: bool = false,

    fn deinit(x: *Extra, gpa: std.mem.Allocator) void {
        for (x.lists.items) |l| gpa.free(l);
        x.lists.deinit(gpa);
        x.calls.deinit(gpa);
        x.names.deinit(gpa);
        gpa.free(x.group_pc);
    }
};

const Compiler = struct {
    gpa: std.mem.Allocator,
    limits: parse.Limits,
    insts: std.ArrayList(Inst) = .empty,
    sets: std.ArrayList(ByteSet) = .empty,
    cp_sets: std.ArrayList([]const utf8.CpRange) = .empty,
    /// The AST slice each entry of cp_sets was copied from, so a node that is
    /// compiled several times (a repeat body) shares one copy.
    cp_sources: std.ArrayList([]const utf8.CpRange) = .empty,
    loop_slots: u32 = 0,
    group_count: u32,
    utf8: bool,
    /// Compile for the Pike VM (see Nfa) instead of the backtracker.
    nfa: bool = false,
    /// Compile the pattern right to left (the DFA that finds match starts).
    reverse: bool = false,
    depth: u32 = 0,
    /// AST nodes compiled so far, counting every copy.
    work: usize = 0,
    diag: *parse.Diagnostic,
    /// Set when compiling a .pcre pattern.
    pcre: ?*Extra = null,

    fn newSlot(c: *Compiler) u32 {
        // After the captures and the pending group starts.
        const slot = 2 * (c.group_count + 1) + c.group_count + c.loop_slots;
        c.loop_slots += 1;
        return slot;
    }

    fn addList(c: *Compiler, groups: []const u32) parse.Error!u32 {
        const x = c.pcre.?;
        const copy = try c.gpa.dupe(u32, groups);
        errdefer c.gpa.free(copy);
        try x.lists.append(c.gpa, copy);
        return @intCast(x.lists.items.len - 1);
    }

    fn nameId(c: *Compiler, name: []const u8) parse.Error!u32 {
        if (name.len == 0) return 0;
        const x = c.pcre.?;
        for (x.names.items, 1..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        try x.names.append(c.gpa, name);
        return @intCast(x.names.items.len);
    }

    fn compileVerb(c: *Compiler, v: ast.Verb) parse.Error!void {
        const x = c.pcre.?;
        switch (v.kind) {
            .commit => _ = try c.emit(.{ .verb = .{ .kind = .commit } }),
            .prune => _ = try c.emit(.{ .verb = .{ .kind = .prune } }),
            .then => _ = try c.emit(.{ .verb = .{ .kind = .then, .id = x.alt } }),
            .skip => _ = try c.emit(.{ .verb = .{ .kind = .skip, .id = try c.nameId(v.name) } }),
            .mark => _ = try c.emit(.{ .verb = .{ .kind = .mark, .id = try c.nameId(v.name) } }),
            .accept => {
                for (v.groups) |g| _ = try c.emit(.{ .close_group = .{ .group = g, .pending = 2 * (c.group_count + 1) + (g - 1) } });
                if (x.accepts) |jumps| {
                    try jumps.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                } else _ = try c.emit(.accept);
            },
        }
    }

    fn compileCond(c: *Compiler, cond: ast.Cond) parse.Error!void {
        var test_at: ?u32 = null;
        switch (cond.when) {
            .always => return c.compile(cond.yes),
            .never => test_at = try c.emit(.{ .jmp = 0 }),
            .groups => |g| test_at = try c.emit(.{ .cond_group = .{ .list = try c.addList(g), .other = 0 } }),
            .recursion => |g| test_at = try c.emit(.{ .cond_call = .{ .list = try c.addList(g), .other = 0 } }),
            .look => |node| test_at = try c.compileAssertion(node.look, true),
        }
        // `.never` leaves its first branch unreachable but callable (DEFINE).
        try c.compile(cond.yes);
        const skip = try c.emit(.{ .jmp = 0 });
        const other = c.here();
        try c.compile(cond.no);
        c.insts.items[skip] = .{ .jmp = c.here() };
        switch (c.insts.items[test_at.?]) {
            .jmp => c.insts.items[test_at.?] = .{ .jmp = other },
            .cond_group => |*t| t.other = other,
            .cond_call => |*t| t.other = other,
            .look_start => |*t| t.end = other,
            else => unreachable,
        }
    }

    /// The branches of a .pcre look-around. Returns where the one instruction
    /// that opens it is, when it has one.
    fn compileAssertion(c: *Compiler, l: ast.Look, cond: bool) parse.Error!?u32 {
        const x = c.pcre.?;
        var start: ?u32 = null;
        var slot: u32 = 0;
        if (l.atomic) {
            start = try c.emit(.{ .look_start = .{ .negate = l.negate, .end = 0, .cond = cond } });
        } else {
            // (*THEN) does not get out of a non-atomic assertion either.
            _ = try c.emit(.na_look_start);
            if (l.ahead) {
                slot = c.newSlot();
                _ = try c.emit(.{ .mark = slot });
            }
        }
        var jumps: std.ArrayList(u32) = .empty;
        defer jumps.deinit(c.gpa);
        const accepts = x.accepts;
        const alt = x.alt;
        x.accepts = &jumps;
        x.alt = 0;
        defer {
            x.accepts = accepts;
            x.alt = alt;
        }
        if (l.ahead) {
            try c.compile(l.sub);
        } else {
            const alts: []const *const ast.Node = switch (l.sub.*) {
                .alt => |a| a,
                else => &.{l.sub},
            };
            try c.compileBranches(alts, true, containsThen(l.sub));
        }
        const end = c.here();
        for (jumps.items) |j| c.insts.items[j] = .{ .jmp = end };
        if (l.atomic) {
            _ = try c.emit(.look_end);
            if (!cond) c.insts.items[start.?] = .{ .look_start = .{ .negate = l.negate, .end = c.here() } };
        } else if (l.ahead) {
            _ = try c.emit(.{ .goto_mark = slot });
        }
        return start;
    }

    /// Alternatives in priority order, each preceded by its step back when
    /// they are those of a look-behind.
    fn compileBranches(c: *Compiler, alts: []const *const ast.Node, behind: bool, then: bool) parse.Error!void {
        const x = c.pcre.?;
        var jumps: std.ArrayList(u32) = .empty;
        defer jumps.deinit(c.gpa);
        const outer = x.alt;
        var id: u32 = 0;
        if (then and alts.len > 1) {
            x.alts += 1;
            id = x.alts;
            x.alt = id;
            _ = try c.emit(.{ .alt_mark = id });
        }
        defer x.alt = outer;
        for (alts, 0..) |alt, i| {
            const last = i + 1 == alts.len;
            var split: u32 = undefined;
            if (!last) split = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const body = c.here();
            if (behind) {
                const w = charWidth(alt, x.info.group_nodes, 0) orelse
                    return c.invalid("length of lookbehind assertion is not limited");
                if (w.min == w.max) {
                    if (w.max > std.math.maxInt(u16)) return c.invalid("lookbehind assertion is too long");
                    _ = try c.emit(.{ .back_chars = w.min });
                    try c.compile(alt);
                } else {
                    if (w.max > max_lookbehind) return c.invalid("branch too long in variable-length lookbehind assertion");
                    const slot = c.newSlot();
                    _ = try c.emit(.{ .mark = slot });
                    _ = try c.emit(.{ .back_range = .{ .min = w.min, .max = w.max } });
                    try c.compile(alt);
                    _ = try c.emit(.{ .at_mark = slot });
                }
            } else try c.compile(alt);
            if (!last) {
                try jumps.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                c.insts.items[split] = if (id != 0)
                    .{ .split_alt = .{ .first = body, .second = c.here(), .alt = id } }
                else
                    .{ .split = .{ .first = body, .second = c.here() } };
            }
        }
        for (jumps.items) |j| c.insts.items[j] = .{ .jmp = c.here() };
    }

    /// The code of every group that is called but stands in no code that was
    /// emitted (under `{0}`), then the targets of the calls.
    fn finishCalls(c: *Compiler) parse.Error!void {
        const x = c.pcre.?;
        var i: usize = 0;
        while (i < x.calls.items.len) : (i += 1) {
            const g = c.insts.items[x.calls.items[i]].call.group;
            if (g != 0 and x.group_pc[g - 1] == unresolved) try c.compile(x.info.group_nodes[g - 1].?);
        }
        for (x.calls.items) |at| {
            const g = c.insts.items[at].call.group;
            // The whole pattern starts after the instruction that saves the start.
            c.insts.items[at].call.target = if (g == 0) 1 else x.group_pc[g - 1];
        }
    }

    fn emit(c: *Compiler, i: Inst) parse.Error!u32 {
        if (c.insts.items.len >= c.limits.max_program_len) {
            c.diag.* = .{ .pos = 0, .message = "compiled program too large", .kind = .limit };
            return error.LimitExceeded;
        }
        try c.insts.append(c.gpa, i);
        return @intCast(c.insts.items.len - 1);
    }

    fn here(c: *Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    fn unsupported(c: *Compiler, msg: []const u8) parse.Error {
        c.diag.* = .{ .pos = 0, .message = msg };
        return error.Unsupported;
    }

    /// A .pcre pattern only the compiler can find fault with.
    fn invalid(c: *Compiler, msg: []const u8) parse.Error {
        c.diag.* = .{ .pos = 0, .message = msg };
        return error.InvalidPattern;
    }

    fn compile(c: *Compiler, n: *const ast.Node) parse.Error!void {
        c.depth += 1;
        defer c.depth -= 1;
        // The parser enforces max_depth. One of its levels is at most three
        // tree levels (group, alternation, sequence), so this is only a
        // backstop and never fails for a pattern the parser accepted.
        if (c.depth > c.limits.max_depth *| 3 +| 8) {
            c.diag.* = .{ .pos = 0, .message = "pattern nesting too deep", .kind = .limit };
            return error.LimitExceeded;
        }
        c.work += 1;
        if (c.work > @max(c.limits.max_program_len *| work_per_instruction, min_work)) {
            c.diag.* = .{ .pos = 0, .message = "pattern expands to too much compile work", .kind = .limit };
            return error.LimitExceeded;
        }
        switch (n.*) {
            .empty => {},
            .byte => |b| _ = try c.emit(.{ .byte = b }),
            .any => |nl| if (c.utf8) try c.compileAnyUtf8(nl) else {
                _ = try c.emit(if (nl) .any_nl else .any);
            },
            .cp_set => |ranges| try c.emitRanges(ranges),
            .set => |s| {
                try c.sets.append(c.gpa, s);
                _ = try c.emit(.{ .set = @intCast(c.sets.items.len - 1) });
            },
            .concat => |items| if (c.reverse) {
                var i = items.len;
                while (i > 0) {
                    i -= 1;
                    try c.compile(items[i]);
                }
            } else for (items) |it| try c.compile(it),
            .alt => |alts| if (c.pcre != null and !c.nfa)
                try c.compileBranches(alts, false, containsThen(n))
            else
                try c.compileAlt(alts, null),
            .repeat => |r| try c.compileRepeat(r),
            .group => |g| {
                if (g.index) |i| {
                    if (c.nfa) {
                        // No back-references here, so nothing can observe a
                        // half-written capture.
                        _ = try c.emit(.{ .save = 2 * i });
                        try c.compile(g.sub);
                        _ = try c.emit(.{ .save = 2 * i + 1 });
                    } else {
                        const pending = 2 * (c.group_count + 1) + (i - 1);
                        const at = try c.emit(.{ .save = pending });
                        if (c.pcre) |x| {
                            if (x.group_pc[i - 1] == unresolved) x.group_pc[i - 1] = at;
                        }
                        try c.compile(g.sub);
                        _ = try c.emit(.{ .close_group = .{ .group = i, .pending = pending } });
                    }
                } else try c.compile(g.sub);
            },
            .atomic => |sub| {
                if (c.nfa) return c.unsupported("atomic group needs the backtracking engine");
                _ = try c.emit(.atomic_start);
                try c.compile(sub);
                _ = try c.emit(.atomic_end);
            },
            .look => |l| try c.compileLook(l),
            .assertion => |a| _ = try c.emit(.{ .assertion = if (c.reverse) reverseAssertion(a) else a }),
            .backref => |b| if (c.nfa) {
                return c.unsupported("back-reference needs the backtracking engine");
            } else if (b.also.len == 0) {
                _ = try c.emit(.{ .backref = .{ .index = b.index, .ignore_case = b.ignore_case } });
            } else {
                // The first of the groups with this name that is set.
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(c.gpa);
                var index = b.index;
                for (b.also) |next| {
                    const test_at = try c.emit(.{ .cond_group = .{ .list = try c.addList(&.{index}), .other = 0 } });
                    _ = try c.emit(.{ .backref = .{ .index = index, .ignore_case = b.ignore_case } });
                    try jumps.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                    c.insts.items[test_at].cond_group.other = c.here();
                    index = next;
                }
                _ = try c.emit(.{ .backref = .{ .index = index, .ignore_case = b.ignore_case } });
                for (jumps.items) |j| c.insts.items[j] = .{ .jmp = c.here() };
            },
            .any_byte => _ = try c.emit(.any_nl),
            .match_reset => _ = try c.emit(.{ .save = 0 }),
            .call => |g| {
                const at = try c.emit(.{ .call = .{ .target = 0, .group = g } });
                try c.pcre.?.calls.append(c.gpa, at);
            },
            .cond => |cond| try c.compileCond(cond),
            .verb => |v| try c.compileVerb(v),
            .script_run => |sub| {
                const slot = c.newSlot();
                _ = try c.emit(.{ .mark = slot });
                try c.compile(sub);
                _ = try c.emit(.{ .script_check = slot });
            },
            .scan => |scan| {
                const x = c.pcre.?;
                x.has_scan = true;
                const slot = c.newSlot();
                _ = c.newSlot();
                _ = try c.emit(.{ .scan_start = .{ .list = try c.addList(scan.groups), .slot = slot } });
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(c.gpa);
                const accepts = x.accepts;
                const alt = x.alt;
                x.accepts = &jumps;
                x.alt = 0;
                defer {
                    x.accepts = accepts;
                    x.alt = alt;
                }
                try c.compile(scan.sub);
                for (jumps.items) |j| c.insts.items[j] = .{ .jmp = c.here() };
                _ = try c.emit(.{ .scan_end = slot });
            },
        }
    }

    /// `.` in utf8 mode: any scalar value, except '\n' unless `nl`.
    fn compileAnyUtf8(c: *Compiler, nl: bool) parse.Error!void {
        var ranges: std.ArrayList(utf8.CpRange) = .empty;
        defer ranges.deinit(c.gpa);
        if (nl) {
            try ranges.append(c.gpa, .{ .lo = 0, .hi = utf8.max_scalar });
        } else {
            try ranges.append(c.gpa, .{ .lo = 0, .hi = '\n' - 1 });
            try ranges.append(c.gpa, .{ .lo = '\n' + 1, .hi = utf8.max_scalar });
        }
        try utf8.normalize(c.gpa, &ranges);
        try c.emitRanges(ranges.items);
    }

    /// A set of scalar values as an alternation of UTF-8 byte sequences (see
    /// utf8.zig). The sequences are disjoint, so their order does not matter.
    fn emitRanges(c: *Compiler, ranges: []const utf8.CpRange) parse.Error!void {
        if (c.nfa) return c.emitRangesNfa(ranges);
        // A large set seen before: no need to lower it again.
        for (c.cp_sources.items, 0..) |src, k| {
            if (src.ptr == ranges.ptr and src.len == ranges.len) {
                _ = try c.emit(.{ .cp_class = @intCast(k) });
                return;
            }
        }
        var seqs: std.ArrayList(utf8.Sequence) = .empty;
        defer seqs.deinit(c.gpa);
        for (ranges) |r| try utf8.appendSequences(c.gpa, &seqs, r);
        if (seqs.items.len > max_inline_sequences) {
            // Trying hundreds of alternatives per character would be slow;
            // decode the character once and binary-search the ranges instead.
            const copy = try c.gpa.dupe(utf8.CpRange, ranges);
            {
                // Only until `cp_sets` owns the copy: after that `build` frees
                // it, also when the `emit` below fails.
                errdefer c.gpa.free(copy);
                try c.cp_sources.ensureUnusedCapacity(c.gpa, 1);
                try c.cp_sets.append(c.gpa, copy);
            }
            c.cp_sources.appendAssumeCapacity(ranges);
            _ = try c.emit(.{ .cp_class = @intCast(c.cp_sets.items.len - 1) });
            return;
        }
        if (seqs.items.len == 0) {
            // An empty set never matches.
            try c.sets.append(c.gpa, .{});
            _ = try c.emit(.{ .set = @intCast(c.sets.items.len - 1) });
            return;
        }
        var jumps: std.ArrayList(u32) = .empty;
        defer jumps.deinit(c.gpa);
        for (seqs.items, 0..) |seq, i| {
            const last = i + 1 == seqs.items.len;
            var split: u32 = undefined;
            if (!last) split = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const body = c.here();
            for (seq.ranges[0..seq.len]) |br| try c.emitByteRange(br);
            if (!last) {
                try jumps.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                c.insts.items[split] = .{ .split = .{ .first = body, .second = c.here() } };
            }
        }
        for (jumps.items) |j| c.insts.items[j] = .{ .jmp = c.here() };
    }

    /// NFA form of a character set: a trie over the byte ranges of the UTF-8
    /// sequences, so sequences that share their first byte ranges share
    /// instructions and the lead byte does not fan out into one thread per
    /// sequence.
    fn emitRangesNfa(c: *Compiler, ranges: []const utf8.CpRange) parse.Error!void {
        var seqs: std.ArrayList(utf8.Sequence) = .empty;
        defer seqs.deinit(c.gpa);
        for (ranges) |r| try utf8.appendSequences(c.gpa, &seqs, r);
        if (seqs.items.len == 0) {
            try c.sets.append(c.gpa, .{});
            _ = try c.emit(.{ .set = @intCast(c.sets.items.len - 1) });
            return;
        }
        // Read right to left, the last byte of a character comes first.
        if (c.reverse) for (seqs.items) |*s| std.mem.reverse(utf8.ByteRange, s.ranges[0..s.len]);
        std.mem.sort(utf8.Sequence, seqs.items, {}, sequenceLessThan);
        var ends: std.ArrayList(u32) = .empty;
        defer ends.deinit(c.gpa);
        try c.emitTrie(seqs.items, 0, &ends);
        for (ends.items) |j| c.insts.items[j] = .{ .jmp = c.here() };
    }

    /// `seqs` is sorted and every member has the same first `depth` ranges.
    /// Left to right, sequences with equal first ranges have equal length.
    /// Right to left they need not (a 2-byte and a 3-byte character can end in
    /// the same continuation range), so a group can contain sequences that
    /// end here as well as sequences that go on.
    fn emitTrie(c: *Compiler, seqs: []const utf8.Sequence, depth: u3, ends: *std.ArrayList(u32)) parse.Error!void {
        var i: usize = 0;
        while (i < seqs.len) {
            const key = seqs[i].ranges[depth];
            var j = i + 1;
            while (j < seqs.len and std.meta.eql(seqs[j].ranges[depth], key)) j += 1;
            const last = j == seqs.len;
            var split: u32 = undefined;
            if (!last) split = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const body = c.here();
            try c.emitByteRange(key);
            // Sorted shorter-first, so the ones that end here come first.
            var ending: usize = 0;
            while (i + ending < j and seqs[i + ending].len == depth + 1) ending += 1;
            const continuing = seqs[i + ending .. j];
            if (ending > 0 and continuing.len > 0) {
                const alt = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
                try ends.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                c.insts.items[alt] = .{ .split = .{ .first = alt + 1, .second = c.here() } };
                try c.emitTrie(continuing, depth + 1, ends);
            } else if (ending > 0) {
                try ends.append(c.gpa, try c.emit(.{ .jmp = 0 }));
            } else {
                try c.emitTrie(continuing, depth + 1, ends);
            }
            if (!last) c.insts.items[split] = .{ .split = .{ .first = body, .second = c.here() } };
            i = j;
        }
    }

    fn emitByteRange(c: *Compiler, br: utf8.ByteRange) parse.Error!void {
        if (br.lo == br.hi) {
            _ = try c.emit(.{ .byte = br.lo });
            return;
        }
        var s: ByteSet = .{};
        s.addRange(br.lo, br.hi);
        // Many sequences share the same continuation range (80-BF); reuse it.
        for (c.sets.items, 0..) |existing, k| {
            if (std.meta.eql(existing, s)) {
                _ = try c.emit(.{ .set = @intCast(k) });
                return;
            }
        }
        try c.sets.append(c.gpa, s);
        _ = try c.emit(.{ .set = @intCast(c.sets.items.len - 1) });
    }

    /// Alternatives in priority order. `back_widths`, when set, gives each
    /// branch a leading `back` (look-behind).
    fn compileAlt(c: *Compiler, alts: []const *const ast.Node, back_widths: ?[]const u32) parse.Error!void {
        var jumps: std.ArrayList(u32) = .empty;
        defer jumps.deinit(c.gpa);
        for (alts, 0..) |alt, i| {
            const last = i + 1 == alts.len;
            var split: u32 = undefined;
            if (!last) split = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const body = c.here();
            if (back_widths) |w| _ = try c.emit(.{ .back = w[i] });
            try c.compile(alt);
            if (!last) {
                try jumps.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                c.insts.items[split] = .{ .split = .{ .first = body, .second = c.here() } };
            }
        }
        for (jumps.items) |j| c.insts.items[j] = .{ .jmp = c.here() };
    }

    fn compileLook(c: *Compiler, l: ast.Look) parse.Error!void {
        if (c.nfa) return c.unsupported("look-around needs the backtracking engine");
        if (c.pcre != null) {
            _ = try c.compileAssertion(l, false);
            return;
        }
        const start = try c.emit(.{ .look_start = .{ .negate = l.negate, .end = 0 } });
        if (l.ahead) {
            try c.compile(l.sub);
        } else {
            // Each top-level alternative must have its own fixed width.
            const alts: []const *const ast.Node = switch (l.sub.*) {
                .alt => |a| a,
                else => &.{l.sub},
            };
            var widths = try c.gpa.alloc(u32, alts.len);
            defer c.gpa.free(widths);
            for (alts, 0..) |a, i| {
                widths[i] = fixedWidth(a, c.utf8) orelse
                    return c.unsupported("look-behind must have a fixed width");
            }
            try c.compileAlt(alts, widths);
        }
        _ = try c.emit(.look_end);
        c.insts.items[start] = .{ .look_start = .{ .negate = l.negate, .end = c.here() } };
    }

    fn compileRepeat(c: *Compiler, r: ast.Repeat) parse.Error!void {
        if (r.greed == .possessive) {
            if (c.nfa) return c.unsupported("possessive quantifier needs the backtracking engine");
            _ = try c.emit(.atomic_start);
            try c.compileRepeatBody(r);
            _ = try c.emit(.atomic_end);
        } else try c.compileRepeatBody(r);
    }

    fn compileRepeatBody(c: *Compiler, r: ast.Repeat) parse.Error!void {
        const lazy = r.greed == .lazy;
        var i: u32 = 0;
        while (i < r.min) : (i += 1) {
            const before = c.here();
            try c.compile(r.sub);
            // A body that emits nothing, such as `(?:)` or `x{0}`, emits
            // nothing every time. Nested, such repeats would multiply.
            if (c.here() == before) break;
        }

        if (r.max) |max| {
            // (x(x(x)?)?)? — every optional copy exits to the same end.
            var splits: std.ArrayList(u32) = .empty;
            defer splits.deinit(c.gpa);
            var k: u32 = r.min;
            while (k < max) : (k += 1) {
                try splits.append(c.gpa, try c.emit(.{ .split = .{ .first = 0, .second = 0 } }));
                try c.compile(r.sub);
            }
            const end = c.here();
            for (splits.items) |s| {
                const body = s + 1;
                c.insts.items[s] = .{ .split = if (lazy)
                    .{ .first = end, .second = body }
                else
                    .{ .first = body, .second = end } };
            }
            return;
        }

        if (c.nfa) {
            // do-while shape: entry: split(body, exit); body; split(body, exit).
            // When the body can match empty, an empty iteration reaches the
            // exit at the priority the body had (as in Perl), where a jump
            // back to the entry would be cut by the Pike VM's visited set and
            // lose that path.
            const entry = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const body = c.here();
            try c.compile(r.sub);
            const again = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
            const exit = c.here();
            const order: @TypeOf(c.insts.items[entry].split) = if (lazy)
                .{ .first = exit, .second = body }
            else
                .{ .first = body, .second = exit };
            c.insts.items[entry] = .{ .split = order };
            c.insts.items[again] = .{ .split = order };
            return;
        }

        // Unbounded tail: L: split(body, exit); body; jmp L; exit:
        const loop = try c.emit(.{ .split = .{ .first = 0, .second = 0 } });
        var slot: ?u32 = null;
        // The Pike VM needs no guard: its visited set stops empty loops.
        if (!c.nfa and canBeEmpty(r.sub)) {
            // After the captures and the pending group starts.
            slot = c.newSlot();
            _ = try c.emit(.{ .mark = slot.? });
        }
        try c.compile(r.sub);
        if (slot) |sl| {
            // loop_end falls through to exit when the iteration was empty.
            _ = try c.emit(.{ .loop_end = .{ .slot = sl, .target = loop } });
        } else _ = try c.emit(.{ .jmp = loop });
        const exit = c.here();
        c.insts.items[loop] = .{ .split = if (lazy)
            .{ .first = exit, .second = loop + 1 }
        else
            .{ .first = loop + 1, .second = exit } };
    }
};

/// The assertion that holds at the same position when the text is read
/// right to left. `$` and `\Z` become start-of-text; the DFA only runs when
/// they mean end of text (see Program.final_newline_assertion).
fn reverseAssertion(a: ast.Assertion) ast.Assertion {
    return switch (a) {
        .line_start => .line_end,
        .line_end => .line_start,
        .text_start => .text_end,
        .text_end, .text_end_or_final_newline => .text_start,
        .word_start => .word_end,
        .word_end => .word_start,
        .word_boundary,
        .not_word_boundary,
        .search_start,
        .ascii_boundary,
        .ascii_not_boundary,
        .ucp_boundary,
        .ucp_not_boundary,
        .latin1_boundary,
        .latin1_not_boundary,
        .inner_line_start,
        => a,
    };
}

/// Whether the lazy DFA can run this pattern: no `\G`, and `\b` only when it
/// is ASCII-only (a Unicode `\b` needs the characters around the position,
/// not just the previous byte).
fn dfaEligible(n: *const ast.Node, unicode_word: bool) bool {
    return switch (n.*) {
        .assertion => |a| switch (a) {
            .search_start, .ascii_boundary, .ascii_not_boundary, .ucp_boundary, .ucp_not_boundary, .latin1_boundary, .latin1_not_boundary, .inner_line_start => false,
            .word_boundary, .not_word_boundary, .word_start, .word_end => !unicode_word,
            else => true,
        },
        .empty, .byte, .any, .set, .cp_set, .atomic, .look, .backref, .any_byte => true,
        // These need the backtracker anyway.
        .match_reset, .call, .cond, .verb, .script_run, .scan => false,
        .concat => |items| for (items) |it| {
            if (!dfaEligible(it, unicode_word)) break false;
        } else true,
        .alt => |alts| for (alts) |a| {
            if (!dfaEligible(a, unicode_word)) break false;
        } else true,
        .repeat => |r| dfaEligible(r.sub, unicode_word),
        .group => |g| dfaEligible(g.sub, unicode_word),
    };
}

/// Appends the literal bytes the pattern must start with. Returns true when
/// the whole of `n` is literal, so the next item in a sequence can extend it.
fn collectPrefix(n: *const ast.Node, out: *std.ArrayList(u8), gpa: std.mem.Allocator) std.mem.Allocator.Error!bool {
    switch (n.*) {
        .empty => return true,
        .byte => |b| {
            try out.append(gpa, b);
            return true;
        },
        .concat => |items| {
            for (items) |it| if (!try collectPrefix(it, out, gpa)) return false;
            return true;
        },
        .group => |g| return collectPrefix(g.sub, out, gpa),
        else => return false,
    }
}

fn hasFinalNewlineAssertion(n: *const ast.Node) bool {
    return switch (n.*) {
        .assertion => |a| a == .text_end_or_final_newline,
        .empty, .byte, .any, .set, .cp_set, .backref, .any_byte, .match_reset, .call, .verb => false,
        .cond => |c| hasFinalNewlineAssertion(c.yes) or hasFinalNewlineAssertion(c.no),
        .script_run => |sub| hasFinalNewlineAssertion(sub),
        .scan => |s| hasFinalNewlineAssertion(s.sub),
        .concat => |items| for (items) |it| {
            if (hasFinalNewlineAssertion(it)) break true;
        } else false,
        .alt => |alts| for (alts) |a| {
            if (hasFinalNewlineAssertion(a)) break true;
        } else false,
        .repeat => |r| hasFinalNewlineAssertion(r.sub),
        .group => |g| hasFinalNewlineAssertion(g.sub),
        .atomic => |sub| hasFinalNewlineAssertion(sub),
        .look => |l| hasFinalNewlineAssertion(l.sub),
    };
}

fn sequenceLessThan(_: void, a: utf8.Sequence, b: utf8.Sequence) bool {
    const n = @min(a.len, b.len);
    for (a.ranges[0..n], b.ranges[0..n]) |x, y| {
        if (x.lo != y.lo) return x.lo < y.lo;
        if (x.hi != y.hi) return x.hi < y.hi;
    }
    return a.len < b.len;
}

/// True if the pattern uses something only the backtracker implements.
fn needsBacktracker(n: *const ast.Node) bool {
    return switch (n.*) {
        .atomic, .look, .backref, .any_byte, .match_reset, .call, .cond, .verb, .script_run, .scan => true,
        .empty, .byte, .any, .set, .cp_set, .assertion => false,
        .concat => |items| for (items) |it| {
            if (needsBacktracker(it)) break true;
        } else false,
        .alt => |alts| for (alts) |a| {
            if (needsBacktracker(a)) break true;
        } else false,
        .repeat => |r| r.greed == .possessive or needsBacktracker(r.sub),
        .group => |g| needsBacktracker(g.sub),
    };
}

/// Width in bytes if every match of `n` has the same length.
fn fixedWidth(n: *const ast.Node, utf8_mode: bool) ?u32 {
    return switch (n.*) {
        .empty, .assertion, .look => 0,
        .byte, .set => 1,
        // A scalar value is 1 to 4 bytes long.
        .any => if (utf8_mode) null else 1,
        // Fixed only when every range stays within one encoded length, and
        // all ranges share it (for example a class of two-byte letters).
        .cp_set => |ranges| blk: {
            var width: ?u32 = null;
            for (ranges) |r| {
                const lo_len = std.unicode.utf8CodepointSequenceLength(r.lo) catch break :blk null;
                const hi_len = std.unicode.utf8CodepointSequenceLength(r.hi) catch break :blk null;
                if (lo_len != hi_len or (width != null and width.? != lo_len)) break :blk null;
                width = lo_len;
            }
            break :blk width;
        },
        .concat => |items| blk: {
            var total: u32 = 0;
            for (items) |it| total +|= fixedWidth(it, utf8_mode) orelse break :blk null;
            break :blk total;
        },
        .alt => |alts| blk: {
            const w = fixedWidth(alts[0], utf8_mode) orelse break :blk null;
            for (alts[1..]) |a| if (fixedWidth(a, utf8_mode) != w) break :blk null;
            break :blk w;
        },
        .repeat => |r| blk: {
            const max = r.max orelse break :blk null;
            if (max != r.min) break :blk null;
            break :blk (fixedWidth(r.sub, utf8_mode) orelse break :blk null) *| r.min;
        },
        .group => |g| fixedWidth(g.sub, utf8_mode),
        .atomic => |sub| fixedWidth(sub, utf8_mode),
        .backref => null,
        .any_byte => 1,
        // Only .pcre makes these, and it measures with `charWidth`.
        .match_reset, .call, .cond, .verb, .script_run, .scan => null,
    };
}

/// PCRE2's limit on a variable-length look-behind branch.
const max_lookbehind = 255;

const Width = struct { min: u32, max: u32 };

/// The least and most characters a match of `n` takes, or null when there is
/// no bound. `calls` counts the groups entered through references.
fn charWidth(n: *const ast.Node, groups: []const ?*const ast.Node, calls: u32) ?Width {
    const zero: Width = .{ .min = 0, .max = 0 };
    const single: Width = .{ .min = 1, .max = 1 };
    return switch (n.*) {
        .empty, .assertion, .look, .match_reset, .verb, .scan => zero,
        // The continuation bytes of a literal are part of its character.
        .byte => |b| if (b & 0xC0 == 0x80) zero else single,
        .set, .cp_set, .any, .any_byte => single,
        .concat => |items| blk: {
            var total = zero;
            for (items) |it| {
                const w = charWidth(it, groups, calls) orelse break :blk null;
                total = .{ .min = total.min +| w.min, .max = total.max +| w.max };
            }
            break :blk total;
        },
        .alt => |alts| blk: {
            var total = charWidth(alts[0], groups, calls) orelse break :blk null;
            for (alts[1..]) |a| {
                const w = charWidth(a, groups, calls) orelse break :blk null;
                total = .{ .min = @min(total.min, w.min), .max = @max(total.max, w.max) };
            }
            break :blk total;
        },
        .repeat => |r| blk: {
            const w = charWidth(r.sub, groups, calls) orelse break :blk null;
            if (w.max == 0) break :blk zero;
            const max = r.max orelse break :blk null;
            break :blk .{ .min = w.min *| r.min, .max = w.max *| max };
        },
        .group => |g| charWidth(g.sub, groups, calls),
        .atomic => |sub| charWidth(sub, groups, calls),
        .script_run => |sub| charWidth(sub, groups, calls),
        .cond => |c| blk: {
            const a = charWidth(c.yes, groups, calls) orelse break :blk null;
            const b = charWidth(c.no, groups, calls) orelse break :blk null;
            break :blk .{ .min = @min(a.min, b.min), .max = @max(a.max, b.max) };
        },
        // A group that refers to itself has no bound: stop at a few levels.
        .backref => |b| referred(b.index, groups, calls),
        .call => |g| referred(g, groups, calls),
    };
}

fn referred(group: u32, groups: []const ?*const ast.Node, calls: u32) ?Width {
    if (group == 0 or group > groups.len or calls >= 10) return null;
    return charWidth(groups[group - 1] orelse return null, groups, calls + 1);
}

/// Whether a (*THEN) stands anywhere in `n`.
fn containsThen(n: *const ast.Node) bool {
    return switch (n.*) {
        .verb => |v| v.kind == .then,
        .empty, .byte, .any, .set, .cp_set, .assertion, .backref, .any_byte, .match_reset, .call => false,
        .concat, .alt => |items| for (items) |it| {
            if (containsThen(it)) break true;
        } else false,
        .repeat => |r| containsThen(r.sub),
        .group => |g| containsThen(g.sub),
        .atomic, .script_run => |sub| containsThen(sub),
        .look => |l| containsThen(l.sub),
        .cond => |c| containsThen(c.yes) or containsThen(c.no),
        .scan => |s| containsThen(s.sub),
    };
}

/// Whether every branch of a top-level alternation starts with all of `set`.
fn branchesAgree(n: *const ast.Node, set: ByteSet) bool {
    return switch (n.*) {
        .alt => |alts| for (alts) |a| {
            const first = firstOf(a);
            if (first.nullable or !std.meta.eql(first.set, set)) break false;
        } else true,
        .group => |g| branchesAgree(g.sub, set),
        else => true,
    };
}

/// A single byte, or the two cases of one ASCII letter.
fn oneCharacter(set: ByteSet) bool {
    var found: [2]u8 = undefined;
    var n: usize = 0;
    for (0..256) |b| {
        if (!set.has(@intCast(b))) continue;
        if (n == 2) return false;
        found[n] = @intCast(b);
        n += 1;
    }
    return n < 2 or std.ascii.toLower(found[0]) == std.ascii.toLower(found[1]);
}

/// Whether a verb that acts on backtracking stands anywhere in the program.
fn containsVerb(n: *const ast.Node) bool {
    return switch (n.*) {
        .verb => |v| v.kind != .accept and v.kind != .mark,
        .empty, .byte, .any, .set, .cp_set, .assertion, .backref, .any_byte, .match_reset, .call => false,
        .concat, .alt => |items| for (items) |it| {
            if (containsVerb(it)) break true;
        } else false,
        .repeat => |r| containsVerb(r.sub),
        .group => |g| containsVerb(g.sub),
        .atomic, .script_run => |sub| containsVerb(sub),
        .look => |l| containsVerb(l.sub),
        .cond => |c| containsVerb(c.yes) or containsVerb(c.no),
        .scan => |s| containsVerb(s.sub),
    };
}

/// Whether a (*ACCEPT) stands anywhere in `n`.
fn containsAccept(n: *const ast.Node) bool {
    return switch (n.*) {
        .verb => |v| v.kind == .accept,
        .empty, .byte, .any, .set, .cp_set, .assertion, .backref, .any_byte, .match_reset, .call => false,
        .concat, .alt => |items| for (items) |it| {
            if (containsAccept(it)) break true;
        } else false,
        .repeat => |r| containsAccept(r.sub),
        .group => |g| containsAccept(g.sub),
        .atomic, .script_run => |sub| containsAccept(sub),
        .look => |l| containsAccept(l.sub),
        .cond => |c| containsAccept(c.yes) or containsAccept(c.no),
        .scan => |s| containsAccept(s.sub),
    };
}

fn canBeEmpty(n: *const ast.Node) bool {
    return switch (n.*) {
        .empty, .assertion, .look, .backref, .match_reset, .call, .verb, .scan => true,
        .byte, .any, .set, .cp_set, .any_byte => false,
        .script_run => |sub| canBeEmpty(sub),
        .cond => |c| canBeEmpty(c.yes) or canBeEmpty(c.no),
        .concat => |items| for (items) |it| {
            if (!canBeEmpty(it)) break false;
        } else true,
        .alt => |alts| for (alts) |a| {
            if (canBeEmpty(a)) break true;
        } else false,
        .repeat => |r| r.min == 0 or canBeEmpty(r.sub),
        .group => |g| canBeEmpty(g.sub),
        .atomic => |sub| canBeEmpty(sub),
    };
}

const First = struct { set: ByteSet = .{}, nullable: bool = false };

/// Conservative superset of the bytes a match of `n` can begin with, and
/// whether `n` can match without consuming input.
fn firstOf(n: *const ast.Node) First {
    var all: ByteSet = .{};
    all.invert();
    switch (n.*) {
        .empty, .assertion, .look, .match_reset, .verb, .scan => return .{ .nullable = true },
        .any_byte => return .{ .set = all },
        .call, .cond => return .{ .set = all, .nullable = true },
        .script_run => |sub| return firstOf(sub),
        .byte => |b| {
            var s: ByteSet = .{};
            s.add(b);
            return .{ .set = s };
        },
        .any => |nl| {
            var s = all;
            if (!nl) {
                s = .{};
                s.add('\n');
                s.invert();
            }
            return .{ .set = s };
        },
        .set => |s| return .{ .set = s },
        .cp_set => |ranges| {
            var s: ByteSet = .{};
            for (ranges) |r| {
                const lead = utf8.leadByteRange(r);
                s.addRange(lead.lo, lead.hi);
            }
            return .{ .set = s };
        },
        .backref => return .{ .set = all, .nullable = true },
        .concat => |items| {
            var r: First = .{ .nullable = true };
            for (items) |it| {
                const f = firstOf(it);
                r.set.unionWith(f.set);
                if (!f.nullable) {
                    r.nullable = false;
                    break;
                }
            }
            return r;
        },
        .alt => |alts| {
            var r: First = .{};
            for (alts) |a| {
                const f = firstOf(a);
                r.set.unionWith(f.set);
                r.nullable = r.nullable or f.nullable;
            }
            return r;
        },
        .repeat => |rep| {
            var f = firstOf(rep.sub);
            if (rep.min == 0) f.nullable = true;
            return f;
        },
        .group => |g| return firstOf(g.sub),
        .atomic => |sub| return firstOf(sub),
    }
}

const Built = struct {
    insts: []const Inst,
    sets: []const ByteSet,
    cp_sets: []const []const utf8.CpRange,
    loop_slots: u32,
};

/// One compilation of the AST: for the backtracker (`nfa` false) or for the
/// Pike VM. The caller owns the returned slices.
fn build(gpa: std.mem.Allocator, parsed: parse.Parsed, limits: parse.Limits, utf8_mode: bool, nfa: bool, reverse: bool, extra: ?*Extra, diag: *parse.Diagnostic) parse.Error!Built {
    var c: Compiler = .{ .gpa = gpa, .limits = limits, .group_count = parsed.group_count, .utf8 = utf8_mode, .nfa = nfa, .reverse = reverse, .diag = diag, .pcre = extra };
    errdefer c.insts.deinit(gpa);
    errdefer c.sets.deinit(gpa);
    errdefer {
        for (c.cp_sets.items) |s| gpa.free(s);
        c.cp_sets.deinit(gpa);
    }
    defer c.cp_sources.deinit(gpa);

    _ = try c.emit(.{ .save = 0 }); // match start
    try c.compile(parsed.root);
    _ = try c.emit(.{ .save = 1 });
    _ = try c.emit(.match);
    if (extra != null and !nfa) try c.finishCalls();

    const insts = try c.insts.toOwnedSlice(gpa);
    errdefer gpa.free(insts);
    const sets = try c.sets.toOwnedSlice(gpa);
    errdefer gpa.free(sets);
    const cp_sets = try c.cp_sets.toOwnedSlice(gpa);
    return .{ .insts = insts, .sets = sets, .cp_sets = cp_sets, .loop_slots = c.loop_slots };
}

/// Compile a parsed pattern. The returned Program owns gpa memory (and copies
/// the group names out of the parser arena). The backtracker program is
/// always built; the Pike VM program is built too when the pattern allows it
/// and `settings.engine` is not `.backtrack`.
pub fn compile(gpa: std.mem.Allocator, parsed: parse.Parsed, limits: parse.Limits, settings: Settings, diag: *parse.Diagnostic) parse.Error!Program {
    const info: parse.PcreInfo = parsed.pcre orelse .{};
    const eligible = !needsBacktracker(parsed.root) and !info.not_empty and !info.not_empty_at_start;
    if ((settings.engine == .pike or settings.engine == .dfa) and !eligible) {
        diag.* = .{ .pos = 0, .message = "pattern needs the backtracking engine (back-reference, look-around, atomic group or possessive quantifier)", .kind = .unsupported };
        return error.Unsupported;
    }

    var extra: ?Extra = null;
    defer if (extra) |*x| x.deinit(gpa);
    if (parsed.pcre != null) {
        const group_pc = try gpa.alloc(u32, parsed.group_count);
        @memset(group_pc, unresolved);
        extra = .{ .info = info, .group_pc = group_pc };
    }
    const bt = try build(gpa, parsed, limits, settings.utf8, false, false, if (extra) |*x| x else null, diag);
    errdefer {
        gpa.free(bt.insts);
        gpa.free(bt.sets);
        for (bt.cp_sets) |s| gpa.free(s);
        gpa.free(bt.cp_sets);
    }

    var nfa: ?Nfa = null;
    errdefer if (nfa) |n| n.deinit(gpa);
    if (eligible and settings.engine != .backtrack) {
        if (build(gpa, parsed, limits, settings.utf8, true, false, null, diag)) |b| {
            nfa = .{ .insts = b.insts, .sets = b.sets };
            gpa.free(b.cp_sets);
        } else |e| switch (e) {
            // Too big for the Pike VM: fall back to the backtracker, unless
            // the caller insisted.
            error.LimitExceeded => if (settings.engine == .pike or settings.engine == .dfa) return e else {
                diag.* = .{};
            },
            else => return e,
        }
    }

    if (nfa) |n| {
        // The Pike VM's two thread lists each hold a capture array per slot.
        const per_slot = 2 * 2 * (@as(usize, parsed.group_count) + 1) * @sizeOf(usize);
        if (n.threadSlots() *| per_slot > limits.max_capture_bytes) {
            diag.* = .{ .pos = 0, .message = "too many capture groups for the pattern's size (Limits.max_capture_bytes)", .kind = .limit };
            return error.LimitExceeded;
        }
    }

    // The lazy DFA needs the pattern compiled right to left as well.
    var reverse_nfa: ?Nfa = null;
    errdefer if (reverse_nfa) |n| n.deinit(gpa);
    if (nfa != null and (settings.engine == .auto or settings.engine == .dfa)) {
        if (dfaEligible(parsed.root, settings.unicode and unicode.enabled)) {
            if (build(gpa, parsed, limits, settings.utf8, true, true, null, diag)) |b| {
                reverse_nfa = .{ .insts = b.insts, .sets = b.sets };
                gpa.free(b.cp_sets);
            } else |e| switch (e) {
                error.LimitExceeded => if (settings.engine == .dfa) return e else {
                    diag.* = .{};
                },
                else => return e,
            }
        } else if (settings.engine == .dfa) {
            diag.* = .{ .pos = 0, .message = "pattern uses an assertion the DFA cannot evaluate (\\G, or \\b with Unicode word characters)", .kind = .unsupported };
            return error.Unsupported;
        }
    }

    var names = try gpa.alloc(parse.Name, parsed.names.len);
    var done: usize = 0;
    errdefer {
        for (names[0..done]) |n| gpa.free(n.name);
        gpa.free(names);
    }
    for (parsed.names, 0..) |n, i| {
        names[i] = .{ .name = try gpa.dupe(u8, n.name), .index = n.index };
        done = i + 1;
    }

    var prefix: std.ArrayList(u8) = .empty;
    errdefer prefix.deinit(gpa);
    _ = try collectPrefix(parsed.root, &prefix, gpa);
    // A single byte is already covered by the first-byte set.
    if (prefix.items.len < 2) prefix.clearRetainingCapacity();
    const literal_prefix = try prefix.toOwnedSlice(gpa);
    errdefer gpa.free(literal_prefix);

    var first = firstOf(parsed.root);
    // (*ACCEPT) can end a match before anything it seems to require.
    // A verb ahead of the first character acts at every start position, so
    // then only a single first byte is looked for.
    if (parsed.pcre != null and (info.no_start_opt or containsAccept(parsed.root) or
        (containsVerb(parsed.root) and !(oneCharacter(first.set) and branchesAgree(parsed.root, first.set))))) first.nullable = true;
    var lists: []const []const u32 = &.{};
    var registers: u32 = 2 * (parsed.group_count + 1) + parsed.group_count + bt.loop_slots;
    var has_calls = false;
    var has_scan = false;
    if (extra) |*x| {
        lists = try x.lists.toOwnedSlice(gpa);
        // The innermost call and the end of the text, after all the others.
        registers += 2;
        has_calls = x.calls.items.len > 0;
        has_scan = x.has_scan;
    }
    return .{
        .insts = bt.insts,
        .lists = lists,
        .has_calls = has_calls,
        .has_scan = has_scan,
        .not_empty = info.not_empty,
        .not_empty_at_start = info.not_empty_at_start,
        .first_bytes = if (first.nullable) null else first.set,
        .sets = bt.sets,
        .cp_sets = bt.cp_sets,
        .group_count = parsed.group_count,
        .reg_count = registers,
        .names = names,
        .utf8 = settings.utf8,
        .unicode = settings.unicode,
        .longest = settings.longest,
        .engine = if (reverse_nfa != null) .dfa else if (nfa != null) .pike else .backtrack,
        .nfa = nfa,
        .reverse_nfa = reverse_nfa,
        .literal_prefix = literal_prefix,
        .final_newline_assertion = hasFinalNewlineAssertion(parsed.root),
    };
}
