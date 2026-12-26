// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! regex-zig: a pure-Zig regular-expression library (see SPEC.md).
//!
//! Five syntaxes (Perl, Oniguruma, POSIX ERE and BRE, Rust); a lazy DFA and a
//! Pike VM, linear per search, and a bounded backtracker for what they cannot
//! run; pattern sets; isMatch/matches/count/findAll/split/replaceAll on
//! Searcher (ops.zig); line search over memory or a `std.Io.Reader`; UTF-8
//! matching (Options.utf8) with Unicode properties and simple case folding
//! (-Dunicode_tables=false leaves the tables out). Full case folding and
//! streaming of matches that span lines are not implemented.
//!
//! Untrusted patterns: `Limits` bounds compile time, program and capture
//! memory and backtracking. Check `Regex.isLinearTime` if backtracking is not
//! acceptable, and bound the input if you iterate over all matches.

const std = @import("std");
const parse = @import("parse.zig");
const program = @import("program.zig");
const backtrack = @import("backtrack.zig");
const ops = @import("ops.zig");
const stream = @import("stream.zig");

pub const Dialect = parse.Dialect;
pub const Whole = parse.Whole;
pub const PcreOptions = parse.PcreOptions;
pub const Limits = parse.Limits;
pub const Error = parse.Error;
pub const Diagnostic = parse.Diagnostic;
/// A named group: its name and its group number.
pub const Name = parse.Name;
pub const escape = @import("escape.zig").escape;
pub const MatchError = backtrack.MatchError;
pub const Match = backtrack.Match;
pub const Searcher = backtrack.Searcher;
pub const Engine = program.Engine;
pub const Span = ops.Span;
pub const Line = ops.Line;
pub const MatchingLines = ops.MatchingLines;
pub const LineStream = stream.LineStream;
pub const Matches = ops.Matches;
pub const ReplaceError = ops.ReplaceError;

pub const Options = struct {
    dialect: Dialect = .perl,
    ignore_case: bool = false,
    /// Match over UTF-8: the pattern must be valid UTF-8, and `.`, classes,
    /// negation and `\x{...}` work on Unicode scalar values. Invalid UTF-8 in
    /// the haystack never matches `.` or a class and never causes a crash.
    /// Also allows `\p{..}`. See `unicode` for the classes and case folding,
    /// and docs/decisions/0001-utf8-matching.md for what is not
    /// covered (full case folding).
    utf8: bool = false,
    /// With `utf8`: `\w \d \s \b` and the common POSIX classes are
    /// Unicode-aware, and `ignore_case` / `(?i)` uses Unicode simple case
    /// folding. Set to false to keep all of those ASCII-only while still
    /// matching whole characters; `\p{..}` keeps working. Ignored without
    /// `utf8`.
    unicode: bool = true,
    limits: Limits = .{},
    /// Which engine runs the pattern. `.auto` picks the Pike VM (linear
    /// time) unless the pattern needs the backtracker; `.backtrack` and
    /// `.pike` force one, mainly for tests. See docs/decisions/0002-matching-engines.md.
    engine: Engine = .auto,
    /// Read by the `.pcre` dialect only. There `utf8` is PCRE2's UTF mode and
    /// `utf8 and unicode` its UCP; a pattern may turn either on itself.
    pcre: PcreOptions = .{},
    /// The `m` flag: `^` and `$` also match at line boundaries. Like `(?m)` at
    /// the start of the pattern; a group may still turn it off. Not read by
    /// the POSIX and `.pcre` dialects.
    multi_line: bool = false,
    /// The `s` flag: `.` also matches a newline (same dialects).
    dot_all: bool = false,
    /// The `x` flag: white space and `#` comments are ignored (same dialects).
    extended: bool = false,

    fn startFlags(o: Options) parse.StartFlags {
        const takes = o.dialect == .perl or o.dialect == .oniguruma or o.dialect == .rust;
        return if (takes) .{ .multi_line = o.multi_line, .dot_all = o.dot_all, .extended = o.extended } else .{};
    }
};

