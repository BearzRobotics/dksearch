// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `Searcher`, which runs a compiled program on whichever engine it was built
//! for, and the backtracking VM for patterns that need back-references,
//! look-around, atomic groups or possessive quantifiers (SPEC §2.3). The VM
//! uses an explicit, bounded stack instead of recursion, and a step budget, so
//! hostile patterns produce an error instead of a crash or an unbounded run.

const std = @import("std");
const program = @import("program.zig");
const parse = @import("parse.zig");
const ByteSet = @import("byteset.zig").ByteSet;
const ops = @import("ops.zig");
const context = @import("context.zig");
const pike = @import("pike.zig");
const dfa = @import("dfa.zig");
const utf8 = @import("utf8.zig");
const unicode = @import("unicode.zig");
const pcre_unicode = @import("pcre_unicode.zig");

const Program = program.Program;

/// A back-reference costs one extra step for each this many bytes it compares,
/// so that the step budget bounds the time of a search and not only the number
/// of instructions. Short references cost what any instruction does.
const compare_bytes_per_step = 32;
const unset = program.unset;
/// Subroutine calls inside one another.
const max_call_depth = 10_000;

pub const MatchError = error{
    OutOfMemory,
    StepLimitExceeded,
    StackLimitExceeded,
};

const Frame = union(enum) {
    /// Alternative to try after a failure.
    branch: struct { pc: u32, pos: usize, alt: u32 = 0 },
    /// Undo a register write.
    restore: struct { reg: u32, old: usize },
    /// Barrier for atomic groups, look-around and conditions.
    marker: struct { kind: Kind, pos: usize, resume_pc: u32 },
    // The rest serve the .pcre dialect only.
    alt_mark: u32,
    call_mark: u32,
    verb: struct { kind: program.VerbKind, id: u32, pos: usize },

    /// `na_look` marks a non-atomic assertion: only (*THEN) sees it.
    const Kind = enum { atomic, look, neg_look, cond, na_look };
};

/// A subroutine call in progress.
const Call = struct {
    ret: u32,
    /// Index of the call this one is inside, or `unset`.
    parent: usize,
    group: u32,
    depth: u32,
    /// Where in `snapshots` the registers to come back to are.
    snapshot: usize,
};

/// Where matching goes on after a failure.
const Failure = union(enum) {
    retry: u32,
    exhausted,
    /// (*COMMIT): no other start is to be tried.
    commit,
    /// (*SKIP): the next start to try.
    skip: usize,
};

pub const Match = struct {
    /// Two offsets per group, group 0 (the whole match) first; `unset` for a
    /// group that did not participate.
    regs: []const usize,

    pub fn start(m: Match) usize {
        return m.regs[0];
    }

    pub fn end(m: Match) usize {
        return m.regs[1];
    }

    /// Span of capture group `i` (0 = whole match), or null if it did not
    /// participate or the pattern has no group `i`.
    pub fn group(m: Match, i: u32) ?[2]usize {
        if (i >= m.regs.len / 2) return null;
        const a = m.regs[2 * i];
        const b = m.regs[2 * i + 1];
        if (a == unset or b == unset) return null;
        return .{ a, b };
    }
};

