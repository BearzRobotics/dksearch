// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! CSS selectors (Selectors Level 4) with the namespaces of CSS Namespaces 3:
//! type, universal, class, id and attribute selectors; the four combinators;
//! `:is()`, `:where()`, `:not()`; `:root`, `:empty`, `:link`, `:any-link`,
//! `:lang()`, `:dir()`; the child and type counting pseudo-classes with
//! `:nth-child(An+B of S)`; `&` and relative selectors in nested rules (CSS
//! Nesting 1); and the pseudo-elements of `Pseudo`.
//!
//! `:has()` looks down and along the tree, so it needs memory for the nodes it
//! visits; the caller gives it some, and without it `:has()` matches nothing.
//! The states of a page in use (`:hover`, `:focus`, `:visited`, `:target` and
//! the like) and the pseudo-elements of controls and shadow trees are read, and
//! nothing in a book is ever in them. A selector using any other name is not
//! kept, as the standard says.

const std = @import("std");
const mem = std.mem;

const css = @import("../css/parser.zig");
const xmldoc = @import("../xmldoc.zig");

/// What matching may spend: steps, and memory for `:has()`.
pub const Budget = struct {
    left: u64,
    a: ?mem.Allocator = null,
};

/// How far down `:has()` looks.
const max_has_depth = 256;

/// More compounds than this and the selector is not kept.
const max_compounds = 16;
/// Selector lists inside selector lists inside selector lists.
const max_nesting = 4;

pub const Test = union(enum) {
    type: []const u8,
    /// The element's namespace; "" for none.
    namespace: []const u8,
    id: []const u8,
    class: []const u8,
    /// `[name]`, or with a value and one of `Operator`.
    attribute: Attribute,
    root,
    empty,
    /// `:link` and `:any-link`: no link has been visited.
    link,
    /// `:first-child`, `:nth-last-of-type()` and the rest.
    nth: Nth,
    /// `:only-child` and `:only-of-type`; true for the latter.
    only: bool,
    /// `:lang()`: any of these language ranges.
    lang: []const []const u8,
    /// `:dir()`: true for `rtl`.
    dir: bool,
    /// `:has()`: any of these.
    has: []const Relative,
    /// Only this element. Made while matching `:has()`.
    element: *const xmldoc.Element,
    /// A state no element of a book is in: `:hover`, `:visited`, `:target`...
    never,
    /// A state of a form control, from its attributes.
    state: State,
    /// `:is()` and `:where()`.
    any: []const Selector,
    /// `:not()`.
    none: []const Selector,
};

pub const State = enum { defined, checked, disabled, enabled, required, optional, read_only, read_write, placeholder_shown };

/// One of the selectors of `:has()`, and how it starts from the element.
pub const Relative = struct {
    combinator: Combinator,
    selector: Selector,
};

pub const Attribute = struct {
    name: []const u8,
    /// The attribute's namespace, "" for none; null for any.
    namespace: ?[]const u8,
    value: ?[]const u8,
    operator: Operator,
    /// The `i` flag: ASCII letters match without regard to case.
    insensitive: bool,
};

/// `=`, `~=`, `|=`, `^=`, `$=` and `*=`.
pub const Operator = enum { equals, word, dash, prefix, suffix, substring };

/// Every `a`th element from the `b`th: positions `b`, `b + a`, `b + 2a`...
pub const Nth = struct {
    a: i32 = 0,
    b: i32,
    from_end: bool = false,
    of_type: bool = false,
    /// Only siblings that match one of these are counted; empty for all.
    of: []const Selector = &.{},
};

/// The part of an element a selector is for.
pub const Pseudo = enum {
    none,
    before,
    after,
    first_letter,
    first_line,
    marker,
    /// One a book has no use for, such as `::placeholder` or `::part()`.
    other,
};

pub const Combinator = enum { descendant, child, next_sibling, later_sibling };

pub const Compound = struct {
    tests: []const Test,
    /// How it relates to the compound before it; unused on the first.
    combinator: Combinator,
};

pub const Selector = struct {
    /// Left to right.
    compounds: []const Compound,
    /// Ids, then classes and attributes, then types (§17), a byte each.
    specificity: u32,
    pseudo: Pseudo = .none,

    pub fn last(s: Selector) []const Test {
        return s.compounds[s.compounds.len - 1].tests;
    }
};

/// An element and how it was reached.
pub const Node = struct {
    element: *const xmldoc.Element,
    parent: ?*const Node,
    /// The element children of the parent, this one among them at `index`;
    /// empty for the root.
    siblings: []const *const xmldoc.Element = &.{},
    index: usize = 0,

    fn before(n: *const Node) []const *const xmldoc.Element {
        return n.siblings[0..n.index];
    }

    fn after(n: *const Node) []const *const xmldoc.Element {
        return if (n.siblings.len == 0) &.{} else n.siblings[n.index + 1 ..];
    }

    fn sibling(n: *const Node, index: usize) Node {
        return .{ .element = n.siblings[index], .parent = n.parent, .siblings = n.siblings, .index = index };
    }
};

/// What a sheet's `@namespace` rules declare.
pub const Namespaces = struct {
    prefixes: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// For type selectors written without a prefix.
    default: ?[]const u8 = null,
};