/// A compiled pattern. Immutable after compile, so it may be shared between
/// threads; matching state lives in a Searcher.
pub const Regex = struct {
    /// Compiles a parsed pattern; shared by `compile` and `RegexSet`.
    fn compileParsed(gpa: std.mem.Allocator, parsed: parse.Parsed, options: Options, d: *Diagnostic) Error!Regex {
        const info = parsed.pcre;
        var limits = options.limits;
        if (info) |i| if (i.match_limit) |m| {
            limits.max_steps = @min(limits.max_steps, m);
        };
        const prog = try program.compile(gpa, parsed, limits, .{
            .utf8 = if (info) |i| i.utf8 else options.utf8,
            // For .pcre this is UCP, with or without UTF mode: caseless
            // back-references follow it.
            .unicode = if (info) |i| i.ucp else options.utf8 and options.unicode,
            .longest = options.dialect == .posix_ere or options.dialect == .posix_bre,
            .engine = options.engine,
        }, d);
        return .{ .prog = prog, .limits = limits };
    }

    prog: program.Program,
    limits: Limits,

    /// `diag`, when given, receives the position and reason for a failure.
    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, options: Options, diag: ?*Diagnostic) Error!Regex {
        var scratch: Diagnostic = .{};
        const d = diag orelse &scratch;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const parsed = try parse.parse(arena_state.allocator(), gpa, pattern, options.dialect, options.ignore_case, options.utf8, options.utf8 and options.unicode, options.limits, options.pcre, options.startFlags(), d);
        return compileParsed(gpa, parsed, options, d);
    }

    pub fn deinit(re: *Regex, gpa: std.mem.Allocator) void {
        re.prog.deinit(gpa);
    }

    /// The Regex must outlive the Searcher (it owns the program memory).
    pub fn searcher(re: *const Regex, gpa: std.mem.Allocator) !Searcher {
        return Searcher.init(gpa, re.prog, re.limits);
    }

    /// True when each search runs in time linear in the input (the DFA or the
    /// Pike VM). False when the backtracker runs the pattern, bounded only by
    /// `Limits.max_steps` and `max_stack`: because it needs it (back-reference,
    /// look-around, atomic group, possessive quantifier), because it is too
    /// large for the linear-time program (`max_program_len`; this can happen
    /// to a large Unicode repeat such as `\p{L}{40}` in any dialect), or
    /// because `Options.engine` asked for it. Check this before accepting
    /// untrusted patterns that must not backtrack. The bound is per `find`.
    pub fn isLinearTime(re: *const Regex) bool {
        return re.prog.engine != .backtrack;
    }

    /// The named groups, in the order they appear in the pattern. Borrowed
    /// from the Regex.
    pub fn groupNames(re: *const Regex) []const Name {
        return re.prog.names;
    }

    /// Number of capture groups (not counting group 0).
    pub fn groupCount(re: *const Regex) u32 {
        return re.prog.group_count;
    }
};

/// Many patterns searched together (for `grep -f`). The combined pattern
/// matches wherever any member does; with leftmost-first dialects an earlier
/// pattern wins a tie at the same position. Capture groups are not reported
/// and back-references are rejected. Each pattern is also compiled alone, so
/// `matchedPatterns` can say which ones match.
pub const RegexSet = struct {
    all: Regex,
    each: []Regex,

    /// `diag.pattern` is the index of the pattern a failure is in, or
    /// `patterns.len` when no single pattern is at fault: the combined program
    /// exceeds a limit.
    pub fn compile(gpa: std.mem.Allocator, patterns: []const []const u8, options: Options, diag: ?*Diagnostic) Error!RegexSet {
        var scratch: Diagnostic = .{};
        const d = diag orelse &scratch;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const parsed = try parse.parseSet(arena_state.allocator(), gpa, patterns, options.dialect, options.ignore_case, options.utf8, options.utf8 and options.unicode, options.limits, options.startFlags(), d);
        const each = try gpa.alloc(Regex, patterns.len);
        var done: usize = 0;
        errdefer {
            for (each[0..done]) |*r| r.deinit(gpa);
            gpa.free(each);
        }
        for (patterns, 0..) |pat, i| {
            each[i] = Regex.compile(gpa, pat, options, d) catch |e| {
                d.pattern = i;
                return e;
            };
            done = i + 1;
        }
        // Last, so that a pattern which fails on its own has been blamed.
        const all = Regex.compileParsed(gpa, parsed, options, d) catch |e| {
            d.pattern = patterns.len;
            return e;
        };
        return .{ .all = all, .each = each };
    }

    pub fn deinit(set: *RegexSet, gpa: std.mem.Allocator) void {
        for (set.each) |*r| r.deinit(gpa);
        gpa.free(set.each);
        set.all.deinit(gpa);
    }

    /// `Regex.isLinearTime` for the combined pattern and every member.
    pub fn isLinearTime(set: *const RegexSet) bool {
        for (set.each) |*re| if (!re.isLinearTime()) return false;
        return set.all.isLinearTime();
    }

    pub fn len(set: *const RegexSet) usize {
        return set.each.len;
    }

    /// A Searcher for the combined pattern: `find`, `isMatch`, `matches`, ...
    /// The set must outlive it.
    pub fn searcher(set: *const RegexSet, gpa: std.mem.Allocator) !Searcher {
        return set.all.searcher(gpa);
    }

    /// The indices (ascending) of the patterns that match somewhere in `hay`.
    /// The caller frees the result.
    pub fn matchedPatterns(set: *const RegexSet, gpa: std.mem.Allocator, hay: []const u8) ![]usize {
        var out: std.ArrayList(usize) = .empty;
        errdefer out.deinit(gpa);
        for (set.each, 0..) |*re, i| {
            var s = try re.searcher(gpa);
            defer s.deinit();
            if (try s.isMatch(hay)) try out.append(gpa, i);
        }
        return out.toOwnedSlice(gpa);
    }
};

test {
    _ = @import("stream.zig");
    _ = @import("byteset.zig");
    _ = @import("utf8.zig");
    _ = @import("unicode.zig");
    _ = @import("tests.zig");
    _ = @import("pcre_tests.zig");
}