/// Per-search mutable state. A compiled Program may be shared; each thread
/// needs its own Searcher.
pub const Searcher = struct {
    gpa: std.mem.Allocator,
    /// Copy of the compiled program's slices; the Regex that owns the memory
    /// must outlive this Searcher, but may be moved.
    prog: Program,
    limits: parse.Limits,
    regs: []usize,
    /// Leftmost-longest mode: the longest match found so far from this start.
    best: []usize = &.{},
    have_best: bool = false,
    /// Set by `matchSpan`: the only position a match may end at.
    end_at: ?usize = null,
    /// The Pike VM, when the program was compiled for it (see Program.engine).
    pike: ?pike.Pike = null,
    /// The lazy DFA pair, when Program.engine is .dfa: forward finds where a
    /// match ends, reverse where it starts.
    fwd: ?dfa.Dfa = null,
    rev: ?dfa.Dfa = null,
    stack: std.ArrayList(Frame) = .empty,
    steps: u64 = 0,
    /// Position recorded by the marker most recently removed by cutToMarker.
    cut_pos: usize = 0,
    calls: std.ArrayList(Call) = .empty,
    snapshots: std.ArrayList(usize) = .empty,
    /// How the last `run` that found nothing ended.
    ended: Failure = .exhausted,

    pub const isMatch = ops.isMatch;
    pub const matches = ops.matches;
    pub const count = ops.count;
    pub const findAll = ops.findAll;
    pub const split = ops.split;
    pub const splitN = ops.splitN;
    pub const matchingLines = ops.matchingLines;
    pub const replaceAll = ops.replaceAll;
    pub const replaceN = ops.replaceN;
    pub const replaceWith = ops.replaceWith;

    pub fn init(gpa: std.mem.Allocator, prog: Program, limits: parse.Limits) !Searcher {
        const regs = try gpa.alloc(usize, prog.reg_count);
        errdefer gpa.free(regs);
        var best: []usize = &.{};
        if (prog.longest and prog.engine == .backtrack) best = try gpa.alloc(usize, prog.reg_count);
        errdefer if (best.len > 0) gpa.free(best);
        var vm: ?pike.Pike = null;
        if (prog.engine == .pike or prog.engine == .dfa) vm = try pike.Pike.init(gpa, prog);
        errdefer if (vm) |*v| v.deinit();
        var fwd: ?dfa.Dfa = null;
        var rev: ?dfa.Dfa = null;
        if (prog.engine == .dfa) {
            fwd = try dfa.Dfa.init(gpa, prog.nfa.?, false, prog.utf8, prog.first_bytes, prog.literal_prefix, limits.max_dfa_cache);
            errdefer if (fwd) |*f| f.deinit();
            rev = try dfa.Dfa.init(gpa, prog.reverse_nfa.?, true, prog.utf8, null, &.{}, limits.max_dfa_cache);
        }
        return .{ .gpa = gpa, .prog = prog, .limits = limits, .regs = regs, .best = best, .pike = vm, .fwd = fwd, .rev = rev };
    }

    pub fn deinit(s: *Searcher) void {
        s.gpa.free(s.regs);
        if (s.best.len > 0) s.gpa.free(s.best);
        if (s.pike) |*vm| vm.deinit();
        if (s.fwd) |*f| f.deinit();
        if (s.rev) |*r| r.deinit();
        s.stack.deinit(s.gpa);
        s.calls.deinit(s.gpa);
        s.snapshots.deinit(s.gpa);
    }

    /// Leftmost match at or after `from`. The returned Match borrows the
    /// searcher's registers and is valid until the next call.
    pub fn find(s: *Searcher, hay: []const u8, from: usize) MatchError!?Match {
        if (s.fwd != null) return s.findDfa(hay, from);
        if (s.pike) |*vm| {
            const regs = vm.find(hay, from) orelse return null;
            return .{ .regs = regs };
        }
        return s.findBacktrack(hay, from, false);
    }

    /// The match that starts exactly at `at`, or null. The text before `at`
    /// is still seen by `^`, `\b` and look-behind. Costs only what that one
    /// attempt needs, so a caller can try positions in any order (searching
    /// backwards, say). The Match is valid until the next call.
    pub fn matchAt(s: *Searcher, hay: []const u8, at: usize) MatchError!?Match {
        if (at > hay.len) return null;
        if (s.pike) |*vm| {
            const regs = vm.matchAt(hay, at) orelse return null;
            return .{ .regs = regs };
        }
        if (s.prog.utf8 and at < hay.len and hay[at] & 0xC0 == 0x80) return null;
        if (s.prog.first_bytes) |set| if (at == hay.len or !set.has(hay[at])) return null;
        s.steps = 0;
        @memset(s.regs, unset);
        s.stack.clearRetainingCapacity();
        if (try s.run(hay, at, at, false)) return .{ .regs = s.captureRegs() };
        return null;
    }

    /// The match that starts at `start` and ends at `end`, or null: the one
    /// the pattern prefers among those, with its captures. Unlike searching
    /// `hay[0..end]`, the text after `end` is still seen by `$`, `\b` and
    /// look-ahead. For callers that know the span from elsewhere (a
    /// leftmost-longest search, say) and want the groups for it. The Match
    /// is valid until the next call.
    pub fn matchSpan(s: *Searcher, hay: []const u8, start: usize, end: usize) MatchError!?Match {
        if (end > hay.len or start > end) return null;
        if (s.pike) |*vm| {
            vm.end_at = end;
            defer vm.end_at = null;
            return s.matchAt(hay, start);
        }
        s.end_at = end;
        defer s.end_at = null;
        return s.matchAt(hay, start);
    }

    /// With `any`, the first match found will do, even in leftmost-longest
    /// mode: only whether there is one matters.
    fn findBacktrack(s: *Searcher, hay: []const u8, from: usize, any: bool) MatchError!?Match {
        s.steps = 0;
        var start = from;
        const first = s.prog.first_bytes;
        while (start <= hay.len) : (start += 1) {
            // In utf8 mode a match never starts inside a character. A stray
            // continuation byte is skipped too: nothing can match it anyway.
            if (s.prog.utf8 and start < hay.len and hay[start] & 0xC0 == 0x80) continue;
            if (first) |set| {
                // A pattern that cannot match empty needs a byte here.
                if (start == hay.len) break;
                if (!set.has(hay[start])) continue;
            }
            @memset(s.regs, unset);
            s.stack.clearRetainingCapacity();
            if (try s.run(hay, start, from, any)) return .{ .regs = s.captureRegs() };
            switch (s.ended) {
                .commit => break,
                // The loop adds one.
                .skip => |at| if (at > start) {
                    start = at - 1;
                },
                else => {},
            }
        }
        return null;
    }

    /// The capture part of `regs`; the backtracker keeps its own state after it.
    fn captureRegs(s: *const Searcher) []const usize {
        return s.regs[0 .. 2 * (s.prog.group_count + 1)];
    }

    fn findPike(s: *Searcher, hay: []const u8, from: usize) ?Match {
        const regs = s.pike.?.find(hay, from) orelse return null;
        return .{ .regs = regs };
    }

    /// The DFA cannot be used when `$` or `\Z` could match before a final newline.
    fn dfaApplies(s: *const Searcher, hay: []const u8) bool {
        return !(s.prog.final_newline_assertion and hay.len > 0 and hay[hay.len - 1] == '\n');
    }

    /// The span from the DFAs, then the Pike VM only when captures are needed.
    fn findDfa(s: *Searcher, hay: []const u8, from: usize) MatchError!?Match {
        if (!s.dfaApplies(hay)) return s.findPike(hay, from);
        const end = (s.fwd.?.findEnd(hay, from, false) catch |e| switch (e) {
            error.GaveUp => return s.findPike(hay, from),
            error.OutOfMemory => return error.OutOfMemory,
        }) orelse return null;
        // Leftmost-longest: the DFA found that a match exists; its span follows
        // a rule the DFA does not implement.
        if (s.prog.longest) return s.findPike(hay, from);
        const start = (s.rev.?.findStart(hay, from, end) catch |e| switch (e) {
            error.GaveUp => return s.findPike(hay, from),
            error.OutOfMemory => return error.OutOfMemory,
        }) orelse return s.findPike(hay, from);
        if (s.prog.group_count == 0) {
            s.regs[0] = start;
            s.regs[1] = end;
            return .{ .regs = s.captureRegs() };
        }
        return s.findPike(hay, start);
    }

    /// A cheap necessary condition for a match: the first position at or
    /// after `pos` where a match could start, judged from a literal prefix or
    /// a one-to-three-byte first-byte set, or `hay.len` when there is none.
    /// Null when the pattern has no such condition (callers then test every
    /// position or line). Never skips a real match.
    pub fn nextCandidate(s: *const Searcher, hay: []const u8, pos: usize) ?usize {
        const f = &(s.fwd orelse return null);
        if (f.first == null) return null;
        if (f.prefix.len < 2 and (f.first_n == 0 or f.first_n > 3)) return null;
        return f.skipIdle(hay, pos);
    }

    /// True if there is a match anywhere (the grep question), without
    /// computing where.
    pub fn matchesAnywhere(s: *Searcher, hay: []const u8) MatchError!bool {
        if (s.fwd != null and s.dfaApplies(hay)) {
            if (s.fwd.?.findEnd(hay, 0, true) catch |e| switch (e) {
                error.GaveUp => null,
                error.OutOfMemory => return error.OutOfMemory,
            }) |_| return true;
            // null: either no match, or the DFA gave up; only the first is final.
            if (s.fwd.?.search_flushes <= 4) return false;
        }
        if (s.fwd == null and s.pike == null) return (try s.findBacktrack(hay, 0, true)) != null;
        return (try s.find(hay, 0)) != null;
    }

    fn push(s: *Searcher, f: Frame) MatchError!void {
        if (s.stack.items.len >= s.limits.max_stack) return error.StackLimitExceeded;
        try s.stack.append(s.gpa, f);
    }

    fn setReg(s: *Searcher, reg: u32, val: usize) MatchError!void {
        try s.push(.{ .restore = .{ .reg = reg, .old = s.regs[reg] } });
        s.regs[reg] = val;
    }

    /// Pop frames until a branch (or a succeeding negative look) gives a new
    /// place to continue.
    fn backtrack(s: *Searcher, pos: *usize) Failure {
        while (s.stack.pop()) |f| switch (f) {
            .restore => |r| s.regs[r.reg] = r.old,
            .branch => |b| {
                pos.* = b.pos;
                return .{ .retry = b.pc };
            },
            // The negative look's body failed everywhere: the look holds. A
            // condition that failed goes to its other branch.
            .marker => |m| if (m.kind == .neg_look or m.kind == .cond) {
                pos.* = m.pos;
                return .{ .retry = m.resume_pc };
            },
            .alt_mark => {},
            .call_mark => |i| s.dropCall(i),
            .verb => |v| {
                const to: ?Failure = switch (v.kind) {
                    .mark => null,
                    .commit => .commit,
                    .prune => .exhausted,
                    .skip => if (v.id == 0) .{ .skip = v.pos } else if (s.findMark(v.id)) |at| .{ .skip = at } else null,
                    .then => blk: {
                        if (v.id == 0) break :blk .exhausted;
                        if (s.nextAlternative(v.id, pos)) |pc| return .{ .retry = pc };
                        break :blk null;
                    },
                };
                if (to) |result| if (s.unwind(result, v.kind == .then, pos)) |out| return out;
            },
        };
        return .exhausted;
    }

    /// Gives up this start as `result` says, unless an assertion or a call
    /// is in the way: then null, and ordinary backtracking goes on from there.
    /// (*THEN), unlike the other verbs, does not leave a positive assertion.
    fn unwind(s: *Searcher, result: Failure, then: bool, pos: *usize) ?Failure {
        while (s.stack.pop()) |f| switch (f) {
            .restore => |r| s.regs[r.reg] = r.old,
            .marker => |m| if (m.kind == .neg_look or m.kind == .cond) {
                pos.* = m.pos;
                return .{ .retry = m.resume_pc };
            } else if (then and (m.kind == .look or m.kind == .na_look)) {
                return null;
            },
            .call_mark => |i| {
                s.dropCall(i);
                return null;
            },
            .branch, .alt_mark, .verb => {},
        };
        return result;
    }

    /// (*THEN): the next branch of alternation `alt`, if it has one.
    fn nextAlternative(s: *Searcher, alt: u32, pos: *usize) ?u32 {
        while (s.stack.pop()) |f| switch (f) {
            .restore => |r| s.regs[r.reg] = r.old,
            .branch => |b| if (b.alt == alt) {
                pos.* = b.pos;
                return b.pc;
            },
            .alt_mark => |id| if (id == alt) return null,
            // It does not leave an assertion or a call: put the frame back.
            .marker, .call_mark => {
                s.stack.appendAssumeCapacity(f);
                return null;
            },
            .verb => {},
        };
        return null;
    }

    fn findMark(s: *const Searcher, id: u32) ?usize {
        var i = s.stack.items.len;
        while (i > 0) {
            i -= 1;
            const f = s.stack.items[i];
            if (f == .verb and f.verb.kind == .mark and f.verb.id == id) return f.verb.pos;
        }
        return null;
    }

    /// Nothing above its mark is left, so the call's storage can be reused.
    fn dropCall(s: *Searcher, i: u32) void {
        s.snapshots.items.len = s.calls.items[i].snapshot;
        s.calls.items.len = i;
    }

    /// Enters a subroutine call that comes back to `ret`.
    fn enterCall(s: *Searcher, group: u32, ret: u32) MatchError!void {
        const reg: u32 = @intCast(s.regs.len - 2);
        const parent = s.regs[reg];
        const depth: u32 = if (parent == unset) 0 else s.calls.items[parent].depth + 1;
        if (depth >= max_call_depth or s.snapshots.items.len >= s.limits.max_stack)
            return error.StackLimitExceeded;
        const index: u32 = @intCast(s.calls.items.len);
        const snapshot = s.snapshots.items.len;
        try s.snapshots.appendSlice(s.gpa, s.regs[0..reg]);
        try s.calls.append(s.gpa, .{ .ret = ret, .parent = parent, .group = group, .depth = depth, .snapshot = snapshot });
        try s.push(.{ .call_mark = index });
        try s.setReg(reg, index);
        s.steps +|= reg / compare_bytes_per_step;
    }

    /// Returns from the innermost call: what it captured is put back, except
    /// the start of the match that `\K` sets. Returns where to go on.
    fn leaveCall(s: *Searcher) MatchError!u32 {
        const reg: u32 = @intCast(s.regs.len - 2);
        const call = s.calls.items[s.regs[reg]];
        var r: u32 = 1;
        while (r < reg) : (r += 1) {
            const old = s.snapshots.items[call.snapshot + r];
            if (s.regs[r] != old) try s.setReg(r, old);
        }
        try s.setReg(reg, call.parent);
        s.steps +|= reg / compare_bytes_per_step;
        return call.ret;
    }

    /// The innermost call, in a program that has calls.
    fn inCall(s: *const Searcher) ?Call {
        if (!s.prog.has_calls) return null;
        const i = s.regs[s.regs.len - 2];
        return if (i == unset) null else s.calls.items[i];
    }

    fn anySet(s: *const Searcher, list: u32) ?u32 {
        for (s.prog.lists[list]) |g| {
            if (s.regs[2 * g] != unset and s.regs[2 * g + 1] != unset) return g;
        }
        return null;
    }

    /// One character back, or null at the start of the text.
    fn stepBack(s: *const Searcher, hay: []const u8, pos: usize) ?usize {
        if (pos == 0) return null;
        var i = pos - 1;
        if (s.prog.utf8) while (i > 0 and hay[i] & 0xC0 == 0x80) {
            i -= 1;
        };
        return i;
    }

    /// Remove the nearest marker and every choice point above it, keeping the
    /// register-restore records so a later failure still undoes captures.
    fn cutToMarker(s: *Searcher) Frame.Kind {
        var i = s.stack.items.len;
        while (i > 0) {
            i -= 1;
            const f = s.stack.items[i];
            if (f == .marker and f.marker.kind != .na_look) break;
        }
        const marker = s.stack.items[i].marker;
        var w = i;
        for (s.stack.items[i + 1 ..]) |f| {
            if (f == .restore) {
                s.stack.items[w] = f;
                w += 1;
            }
        }
        s.stack.shrinkRetainingCapacity(w);
        s.cut_pos = marker.pos;
        return marker.kind;
    }

    /// Leftmost-longest mode, after the search from one start is exhausted:
    /// the best match found, if any.
    fn finishRun(s: *Searcher) bool {
        if (!s.have_best) return false;
        @memcpy(s.regs, s.best);
        return true;
    }

    fn run(s: *Searcher, whole: []const u8, start: usize, search_start: usize, any: bool) MatchError!bool {
        s.have_best = false;
        s.ended = .exhausted;
        s.calls.clearRetainingCapacity();
        s.snapshots.clearRetainingCapacity();
        // The end of the text moves only inside (*scan_substring:.
        const end_reg = s.regs.len -| 1;
        if (s.prog.has_scan) s.regs[end_reg] = whole.len;
        var hay = whole;
        const insts = s.prog.insts;
        var pc: u32 = 0;
        var pos = start;
        while (true) {
            s.steps += 1;
            if (s.steps > s.limits.max_steps) return error.StepLimitExceeded;
            var ok = true;
            switch (insts[pc]) {
                .byte => |b| if (pos < hay.len and hay[pos] == b) {
                    pos += 1;
                    pc += 1;
                } else {
                    ok = false;
                },
                .any => if (pos < hay.len and hay[pos] != '\n') {
                    pos += 1;
                    pc += 1;
                } else {
                    ok = false;
                },
                .any_nl => if (pos < hay.len) {
                    pos += 1;
                    pc += 1;
                } else {
                    ok = false;
                },
                .set => |i| if (pos < hay.len and s.prog.sets[i].has(hay[pos])) {
                    pos += 1;
                    pc += 1;
                } else {
                    ok = false;
                },
                .cp_class => |i| if (context.decodeAt(hay, pos)) |d| {
                    if (utf8.containsRange(s.prog.cp_sets[i], d.cp)) {
                        pos += d.len;
                        pc += 1;
                    } else ok = false;
                } else {
                    ok = false;
                },
                .split => |sp| {
                    try s.push(.{ .branch = .{ .pc = sp.second, .pos = pos } });
                    pc = sp.first;
                },
                .jmp => |t| pc = t,
                .save => |r| {
                    try s.setReg(r, pos);
                    pc += 1;
                },
                .close_group => |g| {
                    try s.setReg(2 * g.group, s.regs[g.pending]);
                    try s.setReg(2 * g.group + 1, pos);
                    pc += 1;
                    if (s.inCall()) |call| if (call.group == g.group) {
                        pc = try s.leaveCall();
                    };
                },
                .assertion => |a| if (context.check(a, hay, pos, search_start, s.prog.unicode)) {
                    pc += 1;
                } else {
                    ok = false;
                },
                .backref => |b| {
                    const a = s.regs[2 * b.index];
                    const e = s.regs[2 * b.index + 1];
                    // A group that did not participate makes the reference fail.
                    if (a == unset or e == unset) {
                        ok = false;
                    } else {
                        const r = backref(hay, a, e, pos, b.ignore_case, s.prog.unicode);
                        // Checked before the next instruction.
                        s.steps +|= r.compared / compare_bytes_per_step;
                        if (r.len) |n| {
                            pos += n;
                            pc += 1;
                        } else ok = false;
                    }
                },
                .atomic_start => {
                    try s.push(.{ .marker = .{ .kind = .atomic, .pos = pos, .resume_pc = 0 } });
                    pc += 1;
                },
                .atomic_end => {
                    _ = s.cutToMarker();
                    pc += 1;
                },
                .look_start => |l| {
                    try s.push(.{ .marker = .{
                        .kind = if (l.cond) .cond else if (l.negate) .neg_look else .look,
                        .pos = pos,
                        .resume_pc = l.end,
                    } });
                    pc += 1;
                },
                .look_end => {
                    const kind = s.cutToMarker();
                    if (kind == .neg_look) {
                        ok = false; // body matched, so the negative look fails
                    } else {
                        pos = s.cut_pos;
                        pc += 1;
                    }
                },
                .back => |n| if (pos >= n) {
                    pos -= n;
                    pc += 1;
                } else {
                    ok = false;
                },
                .mark => |slot| {
                    try s.setReg(slot, pos);
                    pc += 1;
                },
                .loop_end => |l| pc = if (s.regs[l.slot] == pos) pc + 1 else l.target,
                .split_alt => |sp| {
                    try s.push(.{ .branch = .{ .pc = sp.second, .pos = pos, .alt = sp.alt } });
                    pc = sp.first;
                },
                .na_look_start => {
                    try s.push(.{ .marker = .{ .kind = .na_look, .pos = pos, .resume_pc = 0 } });
                    pc += 1;
                },
                .alt_mark => |id| {
                    try s.push(.{ .alt_mark = id });
                    pc += 1;
                },
                .verb => |v| {
                    try s.push(.{ .verb = .{ .kind = v.kind, .id = v.id, .pos = pos } });
                    pc += 1;
                },
                .call => |c| {
                    try s.enterCall(c.group, pc + 1);
                    pc = c.target;
                },
                .cond_group => |c| pc = if (s.anySet(c.list) != null) pc + 1 else c.other,
                .cond_call => |c| {
                    const list = s.prog.lists[c.list];
                    const holds = if (s.inCall()) |call| list.len == 0 or std.mem.indexOfScalar(u32, list, call.group) != null else false;
                    pc = if (holds) pc + 1 else c.other;
                },
                .back_chars => |n| {
                    var left = n;
                    while (left > 0) : (left -= 1) {
                        pos = s.stepBack(hay, pos) orelse {
                            ok = false;
                            break;
                        };
                    }
                    s.steps +|= n / compare_bytes_per_step;
                    pc += 1;
                },
                .back_range => |r| {
                    var left = r.min;
                    while (left > 0) : (left -= 1) {
                        pos = s.stepBack(hay, pos) orelse {
                            ok = false;
                            break;
                        };
                    }
                    pc += 1;
                    if (ok) {
                        var k = r.min;
                        while (k < r.max) : (k += 1) {
                            const before = s.stepBack(hay, pos) orelse break;
                            try s.push(.{ .branch = .{ .pc = pc, .pos = pos } });
                            pos = before;
                        }
                    }
                },
                .at_mark => |slot| if (s.regs[slot] == pos) {
                    pc += 1;
                } else {
                    ok = false;
                },
                .goto_mark => |slot| {
                    pos = s.regs[slot];
                    pc += 1;
                },
                .script_check => |slot| {
                    const from = @min(s.regs[slot], pos);
                    s.steps +|= (pos - from) / compare_bytes_per_step;
                    if (pcre_unicode.isScriptRun(hay[from..pos], s.prog.utf8)) pc += 1 else ok = false;
                },
                .scan_start => |sc| if (s.anySet(sc.list)) |g| {
                    try s.setReg(sc.slot, pos);
                    try s.setReg(sc.slot + 1, hay.len);
                    try s.push(.{ .marker = .{ .kind = .atomic, .pos = pos, .resume_pc = 0 } });
                    try s.setReg(@intCast(end_reg), s.regs[2 * g + 1]);
                    pos = s.regs[2 * g];
                    hay = whole[0..s.regs[end_reg]];
                    pc += 1;
                } else {
                    ok = false;
                },
                .scan_end => |slot| {
                    _ = s.cutToMarker();
                    pos = s.regs[slot];
                    try s.setReg(@intCast(end_reg), s.regs[slot + 1]);
                    hay = whole[0..s.regs[end_reg]];
                    pc += 1;
                },
                .accept, .match => if (s.inCall() != null) {
                    pc = try s.leaveCall();
                } else if (pos == start and (s.prog.not_empty or (s.prog.not_empty_at_start and start == search_start)) and s.regs[0] == pos) {
                    ok = false;
                } else if (s.end_at != null and s.end_at.? != pos) {
                    ok = false;
                } else if (insts[pc] == .accept) {
                    try s.setReg(1, pos);
                    return true;
                } else if (s.prog.longest and !any) {
                    // Keep the longest; go on exploring the other alternatives.
                    if (!s.have_best or s.regs[1] > s.best[1]) {
                        @memcpy(s.best, s.regs);
                        s.have_best = true;
                    }
                    // Nothing can be longer than the rest of the text.
                    if (s.best[1] == hay.len) return s.finishRun();
                    ok = false;
                } else return true,
            }
            if (!ok) {
                switch (s.backtrack(&pos)) {
                    .retry => |to| pc = to,
                    .exhausted => return s.finishRun(),
                    .commit => {
                        s.ended = .commit;
                        return s.finishRun();
                    },
                    .skip => |at| {
                        s.ended = .{ .skip = at };
                        return s.finishRun();
                    },
                }
                if (s.prog.has_scan) hay = whole[0..s.regs[end_reg]];
            }
        }
    }
};

