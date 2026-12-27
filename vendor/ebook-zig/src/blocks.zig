// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! A content document as a flat list of blocks with computed styles (decision
//! 0007), the same for every format. `Publication.blocks` is the way in.
//!
//! Positions are byte offsets into `Blocks.text`. Blocks are separated there
//! by a line feed that belongs to none of them. The only control characters in
//! it are line feeds, and tabs between table cells and in preformatted text.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const xmldoc = @import("xmldoc.zig");
const shown = @import("text.zig");
const fold = @import("unicode/fold.zig");
const content = @import("formats/epub/content.zig");
const css = @import("css/parser.zig");
const css_references = @import("css/references.zig");
pub const style = @import("style/style.zig");
const publication = @import("publication.zig");
const Publication = publication.Publication;
const Target = publication.Target;

pub const Link = union(enum) {
    target: Target,
    /// `http`, `https` or `mailto`.
    url: []const u8,
};

/// A stretch of a block's text that looks one way and leads one place. Runs
/// cover their block without gaps.
pub const Run = struct {
    start: u32,
    end: u32,
    bold: bool,
    italic: bool,
    /// Computer code, to be set in a fixed-width face.
    code: bool,
    /// In ems of the reader's base size.
    font_size: f32,
    /// The first family asked for; "" for the reader's.
    font_family: []const u8,
    color: ?style.Color,
    /// To be applied when shown; `text` is as the book writes it.
    transform: style.Transform = .none,
    direction: style.Direction = .ltr,
    /// BCP 47, as the document says; "" if it does not.
    lang: []const u8 = "",
    link: ?Link,
    /// The link calls for a note: see `Blocks.notes` of its target.
    noteref: bool = false,
    /// The book's own font for this run, as an index into `Blocks.fonts`;
    /// null to use the reader's.
    font: ?u32 = null,
    /// Underlines and other lines to draw. A link has an underline unless the
    /// book takes it away.
    decoration: style.Decorations = .{},
    /// Superscript, subscript or another shift from the baseline of the block.
    vertical_align: style.VerticalAlign = .baseline,
    /// Superscripts around the run less subscripts: 2 for a superscript of a
    /// superscript.
    script_level: i8 = 0,
    /// Spacing, small capitals, line height and the like.
    typography: style.Typography = .{},
    /// Behind the run's text, from the elements within the block.
    background: ?style.Color = null,
    no_wrap: bool = false,
    bidi: style.layout.UnicodeBidi = .normal,
    /// From a style sheet (`::before`, `::after` or `<q>`'s quotation marks),
    /// not from the book's own words.
    generated: bool = false,
};

/// A font the book brings, from `@font-face`: `Publication.read` of
/// `resource` gives the file (TrueType, OpenType, WOFF or WOFF2).
pub const Font = struct {
    family: []const u8,
    resource: u32,
    weight_min: u16,
    weight_max: u16,
    slant: style.Slant,
    /// The widths it is for, as percentages of the normal width.
    stretch_min: f32 = 100,
    stretch_max: f32 = 100,
    /// The code points it is for, as pairs from and to, both included; none
    /// for all of them.
    unicode_ranges: []const [2]u32 = &.{},
    /// The installed fonts the rule offers (`local()`), which a reader may use
    /// instead of loading the file.
    locals: []const []const u8 = &.{},
    /// Entries with the same number come from one rule: other files for the
    /// same face, best first, for a reader that cannot load the first.
    face: u32,

    /// Whether the font is for the code point (`unicode-range`).
    pub fn covers(f: Font, cp: u21) bool {
        if (f.unicode_ranges.len == 0) return true;
        for (f.unicode_ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
        return false;
    }
};

/// A margin box of one of `Blocks.pages` (`@top-center { ... }` in an `@page`
/// rule): its style as the book's rules make it, and its `content` as text,
/// where `counter(page)` and the like are for the one who lays out pages.
pub const PageBox = struct {
    /// An index into `Blocks.pages`.
    page: u32,
    kind: style.MarginKind,
    style: *const style.Computed,
    content: []const u8,
};

/// A cell of a table row. In `text` cells are separated by tabs.
pub const Cell = struct {
    start: u32,
    end: u32,
    header: bool,
    columns: u16,
    /// 0 for all the rows left.
    rows: u16,
    vertical_align: style.VerticalAlign = .middle,
    box: style.Box = .{},
};

/// A block element with a background, border or padding, or that takes part
/// in flex, grid, column or positioned layout, and the blocks it holds. Draw boxes from this list: `Block.style.box` is only that of the
/// innermost element.
pub const Container = struct {
    /// Its blocks are `blocks[first..end]`.
    first: u32,
    end: u32,
    box: style.Box,
    /// The element's text colour, which borders without a colour use.
    color: ?style.Color,
};

pub const NoteKind = enum { footnote, endnote };

/// A footnote or endnote, from `epub:type`, its ARIA role or DTBook.
pub const Note = struct {
    id: []const u8,
    kind: NoteKind,
    /// Its blocks are `blocks[first..end]`.
    first: u32,
    end: u32,
    /// The book hides it: show it when asked for, not where it stands.
    hidden: bool,
};

pub const Kind = enum { paragraph, heading, list_item, pre, table_row, image, rule };

pub const Image = struct {
    /// Null for a picture the publication does not hold.
    resource: ?u32,
    alt: []const u8,
    /// Pixels, where the markup says.
    width: ?u32,
    height: ?u32,
    /// What the style sheets say of the picture itself: sizes, float, border.
    box: style.Box = .{},
};

pub const Block = struct {
    kind: Kind,
    /// The block's text is `text[start..end]`.
    start: u32,
    end: u32,
    /// 1 to 6 for a heading; for anything in a list, how deep, from 1.
    level: u8,
    /// The number of an item of an ordered list.
    ordinal: ?u32,
    quote_depth: u8,
    /// The rest of a block that an image interrupted.
    continued: bool,
    /// Of the element that made the block. Side margins in ems include those
    /// of the elements around it. A page break is always `break_before`.
    style: style.Computed,
    image: ?Image,
    runs: []const Run,
    /// Of a table row.
    cells: []const Cell = &.{},
    /// BCP 47, as the document says; "" if it does not. The direction is in
    /// `style`.
    lang: []const u8 = "",
    /// The note this block is part of, as an index into `Blocks.notes`.
    note: ?u32 = null,
    /// What to put before a list item: a bullet or number, or what
    /// `::marker` says. Not part of `text`.
    marker: []const u8 = "",
    /// The `::marker` style, where the book gives one.
    marker_style: ?*const style.Computed = null,
    /// The `::first-line` style: what fits on the first line is only known
    /// once the text is laid out.
    first_line: ?*const style.Computed = null,
    /// A `::first-letter`: the runs before `end` already look it, and its box
    /// says whether it is floated, as a drop capital is.
    first_letter: ?FirstLetter = null,
};

pub const FirstLetter = struct { end: u32, box: style.Box };

pub const Anchor = struct { id: []const u8, offset: u32 };

pub const Blocks = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8,
    blocks: []const Block,
    /// Every id of the document, in order.
    anchors: []const Anchor,
    notes: []const Note,
    /// The fonts the document's style sheets declare and the book holds.
    fonts: []const Font = &.{},
    /// Outer ones first.
    containers: []const Container = &.{},
    /// The `@page` rules of the document's style sheets, in order.
    pages: []const style.PageRule = &.{},
    /// The margin boxes of those pages, in order.
    page_boxes: []const PageBox = &.{},

    /// The font to draw `cp` with where a run was given `font` (an index into
    /// `fonts`): that one if its `unicode-range` has the code point, else one
    /// of the same family, slant, weight and width that has it. Null if none
    /// of them do, and the reader's own fonts are for it.
    pub fn fontCovering(b: *const Blocks, font: u32, cp: u21) ?u32 {
        const chosen = b.fonts[font];
        if (chosen.covers(cp)) return font;
        var i = b.fonts.len;
        while (i != 0) {
            i -= 1;
            const f = b.fonts[i];
            if (f.slant != chosen.slant or f.weight_min != chosen.weight_min or f.weight_max != chosen.weight_max) continue;
            if (f.stretch_min != chosen.stretch_min or f.stretch_max != chosen.stretch_max) continue;
            if (!std.ascii.eqlIgnoreCase(f.family, chosen.family)) continue;
            if (f.covers(cp)) return @intCast(i);
        }
        return null;
    }

    /// The note a `noteref` link's fragment names. A fragment may be written
    /// with `%XX` escapes, as in a URL, for an id that holds other characters.
    pub fn note(b: *const Blocks, id: []const u8) ?Note {
        for (b.notes) |n| if (mem.eql(u8, n.id, id)) return n;
        var buffer: [max_fragment]u8 = undefined;
        const decoded = unescaped(&buffer, id) orelse return null;
        for (b.notes) |n| if (mem.eql(u8, n.id, decoded)) return n;
        return null;
    }

    pub fn deinit(b: *Blocks) void {
        b.arena.deinit();
        b.* = undefined;
    }

    /// Where a link's or contents entry's fragment is.
    /// The fragment may be written with `%XX` escapes, as in a URL; an id that
    /// holds a `%` itself is found first, as it is written.
    pub fn anchor(b: *const Blocks, id: []const u8) ?u32 {
        for (b.anchors) |a| if (mem.eql(u8, a.id, id)) return a.offset;
        var buffer: [max_fragment]u8 = undefined;
        const decoded = unescaped(&buffer, id) orelse return null;
        for (b.anchors) |a| if (mem.eql(u8, a.id, decoded)) return a.offset;
        return null;
    }

    /// The last block that starts at or before `offset`.
    pub fn blockAt(b: *const Blocks, offset: u32) ?usize {
        var low: usize = 0;
        var high: usize = b.blocks.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (b.blocks[middle].start <= offset) low = middle + 1 else high = middle;
        }
        return if (low == 0) null else low - 1;
    }
};

/// The longest fragment `Blocks.anchor` and `note` decode; a longer one is
/// only compared as it is written.
const max_fragment = 512;

