// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Syntax-independent regular-expression AST. Every parser produces this tree
//! and the compiler consumes it, so engines never see syntax details.
//!
//! Nodes are allocated from the parser's arena; the tree is freed as a whole
//! once compilation is done.

const ByteSet = @import("byteset.zig").ByteSet;
const CpRange = @import("utf8.zig").CpRange;

pub const Assertion = enum {
    line_start, // ^ in line mode
    line_end, // $ in line mode
    text_start, // \A, or ^ outside line mode
    text_end, // \z
    text_end_or_final_newline, // \Z, or $ outside line mode
    word_boundary,
    not_word_boundary,
    word_start, // \<
    word_end, // \>
    search_start, // \G: position where this search began
    // .pcre only:
    ucp_boundary, // \b where word characters are Unicode's (PCRE2's UCP)
    ucp_not_boundary,
    ascii_boundary, // \b that stays ASCII whatever the mode: (?aW)
    ascii_not_boundary,
    latin1_boundary, // the same with a byte per character
    latin1_not_boundary,
    inner_line_start, // (?m)^: not after a final newline
};

pub const Greed = enum { greedy, lazy, possessive };

pub const Node = union(enum) {
    empty,
    byte: u8,
    /// `.`; the payload says whether it also matches '\n'.
    any: bool,
    set: ByteSet,
    /// utf8 mode only: sorted, merged ranges of Unicode scalar values.
    cp_set: []const CpRange,
    concat: []const *const Node,
    alt: []const *const Node,
    repeat: Repeat,
    /// Capturing group when `index` is non-null (1-based), else plain grouping.
    group: Group,
    atomic: *const Node,
    look: Look,
    assertion: Assertion,
    backref: Backref,
    // Only the .pcre dialect makes the nodes below.
    /// `\C`: one byte, whatever the mode.
    any_byte,
    /// `\K`: the match is reported from here.
    match_reset,
    /// A subroutine call of a group; 0 is the whole pattern.
    call: u32,
    cond: Cond,
    verb: Verb,
    /// `(*sr:`: what the body matched must be a script run.
    script_run: *const Node,
    scan: Scan,
};

pub const Cond = struct {
    when: When,
    yes: *const Node,
    no: *const Node,

    pub const When = union(enum) {
        /// Any of these groups has matched.
        groups: []const u32,
        /// Inside a call (of one of these groups, when there are any).
        recursion: []const u32,
        /// Also `(?(DEFINE)`.
        never,
        always,
        /// A `.look` node, never negated.
        look: *const Node,
    };
};

pub const Verb = struct {
    kind: enum { accept, commit, prune, skip, then, mark },
    /// Of `(*MARK:name)` and `(*SKIP:name)`.
    name: []const u8 = "",
    /// For `accept`: the capture groups it closes, innermost first.
    groups: []const u32 = &.{},
};

/// `(*scs:`: `sub` is matched, anchored, against the text of the first of
/// `groups` that is set.
pub const Scan = struct {
    groups: []const u32,
    sub: *const Node,
};

pub const Repeat = struct {
    sub: *const Node,
    min: u32,
    max: ?u32, // null = unbounded
    greed: Greed,
};

pub const Group = struct {
    sub: *const Node,
    index: ?u32,
};

pub const Look = struct {
    sub: *const Node,
    ahead: bool,
    negate: bool,
    /// False for `(?*`, which may be re-entered by backtracking.
    atomic: bool = true,
};

pub const Backref = struct {
    index: u32,
    ignore_case: bool,
    /// Further groups with the same name, tried when `index` is unset.
    also: []const u32 = &.{},
};