/// Appends the selectors of a rule's prelude, or none if any of them is not
/// valid. Names borrow from the parse.
/// `parent` holds the selectors of the rule this one is nested in.
pub fn parse(a: mem.Allocator, list: *std.ArrayList(Selector), prelude: []const css.Value, namespaces: *const Namespaces, parent: ?[]const Selector) mem.Allocator.Error!void {
    var p: Parser = .{ .a = a, .namespaces = namespaces, .parent = parent };
    var items: Items = .{ .values = prelude };
    const from = list.items.len;
    while (items.next()) |item| {
        const whole = if (parent != null) try relative(a, item) else item;
        // One that cannot be read spoils the rule (Selectors 4 §3.1).
        const s = try p.complex(whole) orelse return list.shrinkRetainingCapacity(from);
        try list.append(a, s);
    }
}

/// A nested selector without `&` is read as if it began with one.
fn relative(a: mem.Allocator, item: []const css.Value) mem.Allocator.Error![]const css.Value {
    var first: usize = 0;
    while (first < item.len and space(item[first])) first += 1;
    if (first == item.len) return item;
    const combinator = delim(item[first], '>') or delim(item[first], '+') or delim(item[first], '~');
    if (!combinator and mentionsParent(item, 0)) return item;
    const out = try a.alloc(css.Value, item.len - first + 2);
    out[0] = .{ .token = .{ .type = .delim, .start = 0, .end = 0, .value = "&" } };
    out[1] = .{ .token = .{ .type = .whitespace, .start = 0, .end = 0 } };
    @memcpy(out[2..], item[first..]);
    return out;
}

fn mentionsParent(list: []const css.Value, depth: u32) bool {
    for (list) |v| {
        if (delim(v, '&')) return true;
        if (v == .group and depth < max_nesting and mentionsParent(v.group.values, depth + 1)) return true;
    }
    return false;
}

/// The parts of a comma separated list.
const Items = struct {
    values: []const css.Value,
    at: usize = 0,
    done: bool = false,

    fn next(items: *Items) ?[]const css.Value {
        if (items.done) return null;
        const start = items.at;
        while (items.at < items.values.len) : (items.at += 1) {
            const v = items.values[items.at];
            if (v == .token and v.token.type == .comma) {
                items.at += 1;
                return items.values[start .. items.at - 1];
            }
        }
        items.done = true;
        return items.values[start..];
    }
};

fn ident(v: css.Value) ?[]const u8 {
    return if (v == .token and v.token.type == .ident) v.token.value else null;
}

fn delim(v: css.Value, c: u8) bool {
    return v == .token and v.token.type == .delim and v.token.value.len == 1 and v.token.value[0] == c;
}

fn space(v: css.Value) bool {
    return v == .token and v.token.type == .whitespace;
}

/// Ids, classes and types counted apart.
const Weight = [3]u32;

fn pack(w: Weight) u32 {
    return @as(u32, @min(w[0], 255)) << 16 | @as(u32, @min(w[1], 255)) << 8 | @min(w[2], 255);
}

fn addPacked(w: *Weight, specificity: u32) void {
    for (w, [_]u5{ 16, 8, 0 }) |*sum, shift| sum.* +|= specificity >> shift & 255;
}

fn highest(list: []const Selector) u32 {
    var out: u32 = 0;
    for (list) |s| out = @max(out, s.specificity);
    return out;
}