/// `id` with its `%XX` escapes decoded into `buffer`; null if it has none that
/// are valid or the result does not fit. A `%` that is not an escape is kept.
fn unescaped(buffer: []u8, id: []const u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    var changed = false;
    while (i < id.len) : (n += 1) {
        if (n == buffer.len) return null;
        if (id[i] == '%' and i + 2 < id.len) {
            const high = std.fmt.charToDigit(id[i + 1], 16) catch null;
            const low = std.fmt.charToDigit(id[i + 2], 16) catch null;
            if (high != null and low != null) {
                buffer[n] = high.? * 16 + low.?;
                i += 3;
                changed = true;
                continue;
            }
        }
        buffer[n] = id[i];
        i += 1;
    }
    return if (changed) buffer[0..n] else null;
}

const xlink_ns = "http://www.w3.org/1999/xlink";
const mathml_ns = "http://www.w3.org/1998/Math/MathML";
const ops_ns = "http://www.idpf.org/2007/ops";
/// Elements nested deeper are left out; only a raised XML limit reaches it.
const max_depth = 512;
const max_sheets = 64;
const max_media_bytes = 1024;
const max_sheet_bytes = 2 << 20;
/// Bytes of linked sheets read, used or not, after which no more are.
const max_sheet_read = 8 << 20;
/// Linked sheets that fail to read; each may cost what it claims to hold.
const max_sheet_failures = 4;
/// Text the style sheets of one document may add.
const max_generated = 1 << 18;
const max_counters = 256;
/// Notes inside table rows that a document may have made again after their
/// rows; each holds a copy of its chain of elements.
const max_row_notes = 256;
/// Bytes of a list marker; what `::marker` says is cut to this.
const max_marker = 256;
const OOM = mem.Allocator.Error;

pub fn build(gpa: mem.Allocator, p: *Publication, resource: u32, diag: ?*Diagnostic) Error!Blocks {
    if (resource >= p.resources.len) {
        Diagnostic.report(diag, .zip_entry_not_found, "", null);
        return error.EntryNotFound;
    }
    const r = p.resources[resource];
    if (!mem.eql(u8, r.media_type, "application/xhtml+xml") and !mem.eql(u8, r.media_type, "application/x-dtbook+xml") and !mem.eql(u8, r.media_type, "text/html")) {
        Diagnostic.report(diag, .epub_not_content_document, r.path, null);
        return error.Unsupported;
    }
    const limits = p.openLimits();
    const bytes = try p.read(gpa, resource, diag);
    defer gpa.free(bytes);
    var parsed = try content.parse(gpa, bytes, r.path, limits, diag);
    defer parsed.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    var b: Builder = .{
        .a = arena.allocator(),
        .gpa = gpa,
        .temp = scratch.allocator(),
        .p = p,
        .resource = resource,
        .sheets = try style.Sheets.init(scratch.allocator(), limits),
        .mobi = p.source == .mobi,
    };
    b.sheets.viewport = p.viewport;
    try b.collectSheets(parsed.document.root, 0);
    try b.collectFonts();
    for (b.sheets.pages.items) |page| {
        var own = page;
        own.name = try b.owned(page.name);
        // These live in the sheets; `page_boxes` has them.
        own.margin_boxes = &.{};
        try b.pages.append(b.a, own);
        for (page.margin_boxes) |box| {
            const made = try b.sheets.marginBox(b.gpa, box, 1);
            try b.page_boxes.append(b.a, .{ .page = @intCast(b.pages.items.len - 1), .kind = box.kind, .style = try b.publish(&made.style), .content = try b.owned(made.content) });
        }
    }
    const root: style.selector.Node = .{ .element = parsed.document.root, .parent = null };
    try b.element(&root, &.{ .computed = .{} }, 0);
    try b.close();
    try b.placeAnchors();

    return .{ .arena = arena, .text = b.text.items, .blocks = b.blocks.items, .anchors = b.anchors.items, .notes = b.notes.items, .fonts = b.fonts.items, .containers = b.containers.items, .pages = b.pages.items, .page_boxes = b.page_boxes.items };
}

/// What the blocks made inside an element are.
const Shape = struct {
    kind: Kind = .paragraph,
    level: u8 = 0,
    ordinal: ?u32 = null,
    style: style.Computed = .{ .display = .block },
    /// Set once a block of this shape has been made.
    made: ?*bool = null,
    interrupted: ?*bool = null,
    lang: []const u8 = "",
    marker: []const u8 = "",
    marker_style: ?*const style.Computed = null,
};

const Counter = struct {
    next: u32 = 1,
    /// `<ol reversed>`.
    down: bool = false,
};

/// A CSS counter, and how deep the element that made it is.
const Instance = struct { name: []const u8, value: i64, depth: u32 };

/// What an element hands to its children.
const Context = struct {
    computed: style.Computed,
    shape: Shape = .{},
    root_size: f32 = 1,
    quote_depth: u8 = 0,
    list_depth: u8 = 0,
    /// The numbering of the enclosing ordered list.
    number: ?*Counter = null,
    margin_left: f32 = 0,
    margin_right: f32 = 0,
    link: ?Link = null,
    code: bool = false,
    decoration: style.Decorations = .{},
    vertical_align: style.VerticalAlign = .baseline,
    script_level: i8 = 0,
    background: ?style.Color = null,
    bidi: style.layout.UnicodeBidi = .normal,
    in_row: bool = false,
    in_cell: bool = false,
    lang: []const u8 = "",
    noteref: bool = false,
    note: ?u32 = null,
    /// Inside something the book hides: only notes come out.
    concealed: bool = false,
    /// DTBook's heading level.
    section: u8 = 0,
    /// Inside a note of a table row that is to be made again after the row.
    pending_note: bool = false,
};

/// A note found in a table row, whose blocks cannot be made until the row is
/// closed: where it was, so that it can be walked again.
const RowNote = struct {
    node: *const style.selector.Node,
    context: *const Context,
    depth: u32,
};