const BackrefResult = struct {
    /// Length of the matching text, or null.
    len: ?usize,
    /// Roughly how many bytes of the capture were looked at.
    compared: usize,
};

/// Compares the text at `pos` with the captured text hay[a..e].
/// Case-insensitive comparison in Unicode mode works on characters (simple case
/// folding), so the two texts may differ in byte length.
fn backref(hay: []const u8, a: usize, e: usize, pos: usize, ignore_case: bool, unicode_mode: bool) BackrefResult {
    if (!ignore_case or !unicode_mode) {
        const len = e - a;
        if (hay.len - pos < len) return .{ .len = null, .compared = 0 };
        // In chunks, so a mismatch reports how far the comparison got.
        var done: usize = 0;
        while (done < len) {
            const n = @min(len - done, compare_bytes_per_step);
            if (!eqlBytes(hay[a + done ..][0..n], hay[pos + done ..][0..n], ignore_case))
                return .{ .len = null, .compared = done };
            done += n;
        }
        return .{ .len = len, .compared = len };
    }
    var i = a;
    var j = pos;
    while (i < e) {
        const x = context.decodeAt(hay, i);
        const y = context.decodeAt(hay, j);
        if (x != null and y != null and i + x.?.len <= e) {
            if (!unicode.eqlFold(x.?.cp, y.?.cp)) return .{ .len = null, .compared = i - a };
            i += x.?.len;
            j += y.?.len;
        } else {
            // Not a whole character: compare the bytes themselves.
            if (j >= hay.len or hay[j] != hay[i]) return .{ .len = null, .compared = i - a };
            i += 1;
            j += 1;
        }
    }
    return .{ .len = j - pos, .compared = e - a };
}

fn eqlBytes(a: []const u8, b: []const u8, ignore_case: bool) bool {
    return if (ignore_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}