const Parser = struct {
    a: mem.Allocator,
    namespaces: *const Namespaces,
    parent: ?[]const Selector,
    depth: u32 = 0,
    in_has: bool = false,
    /// `highest(parent)`, once known: a selector may name `&` many times, and
    /// the list can be long (CSS-5).
    parent_specificity: ?u32 = null,

    const Error = mem.Allocator.Error;

    fn complex(p: *Parser, values: []const css.Value) Error!?Selector {
        var compounds: std.ArrayList(Compound) = .empty;
        var tests: std.ArrayList(Test) = .empty;
        var weight: Weight = @splat(0);
        var combinator: Combinator = .descendant;
        var next: Combinator = .descendant;
        var gap = false;
        var any = false;
        // A type or universal selector opens its compound.
        var started = false;
        var pseudo: Pseudo = .none;
        var i: usize = 0;
        while (i < values.len) {
            const v = values[i];
            if (space(v)) {
                gap = any;
                i += 1;
                continue;
            }
            // Only the states of a page in use may follow a pseudo-element.
            if (pseudo != .none) {
                if (!(v == .token and v.token.type == .colon) or i + 1 >= values.len) return null;
                const name = ident(values[i + 1]) orelse return null;
                if (!listed(name, &user_actions)) return null;
                try tests.append(p.a, .never);
                weight[1] += 1;
                i += 2;
                continue;
            }
            if (delim(v, '>') or delim(v, '+') or delim(v, '~')) {
                if (!any or next != .descendant) return null;
                next = if (delim(v, '>')) .child else if (delim(v, '+')) .next_sibling else .later_sibling;
                gap = true;
                i += 1;
                continue;
            }
            if (gap) {
                if (compounds.items.len + 1 >= max_compounds) return null;
                try compounds.append(p.a, .{ .tests = try tests.toOwnedSlice(p.a), .combinator = combinator });
                combinator = next;
                next = .descendant;
                gap = false;
                started = false;
            }
            if (pseudoElement(values[i..])) |found| {
                if (p.depth != 0 or p.in_has) return null;
                // Alone, it belongs to any element.
                if (!started) if (p.namespaces.default) |uri| try tests.append(p.a, .{ .namespace = uri });
                pseudo = found[0];
                i += found[1];
                weight[2] += 1;
                started = true;
                any = true;
                continue;
            }
            const bar = i + 1 < values.len and delim(values[i + 1], '|');
            if (ident(v) != null or delim(v, '*') or delim(v, '|')) {
                // `name`, `prefix|name`, `*|name`, `|name`, or `*` for `name`.
                if (started) return null;
                var namespace: ?[]const u8 = p.namespaces.default;
                var name = v;
                if (delim(v, '|')) {
                    namespace = "";
                    if (i + 1 >= values.len) return null;
                    name = values[i + 1];
                    i += 2;
                } else if (bar) {
                    namespace = if (ident(v)) |prefix| p.namespaces.prefixes.get(prefix) orelse return null else null;
                    if (i + 2 >= values.len) return null;
                    name = values[i + 2];
                    i += 3;
                } else i += 1;
                if (ident(name)) |local| {
                    try tests.append(p.a, .{ .type = local });
                    weight[2] += 1;
                } else if (!delim(name, '*')) return null;
                if (namespace) |uri| try tests.append(p.a, .{ .namespace = uri });
            } else {
                // A default namespace restricts a compound with no type, too.
                if (!started) if (p.namespaces.default) |uri| try tests.append(p.a, .{ .namespace = uri });
                switch (v) {
                    .token => |t| switch (t.type) {
                        .hash => {
                            try tests.append(p.a, .{ .id = t.value });
                            weight[0] += 1;
                            i += 1;
                        },
                        .delim => if (delim(v, '&')) {
                            // Outside a style rule it is the root.
                            if (p.parent) |list| {
                                try tests.append(p.a, .{ .any = list });
                                if (p.parent_specificity == null) p.parent_specificity = highest(list);
                                addPacked(&weight, p.parent_specificity.?);
                            } else try tests.append(p.a, .root);
                            i += 1;
                        } else {
                            if (!delim(v, '.') or i + 1 >= values.len) return null;
                            try tests.append(p.a, .{ .class = ident(values[i + 1]) orelse return null });
                            weight[1] += 1;
                            i += 2;
                        },
                        .colon => {
                            if (i + 1 >= values.len) return null;
                            const found = try p.pseudoClass(values[i + 1], &weight) orelse return null;
                            try tests.append(p.a, found);
                            i += 2;
                        },
                        else => return null,
                    },
                    .group => |g| {
                        if (g.open != .open_square) return null;
                        try tests.append(p.a, .{ .attribute = p.attribute(g.values) orelse return null });
                        weight[1] += 1;
                        i += 1;
                    },
                }
            }
            started = true;
            any = true;
        }
        // A combinator with nothing after it.
        if (!any or next != .descendant) return null;
        try compounds.append(p.a, .{ .tests = try tests.toOwnedSlice(p.a), .combinator = combinator });
        return .{ .compounds = try compounds.toOwnedSlice(p.a), .specificity = pack(weight), .pseudo = pseudo };
    }

    /// A list of selectors in parentheses. A `forgiving` one drops what it
    /// cannot read; otherwise that spoils the list.
    fn nested(p: *Parser, values: []const css.Value, forgiving: bool) Error!?[]const Selector {
        if (p.depth >= max_nesting) return null;
        p.depth += 1;
        defer p.depth -= 1;
        var list: std.ArrayList(Selector) = .empty;
        var items: Items = .{ .values = values };
        while (items.next()) |item| {
            if (try p.complex(item)) |s| try list.append(p.a, s) else if (!forgiving) return null;
        }
        return list.items;
    }

    fn pseudoClass(p: *Parser, v: css.Value, weight: *Weight) Error!?Test {
        switch (v) {
            .token => {
                const name = ident(v) orelse return null;
                const simple = [_]struct { []const u8, Test }{
                    .{ "first-child", .{ .nth = .{ .b = 1 } } },
                    .{ "last-child", .{ .nth = .{ .b = 1, .from_end = true } } },
                    .{ "first-of-type", .{ .nth = .{ .b = 1, .of_type = true } } },
                    .{ "last-of-type", .{ .nth = .{ .b = 1, .of_type = true, .from_end = true } } },
                    .{ "only-child", .{ .only = false } },
                    .{ "only-of-type", .{ .only = true } },
                    .{ "root", .root },
                    .{ "empty", .empty },
                    .{ "link", .link },
                    .{ "any-link", .link },
                };
                for (simple) |s| if (std.ascii.eqlIgnoreCase(name, s[0])) {
                    weight[1] += 1;
                    return s[1];
                };
                const states = [_]struct { []const u8, State }{
                    .{ "defined", .defined },     .{ "checked", .checked },       .{ "disabled", .disabled },
                    .{ "enabled", .enabled },     .{ "required", .required },     .{ "optional", .optional },
                    .{ "read-only", .read_only }, .{ "read-write", .read_write }, .{ "placeholder-shown", .placeholder_shown },
                };
                for (states) |st| if (std.ascii.eqlIgnoreCase(name, st[0])) {
                    weight[1] += 1;
                    return .{ .state = st[1] };
                };
                if (std.ascii.eqlIgnoreCase(name, "scope")) {
                    weight[1] += 1;
                    return .root;
                }
                if (listed(name, &user_actions) or listed(name, &never_classes)) {
                    weight[1] += 1;
                    return .never;
                }
                return null;
            },
            .group => |g| {
                if (g.open != .function) return null;
                if (std.ascii.eqlIgnoreCase(g.name, "not")) {
                    const list = try p.nested(g.values, false) orelse return null;
                    addPacked(weight, highest(list));
                    return .{ .none = list };
                }
                if (std.ascii.eqlIgnoreCase(g.name, "has")) {
                    if (p.in_has or p.depth >= max_nesting) return null;
                    p.in_has = true;
                    p.depth += 1;
                    defer {
                        p.in_has = false;
                        p.depth -= 1;
                    }
                    var found: std.ArrayList(Relative) = .empty;
                    var items: Items = .{ .values = g.values };
                    while (items.next()) |item| {
                        var from: usize = 0;
                        while (from < item.len and space(item[from])) from += 1;
                        var combinator: Combinator = .descendant;
                        if (from < item.len and (delim(item[from], '>') or delim(item[from], '+') or delim(item[from], '~'))) {
                            combinator = if (delim(item[from], '>')) .child else if (delim(item[from], '+')) .next_sibling else .later_sibling;
                            from += 1;
                        }
                        const inner = try p.complex(item[from..]) orelse return null;
                        try found.append(p.a, .{ .combinator = combinator, .selector = inner });
                    }
                    if (found.items.len == 0) return null;
                    var worst: u32 = 0;
                    for (found.items) |r| worst = @max(worst, r.selector.specificity);
                    addPacked(weight, worst);
                    return .{ .has = found.items };
                }
                if (listed(g.name, &never_functions)) {
                    // `:state(name)` and the others take something.
                    if (only(g.values) == null) return null;
                    weight[1] += 1;
                    return .never;
                }
                const is = std.ascii.eqlIgnoreCase(g.name, "is") or std.ascii.eqlIgnoreCase(g.name, "matches") or
                    std.ascii.eqlIgnoreCase(g.name, "-webkit-any") or std.ascii.eqlIgnoreCase(g.name, "-moz-any");
                if (is or std.ascii.eqlIgnoreCase(g.name, "where")) {
                    const list = try p.nested(g.values, true) orelse return null;
                    // `:where()` adds nothing.
                    if (is) addPacked(weight, highest(list));
                    return .{ .any = list };
                }
                weight[1] += 1;
                if (std.ascii.eqlIgnoreCase(g.name, "lang")) {
                    var ranges: std.ArrayList([]const u8) = .empty;
                    var items: Items = .{ .values = g.values };
                    while (items.next()) |item| {
                        const one = only(item) orelse return null;
                        if (one != .token or (one.token.type != .ident and one.token.type != .string)) return null;
                        try ranges.append(p.a, one.token.value);
                    }
                    return .{ .lang = ranges.items };
                }
                if (std.ascii.eqlIgnoreCase(g.name, "dir")) {
                    const word = ident(only(g.values) orelse return null) orelse return null;
                    if (std.ascii.eqlIgnoreCase(word, "rtl")) return .{ .dir = true };
                    return if (std.ascii.eqlIgnoreCase(word, "ltr")) .{ .dir = false } else null;
                }
                var out: Nth = .{ .b = 0 };
                const kinds = [_]struct { []const u8, bool, bool }{
                    .{ "nth-child", false, false },  .{ "nth-last-child", true, false },
                    .{ "nth-of-type", false, true }, .{ "nth-last-of-type", true, true },
                };
                for (kinds) |k| {
                    if (!std.ascii.eqlIgnoreCase(g.name, k[0])) continue;
                    out.from_end = k[1];
                    out.of_type = k[2];
                    break;
                } else return null;
                var end = g.values.len;
                for (g.values, 0..) |inner, i| {
                    const word = ident(inner) orelse continue;
                    if (!std.ascii.eqlIgnoreCase(word, "of")) continue;
                    if (out.of_type) return null;
                    out.of = try p.nested(g.values[i + 1 ..], false) orelse return null;
                    addPacked(weight, highest(out.of));
                    end = i;
                    break;
                }
                out.a, out.b = anPlusB(g.values[0..end]) orelse return null;
                return .{ .nth = out };
            },
        }
    }

    fn attribute(p: *Parser, values: []const css.Value) ?Attribute {
        var tokens: [8]css.Value = undefined;
        var n: usize = 0;
        for (values) |v| {
            if (v != .token) return null;
            if (space(v)) continue;
            if (n == tokens.len) return null;
            tokens[n] = v;
            n += 1;
        }
        var out: Attribute = .{ .name = "", .namespace = "", .value = null, .operator = .equals, .insensitive = false };
        var at: usize = 0;
        // A bar before `=` is the dash operator, not the end of a prefix.
        if (n >= 3 and delim(tokens[1], '|') and !delim(tokens[2], '=')) {
            if (ident(tokens[0])) |prefix| {
                out.namespace = p.namespaces.prefixes.get(prefix) orelse return null;
            } else if (delim(tokens[0], '*')) {
                out.namespace = null;
            } else return null;
            at = 2;
        } else if (n >= 2 and delim(tokens[0], '|')) at = 1;
        if (at >= n) return null;
        out.name = ident(tokens[at]) orelse return null;
        at += 1;
        if (at == n) return out;
        if (!delim(tokens[at], '=')) {
            const marks = [_]struct { u8, Operator }{
                .{ '~', .word }, .{ '|', .dash }, .{ '^', .prefix }, .{ '$', .suffix }, .{ '*', .substring },
            };
            out.operator = for (marks) |mark| {
                if (delim(tokens[at], mark[0])) break mark[1];
            } else return null;
            at += 1;
        }
        if (at >= n or !delim(tokens[at], '=') or at + 1 >= n) return null;
        const value_token = tokens[at + 1].token;
        if (value_token.type != .ident and value_token.type != .string) return null;
        out.value = value_token.value;
        at += 2;
        if (at < n) {
            const flag = ident(tokens[at]) orelse return null;
            if (std.ascii.eqlIgnoreCase(flag, "i")) {
                out.insensitive = true;
            } else if (!std.ascii.eqlIgnoreCase(flag, "s")) return null;
            at += 1;
        }
        return if (at == n) out else null;
    }
};