const Builder = struct {
    /// What is returned.
    a: mem.Allocator,
    gpa: mem.Allocator,
    /// Gone when the blocks are built.
    temp: mem.Allocator,
    p: *Publication,
    resource: u32,
    sheets: style.Sheets,
    mobi: bool,
    sheet_count: usize = 0,
    sheet_bytes: usize = 0,
    sheet_read: usize = 0,
    sheet_failures: u32 = 0,
    seen_sheets: std.AutoHashMapUnmanaged(u32, void) = .empty,

    text: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    anchors: std.ArrayList(Anchor) = .empty,
    /// Anchors waiting for the next thing in the text.
    waiting: usize = 0,
    open: ?Block = null,
    runs: std.ArrayList(Run) = .empty,
    space: bool = false,
    page_break: bool = false,
    cells: std.ArrayList(Cell) = .empty,
    notes: std.ArrayList(Note) = .empty,
    containers: std.ArrayList(Container) = .empty,
    counters: std.ArrayList(Instance) = .empty,
    quote_level: u32 = 0,
    row_notes: std.ArrayList(RowNote) = .empty,
    row_notes_made: usize = 0,
    generated_bytes: usize = 0,
    generating: bool = false,
    /// `::first-letter` and `::first-line` waiting for text.
    pending_letter: ?*const style.Computed = null,
    pending_line: ?*const style.Computed = null,
    families: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Lists of values that repeat, one copy each, in what is returned.
    lists: std.StringHashMapUnmanaged([]const u8) = .empty,
    fonts: std.ArrayList(Font) = .empty,
    pages: std.ArrayList(style.PageRule) = .empty,
    page_boxes: std.ArrayList(PageBox) = .empty,
    /// The case-folded family of each of `fonts`.
    font_keys: std.ArrayList([]const u8) = .empty,
    font_choices: std.AutoHashMapUnmanaged(Wanted, ?u32) = .empty,

    /// What a run asks of a font; the family is an interned string.
    const Wanted = struct { family: usize, weight: u16, italic: bool };

    /// A copy in what is returned, without control characters: a front end
    /// that writes it to a terminal would obey them.
    fn owned(b: *Builder, text: []const u8) OOM![]const u8 {
        return b.a.dupe(u8, try shown.clean(b.temp, text, .one));
    }

    fn ownedList(b: *Builder, list: []const []const u8) OOM![]const []const u8 {
        const out = try b.a.alloc([]const u8, list.len);
        for (list, out) |from, *to| to.* = try b.owned(from);
        return out;
    }

    // -------------------------------------------------------- fonts

    fn collectFonts(b: *Builder) OOM!void {
        for (b.sheets.faces.items, 0..) |face, number| {
            for (face.sources) |url| {
                const target = b.p.resolve(face.base, url) orelse continue;
                try b.font_keys.append(b.temp, try fold.key(b.temp, face.family));
                try b.fonts.append(b.a, .{
                    .family = try b.owned(face.family),
                    .resource = target.resource,
                    .weight_min = face.weight_min,
                    .weight_max = face.weight_max,
                    .slant = face.slant,
                    .stretch_min = face.stretch_min,
                    .stretch_max = face.stretch_max,
                    .unicode_ranges = try b.a.dupe([2]u32, face.unicode_ranges),
                    .locals = try b.ownedList(face.locals),
                    .face = @intCast(number),
                });
            }
        }
    }

    /// The best of the book's fonts for a run, after CSS Fonts 4 §5.2: names
    /// match without regard to case, then the slant is chosen, then the
    /// weight. Of two rules that are equally good, the later one.
    fn chooseFont(b: *Builder, family: []const u8, weight: u16, italic: bool) OOM!?u32 {
        if (b.fonts.items.len == 0 or family.len == 0) return null;
        const slot = try b.font_choices.getOrPut(b.temp, .{ .family = @intFromPtr(family.ptr), .weight = weight, .italic = italic });
        if (slot.found_existing) return slot.value_ptr.*;
        slot.value_ptr.* = null;
        const key = try fold.key(b.temp, family);
        var best: ?u32 = null;
        var best_rank: u32 = std.math.maxInt(u32);
        var best_face: u32 = 0;
        for (b.fonts.items, b.font_keys.items, 0..) |f, other, i| {
            if (!mem.eql(u8, key, other)) continue;
            const slant: u32 = switch (f.slant) {
                .normal => if (italic) 2 else 0,
                .italic => if (italic) 0 else 2,
                .oblique => 1,
            };
            const rank = slant * 4000 + weightRank(weight, std.math.clamp(weight, f.weight_min, f.weight_max));
            if (rank < best_rank or (rank == best_rank and f.face != best_face)) {
                best = @intCast(i);
                best_rank = rank;
                best_face = f.face;
            }
        }
        slot.value_ptr.* = best;
        return best;
    }

    /// Lower is tried first.
    fn weightRank(wanted: u16, have: u16) u32 {
        const w: u32 = wanted;
        const h: u32 = have;
        if (w >= 400 and w <= 500) {
            if (h >= w and h <= 500) return h - w;
            return if (h < w) 1000 + w - h else 2000 + h - 500;
        }
        if (w < 400) return if (h <= w) w - h else 1000 + h - w;
        return if (h >= w) h - w else 1000 + w - h;
    }

    // -------------------------------------------------------- sheets

    fn collectSheets(b: *Builder, el: *const xmldoc.Element, depth: u32) OOM!void {
        if (depth > max_depth) return;
        const name = el.name.local;
        if (mem.eql(u8, name, "link")) {
            var words = mem.tokenizeAny(u8, el.attr("rel") orelse "", " \t\r\n");
            var sheet = false;
            while (words.next()) |word| {
                if (std.ascii.eqlIgnoreCase(word, "stylesheet")) sheet = true;
                if (std.ascii.eqlIgnoreCase(word, "alternate")) return;
            }
            if (sheet and try b.mediaMatches(el.attr("media"))) {
                if (el.attr("href")) |href| try b.load(b.resource, href, 0);
            }
        } else if (mem.eql(u8, name, "style")) {
            // Elements inside one are not more sheets.
            if (try b.mediaMatches(el.attr("media"))) try b.addSheet(try xmldoc.ownText(b.temp, el), b.resource, 0);
            return;
        }
        var it = el.elements();
        while (it.next()) |child| try b.collectSheets(child, depth + 1);
    }

    /// Whether a `media` attribute applies.
    fn mediaMatches(b: *Builder, attribute: ?[]const u8) OOM!bool {
        const text = attribute orelse return true;
        // Nothing that could end the rule it is parsed as the prelude of.
        if (text.len > max_media_bytes or mem.findAny(u8, text, "{};") != null) return false;
        const wrapped = try std.fmt.allocPrint(b.temp, "@media {s}{{}}", .{text});
        var sheet = css.parse(.stylesheet, b.gpa, wrapped, "", b.sheets.limits, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer sheet.deinit();
        if (sheet.value.len != 1) return false;
        return style.media.matches(sheet.value[0].prelude, b.p.viewport);
    }

    fn load(b: *Builder, from: u32, href: []const u8, depth: u32) OOM!void {
        const target = b.p.resolve(from, href) orelse return;
        if (b.sheet_count >= max_sheets or b.sheet_read >= max_sheet_read or b.sheet_failures >= max_sheet_failures) return;
        if ((try b.seen_sheets.getOrPut(b.temp, target.resource)).found_existing) return;
        const bytes = b.p.read(b.gpa, target.resource, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A sheet that cannot be read styles nothing.
            else => {
                b.sheet_failures += 1;
                return;
            },
        };
        defer b.gpa.free(bytes);
        b.sheet_read +|= bytes.len;
        if (bytes.len > max_sheet_bytes - b.sheet_bytes) return;
        try b.addSheet(try b.temp.dupe(u8, bytes), target.resource, depth);
    }

    const Import = struct {
        /// The media query list.
        media: []const css.Value = &.{},
        /// The name in `layer(name)`, empty for a bare `layer`.
        layer: ?[]const css.Value = null,
    };

    /// What follows the URL of an `@import`. `supports()` is not looked into.
    fn importParts(prelude: []const css.Value) Import {
        var out: Import = .{};
        var url = false;
        for (prelude, 0..) |v, i| {
            if (v == .token and v.token.type == .whitespace) continue;
            if (!url) {
                url = true;
                continue;
            }
            const word = if (v == .token) (if (v.token.type == .ident) v.token.value else "") else v.group.name;
            if (std.ascii.eqlIgnoreCase(word, "layer")) {
                out.layer = if (v == .group) v.group.values else &.{};
                continue;
            }
            if (std.ascii.eqlIgnoreCase(word, "supports")) continue;
            out.media = prelude[i..];
            break;
        }
        return out;
    }

    /// Imports first, then the sheet itself.
    fn addSheet(b: *Builder, bytes: []const u8, resource: u32, depth: u32) OOM!void {
        if (b.sheet_count >= max_sheets or bytes.len > max_sheet_bytes - b.sheet_bytes) return;
        b.sheet_count += 1;
        b.sheet_bytes += bytes.len;
        const layer = b.sheets.outer;
        if (depth < 8 and std.ascii.findIgnoreCase(bytes, "@import") != null) {
            if (css.parse(.stylesheet, b.gpa, bytes, "", b.sheets.limits, null)) |parsed| {
                var sheet = parsed;
                defer sheet.deinit();
                for (sheet.value) |at| {
                    if (at.kind != .at) continue;
                    // Layers named before an import keep their place.
                    if (!at.block and std.ascii.eqlIgnoreCase(at.name, "layer")) try b.sheets.declareLayers(layer, at.prelude);
                    if (!std.ascii.eqlIgnoreCase(at.name, "import")) continue;
                    const import = importParts(at.prelude);
                    if (!style.media.matches(import.media, b.p.viewport)) continue;
                    var urls: css_references.List = .empty;
                    try css_references.fromRules(b.temp, &urls, &.{at});
                    b.sheets.outer = if (import.layer) |name| try b.sheets.importLayer(layer, name) else layer;
                    defer b.sheets.outer = layer;
                    for (urls.items) |url| try b.load(resource, url.text, depth + 1);
                }
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        b.sheets.base = resource;
        try b.sheets.addAuthor(bytes);
    }

    /// What HTML's old presentation attributes ask for, as declarations.
    fn hints(b: *Builder, el: *const xmldoc.Element) OOM![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const name = el.name.local;
        if (el.attr("align")) |v| for ([_][]const u8{ "left", "right", "center", "justify" }) |known| {
            if (std.ascii.eqlIgnoreCase(v, known)) try out.print(b.temp, "text-align:{s};", .{known});
        };
        if (el.attr("dir")) |v| for ([_][]const u8{ "ltr", "rtl", "auto" }) |known| {
            if (std.ascii.eqlIgnoreCase(v, known)) try out.print(b.temp, "direction:{s};", .{known});
        };
        if (mem.eql(u8, name, "font")) {
            if (el.attr("color")) |v| if (plain(v, "#")) try out.print(b.temp, "color:{s};", .{v});
            if (el.attr("face")) |v| if (plain(v, " -")) try out.print(b.temp, "font-family:\"{s}\";", .{v});
            if (el.attr("size")) |v| {
                // HTML: 1 to 7, or relative to 3.
                const sizes = [_][]const u8{ "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large" };
                var n: i32 = std.fmt.parseInt(i8, v, 10) catch 3;
                if (v.len != 0 and (v[0] == '+' or v[0] == '-')) n += 3;
                try out.print(b.temp, "font-size:{s};", .{sizes[@intCast(std.math.clamp(n, 1, 7) - 1)]});
            }
        }
        if (el.attr("valign")) |v| for ([_][]const u8{ "top", "middle", "bottom", "baseline" }) |known| {
            if (std.ascii.eqlIgnoreCase(v, known)) try out.print(b.temp, "vertical-align:{s};", .{known});
        };
        if (el.attr("bgcolor")) |v| if (plain(v, "#")) try out.print(b.temp, "background-color:{s};", .{v});
        if (mem.eql(u8, name, "ol") or mem.eql(u8, name, "ul") or mem.eql(u8, name, "li")) {
            if (el.attr("type")) |v| {
                const kinds = [_][2][]const u8{
                    .{ "1", "decimal" },     .{ "a", "lower-alpha" }, .{ "A", "upper-alpha" }, .{ "i", "lower-roman" },
                    .{ "I", "upper-roman" }, .{ "disc", "disc" },     .{ "circle", "circle" }, .{ "square", "square" },
                };
                for (kinds) |kind| if (mem.eql(u8, v, kind[0])) try out.print(b.temp, "list-style-type:{s};", .{kind[1]});
            }
        }
        // MOBI's meaning for these on a paragraph (MobileRead wiki).
        if (b.mobi and (mem.eql(u8, name, "p") or mem.eql(u8, name, "div"))) {
            if (el.attr("width")) |v| if (plain(v, ".%-")) try out.print(b.temp, "text-indent:{s};", .{v});
            if (el.attr("height")) |v| if (plain(v, ".%-")) try out.print(b.temp, "margin-top:{s};", .{v});
        }
        return out.items;
    }

    /// Letters, digits and `also`: nothing that could end a declaration.
    fn plain(v: []const u8, also: []const u8) bool {
        if (v.len == 0 or v.len > 64) return false;
        for (v) |c| if (!std.ascii.isAlphanumeric(c) and mem.indexOfScalar(u8, also, c) == null) return false;
        return true;
    }

    // ---------------------------------------------------------- walk

    fn element(b: *Builder, node: *const style.selector.Node, outer: *const Context, depth: u32) OOM!void {
        const el = node.element;
        const name = el.name.local;
        // The style and the context are large and this recurses, so they are
        // not on the stack.
        const computed = try b.gpa.create(style.Computed);
        defer b.gpa.destroy(computed);
        computed.* = try b.sheets.compute(b.gpa, node, &outer.computed, outer.root_size, try b.hints(el));
        try b.lasting(computed);
        const dtbook = mem.eql(u8, el.name.uri, content.dtbook_ns);
        if (dtbook and computed.display == .@"inline" and isDtbookBlock(name)) computed.display = if (mem.eql(u8, name, "li")) .list_item else .block;

        const note = noteKind(el, dtbook);
        const id = el.attr("id") orelse el.attrNs(xmldoc.xml_namespace, "id");
        try b.addIds(el);

        const in = try b.gpa.create(Context);
        defer b.gpa.destroy(in);
        in.* = outer.*;
        // A note in a table row is also made after the row, as blocks of its
        // own, which is where its text is when it is asked for.
        if (note != null and outer.in_row and !outer.pending_note and depth <= max_depth) try b.deferNote(node, outer, depth);
        if (note != null and outer.in_row) in.pending_note = true;
        if (el.attrNs(xmldoc.xml_namespace, "lang") orelse el.attr("lang")) |v| in.lang = try b.intern(v);
        var concealed = false;
        if (note != null and !outer.in_row and depth <= max_depth) {
            // A note is kept even when hidden, to be popped up.
            concealed = outer.concealed or computed.display == .none or computed.invisible;
            if (computed.display == .none or computed.display == .@"inline") computed.display = .block;
            if (concealed) computed.invisible = false;
            in.concealed = false;
        } else if (computed.display == .none or outer.concealed or depth > max_depth) {
            in.computed = computed.*;
            in.concealed = true;
            return b.hidden(node, in, depth);
        }
        in.computed = computed.*;
        // Kept where the element ends early (rule, picture, formula) too.
        defer {
            if (computed.display != .@"inline" and !outer.in_row and computed.break_after == .page) b.page_break = true;
        }
        if (depth == 0) in.root_size = computed.font_size;
        // What the children make is gone when this element ends.
        defer b.leaveCounters(depth);
        try b.count(computed, depth);
        if (computed.atomic) in.decoration = .{};
        in.decoration = in.decoration.with(computed);
        // On a cell it places the cell's content, not a run within the line.
        const is_cell = in.in_row and (mem.eql(u8, name, "td") or mem.eql(u8, name, "th"));
        if (computed.display != .@"inline" or is_cell) {
            in.vertical_align = .baseline;
            in.script_level = 0;
        } else if (computed.vertical_align != .baseline) {
            in.vertical_align = computed.vertical_align;
            if (computed.vertical_align == .super) in.script_level +|= 1;
            if (computed.vertical_align == .sub) in.script_level -|= 1;
        }

        if (el.name.is(content.svg_ns, "svg")) return b.svg(el, in, 0);
        if (el.name.is(mathml_ns, "math")) {
            try b.idsBelow(el, 0);
            const alt = el.attr("alttext") orelse try el.textContent(b.temp);
            // A formula that is a block is not part of the words around it.
            const apart = computed.display != .@"inline" and !outer.in_row;
            if (apart) {
                try b.close();
                if (computed.break_before == .page) b.page_break = true;
            }
            try b.add(alt, in);
            if (apart) try b.close();
            return;
        }
        if (mem.eql(u8, name, "br")) return b.lineBreak(in);
        if (mem.eql(u8, name, "img")) {
            const alt = el.attr("alt") orelse "";
            if (in.in_row) return b.add(alt, in);
            return b.image(el.attr("src"), alt, el, in);
        }
        if (mem.eql(u8, name, "a")) {
            if (el.attr("href") orelse el.attrNs(xlink_ns, "href")) |href| in.link = try b.link(href);
            if (hasType(el, "noteref") or hasRole(el, "doc-noteref")) in.noteref = in.link != null;
        }
        if (dtbook and (mem.eql(u8, name, "noteref") or mem.eql(u8, name, "annoref"))) {
            if (el.attr("idref")) |ref| {
                in.link = try b.link(if (mem.indexOfScalar(u8, ref, '#') != null) ref else try mem.concat(b.temp, u8, &.{ "#", ref }));
                in.noteref = in.link != null;
            }
        }
        if (mem.eql(u8, name, "code") or mem.eql(u8, name, "kbd") or mem.eql(u8, name, "samp") or mem.eql(u8, name, "tt")) in.code = true;
        // The index of the cell this element is.
        var cell: ?usize = null;
        // Words around a block in a cell are apart from it.
        var apart = false;
        if ((mem.eql(u8, name, "td") or mem.eql(u8, name, "th")) and in.in_row) {
            if (in.in_cell) {
                // A table inside a cell is only words in it.
                b.space = true;
                apart = true;
            } else {
                cell = try b.openCell(el, in);
                in.in_cell = true;
            }
        } else if (in.in_row and computed.display != .@"inline") {
            b.space = true;
            apart = true;
        }

        var number: Counter = .{};
        if (mem.eql(u8, name, "ul") or mem.eql(u8, name, "ol") or (dtbook and mem.eql(u8, name, "list"))) {
            in.list_depth +|= 1;
            const ordered = mem.eql(u8, name, "ol") or (dtbook and mem.eql(u8, el.attr("type") orelse "", "ol"));
            if (ordered) {
                // HTML: a reversed list starts at the number of its items.
                number.down = el.attr("reversed") != null;
                if (number.down) {
                    var items = el.elements();
                    number.next = 0;
                    while (items.next()) |item| {
                        if (mem.eql(u8, item.name.local, "li")) number.next +|= 1;
                    }
                }
                if (el.attr("start")) |v| number.next = std.fmt.parseInt(u32, v, 10) catch number.next;
            }
            in.number = if (ordered) &number else null;
            // Items of a list within an item are counted from 1 again, and
            // `counters(list-item)` has one number for each level.
            try b.resetCounter("list-item", 0, depth);
        }
        if (dtbook and mem.startsWith(u8, name, "level")) in.section +|= 1;

        const block = computed.display != .@"inline" and !in.in_row;
        var made = false;
        var interrupted = false;
        if (block) {
            try b.close();
            if (computed.break_before == .page) b.page_break = true;
            in.margin_left += switch (computed.margin_left) {
                .em => |e| e,
                .percent, .mixed => 0,
            };
            in.margin_right += switch (computed.margin_right) {
                .em => |e| e,
                .percent, .mixed => 0,
            };
            const shape = &in.shape;
            shape.* = .{ .style = computed.*, .interrupted = &interrupted, .level = in.list_depth, .lang = in.lang };
            if (computed.margin_left == .em) shape.style.margin_left = .{ .em = in.margin_left };
            if (computed.margin_right == .em) shape.style.margin_right = .{ .em = in.margin_right };
            if (headingLevel(name, dtbook, in.section)) |level| {
                shape.kind = .heading;
                shape.level = level;
            } else if (outer.shape.kind == .heading or outer.shape.kind == .pre) {
                shape.kind = outer.shape.kind;
                shape.level = outer.shape.level;
            } else if (computed.preformatted) {
                shape.kind = .pre;
            } else if (computed.display == .list_item) {
                shape.kind = .list_item;
                shape.made = &made;
                if (in.number) |n| {
                    if (el.attr("value")) |v| n.next = std.fmt.parseInt(u32, v, 10) catch n.next;
                    shape.ordinal = n.next;
                    n.next = if (n.down) n.next -| 1 else n.next +| 1;
                }
                if (shape.ordinal) |n| {
                    try b.setCounter("list-item", n, depth);
                } else if (b.counterNamed("list-item")) |found| found.value +|= 1;
                try b.listMarker(node, shape, computed, in.root_size, depth);
            } else if (outer.shape.kind == .list_item) {
                // The item's first block is the item.
                shape.kind = .list_item;
                shape.ordinal = outer.shape.ordinal;
                shape.made = outer.shape.made;
                shape.marker = outer.shape.marker;
                shape.marker_style = outer.shape.marker_style;
            }
            if (mem.eql(u8, name, "tr")) {
                shape.kind = .table_row;
                in.in_row = true;
            }
            if (outer.shape.kind == .list_item and shape.kind != .list_item) {
                // The item's first block is the item, whatever kind it is.
                shape.ordinal = outer.shape.ordinal;
                shape.made = outer.shape.made;
                shape.marker = outer.shape.marker;
                shape.marker_style = outer.shape.marker_style;
            }
            if (mem.eql(u8, name, "blockquote")) in.quote_depth +|= 1;
        }
        if (mem.eql(u8, name, "hr")) return b.rule(in);

        // The index of the box this element is.
        var boxed: ?usize = null;
        // A child of a flex or grid container takes part in its layout.
        const item = outer.computed.box.formatting == .flex or outer.computed.box.formatting == .grid;
        if (block and (computed.box.significant() or item)) {
            boxed = b.containers.items.len;
            try b.containers.append(b.a, .{ .first = @intCast(b.blocks.items.len), .end = 0, .box = computed.box, .color = computed.color });
        }
        // On a block these paint the box; within one they paint the text.
        if (block or is_cell) {
            in.background = null;
        } else if (computed.box.background_color) |c| {
            in.background = c;
        }
        in.bidi = if (block) .normal else computed.box.unicode_bidi;

        // The index of the note this element is.
        var noted: ?usize = null;
        if (note) |kind| if (block) {
            noted = b.notes.items.len;
            try b.notes.append(b.a, .{
                .id = try b.a.dupe(u8, mem.trim(u8, id orelse "", " \t\r\n")),
                .kind = kind,
                .first = @intCast(b.blocks.items.len),
                .end = @intCast(b.blocks.items.len),
                .hidden = concealed,
            });
            in.note = @intCast(noted.?);
        };

        // The element's own first letter and line, and what they stand in for.
        var letter: ?*const style.Computed = null;
        var line: ?*const style.Computed = null;
        const letter_before = b.pending_letter;
        const line_before = b.pending_line;
        if (block) {
            letter = try b.pseudoStyle(node, .first_letter, computed, in.root_size);
            line = try b.pseudoStyle(node, .first_line, computed, in.root_size);
            if (letter != null) b.pending_letter = letter;
            if (line != null) b.pending_line = line;
        }
        try b.generate(node, .before, in, depth);
        const siblings = try b.elementsOf(el);
        var index: usize = 0;
        for (el.children) |child| switch (child) {
            .text, .cdata => |t| try b.add(t, in),
            .element => |e| {
                const next: style.selector.Node = .{ .element = e, .parent = node, .siblings = siblings, .index = index };
                try b.element(&next, in, depth + 1);
                index += 1;
            },
            else => {},
        };
        try b.generate(node, .after, in, depth);
        if (apart) b.space = true;
        if (cell) |i| b.cells.items[i].end = @intCast(b.text.items.len);
        if (block) {
            try b.close();
            // With no text here, an outer one still waits; once text has
            // taken this one, that was the outer one's first too.
            if (letter != null) b.pending_letter = if (b.pending_letter == letter) letter_before else null;
            if (line != null) b.pending_line = if (b.pending_line == line) line_before else null;
            if (in.in_row and !outer.in_row) try b.flushNotes();
        }
        if (noted) |i| b.notes.items[i].end = @intCast(b.blocks.items.len);
        if (boxed) |i| b.containers.items[i].end = @intCast(b.blocks.items.len);
    }

    /// Keeps a note of a table row to be walked again once the row is closed.
    fn deferNote(b: *Builder, node: *const style.selector.Node, outer: *const Context, depth: u32) OOM!void {
        if (b.row_notes_made >= max_row_notes) return;
        b.row_notes_made += 1;
        const context = try b.temp.create(Context);
        context.* = outer.*;
        context.in_row = false;
        context.in_cell = false;
        // These point into frames that are gone by then.
        context.shape = .{};
        context.number = null;
        // Already in the row, in the cell: here it is for when it is asked for.
        context.concealed = true;
        try b.row_notes.append(b.temp, .{ .node = try b.copyChain(node), .context = context, .depth = depth });
    }

    /// `node` and what it hangs from, in the scratch space.
    fn copyChain(b: *Builder, node: *const style.selector.Node) OOM!*const style.selector.Node {
        const copy_ = try b.temp.create(style.selector.Node);
        copy_.* = node.*;
        if (node.parent) |parent| copy_.parent = try b.copyChain(parent);
        return copy_;
    }

    /// The notes of a table row, now that the row is closed.
    fn flushNotes(b: *Builder) OOM!void {
        // Notes in what these make are for the row they are in.
        const pending = b.row_notes;
        b.row_notes = .empty;
        for (pending.items) |item| try b.element(item.node, item.context, item.depth);
    }

    /// The published style of a pseudo-element; its own function to keep the
    /// copies off `element`'s frame.
    noinline fn pseudoStyle(b: *Builder, node: *const style.selector.Node, pseudo: style.selector.Pseudo, own: *const style.Computed, root_size: f32) OOM!?*const style.Computed {
        const computed = try b.sheets.computePseudo(b.gpa, node, pseudo, own, root_size) orelse return null;
        return try b.publish(&computed);
    }

    /// A computed style as it may be handed out: its strings and lists are
    /// copies in what is returned, not in the scratch space, whatever the
    /// style came from. Everything that hands a style out goes through here
    /// (`publish` does), so that none can forget.
    fn plainStyle(b: *Builder, computed: *const style.Computed) OOM!style.Computed {
        var out = computed.*;
        try b.lasting(&out);
        out.font_family = try b.intern(out.font_family);
        out.page = try b.intern(out.page);
        out.typography.list_style_string = try b.intern(out.typography.list_style_string);
        out.custom = null;
        out.containers = null;
        out.quotes = null;
        out.content = null;
        out.counter_reset = null;
        out.counter_set = null;
        out.counter_increment = null;
        return out;
    }

    fn publish(b: *Builder, computed: *const style.Computed) OOM!*const style.Computed {
        const out = try b.a.create(style.Computed);
        out.* = try b.plainStyle(computed);
        return out;
    }

    // ------------------------------------------------------- counters

    /// The counter of this name that is in force, if there is one.
    fn counterNamed(b: *Builder, name: []const u8) ?*Instance {
        var i = b.counters.items.len;
        while (i > 0) {
            i -= 1;
            if (mem.eql(u8, b.counters.items[i].name, name)) return &b.counters.items[i];
        }
        return null;
    }

    /// `counter-reset`: a new counter for the element, its descendants and the
    /// siblings after it. One a sibling made is taken over.
    fn resetCounter(b: *Builder, name: []const u8, value: i64, depth: u32) OOM!void {
        if (b.counterNamed(name)) |found| if (found.depth == depth) {
            found.value = value;
            return;
        };
        if (b.counters.items.len >= max_counters) return;
        try b.counters.append(b.temp, .{ .name = try b.temp.dupe(u8, name[0..@min(name.len, 64)]), .value = value, .depth = depth });
    }

    fn setCounter(b: *Builder, name: []const u8, value: i64, depth: u32) OOM!void {
        if (b.counterNamed(name)) |found| found.value = value else try b.resetCounter(name, value, depth);
    }

    /// The names and numbers of a counter property; a name without one has
    /// `otherwise`.
    fn counterList(b: *Builder, value: ?[]const css.Value, otherwise: i64, comptime kind: enum { reset, set, increment }, depth: u32) OOM!void {
        const list = value orelse return;
        var name: ?[]const u8 = null;
        for (0..list.len + 1) |i| {
            const v: ?css.Value = if (i < list.len) list[i] else null;
            if (v != null and v.? == .token and v.?.token.type == .whitespace) continue;
            const number: ?i64 = if (v != null and v.? == .token and v.?.token.type == .number and v.?.token.integer) @intFromFloat(std.math.clamp(v.?.token.number, -1e9, 1e9)) else null;
            if (name) |n| {
                const amount = number orelse otherwise;
                switch (kind) {
                    .reset => try b.resetCounter(n, amount, depth),
                    .set => try b.setCounter(n, amount, depth),
                    .increment => {
                        if (b.counterNamed(n) == null) try b.resetCounter(n, 0, depth);
                        if (b.counterNamed(n)) |found| found.value +|= amount;
                    },
                }
                name = null;
                if (number != null) continue;
            }
            const word = v orelse break;
            if (word != .token or word.token.type != .ident or std.ascii.eqlIgnoreCase(word.token.value, "none")) break;
            name = word.token.value;
        }
    }

    fn count(b: *Builder, computed: *const style.Computed, depth: u32) OOM!void {
        try b.counterList(computed.counter_reset, 0, .reset, depth);
        try b.counterList(computed.counter_increment, 1, .increment, depth);
        try b.counterList(computed.counter_set, 0, .set, depth);
    }

    fn leaveCounters(b: *Builder, depth: u32) void {
        while (b.counters.items.len != 0 and b.counters.items[b.counters.items.len - 1].depth > depth) _ = b.counters.pop();
    }

    // ------------------------------------------------ generated content

    /// The quotation mark of a depth: from `quotes`, or the English pair.
    fn quote(computed: *const style.Computed, level: u32, closing: bool) []const u8 {
        const written = computed.quotes orelse {
            if (level == 0) return if (closing) "\u{201D}" else "\u{201C}";
            return if (closing) "\u{2019}" else "\u{2018}";
        };
        var pairs: usize = 0;
        for (written) |v| {
            if (v == .token and v.token.type == .string) pairs += 1;
        }
        pairs /= 2;
        if (pairs == 0) return "";
        var wanted = @min(level, pairs - 1) * 2 + @intFromBool(closing);
        for (written) |v| {
            if (v != .token or v.token.type != .string) continue;
            if (wanted == 0) return v.token.value;
            wanted -= 1;
        }
        return "";
    }

    /// `text` cut to at most `room` bytes, not inside a character.
    fn fit(text: []const u8, room: usize) []const u8 {
        var n = @min(text.len, room);
        while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
        return text[0..n];
    }

    /// The text `content` asks for, from `tmp`, which the caller frees as a
    /// whole when it has used the text; null for `none`, `normal` or nothing
    /// that can be read. It stops at `limit` bytes, so the budget is charged
    /// before the memory is.
    fn contentText(b: *Builder, tmp: mem.Allocator, el: *const xmldoc.Element, computed: *const style.Computed, limit: usize) OOM!?[]const u8 {
        const list = computed.content orelse return null;
        var out: std.ArrayList(u8) = .empty;
        var any = false;
        for (list) |v| {
            if (out.items.len >= limit) break;
            switch (v) {
                .token => |t| switch (t.type) {
                    .string => {
                        any = true;
                        try out.appendSlice(tmp, fit(t.value, limit - out.items.len));
                    },
                    .ident => {
                        const open = std.ascii.eqlIgnoreCase(t.value, "open-quote");
                        const close_ = std.ascii.eqlIgnoreCase(t.value, "close-quote");
                        const silent_open = std.ascii.eqlIgnoreCase(t.value, "no-open-quote");
                        const silent_close = std.ascii.eqlIgnoreCase(t.value, "no-close-quote");
                        if (close_ or silent_close) b.quote_level -|= 1;
                        if (open) try out.appendSlice(tmp, quote(computed, b.quote_level, false));
                        if (close_) try out.appendSlice(tmp, quote(computed, b.quote_level, true));
                        if (open or silent_open) b.quote_level +|= 1;
                        if (open or close_ or silent_open or silent_close) any = true;
                    },
                    // What follows is a description for speech.
                    .delim => if (mem.eql(u8, t.value, "/")) break,
                    else => {},
                },
                .group => |g| {
                    if (g.open != .function) continue;
                    var parts: [3]css.Value = undefined;
                    var n: usize = 0;
                    for (g.values) |inner| {
                        if (inner == .token and (inner.token.type == .whitespace or inner.token.type == .comma)) continue;
                        if (n == parts.len) break;
                        parts[n] = inner;
                        n += 1;
                    }
                    if (n == 0 or parts[0] != .token) continue;
                    const name = parts[0].token.value;
                    if (std.ascii.eqlIgnoreCase(g.name, "attr")) {
                        const value = el.attr(name) orelse "";
                        any = true;
                        try out.appendSlice(tmp, fit(value, limit - out.items.len));
                        continue;
                    }
                    const all = std.ascii.eqlIgnoreCase(g.name, "counters");
                    if (!all and !std.ascii.eqlIgnoreCase(g.name, "counter")) continue;
                    any = true;
                    const style_at: usize = if (all) 2 else 1;
                    const kind_value: ?css.Value = if (n > style_at) parts[style_at] else null;
                    const between_ = if (all and n > 1 and parts[1] == .token) parts[1].token.value else "";
                    var written = false;
                    if (all) {
                        for (b.counters.items) |c| {
                            if (!mem.eql(u8, c.name, name) or out.items.len >= limit) continue;
                            if (written) try out.appendSlice(tmp, between_[0..@min(between_.len, 64)]);
                            try b.counterText(tmp, &out, kind_value, c.value);
                            written = true;
                        }
                    }
                    // A counter that was never made counts from zero.
                    if (!written) try b.counterText(tmp, &out, kind_value, if (b.counterNamed(name)) |c| c.value else 0);
                },
            }
        }
        return if (any) out.items else null;
    }

    /// The text of `::before` or `::after`.
    fn generate(b: *Builder, node: *const style.selector.Node, pseudo: style.selector.Pseudo, outer: *const Context, depth: u32) OOM!void {
        var computed = try b.sheets.computePseudo(b.gpa, node, pseudo, &outer.computed, outer.root_size) orelse return;
        try b.lasting(&computed);
        if (computed.display == .none) return;
        // It counts as a child of the element.
        defer b.leaveCounters(depth + 1);
        try b.count(&computed, depth + 1);
        // What the budget leaves is charged before the text is made, and the
        // memory for it is given back when it is in the text.
        const limit = max_generated - b.generated_bytes;
        var scratch = std.heap.ArenaAllocator.init(b.gpa);
        defer scratch.deinit();
        const whole = try b.contentText(scratch.allocator(), node.element, &computed, limit) orelse return;
        const text = fit(whole, limit);
        b.generated_bytes += text.len;
        if (text.len == 0) return;

        var in = outer.*;
        in.computed = computed;
        if (computed.atomic) in.decoration = .{};
        in.decoration = in.decoration.with(&computed);
        const block = computed.display != .@"inline" and !in.in_row;
        if (block) {
            try b.close();
            if (computed.break_before == .page) b.page_break = true;
            in.shape = .{ .style = computed, .level = in.list_depth, .lang = in.lang };
            in.vertical_align = .baseline;
            in.script_level = 0;
            in.background = null;
        } else {
            if (computed.vertical_align != .baseline) in.vertical_align = computed.vertical_align;
            if (computed.box.background_color) |c| in.background = c;
        }
        b.generating = true;
        defer b.generating = false;
        try b.add(text, &in);
        if (block) {
            try b.close();
            if (computed.break_after == .page) b.page_break = true;
        }
    }

    /// The style a name stands for when it is one a sheet defines or one the
    /// standard has that `ListType` has not; null for the others.
    fn counterStyle(b: *Builder, name: []const u8) ?style.counters.Style {
        if (style.counters.find(b.sheets.counter_styles.items, name)) |found| {
            // The sheets' own are always used; of the standard's, those that
            // `ListType` has are written by `style.marker`.
            for (b.sheets.counter_styles.items) |own| if (mem.eql(u8, own.name, name)) return found;
            if (style.layout.enumValue(style.layout.ListType, .{ .token = .{ .type = .ident, .start = 0, .end = 0, .value = name } }) != null) return null;
            return found;
        }
        return null;
    }

    /// `n` as a counter written in the style that `value` names.
    fn counterText(b: *Builder, tmp: mem.Allocator, out: *std.ArrayList(u8), value: ?css.Value, n: i64) OOM!void {
        if (value) |v| {
            if (v == .group and v.group.open == .function and std.ascii.eqlIgnoreCase(v.group.name, "symbols")) {
                if (try style.counters.fromSymbols(tmp, v.group)) |anonymous| {
                    return style.counters.write(tmp, out, b.sheets.counter_styles.items, anonymous, n, 0);
                }
            } else if (v == .token and v.token.type == .ident) {
                if (b.counterStyle(v.token.value)) |found| return style.counters.write(tmp, out, b.sheets.counter_styles.items, found, n, 0);
            }
        }
        var buffer: [32]u8 = undefined;
        const kind: style.layout.ListType = if (value) |v| style.layout.enumValue(style.layout.ListType, v) orelse .decimal else .decimal;
        try out.appendSlice(tmp, style.layout.counter(&buffer, if (kind == .named) .decimal else kind, n));
    }

    /// The marker of a list item whose style is one that `ListType` names, a
    /// style a sheet defines or `symbols()`.
    fn markerText(b: *Builder, typography: style.layout.Typography, ordinal: ?u32) OOM!?[]const u8 {
        const kind = typography.list_style_type;
        var found: ?style.counters.Style = null;
        if (kind == .named) {
            const written = typography.list_style_string;
            found = if (mem.startsWith(u8, written, style.counters.separator)) try style.counters.decodeSymbols(b.temp, written) else b.counterStyle(written) orelse style.counters.builtin(written);
            // A name that no style defines is written in decimal.
            if (found == null) found = style.counters.builtin("decimal");
        } else if (kind != .string and kind != .none) {
            var name: [24]u8 = undefined;
            const tag = @tagName(kind);
            if (tag.len > name.len) return null;
            for (tag, name[0..tag.len]) |c, *o| o.* = if (c == '_') '-' else c;
            for (b.sheets.counter_styles.items) |own| {
                if (mem.eql(u8, own.name, name[0..tag.len])) found = own.style;
            }
        }
        const chosen = found orelse return null;
        var out: std.ArrayList(u8) = .empty;
        try style.counters.marker(b.temp, &out, b.sheets.counter_styles.items, chosen, ordinal orelse 1);
        return out.items;
    }

    fn listMarker(b: *Builder, node: *const style.selector.Node, shape: *Shape, computed: *const style.Computed, root_size: f32, depth: u32) OOM!void {
        var own = try b.sheets.computePseudo(b.gpa, node, .marker, computed, root_size);
        if (own) |*c| try b.lasting(c);
        var scratch = std.heap.ArenaAllocator.init(b.gpa);
        defer scratch.deinit();
        var buffer: [32]u8 = undefined;
        const typography = if (own) |c| c.typography else computed.typography;
        var text: []const u8 = try b.markerText(typography, shape.ordinal) orelse style.marker(&buffer, typography.list_style_type, typography.list_style_string, shape.ordinal);
        if (own) |c| {
            shape.marker_style = try b.publish(&c);
            defer b.leaveCounters(depth + 1);
            try b.count(&c, depth + 1);
            if (c.content != null) text = try b.contentText(scratch.allocator(), node.element, &c, max_marker) orelse "";
        }
        shape.marker = try b.intern(fit(text, max_marker));
    }

    /// Styles the first letter of the block about to be closed, with the
    /// punctuation around it, by splitting its runs.
    fn firstLetter(b: *Builder, block: *Block, computed: *const style.Computed) OOM!void {
        const text = b.text.items[block.start..block.end];
        var i: usize = 0;
        var letter = false;
        var end: usize = 0;
        while (i < text.len) {
            const from = i;
            const cp = shown.decode(text, &i);
            const punctuation = isPunctuation(cp);
            const mark = cp >= 0x300 and cp <= 0x36f;
            if (!letter) {
                if (cp == ' ' or cp == '\n' or cp == '\t') {
                    if (from == 0) continue;
                    break;
                }
                if (!punctuation) letter = true;
            } else if (!punctuation and !mark) break;
            end = i;
        }
        if (!letter) return;
        const split: u32 = block.start + @as(u32, @intCast(end));
        block.first_letter = .{ .end = split, .box = computed.box };
        var n: usize = 0;
        while (n < b.runs.items.len and b.runs.items[n].start < split) : (n += 1) {}
        if (n == 0) return;
        if (b.runs.items[n - 1].end > split) {
            var rest = b.runs.items[n - 1];
            rest.start = split;
            b.runs.items[n - 1].end = split;
            try b.runs.insert(b.temp, n, rest);
        }
        const family = try b.intern(computed.font_family);
        for (b.runs.items[0..n]) |*run| {
            run.bold = computed.font_weight >= 600;
            run.italic = computed.italic;
            run.font_size = computed.font_size;
            run.font_family = family;
            run.font = try b.chooseFont(family, computed.font_weight, computed.italic);
            run.color = computed.color;
            run.transform = computed.text_transform;
            run.typography = (try b.plainStyle(computed)).typography;
            run.decoration = run.decoration.with(computed);
            if (computed.box.background_color) |c| run.background = c;
        }
    }

    fn isPunctuation(cp: u21) bool {
        return switch (cp) {
            '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
            0xa1, 0xa7, 0xab, 0xb6, 0xb7, 0xbb, 0xbf, 0x2010...0x2027, 0x2030...0x205e, 0x3001...0x3003, 0x3008...0x3011 => true,
            else => false,
        };
    }

    /// Ids inside what is not shown still lead to the place, and notes there
    /// still come out.
    fn hidden(b: *Builder, node: *const style.selector.Node, in: *const Context, depth: u32) OOM!void {
        if (depth > max_depth) return;
        const siblings = try b.elementsOf(node.element);
        for (siblings, 0..) |child, index| {
            const next: style.selector.Node = .{ .element = child, .parent = node, .siblings = siblings, .index = index };
            if (noteKind(child, mem.eql(u8, child.name.uri, content.dtbook_ns)) != null) {
                try b.element(&next, in, depth + 1);
            } else {
                try b.addIds(child);
                try b.hidden(&next, in, depth + 1);
            }
        }
    }

    fn elementsOf(b: *Builder, el: *const xmldoc.Element) OOM![]const *const xmldoc.Element {
        var list: std.ArrayList(*const xmldoc.Element) = .empty;
        var it = el.elements();
        while (it.next()) |child| try list.append(b.temp, child);
        return list.items;
    }

    fn hasWord(list: ?[]const u8, word: []const u8) bool {
        var it = mem.tokenizeAny(u8, list orelse return false, " \t\r\n");
        while (it.next()) |w| if (mem.eql(u8, w, word)) return true;
        return false;
    }

    fn hasType(el: *const xmldoc.Element, word: []const u8) bool {
        return hasWord(el.attrNs(ops_ns, "type"), word);
    }

    fn hasRole(el: *const xmldoc.Element, word: []const u8) bool {
        return hasWord(el.attr("role"), word);
    }

    fn noteKind(el: *const xmldoc.Element, dtbook: bool) ?NoteKind {
        if (dtbook) return if (mem.eql(u8, el.name.local, "note") or mem.eql(u8, el.name.local, "annotation")) .footnote else null;
        if (hasType(el, "footnote") or hasRole(el, "doc-footnote")) return .footnote;
        if (hasType(el, "endnote") or hasType(el, "rearnote") or hasRole(el, "doc-endnote")) return .endnote;
        return null;
    }

    /// The pictures and words of inline SVG, as in a cover or a fixed page.
    /// Each `text` element is a paragraph, in document order.
    fn svg(b: *Builder, el: *const xmldoc.Element, in: *const Context, depth: u32) OOM!void {
        if (depth > max_depth) return;
        var it = el.elements();
        while (it.next()) |child| try b.svgChild(child, in, depth);
    }

    fn svgChild(b: *Builder, child: *const xmldoc.Element, in: *const Context, depth: u32) OOM!void {
        if (depth > max_depth) return;
        try b.addIds(child);
        if (svgOff(child)) return b.idsBelow(child, depth + 1);
        if (child.name.is(content.svg_ns, "switch")) {
            // Only the first branch whose conditions hold is drawn.
            const chosen = svgBranch(child, in.lang);
            var branches = child.elements();
            while (branches.next()) |branch| {
                if (chosen == branch) {
                    try b.svgChild(branch, in, depth + 1);
                } else {
                    try b.addIds(branch);
                    try b.idsBelow(branch, depth + 2);
                }
            }
        } else if (child.name.is(content.svg_ns, "image") and !in.in_row) {
            try b.image(child.attr("href") orelse child.attrNs(xlink_ns, "href"), "", child, in);
        } else if (child.name.is(content.svg_ns, "text")) {
            try b.idsBelow(child, depth + 1);
            var words = in.*;
            words.computed.preformatted = false;
            // In a table row they are words of the cell.
            if (in.in_row) b.space = true else try b.close();
            try b.add(try child.textContent(b.temp), &words);
            if (in.in_row) b.space = true else try b.close();
        } else try b.svg(child, in, depth + 1);
    }

    /// `display="none"` or a style that says so.
    fn svgOff(el: *const xmldoc.Element) bool {
        if (el.attr("display")) |v| if (std.ascii.eqlIgnoreCase(mem.trim(u8, v, " \t\r\n"), "none")) return true;
        const written = el.attr("style") orelse return false;
        var declarations = mem.tokenizeScalar(u8, written, ';');
        while (declarations.next()) |d| {
            const colon = mem.indexOfScalar(u8, d, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(mem.trim(u8, d[0..colon], " \t\r\n"), "display")) continue;
            if (std.ascii.eqlIgnoreCase(mem.trim(u8, d[colon + 1 ..], " \t\r\n"), "none")) return true;
        }
        return false;
    }

    /// The branch of a `switch` that is drawn: the first whose `systemLanguage`
    /// has the document's language and that asks for no extension.
    fn svgBranch(switch_: *const xmldoc.Element, lang: []const u8) ?*const xmldoc.Element {
        var it = switch_.elements();
        while (it.next()) |branch| {
            if (branch.attr("requiredExtensions") != null) continue;
            if (branch.attr("systemLanguage")) |wanted| {
                var any = false;
                var tags = mem.tokenizeScalar(u8, wanted, ',');
                while (tags.next()) |raw| {
                    const tag = mem.trim(u8, raw, " \t\r\n");
                    const primary = tag[0 .. mem.indexOfScalar(u8, tag, '-') orelse tag.len];
                    const mine = lang[0 .. mem.indexOfScalar(u8, lang, '-') orelse lang.len];
                    if (mine.len != 0 and std.ascii.eqlIgnoreCase(primary, mine)) any = true;
                }
                if (!any) continue;
            }
            return branch;
        }
        return null;
    }

    fn headingLevel(name: []const u8, dtbook: bool, section: u8) ?u8 {
        if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') return name[1] - '0';
        if (dtbook and mem.eql(u8, name, "hd")) return @max(1, @min(section, 6));
        return null;
    }

    fn isDtbookBlock(name: []const u8) bool {
        for ([_][]const u8{
            "dtbook", "book",    "frontmatter", "bodymatter", "rearmatter", "level",    "level1",  "level2",    "level3",
            "level4", "level5",  "level6",      "p",          "list",       "li",       "hd",      "linegroup", "line",
            "note",   "sidebar", "prodnote",    "annotation", "doctitle",   "imggroup", "caption", "docauthor", "bridgehead",
            "poem",   "stanza",  "blockquote",  "epigraph",   "byline",     "dateline", "address", "table",     "tr",
        }) |block| if (mem.eql(u8, name, block)) return true;
        return false;
    }

    fn link(b: *Builder, href: []const u8) OOM!?Link {
        if (b.p.resolve(b.resource, href)) |target| {
            var t = target;
            t.fragment = try b.a.dupe(u8, target.fragment);
            return .{ .target = t };
        }
        for ([_][]const u8{ "http:", "https:", "mailto:" }) |scheme| {
            if (std.ascii.startsWithIgnoreCase(href, scheme)) return .{ .url = try b.a.dupe(u8, try shown.clean(b.temp, href, .one)) };
        }
        return null;
    }

    // -------------------------------------------------------- output

    /// The anchors of one element: `id`, `xml:id` and the `name` of an `a`.
    fn addIds(b: *Builder, el: *const xmldoc.Element) OOM!void {
        if (el.attr("id") orelse el.attrNs(xmldoc.xml_namespace, "id")) |v| try b.addAnchor(v);
        if (mem.eql(u8, el.name.local, "a")) if (el.attr("name")) |v| try b.addAnchor(v);
    }

    /// The anchors of everything inside an element that is not walked, such as
    /// the parts of a formula.
    fn idsBelow(b: *Builder, el: *const xmldoc.Element, depth: u32) OOM!void {
        if (depth > max_depth) return;
        var it = el.elements();
        while (it.next()) |child| {
            try b.addIds(child);
            try b.idsBelow(child, depth + 1);
        }
    }

    fn addAnchor(b: *Builder, id: []const u8) OOM!void {
        try b.anchors.append(b.a, .{ .id = try b.a.dupe(u8, mem.trim(u8, id, " \t\r\n")), .offset = 0 });
        b.waiting += 1;
    }

    /// Gives the waiting anchors the current end of the text.
    fn placeAnchors(b: *Builder) OOM!void {
        for (b.anchors.items[b.anchors.items.len - b.waiting ..]) |*a| a.offset = @intCast(b.text.items.len);
        b.waiting = 0;
    }

    fn start(b: *Builder, in: *const Context, kind: Kind) OOM!Block {
        if (b.text.items.len != 0 or b.blocks.items.len != 0) try b.text.append(b.a, '\n');
        const shape = in.shape;
        var out: Block = .{
            .kind = kind,
            .start = @intCast(b.text.items.len),
            .end = 0,
            .level = shape.level,
            .ordinal = shape.ordinal,
            .quote_depth = in.quote_depth,
            .continued = if (shape.interrupted) |i| i.* else false,
            .style = shape.style,
            .image = null,
            .runs = &.{},
            .lang = shape.lang,
            .note = in.note,
            .marker = shape.marker,
            .marker_style = shape.marker_style,
        };
        // The first block of an item has its marker, unless it is a rule.
        if (shape.made) |made| {
            if (kind == .rule or made.*) {
                if (out.kind == .list_item) out.kind = .paragraph;
                out.ordinal = null;
                out.marker = "";
                out.marker_style = null;
            }
            if (kind != .rule) made.* = true;
        }
        out.style.break_before = if (b.page_break) .page else if (shape.style.break_before == .page) .auto else shape.style.break_before;
        if (shape.style.break_after == .page) out.style.break_after = .auto;
        out.style = try b.plainStyle(&out.style);
        b.page_break = false;
        if (shape.interrupted) |i| i.* = false;
        return out;
    }

    /// `items` in what is returned, once for equal lists.
    fn lastingList(b: *Builder, comptime T: type, items: []const T) OOM![]const T {
        if (items.len == 0) return &.{};
        const key = mem.sliceAsBytes(items);
        const slot = try b.lists.getOrPut(b.temp, key);
        if (!slot.found_existing) {
            const copy_ = try b.a.alignedAlloc(u8, .@"8", key.len);
            @memcpy(copy_, key);
            slot.key_ptr.* = copy_;
            slot.value_ptr.* = copy_;
        }
        const pointer: [*]const T = @ptrCast(@alignCast(slot.value_ptr.*.ptr));
        return pointer[0..items.len];
    }

    /// Makes what the lists and texts of a struct point to last as long as
    /// what is returned.
    fn lastingFields(b: *Builder, ptr: anytype) OOM!void {
        const info = @typeInfo(@TypeOf(ptr.*)).@"struct";
        inline for (info.field_names, info.field_types) |name, F| {
            const field = &@field(ptr.*, name);
            if (F == []const u8) {
                field.* = try b.intern(field.*);
            } else if (F == style.layout.types.Image) {
                field.text = try b.intern(field.text);
            } else if (@typeInfo(F) == .pointer and @typeInfo(F).pointer.size == .slice) {
                const E = @typeInfo(F).pointer.child;
                if (E == style.layout.types.Image) {
                    const copy_ = try b.temp.alloc(E, field.len);
                    for (field.*, copy_) |one, *out| out.* = .{ .kind = one.kind, .text = try b.intern(one.text) };
                    field.* = try b.lastingList(E, copy_);
                } else field.* = try b.lastingList(E, field.*);
            }
        }
    }

    /// Makes what a style points to last as long as what is returned.
    fn lasting(b: *Builder, computed: *style.Computed) OOM!void {
        try b.lastingFields(&computed.typography);
        try b.lastingFields(&computed.box);
    }

    /// One copy, in what is returned, of a string that repeats.
    fn intern(b: *Builder, name: []const u8) OOM![]const u8 {
        const slot = try b.families.getOrPut(b.temp, name);
        if (!slot.found_existing) {
            slot.value_ptr.* = try shown.clean(b.a, try b.a.dupe(u8, name), .one);
            slot.key_ptr.* = try b.temp.dupe(u8, name);
        }
        return slot.value_ptr.*;
    }

    fn close(b: *Builder) OOM!void {
        b.space = false;
        var block = b.open orelse return;
        b.open = null;
        // Line breaks at the end say nothing.
        while (b.text.items.len > block.start and b.text.items[b.text.items.len - 1] == '\n') _ = b.text.pop();
        block.end = @intCast(b.text.items.len);
        b.clampAnchors();
        if (mem.trim(u8, b.text.items[block.start..], " \t\n").len == 0) {
            // Only white space, in preformatted text: no block after all.
            b.text.shrinkRetainingCapacity(block.start -| 1);
            b.clampAnchors();
            if (block.style.break_before == .page) b.page_break = true;
            b.runs.clearRetainingCapacity();
            b.cells.clearRetainingCapacity();
            return;
        }
        while (b.runs.items.len != 0 and b.runs.items[b.runs.items.len - 1].start >= block.end) _ = b.runs.pop();
        if (b.runs.items.len != 0) b.runs.items[b.runs.items.len - 1].end = block.end;
        if (b.pending_line) |line| {
            block.first_line = line;
            b.pending_line = null;
        }
        if (b.pending_letter) |letter| {
            try b.firstLetter(&block, letter);
            b.pending_letter = null;
        }
        for (b.cells.items) |*c| {
            c.start = @min(c.start, block.end);
            c.end = @min(c.end, block.end);
        }
        block.cells = try b.a.dupe(Cell, b.cells.items);
        b.cells.clearRetainingCapacity();
        block.runs = try b.a.dupe(Run, b.runs.items);
        b.runs.clearRetainingCapacity();
        try b.blocks.append(b.a, block);
    }

    /// Offsets only grow, so just the last ones can be past the end.
    fn clampAnchors(b: *Builder) void {
        var i = b.anchors.items.len - b.waiting;
        while (i > 0 and b.anchors.items[i - 1].offset > b.text.items.len) : (i -= 1) {
            b.anchors.items[i - 1].offset = @intCast(b.text.items.len);
        }
    }

    fn add(b: *Builder, raw: []const u8, in: *const Context) OOM!void {
        const keep = in.computed.preformatted;
        // What is inside may be made visible again; white space in it still
        // separates the words around it.
        if (in.computed.invisible) {
            if (!keep and mem.indexOfAny(u8, raw, " \t\r\n") != null) b.space = true;
            return;
        }
        // One call has one style, so it is looked up once.
        var styled = false;
        var i: usize = 0;
        while (i < raw.len) {
            const cp = shown.decode(raw, &i);
            const white = cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r';
            if (cp == '\n' and !keep and in.computed.keep_lines) {
                try b.lineBreak(in);
                // The next line starts a run of its own if the look differs.
                styled = false;
                continue;
            }
            if (white and !keep) {
                b.space = true;
                continue;
            }
            if (shown.isControl(cp) and !(keep and (cp == '\t' or cp == '\n'))) continue;
            if (b.open == null) {
                // Blank lines before preformatted text are not part of it, but
                // the indentation of its first line is.
                if (cp == '\n' or cp == '\r') continue;
                b.open = try b.start(in, in.shape.kind);
                b.space = false;
            }
            try b.placeAnchorsBefore(b.space);
            if (b.space) {
                const last = if (b.text.items.len > b.open.?.start) b.text.items[b.text.items.len - 1] else '\n';
                if (last != '\n' and last != '\t' and last != ' ') {
                    // The space belongs to the run before it, unless that
                    // would stretch a link.
                    const previous = b.runs.items[b.runs.items.len - 1];
                    // The space before generated text is the book's, not the
                    // style sheet's.
                    if (previous.link != null or (previous.generated and !b.generating)) {
                        const generating = b.generating;
                        b.generating = generating and previous.generated;
                        defer b.generating = generating;
                        try b.style_(in);
                    }
                    try b.text.append(b.a, ' ');
                    b.runs.items[b.runs.items.len - 1].end = @intCast(b.text.items.len);
                }
                b.space = false;
            }
            if (!styled) {
                try b.style_(in);
                styled = true;
            }
            var buffer: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
            try b.text.appendSlice(b.a, buffer[0..n]);
            b.runs.items[b.runs.items.len - 1].end = @intCast(b.text.items.len);
        }
    }

    /// Anchors go after the space that comes before the text they mark.
    fn placeAnchorsBefore(b: *Builder, space: bool) OOM!void {
        if (b.waiting == 0) return;
        const last = if (b.text.items.len > b.open.?.start) b.text.items[b.text.items.len - 1] else '\n';
        const offset: u32 = @intCast(b.text.items.len + @intFromBool(space and last != '\n' and last != '\t' and last != ' '));
        for (b.anchors.items[b.anchors.items.len - b.waiting ..]) |*a| a.offset = offset;
        b.waiting = 0;
    }

    /// Starts a run where the look or the link changes.
    fn style_(b: *Builder, in: *const Context) OOM!void {
        const c = in.computed;
        const family = try b.intern(c.font_family);
        const run: Run = .{
            .start = @intCast(b.text.items.len),
            .end = @intCast(b.text.items.len),
            .bold = c.font_weight >= 600,
            .italic = c.italic,
            .code = in.code or std.ascii.findIgnoreCase(c.font_family, "mono") != null,
            .font_size = c.font_size,
            .font_family = family,
            .font = try b.chooseFont(family, c.font_weight, c.italic),
            .color = c.color,
            .transform = c.text_transform,
            .direction = c.direction,
            .lang = in.lang,
            .link = in.link,
            .noteref = in.noteref,
            .decoration = in.decoration,
            .vertical_align = in.vertical_align,
            .script_level = in.script_level,
            .typography = blk: {
                var typography = c.typography;
                typography.list_style_string = try b.intern(typography.list_style_string);
                break :blk typography;
            },
            .background = in.background,
            .no_wrap = c.no_wrap,
            .bidi = in.bidi,
            .generated = b.generating,
        };
        if (b.runs.items.len != 0) {
            const last = b.runs.items[b.runs.items.len - 1];
            if (last.bold == run.bold and last.italic == run.italic and last.code == run.code and last.font_size == run.font_size and
                last.font_family.ptr == run.font_family.ptr and last.font == run.font and std.meta.eql(last.color, run.color) and sameLink(last.link, run.link) and
                last.transform == run.transform and last.direction == run.direction and last.lang.ptr == run.lang.ptr and last.noteref == run.noteref and
                last.script_level == run.script_level and std.meta.eql(last.vertical_align, run.vertical_align) and
                std.meta.eql(last.decoration, run.decoration) and std.meta.eql(last.typography, run.typography) and
                std.meta.eql(last.background, run.background) and last.no_wrap == run.no_wrap and last.bidi == run.bidi and
                last.generated == run.generated) return;
        }
        try b.runs.append(b.temp, run);
    }

    fn sameLink(a: ?Link, b: ?Link) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return switch (x) {
            .url => |u| y == .url and y.url.ptr == u.ptr,
            .target => |t| y == .target and y.target.resource == t.resource and y.target.fragment.ptr == t.fragment.ptr,
        };
    }

    fn lineBreak(b: *Builder, in: *const Context) OOM!void {
        const block = b.open orelse return;
        if (b.text.items.len == block.start) return;
        // The line break is not part of a link that ended before it.
        if (b.runs.items[b.runs.items.len - 1].link != null) try b.style_(in);
        try b.text.append(b.a, '\n');
        b.runs.items[b.runs.items.len - 1].end = @intCast(b.text.items.len);
        b.space = false;
    }

    /// Starts a cell, and the row's block with its first, so that empty cells
    /// keep their column. A row with no words is dropped by `close`.
    fn openCell(b: *Builder, el: *const xmldoc.Element, in: *const Context) OOM!usize {
        if (b.open == null) b.open = try b.start(in, in.shape.kind);
        if (b.cells.items.len != 0) {
            b.cells.items[b.cells.items.len - 1].end = @intCast(b.text.items.len);
            if (b.runs.items.len == 0) try b.style_(in);
            try b.text.append(b.a, '\t');
            b.runs.items[b.runs.items.len - 1].end = @intCast(b.text.items.len);
        }
        b.space = false;
        const columns = std.fmt.parseInt(u16, el.attr("colspan") orelse "1", 10) catch 1;
        try b.cells.append(b.temp, .{
            .start = @intCast(b.text.items.len),
            .end = @intCast(b.text.items.len),
            .header = mem.eql(u8, el.name.local, "th"),
            .columns = std.math.clamp(columns, 1, 1000),
            .rows = std.fmt.parseInt(u16, el.attr("rowspan") orelse "1", 10) catch 1,
            .vertical_align = in.computed.vertical_align,
            .box = in.computed.box,
        });
        return b.cells.items.len - 1;
    }

    fn image(b: *Builder, src: ?[]const u8, alt: []const u8, el: *const xmldoc.Element, in: *const Context) OOM!void {
        if (in.computed.invisible) return;
        const interrupted = b.open != null;
        try b.close();
        var block = try b.start(in, .image);
        block.level = in.list_depth;
        block.ordinal = null;
        block.continued = false;
        // The picture's own margins and breaks, within those of its block.
        if (in.computed.break_before == .page) block.style.break_before = .page;
        try b.placeAnchors();
        const words = try shown.clean(b.temp, alt, .one);
        try b.text.appendSlice(b.a, words);
        block.end = @intCast(b.text.items.len);
        const found = if (src) |s| b.p.resolve(b.resource, s) else null;
        block.image = .{
            .resource = if (found) |t| t.resource else null,
            .alt = b.text.items[block.start..block.end],
            .width = pixels(el.attr("width")),
            .height = pixels(el.attr("height")),
            .box = in.computed.box,
        };
        // `alt` must not move when the text grows.
        block.image.?.alt = try b.a.dupe(u8, block.image.?.alt);
        if (in.link) |l| {
            block.runs = try b.a.dupe(Run, &.{.{ .start = block.start, .end = block.end, .bold = false, .italic = false, .code = false, .font_size = in.computed.font_size, .font_family = "", .color = null, .lang = in.lang, .link = l, .noteref = in.noteref, .decoration = in.decoration, .vertical_align = in.vertical_align, .script_level = in.script_level }});
        }
        try b.blocks.append(b.a, block);
        if (interrupted) if (in.shape.interrupted) |i| {
            i.* = true;
        };
    }

    fn pixels(value: ?[]const u8) ?u32 {
        return std.fmt.parseInt(u32, value orelse return null, 10) catch null;
    }

    fn rule(b: *Builder, in: *const Context) OOM!void {
        if (in.computed.invisible) return;
        if (in.in_row) {
            b.space = true;
            return;
        }
        try b.close();
        var block = try b.start(in, .rule);
        block.end = block.start;
        try b.placeAnchors();
        try b.blocks.append(b.a, block);
    }
};