/// `::name`, or the one colon that the four oldest may still be written with,
/// and how many values it takes.
fn listed(name: []const u8, list: []const []const u8) bool {
    for (list) |n| if (std.ascii.eqlIgnoreCase(name, n)) return true;
    return false;
}

/// The states of a page in use.
const user_actions = [_][]const u8{ "hover", "active", "focus", "focus-visible", "focus-within", "target-within", "visited", "user-valid", "user-invalid" };
const never_classes = [_][]const u8{
    "target",             "local-link",   "current",          "past",                  "future",        "playing",                "paused",
    "seeking",            "buffering",    "stalled",          "muted",                 "volume-locked", "fullscreen",             "modal",
    "picture-in-picture", "popover-open", "open",             "closed",                "autofill",      "valid",                  "invalid",
    "in-range",           "out-of-range", "indeterminate",    "default",               "host",          "blank",                  "-webkit-autofill",
    "-moz-focusring",     "focusring",    "-moz-placeholder", "-ms-input-placeholder", "paused",        "active-view-transition",
};
const never_functions = [_][]const u8{ "host", "host-context", "state", "current", "nth-col", "nth-last-col", "active-view-transition-type" };
/// Pseudo-elements a book has nothing for.
const other_idents = [_][]const u8{
    "placeholder",                "selection",           "backdrop",      "file-selector-button", "spelling-error", "grammar-error",   "target-text",
    "scroll-marker",              "scroll-marker-group", "column",        "checkmark",            "picker-icon",    "details-content", "view-transition",
    "view-transition-image-pair", "marker-group",        "scroll-button", "cue",                  "cue-region",
};
const other_functions = [_][]const u8{
    "part",                "slotted",             "highlight",     "picker", "cue", "cue-region", "view-transition-group", "view-transition-image-pair",
    "view-transition-old", "view-transition-new", "scroll-button",
};

fn pseudoElement(values: []const css.Value) ?struct { Pseudo, usize } {
    const colon = struct {
        fn f(v: css.Value) bool {
            return v == .token and v.token.type == .colon;
        }
    }.f;
    if (values.len < 2 or !colon(values[0])) return null;
    const double = colon(values[1]);
    const at: usize = if (double) 2 else 1;
    if (at >= values.len) return null;
    // `::part(name)` and the other functional ones.
    if (double and values[at] == .group and values[at].group.open == .function) {
        const g = values[at].group;
        return if (listed(g.name, &other_functions) and only(g.values) != null) .{ .other, at + 1 } else null;
    }
    const name = ident(values[at]) orelse return null;
    if (double and (listed(name, &other_idents) or mem.startsWith(u8, name, "-webkit-") or mem.startsWith(u8, name, "-moz-") or mem.startsWith(u8, name, "-ms-") or mem.startsWith(u8, name, "-o-"))) {
        return .{ .other, at + 1 };
    }
    const names = [_]struct { []const u8, Pseudo }{
        .{ "before", .before },         .{ "after", .after },   .{ "first-letter", .first_letter },
        .{ "first-line", .first_line }, .{ "marker", .marker },
    };
    for (names) |n| {
        if (!std.ascii.eqlIgnoreCase(name, n[0])) continue;
        if (!double and n[1] == .marker) return null;
        return .{ n[1], at + 1 };
    }
    return null;
}

/// The one value that is not white space.
fn only(values: []const css.Value) ?css.Value {
    var found: ?css.Value = null;
    for (values) |v| {
        if (space(v)) continue;
        if (found != null) return null;
        found = v;
    }
    return found;
}

/// `An+B` (CSS Syntax 3 §6), read from the text its tokens were written as.
fn anPlusB(values: []const css.Value) ?struct { i32, i32 } {
    var buffer: [48]u8 = undefined;
    var n: usize = 0;
    for (values) |v| {
        if (v != .token) return null;
        const t = v.token;
        const parts: [2][]const u8 = switch (t.type) {
            .whitespace => .{ " ", "" },
            .ident, .delim => .{ t.value, "" },
            .number => .{ t.repr, "" },
            .dimension => .{ t.repr, t.value },
            else => return null,
        };
        for (parts) |part| {
            if (part.len > buffer.len - n) return null;
            _ = std.ascii.lowerString(buffer[n..], part);
            n += part.len;
        }
    }
    const text = mem.trim(u8, buffer[0..n], " ");
    if (mem.eql(u8, text, "odd")) return .{ 2, 1 };
    if (mem.eql(u8, text, "even")) return .{ 2, 0 };
    const at = mem.indexOfScalar(u8, text, 'n') orelse {
        return .{ 0, std.fmt.parseInt(i32, text, 10) catch return null };
    };
    const head = text[0..at];
    const a: i32 = if (head.len == 0 or mem.eql(u8, head, "+"))
        1
    else if (mem.eql(u8, head, "-"))
        -1
    else
        std.fmt.parseInt(i32, head, 10) catch return null;
    const tail = mem.trim(u8, text[at + 1 ..], " ");
    if (tail.len == 0) return .{ a, 0 };
    if (tail[0] != '+' and tail[0] != '-') return null;
    const digits = mem.trim(u8, tail[1..], " ");
    if (digits.len == 0 or !std.ascii.isDigit(digits[0])) return null;
    const b = std.fmt.parseInt(i32, digits, 10) catch return null;
    return .{ a, if (tail[0] == '-') -b else b };
}

// -------------------------------------------------------------- matching

/// Whether `selector` matches `node`. `steps` is the work still allowed; at 0
/// nothing matches.
/// `scratch` is memory for `:has()`; null and it never matches.
pub fn matches(selector: Selector, node: *const Node, steps: *u64, scratch: ?mem.Allocator) bool {
    var budget: Budget = .{ .left = steps.*, .a = scratch };
    defer steps.* = budget.left;
    return matchAt(selector.compounds, node, &budget);
}

fn matchAt(compounds: []const Compound, node: *const Node, steps: *Budget) bool {
    const c = compounds[compounds.len - 1];
    if (!matchCompound(c.tests, node, steps)) return false;
    const rest = compounds[0 .. compounds.len - 1];
    if (rest.len == 0) return true;
    switch (c.combinator) {
        .child => return if (node.parent) |p| matchAt(rest, p, steps) else false,
        .descendant => {
            var p = node.parent;
            while (p) |ancestor| : (p = ancestor.parent) {
                if (steps.left == 0) return false;
                if (matchAt(rest, ancestor, steps)) return true;
            }
            return false;
        },
        .next_sibling, .later_sibling => {
            var i = node.before().len;
            while (i > 0) {
                i -= 1;
                if (steps.left == 0) return false;
                const sibling = node.sibling(i);
                if (matchAt(rest, &sibling, steps)) return true;
                if (c.combinator == .next_sibling) break;
            }
            return false;
        },
    }
}

fn matchAny(list: []const Selector, node: *const Node, steps: *Budget) bool {
    for (list) |s| {
        if (steps.left == 0) return false;
        if (matchAt(s.compounds, node, steps)) return true;
    }
    return false;
}

fn matchCompound(tests: []const Test, node: *const Node, steps: *Budget) bool {
    if (steps.left == 0) return false;
    steps.left -= 1;
    const el = node.element;
    for (tests) |t| {
        if (steps.left == 0) return false;
        // Finding and reading an attribute costs what it is long.
        steps.left -|= 1 + el.attributes.len / 8 + switch (t) {
            .class => if (el.attr("class")) |v| v.len / 32 else 0,
            .attribute => |wanted| wanted.name.len / 32 + if (attributeValue(el, wanted)) |v| attributeCost(v, wanted.value orelse "", wanted.operator) else 0,
            .type => |name| name.len / 32,
            .id => |id| id.len / 32,
            else => 0,
        };
        switch (t) {
            .type => |name| if (!mem.eql(u8, el.name.local, name)) return false,
            .namespace => |uri| if (!mem.eql(u8, el.name.uri, uri)) return false,
            .id => |id| if (!mem.eql(u8, el.attr("id") orelse return false, id)) return false,
            .class => |class| if (!hasWord(el.attr("class") orelse return false, class)) return false,
            .attribute => |wanted| {
                const have = attributeValue(el, wanted) orelse return false;
                if (wanted.value) |w| {
                    if (!compare(have, w, wanted.operator, wanted.insensitive)) return false;
                }
            },
            .link => {
                if (!mem.eql(u8, el.name.local, "a") and !mem.eql(u8, el.name.local, "area")) return false;
                if (el.attr("href") == null) return false;
            },
            .root => if (node.parent != null) return false,
            .empty => for (el.children) |child| {
                // Comments and the like are skipped but not free (CSS-4).
                steps.left -|= 1;
                if (steps.left == 0) return false;
                switch (child) {
                    .element => return false,
                    .text, .cdata => |text| if (text.len != 0) return false,
                    else => {},
                }
            },
            .only => |of_type| for (node.siblings, 0..) |other, i| {
                steps.left -|= 1;
                if (i != node.index and (!of_type or sameType(other, el))) return false;
            },
            .nth => |nth| if (!matchNth(nth, node, steps)) return false,
            .lang => |ranges| if (!matchLang(ranges, node, steps)) return false,
            .dir => |rtl| if (rightToLeft(node, steps) != rtl) return false,
            .never => return false,
            .element => |only_el| if (only_el != el) return false,
            .state => |state| if (!matchState(state, el)) return false,
            .has => |list| if (!matchHas(list, node, steps)) return false,
            .any => |list| if (!matchAny(list, node, steps)) return false,
            .none => |list| {
                if (matchAny(list, node, steps)) return false;
                // Out of work is not the same as "does not match".
                if (steps.left == 0) return false;
            },
        }
    }
    return true;
}

fn isControl(name: []const u8) bool {
    return listed(name, &.{ "button", "input", "select", "textarea", "optgroup", "option", "fieldset" });
}

/// What the markup says of a form control. Nothing is ever typed into a book.
fn matchState(state: State, el: *const xmldoc.Element) bool {
    const name = el.name.local;
    const type_ = el.attr("type") orelse "";
    const text_like = mem.eql(u8, name, "textarea") or (mem.eql(u8, name, "input") and
        (type_.len == 0 or listed(type_, &.{ "text", "search", "url", "tel", "email", "password", "date", "month", "week", "time", "datetime-local", "number" })));
    return switch (state) {
        .defined => true,
        .checked => (mem.eql(u8, name, "input") and listed(type_, &.{ "checkbox", "radio" }) and el.attr("checked") != null) or
            (mem.eql(u8, name, "option") and el.attr("selected") != null),
        .disabled => isControl(name) and el.attr("disabled") != null,
        .enabled => isControl(name) and el.attr("disabled") == null,
        .required => (mem.eql(u8, name, "input") or mem.eql(u8, name, "select") or mem.eql(u8, name, "textarea")) and el.attr("required") != null,
        .optional => (mem.eql(u8, name, "input") or mem.eql(u8, name, "select") or mem.eql(u8, name, "textarea")) and el.attr("required") == null,
        .read_write => (text_like and el.attr("readonly") == null and el.attr("disabled") == null) or
            (if (el.attr("contenteditable")) |v| !std.ascii.eqlIgnoreCase(v, "false") else false),
        .read_only => !matchState(.read_write, el),
        .placeholder_shown => text_like and (el.attr("placeholder") orelse @as([]const u8, "")).len != 0 and (el.attr("value") orelse @as([]const u8, "")).len == 0,
    };
}

/// Whether some element below, or after, `node` is related to it as one of
/// `list` says.
fn matchHas(list: []const Relative, node: *const Node, steps: *Budget) bool {
    const a = steps.a orelse return false;
    for (list) |rel| {
        if (steps.left == 0) return false;
        const count = rel.selector.compounds.len;
        if (count + 1 > max_compounds + 1) continue;
        // The element, then the selector joined to it as the combinator says.
        var buffer: [max_compounds + 1]Compound = undefined;
        const only_it = [_]Test{.{ .element = node.element }};
        buffer[0] = .{ .tests = &only_it, .combinator = .descendant };
        @memcpy(buffer[1 .. count + 1], rel.selector.compounds);
        buffer[1].combinator = rel.combinator;
        const whole = buffer[0 .. count + 1];
        switch (rel.combinator) {
            .descendant, .child => if (below(whole, node, steps, a, 0)) return true,
            .next_sibling, .later_sibling => {
                const after = node.after();
                for (after, 0..) |_, i| {
                    if (steps.left == 0) return false;
                    const sibling = node.sibling(node.index + 1 + i);
                    if (matchAt(whole, &sibling, steps) or below(whole, &sibling, steps, a, 0)) return true;
                    if (rel.combinator == .next_sibling) break;
                }
            },
        }
    }
    return false;
}

/// Whether `whole` matches any element below `parent`.
fn below(whole: []const Compound, parent: *const Node, steps: *Budget, a: mem.Allocator, depth: u32) bool {
    if (depth >= max_has_depth) return false;
    var children: std.ArrayList(*const xmldoc.Element) = .empty;
    var it = parent.element.elements();
    while (it.next()) |child| {
        children.append(a, child) catch return false;
        steps.left -|= 1;
    }
    for (children.items, 0..) |child, i| {
        if (steps.left == 0) return false;
        const at: Node = .{ .element = child, .parent = parent, .siblings = children.items, .index = i };
        if (matchAt(whole, &at, steps) or below(whole, &at, steps, a, depth + 1)) return true;
    }
    return false;
}

fn attributeValue(el: *const xmldoc.Element, wanted: Attribute) ?[]const u8 {
    if (wanted.namespace) |uri| {
        return if (uri.len == 0) el.attr(wanted.name) else el.attrNs(uri, wanted.name);
    }
    for (el.attributes) |a| if (mem.eql(u8, a.name.local, wanted.name)) return a.value;
    return null;
}

fn sameType(a: *const xmldoc.Element, b: *const xmldoc.Element) bool {
    return mem.eql(u8, a.name.local, b.name.local) and mem.eql(u8, a.name.uri, b.name.uri);
}

/// Where `node` comes among the siblings that count, from 1.
fn matchNth(nth: Nth, node: *const Node, steps: *Budget) bool {
    if (nth.of.len != 0 and !matchAny(nth.of, node, steps)) return false;
    const others = if (nth.from_end) node.after() else node.before();
    var position: i64 = 1;
    if (!nth.of_type and nth.of.len == 0) {
        position += @intCast(others.len);
    } else for (0..others.len) |i| {
        if (steps.left == 0) return false;
        steps.left -= 1;
        if (nth.of_type) {
            if (sameType(others[i], node.element)) position += 1;
        } else {
            const other = node.sibling(if (nth.from_end) node.index + 1 + i else i);
            if (matchAny(nth.of, &other, steps)) position += 1;
        }
    }
    const past = position - nth.b;
    if (nth.a == 0) return past == 0;
    return @rem(past, nth.a) == 0 and @divTrunc(past, nth.a) >= 0;
}

fn matchLang(ranges: []const []const u8, node: *const Node, steps: *Budget) bool {
    var at: ?*const Node = node;
    const language = while (at) |n| : (at = n.parent) {
        steps.left -|= 1 + n.element.attributes.len / 8;
        if (n.element.attrNs(xmldoc.xml_namespace, "lang") orelse n.element.attr("lang")) |found| break found;
    } else return false;
    for (ranges) |range| {
        steps.left -|= 1;
        if (range.len == 0 or !std.ascii.startsWithIgnoreCase(language, range)) continue;
        if (language.len == range.len or language[range.len] == '-') return true;
    }
    return false;
}

/// The direction the markup gives. `dir="auto"` is not worked out here.
fn rightToLeft(node: *const Node, steps: *Budget) bool {
    var at: ?*const Node = node;
    while (at) |n| : (at = n.parent) {
        steps.left -|= 1 + n.element.attributes.len / 8;
        const found = n.element.attr("dir") orelse continue;
        if (std.ascii.eqlIgnoreCase(found, "rtl")) return true;
        if (std.ascii.eqlIgnoreCase(found, "ltr")) return false;
    }
    return false;
}

/// A search may look at the whole value once for each part of what is wanted.
fn attributeCost(have: []const u8, wanted: []const u8, operator: Operator) u64 {
    const once = have.len / 32;
    return if (operator == .substring) once *| (1 + wanted.len / 8) else once;
}

/// The three that search find nothing when asked for nothing (§6.2).
fn compare(have: []const u8, wanted: []const u8, operator: Operator, insensitive: bool) bool {
    const equal = struct {
        fn f(a: []const u8, b: []const u8, fold: bool) bool {
            return if (fold) std.ascii.eqlIgnoreCase(a, b) else mem.eql(u8, a, b);
        }
    }.f;
    switch (operator) {
        .equals => return equal(have, wanted, insensitive),
        .word => {
            var it = mem.tokenizeAny(u8, have, " \t\r\n\x0c");
            while (it.next()) |w| if (equal(w, wanted, insensitive)) return true;
            return false;
        },
        .dash => return have.len >= wanted.len and equal(have[0..wanted.len], wanted, insensitive) and (have.len == wanted.len or have[wanted.len] == '-'),
        .prefix => return wanted.len != 0 and have.len >= wanted.len and equal(have[0..wanted.len], wanted, insensitive),
        .suffix => return wanted.len != 0 and have.len >= wanted.len and equal(have[have.len - wanted.len ..], wanted, insensitive),
        .substring => {
            if (wanted.len == 0) return false;
            return (if (insensitive) std.ascii.findIgnoreCase(have, wanted) else mem.find(u8, have, wanted)) != null;
        },
    }
}

fn hasWord(list: []const u8, word: []const u8) bool {
    var it = mem.tokenizeAny(u8, list, " \t\r\n\x0c");
    while (it.next()) |w| if (mem.eql(u8, w, word)) return true;
    return false;
}

const testing = std.testing;

test "An+B" {
    const cases = [_]struct { []const u8, ?struct { i32, i32 } }{
        .{ "odd", .{ 2, 1 } },   .{ "EVEN", .{ 2, 0 } },    .{ "3", .{ 0, 3 } },       .{ "-3", .{ 0, -3 } },
        .{ "n", .{ 1, 0 } },     .{ "+n", .{ 1, 0 } },      .{ "-n+3", .{ -1, 3 } },   .{ "2n+1", .{ 2, 1 } },
        .{ "2n-1", .{ 2, -1 } }, .{ "2n - 1", .{ 2, -1 } }, .{ "-2n+ 4", .{ -2, 4 } }, .{ "n- 1", .{ 1, -1 } },
        .{ "10N", .{ 10, 0 } },  .{ "2 n", null },          .{ "n+", null },           .{ "n 1", null },
        .{ "n+-1", null },       .{ "x", null },            .{ "2.5n", null },         .{ "", null },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "a:f({s})", .{case[0]});
        var parsed = try css.parse(.block_contents, testing.allocator, text, "", .{}, null);
        defer parsed.deinit();
        const got = anPlusB(parsed.value[0].declaration.value[0].group.values);
        testing.expectEqualDeep(case[1], got) catch |err| {
            std.debug.print("An+B: {s}\n", .{case[0]});
            return err;
        };
    }
}
