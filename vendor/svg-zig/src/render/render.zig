// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Draws a document: the rendering model of SVG 1.1 chapter 3 and SVG 2 chapter 3, with clipping and masking as
//! in CSS Masking 1 and compositing as in Compositing and Blending 1.
//!
//! Scripts and animation are not run. Nothing outside the document is read unless the caller supplies it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Element = dom.Element;
const tables = @import("../tables.zig");
const style_ = @import("../style.zig");
const Style = style_.Style;
const Cascade = style_.Cascade;
const geometry = @import("../geometry.zig");
const Viewport = geometry.Viewport;
const ViewBox = geometry.ViewBox;
const AspectRatio = geometry.AspectRatio;
const transform = @import("../value/transform.zig");
const Point = transform.Point;
const Matrix = transform.Matrix;
const path = @import("../value/path.zig");
const Outline = path.Outline;
const Box = path.Box;
const Color = @import("../value/color.zig").Color;
const Length = @import("../value/length.zig").Length;
const scan = @import("../value/scan.zig");
const surface = @import("surface.zig");
const Surface = surface.Surface;
const Pixel = surface.Pixel;
const Rect = surface.Rect;
const Blend = surface.Blend;
const raster = @import("raster.zig");
const stroke_ = @import("stroke.zig");
const paint_ = @import("paint.zig");
const Paint = paint_.Paint;
const png = @import("../image/png.zig");
const jpeg = @import("../image/jpeg.zig");
const text_ = @import("text.zig");
const basic_shape = @import("basic_shape.zig");
const filter_ = @import("filter.zig");
const SvgFont = @import("../text/svgfont.zig").SvgFont;
const FontSet = @import("../text/fontset.zig").FontSet;
const Font = @import("../text/font.zig").Font;
const woff = @import("../text/woff.zig");

pub const Options = struct {
    /// Pixels of output per CSS pixel.
    scale: f64 = 1,
    /// Fit the picture to this many pixels across or down; `scale` is then not used.
    width: ?u32 = null,
    height: ?u32 = null,
    /// What lies under the picture.
    background: ?Color = null,
    /// The language `systemLanguage` is tested against.
    language: []const u8 = "en",
    /// The size of a document that states none.
    default_width: f64 = 300,
    default_height: f64 = 150,
    max_pixels: u64 = 64 << 20,
    /// Shapes, images and groups drawn: bounds what `<use>` of `<use>` can multiply into.
    max_elements: u32 = 1 << 20,
    /// Fetches what an `<image>` names other than a `data:` URI; without it such pictures are left out. The bytes
    /// are allocated with `gpa`.
    resolver: ?Resolver = null,
    /// The fonts text is drawn with; without them text is left out.
    fonts: ?*FontSet = null,
};

pub const Resolver = struct {
    context: ?*anyopaque,
    fetch: *const fn (context: ?*anyopaque, gpa: Allocator, href: []const u8) Allocator.Error!?[]u8,
};

pub const Error = error{ OutOfMemory, TooLarge, NotSvg };

/// How deep elements and references may nest.
const max_depth = 48;

pub const Picture = struct {
    width: u32,
    height: u32,
    /// Straight 8-bit RGBA, rows from the top.
    pixels: []u8,

    pub fn deinit(self: Picture, gpa: Allocator) void {
        gpa.free(self.pixels);
    }

    pub fn writePng(self: Picture, gpa: Allocator, out: *Io.Writer) (Io.Writer.Error || Allocator.Error)!void {
        return png.encode(gpa, out, self.width, self.height, self.pixels);
    }
};

/// The size the root element asks for, in CSS pixels.
pub fn intrinsicSize(root: *const Element, options: Options) struct { width: f64, height: f64 } {
    const box = if (root.get("viewBox")) |t| ViewBox.parse(t) else null;
    const read = struct {
        fn f(text: ?[]const u8) ?f64 {
            const l = Length.parse(text orelse return null) orelse return null;
            if (l.unit == .percent) return null;
            const v = l.resolve(.{});
            return if (v > 0 and std.math.isFinite(v)) v else null;
        }
    }.f;
    var w = read(root.get("width"));
    var h = read(root.get("height"));
    if (box) |b| if (b.width > 0 and b.height > 0) {
        if (w == null and h != null) w = h.? * b.width / b.height;
        if (h == null and w != null) h = w.? * b.height / b.width;
        if (w == null) {
            w = b.width;
            h = b.height;
        }
    };
    return .{ .width = w orelse options.default_width, .height = h orelse options.default_height };
}

pub fn render(gpa: Allocator, document: *dom.Document, options: Options) Error!Picture {
    const root = document.root;
    if (root.tag() != .svg) return error.NotSvg;
    const size = intrinsicSize(root, options);
    var sx = options.scale;
    var sy = options.scale;
    if (options.width) |w| sx = @as(f64, @floatFromInt(w)) / size.width;
    if (options.height) |h| sy = @as(f64, @floatFromInt(h)) / size.height;
    if (options.width != null and options.height == null) sy = sx;
    if (options.height != null and options.width == null) sx = sy;
    const fw = @round(size.width * sx);
    const fh = @round(size.height * sy);
    if (!(fw >= 1 and fh >= 1)) return error.TooLarge;
    if (!(fw * fh <= @as(f64, @floatFromInt(options.max_pixels))) or fw > 1 << 20 or fh > 1 << 20) return error.TooLarge;
    const width: u32 = @intFromFloat(fw);
    const height: u32 = @intFromFloat(fh);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var r: Renderer = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .options = options,
        .budget = options.max_elements,
        .root = root,
    };
    defer r.deinit();
    _ = try r.addSource(document, "");

    const canvas = try Surface.init(gpa, .{ .x0 = 0, .y0 = 0, .x1 = @intCast(width), .y1 = @intCast(height) });
    defer canvas.deinit(gpa);
    if (options.background) |c| @memset(canvas.pixels, paint_.premultiply(c));
    const initial = try r.compute(root, null);
    try r.element(.{
        .target = canvas,
        .matrix = .scaling(sx, sy),
        .view = .{ .width = size.width, .height = size.height, .root_font_size = initial.font_size },
        .clip = canvas.area,
    }, root, null);
    return .{ .width = width, .height = height, .pixels = try canvas.straight(gpa) };
}

/// Where and how to draw.
const Ctx = struct {
    target: Surface,
    matrix: Matrix,
    view: Viewport,
    /// Nothing is drawn outside this.
    clip: Rect,
    depth: u8 = 0,
    patterns: u8 = 0,
    /// The size a `<use>` gives the `<symbol>` or `<svg>` it shows.
    use_width: ?f64 = null,
    use_height: ?f64 = null,
    /// What `context-fill` and `context-stroke` stand for, inside a marker or a use.
    context_fill: []const u8 = "none",
    context_stroke: []const u8 = "none",
};

const Renderer = struct {
    gpa: Allocator,
    arena: Allocator,
    options: Options,
    /// The document being drawn first, then the files it refers to.
    sources: std.ArrayList(*Source) = .empty,
    styles: std.AutoHashMapUnmanaged(*const Element, *const Style) = .empty,
    budget: u32,
    /// How many `feImage`s are inside one another.
    filter_images: u8 = 0,
    /// The fonts of `@font-face` rules that have been read, or found wanting.
    web_fonts: std.StringHashMapUnmanaged(?*const Font) = .empty,
    /// The fonts the document defines, gathered when text is first met.
    svg_fonts: ?std.ArrayList(*const SvgFont) = null,
    root: *Element,

    /// A document elements are taken from, with its own style sheets and ids.
    const Source = struct {
        document: *dom.Document,
        /// The name it was asked for by, and the folder part that its own references are relative to.
        path: []const u8,
        base: []const u8,
        owned: bool,
        cascade: Cascade,
        ids: std.StringHashMapUnmanaged(*Element) = .empty,
    };

    /// How many other files one drawing may take elements from.
    const max_sources = 16;

    fn deinit(self: *Renderer) void {
        for (self.sources.items) |source| if (source.owned) source.document.destroy();
    }

    fn addSource(self: *Renderer, document: *dom.Document, name: []const u8) Allocator.Error!*Source {
        const source = try self.arena.create(Source);
        const slash = std.mem.lastIndexOfScalar(u8, name, '/');
        source.* = .{
            .document = document,
            .path = name,
            .base = if (slash) |i| name[0 .. i + 1] else "",
            .owned = false,
            .cascade = try Cascade.init(self.arena, document),
        };
        var walker = document.root.walk(self.arena);
        while (try walker.next()) |e| {
            const id = e.get("id") orelse e.get("xml:id") orelse continue;
            const entry = try source.ids.getOrPut(self.arena, id);
            if (!entry.found_existing) entry.value_ptr.* = e;
        }
        try self.sources.append(self.arena, source);
        return source;
    }

    fn sourceOf(self: *Renderer, e: *const Element) *Source {
        for (self.sources.items) |source| if (source.document == e.document) return source;
        return self.sources.items[0];
    }

    fn compute(self: *Renderer, e: *const Element, parent: ?*const Style) Allocator.Error!Style {
        return self.sourceOf(e).cascade.compute(e, parent);
    }

    /// `href` as the resolver is to be asked for it, when `from` is the element that says it.
    fn relative(self: *Renderer, from: *const Element, href: []const u8) Allocator.Error![]const u8 {
        const base = self.sourceOf(from).base;
        if (base.len == 0 or href.len == 0 or href[0] == '/' or std.mem.indexOfScalar(u8, href, ':') != null) return href;
        return std.mem.concat(self.arena, u8, &.{ base, href });
    }

    /// The file `name`, read once; null when it cannot be had or is not SVG.
    fn external(self: *Renderer, name: []const u8) Allocator.Error!?*Source {
        for (self.sources.items[1..]) |source| if (std.mem.eql(u8, source.path, name)) return source;
        const resolver = self.options.resolver orelse return null;
        if (self.sources.items.len > max_sources) return null;
        const bytes = (try resolver.fetch(resolver.context, self.gpa, name)) orelse return null;
        defer self.gpa.free(bytes);
        const document = dom.Document.parse(self.gpa, bytes, .{}, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        var kept = false;
        defer if (!kept) document.destroy();
        if (document.root.tag() != .svg) return null;
        const source = try self.addSource(document, try self.arena.dupe(u8, name));
        source.owned = true;
        kept = true;
        return source;
    }

    /// The style an element has where it stands in the document, for what is used by reference.
    fn styleOf(self: *Renderer, e: *const Element) Allocator.Error!*const Style {
        if (self.styles.get(e)) |s| return s;
        var chain: std.ArrayList(*const Element) = .empty;
        var at: ?*const Element = e;
        var above: ?*const Style = null;
        while (at) |x| : (at = x.parent) {
            if (self.styles.get(x)) |s| {
                above = s;
                break;
            }
            try chain.append(self.arena, x);
        }
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const s = try self.arena.create(Style);
            s.* = try self.compute(chain.items[i], above);
            try self.styles.put(self.arena, chain.items[i], s);
            above = s;
        }
        return above.?;
    }

    /// The element `href` or `url(..)` names: `#id` in the document `from` is in, or `file#id` through the
    /// resolver. A file named without an id stands for its root.
    fn referenced(self: *Renderer, from: *const Element, text: []const u8) Allocator.Error!?*Element {
        const t = std.mem.trim(u8, text, " \t\r\n");
        const hash = std.mem.indexOfScalar(u8, t, '#') orelse t.len;
        const id = if (hash < t.len) t[hash + 1 ..] else "";
        if (hash == 0) return if (id.len == 0) null else self.sourceOf(from).ids.get(id);
        const file = t[0..hash];
        if (file.len == 0 or std.ascii.startsWithIgnoreCase(file, "data:")) return null;
        const source = (try self.external(try self.relative(from, file))) orelse return null;
        return if (id.len == 0) source.document.root else source.ids.get(id);
    }

    fn viaUrl(self: *Renderer, from: *const Element, value: []const u8, tag: tables.Tag) Allocator.Error!?*Element {
        const u = parseUrl(value) orelse return null;
        const e = (try self.referenced(from, u.href)) orelse return null;
        return if (e.tag() == tag) e else null;
    }

    fn passes(self: *Renderer, e: *const Element) bool {
        if (e.get("requiredExtensions")) |_| return false;
        // SVG 2 dropped this; an SVG 1.1 file may only count on the features that version names.
        if (e.get("requiredFeatures")) |t| {
            var words = std.mem.tokenizeAny(u8, t, " \t\r\n");
            var any = false;
            while (words.next()) |word| : (any = true) {
                if (!std.mem.startsWith(u8, word, "http://www.w3.org/TR/SVG11/feature#") and !std.mem.startsWith(u8, word, "org.w3c.")) return false;
            }
            if (!any) return false;
        }
        if (e.get("systemLanguage")) |list| {
            var it = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (it.next()) |tag| {
                const want = self.options.language;
                if (std.ascii.eqlIgnoreCase(tag, want)) return true;
                if (want.len > tag.len and want[tag.len] == '-' and std.ascii.startsWithIgnoreCase(want, tag)) return true;
                if (tag.len > want.len and tag[want.len] == '-' and std.ascii.startsWithIgnoreCase(tag, want)) return true;
            }
            return false;
        }
        return true;
    }

    /// The transform an element adds: its CSS `transform` if a style gives one, else the attribute.
    fn localTransform(e: *const Element, s: *const Style, view: Viewport) Matrix {
        const css = s.get("transform");
        const m: Matrix = if (!std.mem.eql(u8, css, "none")) Matrix.parse(css) orelse .identity else geometry.elementTransform(e, "transform");
        if (m.isIdentity()) return m;
        var it = std.mem.tokenizeAny(u8, s.get("transform-origin"), " \t\r\n");
        const first = it.next() orelse return m;
        const second = it.next();
        const ox = originPart(first, view, .x);
        const oy = if (second) |t| originPart(t, view, .y) else if (std.mem.eql(u8, first, "0")) 0 else view.height / 2;
        return Matrix.translate(ox, oy).mul(m).mul(.translate(-ox, -oy));
    }

    fn originPart(word: []const u8, view: Viewport, axis: Viewport.Axis) f64 {
        const size = if (axis == .x) view.width else view.height;
        if (std.mem.eql(u8, word, "center")) return size / 2;
        if (std.mem.eql(u8, word, "left") or std.mem.eql(u8, word, "top")) return 0;
        if (std.mem.eql(u8, word, "right") or std.mem.eql(u8, word, "bottom")) return size;
        return view.resolve(word, axis) orelse 0;
    }

    /// Draws one element and what is in it. `parent` is the style it inherits from.
    fn element(self: *Renderer, ctx: Ctx, e: *Element, parent: ?*const Style) Error!void {
        const tag = tagOf(e) orelse return;
        switch (tag) {
            .svg, .g, .a, .@"switch", .use, .symbol, .image, .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .text => {},
            else => return,
        }
        if (ctx.depth >= max_depth or self.budget == 0) return;
        if (!self.passes(e)) return;
        const s = try self.arena.create(Style);
        s.* = try self.compute(e, parent);
        if (std.mem.eql(u8, s.get("display"), "none")) return;
        self.budget -= 1;

        var inner = ctx;
        inner.depth += 1;
        inner.view.font_size = s.font_size;
        // The root's size and placing are the canvas's own.
        if (parent != null or tag != .svg) inner.matrix = ctx.matrix.mul(localTransform(e, s, ctx.view));

        const opacity = unit(s.get("opacity"), 1);
        const mode: Blend = .parse(s.get("mix-blend-mode"));
        const clip_value = s.get("clip-path");
        const mask_value = s.get("mask");
        const clip_element = try self.viaUrl(e, clip_value, .clipPath);
        const mask_element = try self.viaUrl(e, mask_value, .mask);
        const clip_shape = basic_shape.split(clip_value);
        const isolated = std.mem.eql(u8, s.get("isolation"), "isolate");
        const filter_value = std.mem.trim(u8, s.get("filter"), " \t\r\n");
        const filtered = !std.mem.eql(u8, filter_value, "none") and filter_value.len > 0;
        if (opacity == 1 and mode == .normal and clip_element == null and mask_element == null and clip_shape == null and !isolated and !filtered)
            return self.content(inner, e, s);
        if (opacity == 0 or (inner.clip.isEmpty() and !filtered)) return;

        // A filter works over its own region, which may reach beyond what is seen: a blur needs what is just outside.
        var area = inner.clip;
        var filter_element: ?*Element = null;
        var box: Box = .none;
        if (filtered) {
            box = try self.bounds(e, inner.view, .identity, inner.depth);
            var wanted: ?Box = null;
            if (parseUrl(filter_value)) |u| {
                // A reference to nothing draws nothing.
                filter_element = (try self.referenced(e, u.href)) orelse return;
                if (filter_element.?.tag() != .filter) return;
                wanted = filter_.filterRegion(filter_element.?, box, inner.view) orelse return;
            } else if (!box.isEmpty()) {
                const margin = 64 / @max(inner.matrix.maxScale(), 1e-9) + @max(box.width(), box.height()) / 4;
                wanted = .{ .x0 = box.x0 - margin, .y0 = box.y0 - margin, .x1 = box.x1 + margin, .y1 = box.y1 + margin };
            }
            const c = ctx.target.area;
            area = filter_.deviceRect(inner.matrix, wanted orelse return).intersect(.{ .x0 = c.x0 - 200, .y0 = c.y0 - 200, .x1 = c.x1 + 200, .y1 = c.y1 + 200 });
            if (area.isEmpty()) return;
            if (@as(u64, area.width()) * area.height() > self.options.max_pixels) return error.TooLarge;
        }

        const layer = try Surface.init(self.gpa, area);
        defer layer.deinit(self.gpa);
        var into = inner;
        into.target = layer;
        into.clip = area;
        try self.content(into, e, s);
        if (filtered) {
            const job: filter_.Job = .{
                .gpa = self.gpa,
                .host = .{ .context = self, .style = filterStyle, .image = filterImage },
                .source = layer,
                .matrix = inner.matrix,
                .view = inner.view,
                .box = box,
            };
            if (filter_element) |f| {
                // A filter with nothing of its own takes the primitives of the one it names.
                var holder = f;
                for (0..8) |_| {
                    var it = holder.childElements();
                    if (it.next() != null) break;
                    holder = (try self.referenced(holder, holder.href() orelse break)) orelse break;
                }
                try filter_.apply(job, f, holder);
            } else try filter_.applyFunctions(job, filter_value, currentColor(s));
        }
        if (clip_element) |c| try self.applyClip(inner, c, e, layer);
        if (clip_shape) |c| try self.applyShape(inner, c, e, s, layer);
        if (mask_element) |m| try self.applyMask(inner, m, e, layer);
        ctx.target.composite(layer, byte(opacity), mode);
    }

    fn filterStyle(context: *anyopaque, e: *const Element) Allocator.Error!*const Style {
        const self: *Renderer = @ptrCast(@alignCast(context));
        return self.styleOf(e);
    }

    /// What `feImage` shows: an element of this document drawn where it would be, or a picture fitted to the region.
    fn filterImage(context: *anyopaque, e: *Element, into: Surface, matrix: Matrix, region: Box) Error!void {
        const self: *Renderer = @ptrCast(@alignCast(context));
        const href = e.href() orelse return;
        // An element shown by its own filter would otherwise never finish.
        if (self.filter_images >= 3) return;
        self.filter_images += 1;
        defer self.filter_images -= 1;
        const view: Viewport = .{ .width = region.width(), .height = region.height() };
        const ctx: Ctx = .{ .target = into, .matrix = matrix, .view = view, .clip = into.area, .depth = max_depth - 16 };
        if (try self.referenced(e, href)) |target| {
            const parent = if (target.parent) |p| try self.styleOf(p) else null;
            return self.element(ctx, target, parent);
        }
        if (region.isEmpty() or !(region.width() > 0 and region.height() > 0)) return;
        var buf: [4][64]u8 = undefined;
        var node: Element = .{ .document = e.document, .parent = e.parent, .name = "image", .uri = e.uri };
        var attributes: [6]dom.Attribute = undefined;
        var n: usize = 0;
        for ([_][]const u8{ "x", "y", "width", "height" }, [_]f64{ region.x0, region.y0, region.width(), region.height() }, 0..) |name, v, i| {
            attributes[n] = .{ .name = name, .value = std.fmt.bufPrint(&buf[i], "{d}", .{v}) catch return };
            n += 1;
        }
        attributes[n] = .{ .name = "href", .value = href };
        n += 1;
        if (e.get("preserveAspectRatio")) |v| {
            attributes[n] = .{ .name = "preserveAspectRatio", .value = v };
            n += 1;
        }
        node.attributes = .initBuffer(&attributes);
        node.attributes.items.len = n;
        try self.image(ctx, &node, try self.styleOf(e));
    }

    /// What an element is drawn as: Inkscape's `<flowRoot>` is text.
    fn tagOf(e: *const Element) ?tables.Tag {
        return e.tag() orelse if (text_.isFlow(e) and std.mem.eql(u8, e.local(), "flowRoot")) .text else null;
    }

    /// The element itself, its group effects already arranged.
    fn content(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        switch (tagOf(e).?) {
            .g, .a => try self.children(ctx, e, s),
            .@"switch" => {
                var it = e.childElements();
                while (it.next()) |child| {
                    if (child.tag() == null or !self.passes(child)) continue;
                    return self.element(ctx, child, s);
                }
            },
            .svg => try self.viewport(ctx, e, s),
            .symbol => if (ctx.use_width != null) try self.viewport(ctx, e, s),
            .use => try self.use(ctx, e, s),
            .image => try self.image(ctx, e, s),
            .text => try self.drawText(ctx, e, s),
            else => try self.shape(ctx, e, s),
        }
    }

    fn children(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        var inner = ctx;
        inner.use_width = null;
        inner.use_height = null;
        var it = e.childElements();
        while (it.next()) |child| try self.element(inner, child, s);
    }

    /// The part of the canvas a rectangle of user space covers, when it stays a rectangle.
    fn deviceRect(matrix: Matrix, x: f64, y: f64, w: f64, h: f64) Rect {
        var box: Box = .none;
        for ([_]Point{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } }) |p| box.add(matrix.apply(p));
        const c = struct {
            fn f(v: f64) i32 {
                return @intFromFloat(std.math.clamp(@round(v), -(1 << 28), 1 << 28));
            }
        }.f;
        if (box.isEmpty()) return .empty;
        return .{ .x0 = c(box.x0), .y0 = c(box.y0), .x1 = c(box.x1), .y1 = c(box.y1) };
    }

    /// Draws `draw` clipped to a rectangle that the matrix may have turned.
    fn clippedChildren(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style, x: f64, y: f64, w: f64, h: f64) Error!void {
        var inner = ctx;
        inner.clip = ctx.clip.intersect(deviceRect(ctx.matrix, x, y, w, h));
        if (inner.clip.isEmpty()) return;
        const straight = (ctx.matrix.b == 0 and ctx.matrix.c == 0) or (ctx.matrix.a == 0 and ctx.matrix.d == 0);
        if (straight) return self.childrenOf(inner, ctx, e, s);
        const layer = try Surface.init(self.gpa, inner.clip);
        defer layer.deinit(self.gpa);
        var into = inner;
        into.target = layer;
        try self.childrenOf(into, ctx, e, s);
        var outline: Outline = .init(self.gpa);
        defer outline.deinit();
        for ([_]Point{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } }, 0..) |p, i|
            if (i == 0) try outline.moveTo(p) else try outline.lineTo(p);
        try outline.close();
        var polygons = try self.polygonsOf(outline, ctx.matrix);
        defer polygons.deinit(self.gpa);
        const mask = try raster.coverage(self.gpa, polygons, .nonzero, inner.clip);
        defer mask.deinit(self.gpa);
        multiply(layer, mask);
        ctx.target.composite(layer, 255, .normal);
    }

    /// Children drawn with `inner`'s target and clip but `outer`'s coordinates.
    fn childrenOf(self: *Renderer, inner: Ctx, outer: Ctx, e: *Element, s: *const Style) Error!void {
        var ctx = outer;
        ctx.target = inner.target;
        ctx.clip = inner.clip;
        return self.children(ctx, e, s);
    }

    fn hidesOverflow(s: *const Style, specified: bool) bool {
        const o = s.get("overflow");
        // The initial value here is `visible`, but SVG's own style sheet hides what spills from a new viewport.
        return !specified or std.mem.eql(u8, o, "hidden") or std.mem.eql(u8, o, "scroll");
    }

    /// An inner `<svg>` or a used `<symbol>`: a new rectangle and coordinate system.
    fn viewport(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        const v = ctx.view;
        const root = e == self.root;
        const x = if (root) 0 else v.resolve(s.geometry.of(e, "x"), .x) orelse 0;
        const y = if (root) 0 else v.resolve(s.geometry.of(e, "y"), .y) orelse 0;
        const w = if (root) v.width else ctx.use_width orelse v.resolve(s.geometry.of(e, "width"), .x) orelse v.width;
        const h = if (root) v.height else ctx.use_height orelse v.resolve(s.geometry.of(e, "height"), .y) orelse v.height;
        if (!(w > 0 and h > 0)) return;
        var inner = ctx;
        inner.matrix = ctx.matrix.mul(.translate(x, y));
        inner.view.width = w;
        inner.view.height = h;
        if (e.get("viewBox")) |t| if (ViewBox.parse(t)) |box| {
            const fit = geometry.viewBoxTransform(box, .parse(e.get("preserveAspectRatio")), 0, 0, w, h) orelse return;
            inner.matrix = inner.matrix.mul(fit);
            inner.view.width = box.width;
            inner.view.height = box.height;
        };
        if (root or !hidesOverflow(s, hasOverflow(e))) return self.children(inner, e, s);
        // The clip is the viewport, in the outer coordinates.
        var turned = inner;
        turned.matrix = ctx.matrix;
        var clip = ctx;
        clip.clip = ctx.clip.intersect(deviceRect(turned.matrix, x, y, w, h));
        if (clip.clip.isEmpty()) return;
        inner.clip = clip.clip;
        return self.children(inner, e, s);
    }

    fn hasOverflow(e: *const Element) bool {
        if (e.get("overflow") != null) return true;
        return if (e.get("style")) |t| std.mem.indexOf(u8, t, "overflow") != null else false;
    }

    fn use(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        const target = (try self.referenced(e, e.href() orelse return)) orelse return;
        // Showing one of its own ancestors would never end.
        var up: ?*Element = e;
        while (up) |u| : (up = u.parent) if (u == target) return;
        const v = ctx.view;
        var inner = ctx;
        inner.matrix = ctx.matrix.mul(.translate(v.resolve(s.geometry.of(e, "x"), .x) orelse 0, v.resolve(s.geometry.of(e, "y"), .y) orelse 0));
        inner.use_width = v.resolve(s.geometry.of(e, "width"), .x) orelse v.width;
        inner.use_height = v.resolve(s.geometry.of(e, "height"), .y) orelse v.height;
        if (target.tag() == .svg) {
            inner.use_width = v.resolve(s.geometry.of(e, "width"), .x) orelse v.resolve(target.get("width"), .x) orelse v.width;
            inner.use_height = v.resolve(s.geometry.of(e, "height"), .y) orelse v.resolve(target.get("height"), .y) orelse v.height;
        }
        inner.context_fill = s.get("fill");
        inner.context_stroke = s.get("stroke");
        try self.element(inner, target, s);
    }

    fn polygonsOf(self: *Renderer, outline: Outline, matrix: Matrix) Allocator.Error!raster.Polygons {
        const scale = @max(matrix.maxScale(), 1e-9);
        var lines = try stroke_.Polylines.init(self.gpa, outline, 0.1 / scale);
        defer lines.deinit();
        var polygons: raster.Polygons = .{};
        errdefer polygons.deinit(self.gpa);
        for (lines.lines.items) |line| {
            for (lines.points.items[line.start..line.end]) |p| try polygons.add(self.gpa, matrix.apply(p));
            try polygons.end(self.gpa);
        }
        return polygons;
    }

    fn fillPolygons(self: *Renderer, ctx: Ctx, polygons: raster.Polygons, rule: raster.Rule, paint: Paint, opacity: f64, crisp: bool) Allocator.Error!void {
        const mask = try raster.coverage(self.gpa, polygons, rule, ctx.clip.intersect(ctx.target.area));
        defer mask.deinit(self.gpa);
        const k = byte(opacity);
        if (k == 0) return;
        var y = mask.area.y0;
        while (y < mask.area.y1) : (y += 1) {
            const row = ctx.target.row(y, mask.area.x0, mask.area.x1);
            for (row, mask.row(y), 0..) |*d, m, i| {
                var cover: u32 = m;
                if (crisp) cover = if (m >= 128) 255 else 0;
                if (cover == 0) continue;
                const src = paint.at(mask.area.x0 + @as(i32, @intCast(i)), y);
                d.* = surface.over(d.*, surface.scale(src, @intCast(surface.mul255(cover, k))));
            }
        }
    }

    /// The paint a `fill` or `stroke` value asks for; null for none.
    fn resolvePaint(self: *Renderer, ctx: Ctx, from: *const Element, value: []const u8, s: *const Style, box: Box, scratch: Allocator) Error!?Paint {
        var v = std.mem.trim(u8, value, " \t\r\n");
        if (std.mem.eql(u8, v, "context-fill")) v = ctx.context_fill;
        if (std.mem.eql(u8, v, "context-stroke")) v = ctx.context_stroke;
        if (parseUrl(v)) |u| {
            if (try self.referenced(from, u.href)) |server| {
                switch (server.tag() orelse .g) {
                    // A server that cannot paint (no area to measure in, no tile) gives way to the fallback.
                    .linearGradient, .radialGradient => if (try self.gradient(ctx, server, box)) |p| return p,
                    // A pattern filled with a pattern, four deep, is as far as it goes: each level is a picture.
                    .pattern => if (ctx.patterns < 4) {
                        if (try self.pattern(ctx, server, box, scratch)) |p| return p;
                    },
                    else => {},
                }
            }
            v = u.fallback;
        }
        if (v.len == 0 or std.mem.eql(u8, v, "none")) return null;
        const color = if (std.ascii.eqlIgnoreCase(v, "currentColor")) currentColor(s) else Color.parse(v) orelse return null;
        return .{ .solid = paint_.premultiply(color) };
    }

    fn currentColor(s: *const Style) Color {
        return Color.parse(s.get("color")) orelse .{ .r = 0, .g = 0, .b = 0 };
    }

    /// The elements a gradient or pattern takes what it lacks from, itself first.
    const Chain = struct {
        items: [16]*Element = undefined,
        len: usize = 0,

        fn attr(self: Chain, name: []const u8) ?[]const u8 {
            for (self.items[0..self.len]) |e| if (e.get(name)) |v| return v;
            return null;
        }
    };

    fn chainOf(self: *Renderer, first: *Element) Allocator.Error!Chain {
        var chain: Chain = .{};
        var at: ?*Element = first;
        while (at) |e| {
            if (chain.len == chain.items.len) break;
            for (chain.items[0..chain.len]) |seen| {
                if (seen == e) return chain;
            }
            chain.items[chain.len] = e;
            chain.len += 1;
            at = if (e.href()) |h| try self.referenced(e, h) else null;
            if (at) |n| {
                const t = n.tag() orelse break;
                const gradient_ = first.tag() == .linearGradient or first.tag() == .radialGradient;
                if (gradient_ and t != .linearGradient and t != .radialGradient) break;
                if (!gradient_ and t != first.tag().?) break;
            }
        }
        return chain;
    }

    /// The matrix from a paint server's units to user space, and the lengths' viewport; null when the box has no
    /// area to measure in.
    fn units(chain_value: ?[]const u8, default_box: bool, box: Box, view: Viewport) ?struct { matrix: Matrix, view: Viewport } {
        const of_box = if (chain_value) |v| std.mem.eql(u8, v, "objectBoundingBox") else default_box;
        if (!of_box) return .{ .matrix = .identity, .view = view };
        if (box.isEmpty() or !(box.width() > 0 and box.height() > 0)) return null;
        var unit_view = view;
        unit_view.width = 1;
        unit_view.height = 1;
        return .{ .matrix = .{ .a = box.width(), .d = box.height(), .e = box.x0, .f = box.y0 }, .view = unit_view };
    }

    fn stopsOf(self: *Renderer, chain: Chain) Allocator.Error![]const paint_.Stop {
        var out: std.ArrayList(paint_.Stop) = .empty;
        for (chain.items[0..chain.len]) |g| {
            var it = g.childElements();
            var last: f64 = 0;
            while (it.next()) |stop| {
                if (stop.tag() != .stop) continue;
                const s = try self.styleOf(stop);
                const offset = @max(last, unit(stop.get("offset") orelse "0", 0));
                last = offset;
                const text = s.get("stop-color");
                var color = if (std.ascii.eqlIgnoreCase(text, "currentColor")) currentColor(s) else Color.parse(text) orelse Color{ .r = 0, .g = 0, .b = 0 };
                color.a = byte(@as(f64, @floatFromInt(color.a)) / 255 * unit(s.get("stop-opacity"), 1));
                try out.append(self.arena, .{ .offset = offset, .color = color });
            }
            if (out.items.len > 0) break;
        }
        return out.items;
    }

    fn gradient(self: *Renderer, ctx: Ctx, e: *Element, box: Box) Error!?Paint {
        const chain = try self.chainOf(e);
        const stops = try self.stopsOf(chain);
        // No stops paint nothing, fallback or not.
        if (stops.len == 0) return .{ .solid = .{ 0, 0, 0, 0 } };
        const last: Paint = .{ .solid = paint_.premultiply(stops[stops.len - 1].color) };
        if (stops.len == 1) return last;
        const u = units(chain.attr("gradientUnits"), true, box, ctx.view) orelse return null;
        var matrix = ctx.matrix.mul(u.matrix);
        if (chain.attr("gradientTransform")) |t| matrix = matrix.mul(Matrix.parse(t) orelse .identity);
        const inverse = matrix.invert() orelse return last;
        const num = struct {
            fn f(c: Chain, v: Viewport, name: []const u8, axis: Viewport.Axis, default: []const u8) f64 {
                return v.resolve(c.attr(name), axis) orelse v.resolve(default, axis).?;
            }
        }.f;
        const spread_text = chain.attr("spreadMethod") orelse "pad";
        var g: paint_.Gradient = .{
            .inverse = inverse,
            .stops = stops,
            .spread = std.meta.stringToEnum(paint_.Spread, spread_text) orelse .pad,
            .kind = undefined,
        };
        if (e.tag() == .linearGradient) {
            g.kind = .{ .linear = .{
                .from = .{ .x = num(chain, u.view, "x1", .x, "0%"), .y = num(chain, u.view, "y1", .y, "0%") },
                .to = .{ .x = num(chain, u.view, "x2", .x, "100%"), .y = num(chain, u.view, "y2", .y, "0%") },
            } };
            if (g.kind.linear.from.x == g.kind.linear.to.x and g.kind.linear.from.y == g.kind.linear.to.y) return last;
        } else {
            const center: Point = .{ .x = num(chain, u.view, "cx", .x, "50%"), .y = num(chain, u.view, "cy", .y, "50%") };
            const radius = num(chain, u.view, "r", .other, "50%");
            if (!(radius > 0)) return last;
            g.kind = .{ .radial = .{
                .center = center,
                .radius = radius,
                .focus = .{ .x = u.view.resolve(chain.attr("fx"), .x) orelse center.x, .y = u.view.resolve(chain.attr("fy"), .y) orelse center.y },
                .focus_radius = @max(0, u.view.resolve(chain.attr("fr"), .other) orelse 0),
            } };
        }
        return .{ .gradient = g };
    }

    fn pattern(self: *Renderer, ctx: Ctx, e: *Element, box: Box, scratch: Allocator) Error!?Paint {
        const chain = try self.chainOf(e);
        const u = units(chain.attr("patternUnits"), true, box, ctx.view) orelse return null;
        const x = u.view.resolve(chain.attr("x"), .x) orelse 0;
        const y = u.view.resolve(chain.attr("y"), .y) orelse 0;
        const w = u.view.resolve(chain.attr("width"), .x) orelse 0;
        const h = u.view.resolve(chain.attr("height"), .y) orelse 0;
        // The tile in user space.
        const tile_origin = u.matrix.apply(.{ .x = x, .y = y });
        const tile_w = w * u.matrix.a;
        const tile_h = h * u.matrix.d;
        if (!(tile_w > 0 and tile_h > 0)) return null;
        var to_user: Matrix = .translate(tile_origin.x, tile_origin.y);
        if (chain.attr("patternTransform")) |t| {
            const given: Matrix = Matrix.parse(t) orelse .identity;
            to_user = given.mul(to_user);
        }
        const to_device = ctx.matrix.mul(to_user);
        // Draw one tile at about the size it will be seen.
        const sx = @sqrt(to_device.a * to_device.a + to_device.b * to_device.b);
        const sy = @sqrt(to_device.c * to_device.c + to_device.d * to_device.d);
        const limit = 2048;
        const pw: i32 = @intFromFloat(std.math.clamp(@ceil(tile_w * sx), 1, limit));
        const ph: i32 = @intFromFloat(std.math.clamp(@ceil(tile_h * sy), 1, limit));
        if (!std.math.isFinite(tile_w * sx) or !std.math.isFinite(tile_h * sy)) return null;

        const holder: *Element = for (chain.items[0..chain.len]) |c| {
            var it = c.childElements();
            if (it.next() != null) break c;
        } else return null;
        const tile = try Surface.init(scratch, .{ .x0 = 0, .y0 = 0, .x1 = pw, .y1 = ph });
        const scale_x = @as(f64, @floatFromInt(pw)) / tile_w;
        const scale_y = @as(f64, @floatFromInt(ph)) / tile_h;
        var inner: Ctx = .{ .target = tile, .matrix = .scaling(scale_x, scale_y), .view = ctx.view, .clip = tile.area, .depth = ctx.depth + 1, .patterns = ctx.patterns + 1 };
        if (chain.attr("viewBox")) |t| {
            const vb = ViewBox.parse(t) orelse return null;
            const fit = geometry.viewBoxTransform(vb, .parse(chain.attr("preserveAspectRatio")), 0, 0, tile_w, tile_h) orelse return null;
            inner.matrix = inner.matrix.mul(fit);
        } else if (chain.attr("patternContentUnits")) |units_text| {
            if (std.mem.eql(u8, units_text, "objectBoundingBox")) {
                if (box.isEmpty()) return null;
                inner.matrix = inner.matrix.mul(.scaling(box.width(), box.height()));
            }
        }
        if (inner.depth >= max_depth) return null;
        try self.children(inner, holder, try self.styleOf(holder));
        const inverse = to_device.invert() orelse return null;
        return .{ .picture = .{
            .inverse = Matrix.scaling(scale_x, scale_y).mul(inverse),
            .pixels = tile.pixels,
            .width = @intCast(pw),
            .height = @intCast(ph),
            .repeat = true,
        } };
    }

    fn styleChild(context: *anyopaque, e: *const Element, parent: *const Style) Allocator.Error!*const Style {
        const self: *Renderer = @ptrCast(@alignCast(context));
        const s = try self.arena.create(Style);
        s.* = try self.compute(e, parent);
        return s;
    }

    fn findElement(context: *anyopaque, from: *const Element, href: []const u8) Allocator.Error!?*Element {
        const self: *Renderer = @ptrCast(@alignCast(context));
        return self.referenced(from, href);
    }

    fn findSvgFont(context: *anyopaque, family: []const u8) Allocator.Error!?*const SvgFont {
        const self: *Renderer = @ptrCast(@alignCast(context));
        if (self.svg_fonts == null) try self.gatherFonts();
        for (self.svg_fonts.?.items) |f| if (std.ascii.eqlIgnoreCase(f.family, family)) return f;
        return null;
    }

    fn keepFont(self: *Renderer, element_: *const Element, family: ?[]const u8) Allocator.Error!void {
        const found = (try SvgFont.parse(self.arena, element_)) orelse return;
        const kept = try self.arena.create(SvgFont);
        kept.* = found;
        if (family) |f| kept.family = try self.arena.dupe(u8, std.mem.trim(u8, f, " \t\r\n\"'"));
        try self.svg_fonts.?.append(self.arena, kept);
    }

    /// `<font>` elements of the document, and those a `<font-face>` points at, here or in a file the resolver gives.
    fn gatherFonts(self: *Renderer) Allocator.Error!void {
        self.svg_fonts = .empty;
        var walker = self.root.walk(self.arena);
        while (try walker.next()) |e| {
            switch (e.tag() orelse continue) {
                .font => try self.keepFont(e, null),
                .@"font-face" => {
                    const src = e.childNamed("font-face-src") orelse continue;
                    const uri = src.childNamed("font-face-uri") orelse continue;
                    const href = uri.href() orelse continue;
                    const family = e.get("font-family") orelse continue;
                    const target = (try self.referenced(uri, href)) orelse continue;
                    if (target.tag() == .font) try self.keepFont(target, family);
                },
                else => {},
            }
        }
    }

    /// How many font files one drawing may read.
    const max_web_fonts = 64;

    /// The faces `@font-face` gives `family`: of those nearest in slant and weight, all, so that a family split by
    /// ranges of characters is whole.
    fn findWebFonts(context: *anyopaque, family: []const u8, weight: u16, italic: bool, out: *std.ArrayList(*const Font)) Allocator.Error!void {
        const self: *Renderer = @ptrCast(@alignCast(context));
        var best: u32 = std.math.maxInt(u32);
        for ([_]bool{ false, true }) |take| {
            for (self.sources.items) |source| for (source.cascade.sheet.font_faces.items) |rule| {
                var name: []const u8 = "";
                var src: []const u8 = "";
                var w: u16 = 400;
                var slanted = false;
                for (rule) |d| {
                    if (std.mem.eql(u8, d.name, "font-family")) {
                        name = std.mem.trim(u8, d.value, " \t\r\n\"'");
                    } else if (std.mem.eql(u8, d.name, "src")) {
                        src = d.value;
                    } else if (std.mem.eql(u8, d.name, "font-weight")) {
                        var words = std.mem.tokenizeScalar(u8, d.value, ' ');
                        const low = words.next() orelse continue;
                        w = if (std.mem.eql(u8, low, "bold")) 700 else std.fmt.parseInt(u16, low, 10) catch 400;
                        // A range covers what lies in it.
                        if (words.next()) |high| w = std.math.clamp(weight, w, @max(w, std.fmt.parseInt(u16, high, 10) catch w));
                    } else if (std.mem.eql(u8, d.name, "font-style")) {
                        slanted = !std.mem.eql(u8, d.value, "normal");
                    }
                }
                if (!std.ascii.eqlIgnoreCase(name, family)) continue;
                const far = @abs(@as(i32, w) - weight) + @as(u32, if (slanted != italic) 10_000 else 0);
                if (!take) {
                    best = @min(best, far);
                } else if (far == best and out.items.len < 16) {
                    if (try self.webFont(source, src)) |font| try out.append(self.arena, font);
                }
            };
        }
    }

    /// The first of a `src` list that can be had.
    fn webFont(self: *Renderer, source: *const Source, src: []const u8) Allocator.Error!?*const Font {
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, src, at, '(')) |open| {
            // A `data:` URI may hold brackets only when quoted.
            var close = open + 1;
            var quote: u8 = 0;
            while (close < src.len) : (close += 1) {
                const c = src[close];
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '"' or c == '\'') quote = c else if (c == ')') break;
            }
            if (close == src.len) return null;
            const word = std.mem.trim(u8, src[at..open], " \t\r\n,");
            const argument = std.mem.trim(u8, src[open + 1 .. close], " \t\r\n\"'");
            at = close + 1;
            const local = std.ascii.endsWithIgnoreCase(word, "local");
            if (!local and !std.ascii.endsWithIgnoreCase(word, "url")) continue;
            if (local) {
                const set = self.options.fonts orelse continue;
                const i = set.inFamily(argument, 400, false) orelse continue;
                return (try set.load(i)) orelse continue;
            }
            const entry = try self.web_fonts.getOrPut(self.arena, argument);
            if (!entry.found_existing) {
                entry.value_ptr.* = null;
                if (self.web_fonts.count() <= max_web_fonts) entry.value_ptr.* = try self.readFont(source, argument);
            }
            if (entry.value_ptr.*) |font| return font;
        }
        return null;
    }

    fn readFont(self: *Renderer, source: *const Source, href: []const u8) Allocator.Error!?*const Font {
        var data: []const u8 = undefined;
        if (std.ascii.startsWithIgnoreCase(href, "data:")) {
            data = (try decodeDataUri(self.arena, href)) orelse return null;
        } else {
            const resolver = self.options.resolver orelse return null;
            const name = try self.relative(source.document.root, href);
            const bytes = (try resolver.fetch(resolver.context, self.gpa, name)) orelse return null;
            defer self.gpa.free(bytes);
            data = try self.arena.dupe(u8, bytes);
        }
        if (std.mem.startsWith(u8, data, "wOFF")) data = (try woff.unpack(self.arena, data)) orelse return null;
        const font = try self.arena.create(Font);
        font.* = Font.parse(data, 0) catch return null;
        return font;
    }

    fn layoutText(self: *Renderer, e: *Element, s: *const Style, view: Viewport) Error!?text_.Layout {
        return try text_.layout(self.arena, self.gpa, self.options.fonts, .{ .context = self, .compute = styleChild, .find = findElement, .svg_font = findSvgFont, .web_fonts = findWebFonts }, e, s, view);
    }

    fn drawText(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        var laid = (try self.layoutText(e, s, ctx.view)) orelse return;
        defer laid.deinit();
        for (laid.spans) |span| try self.paintOutline(ctx, span.element, span.style, span.outline, laid.box);
    }

    fn shape(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        var outline = (try geometry.shape(self.gpa, e, &s.geometry, ctx.view)) orelse return;
        defer outline.deinit();
        try self.paintOutline(ctx, e, s, outline, outline.bounds());
    }

    fn paintOutline(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style, outline: Outline, box: Box) Error!void {
        if (outline.verbs.items.len == 0) return;
        const visible = std.mem.eql(u8, s.get("visibility"), "visible");
        const markable = switch (e.tag() orelse .g) {
            .path, .line, .polyline, .polygon => true,
            else => false,
        };
        // `paint-order` names what comes first; the rest follow in the usual order.
        var order: [3]u8 = undefined;
        var n: usize = 0;
        var words = std.mem.tokenizeAny(u8, s.get("paint-order"), " \t\r\n");
        while (words.next()) |w| {
            const code: u8 = if (std.mem.eql(u8, w, "fill")) 'f' else if (std.mem.eql(u8, w, "stroke")) 's' else if (std.mem.eql(u8, w, "markers")) 'm' else continue;
            if (std.mem.indexOfScalar(u8, order[0..n], code) == null) {
                order[n] = code;
                n += 1;
            }
        }
        for ("fsm") |code| if (std.mem.indexOfScalar(u8, order[0..n], code) == null) {
            order[n] = code;
            n += 1;
        };
        const crisp = std.mem.eql(u8, s.get("shape-rendering"), "crispEdges");
        for (order) |code| switch (code) {
            'f' => if (visible) {
                var scratch: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch.deinit();
                const paint = (try self.resolvePaint(ctx, e, s.get("fill"), s, box, scratch.allocator())) orelse continue;
                var polygons = try self.polygonsOf(outline, ctx.matrix);
                defer polygons.deinit(self.gpa);
                const rule: raster.Rule = if (std.mem.eql(u8, s.get("fill-rule"), "evenodd")) .evenodd else .nonzero;
                try self.fillPolygons(ctx, polygons, rule, paint, unit(s.get("fill-opacity"), 1), crisp);
            },
            's' => if (visible) {
                var scratch: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch.deinit();
                const paint = (try self.resolvePaint(ctx, e, s.get("stroke"), s, box, scratch.allocator())) orelse continue;
                var polygons = try self.strokePolygons(ctx, e, s, outline);
                defer polygons.deinit(self.gpa);
                try self.fillPolygons(ctx, polygons, .nonzero, paint, unit(s.get("stroke-opacity"), 1), crisp);
            },
            else => if (markable) try self.markers(ctx, e, s, outline),
        };
    }

    fn strokePolygons(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style, outline: Outline) Error!raster.Polygons {
        var polygons: raster.Polygons = .{};
        errdefer polygons.deinit(self.gpa);
        const width = ctx.view.resolve(s.get("stroke-width"), .other) orelse 1;
        if (!(width > 0)) return polygons;
        // `pathLength` says how long the author took the path to be; dashes are measured by that.
        var dash_scale: f64 = 1;
        if (e.get("pathLength")) |t| if (scan.number(t)) |stated| if (stated > 0) {
            dash_scale = outline.length(0.05) / stated;
        };
        var dashes: std.ArrayList(f64) = .empty;
        const list = s.get("stroke-dasharray");
        if (!std.mem.eql(u8, list, "none")) {
            var it = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            var total: f64 = 0;
            while (it.next()) |t| {
                const v = ctx.view.resolve(t, .other) orelse -1;
                if (v < 0 or dashes.items.len == 64) {
                    dashes.clearRetainingCapacity();
                    total = 0;
                    break;
                }
                try dashes.append(self.arena, v * dash_scale);
                total += v;
            }
            if (!(total > 0)) dashes.clearRetainingCapacity();
        }
        var style: stroke_.Style = .{
            .width = width,
            .cap = std.meta.stringToEnum(stroke_.Cap, s.get("stroke-linecap")) orelse .butt,
            .join = if (std.mem.eql(u8, s.get("stroke-linejoin"), "miter-clip")) .miter_clip else std.meta.stringToEnum(stroke_.Join, s.get("stroke-linejoin")) orelse .miter,
            .miter_limit = @max(1, scan.number(s.get("stroke-miterlimit")) orelse 4),
            .dashes = dashes.items,
            .dash_offset = (ctx.view.resolve(s.get("stroke-dashoffset"), .other) orelse 0) * dash_scale,
        };
        if (std.mem.eql(u8, s.get("vector-effect"), "non-scaling-stroke")) {
            // Move the shape to the canvas first, so the pen is not stretched with it.
            var moved: Outline = .init(self.gpa);
            defer moved.deinit();
            try moved.verbs.appendSlice(self.gpa, outline.verbs.items);
            try moved.points.appendSlice(self.gpa, outline.points.items);
            moved.transformBy(ctx.matrix);
            style.width = width * self.options.scale;
            try stroke_.stroke(self.gpa, &polygons, moved, .identity, style);
        } else try stroke_.stroke(self.gpa, &polygons, outline, ctx.matrix, style);
        return polygons;
    }

    fn markers(self: *Renderer, ctx: Ctx, e: *const Element, s: *const Style, outline: Outline) Error!void {
        const start = try self.viaUrl(e, s.get("marker-start"), .marker);
        const mid = try self.viaUrl(e, s.get("marker-mid"), .marker);
        const end = try self.viaUrl(e, s.get("marker-end"), .marker);
        if (start == null and mid == null and end == null) return;
        const vertices = try outline.vertices(self.arena);
        const stroke_width = ctx.view.resolve(s.get("stroke-width"), .other) orelse 1;
        for (vertices, 0..) |vertex, i| {
            // The first and last vertex of the whole path, which a single point is both of.
            var list: [2]?*Element = .{ null, null };
            if (i == 0) list[0] = start;
            if (i == vertices.len - 1) list[1] = end;
            if (i != 0 and i != vertices.len - 1) list[0] = mid;
            for (list, 0..) |found, which| {
                const m = found orelse continue;
                const is_start = i == 0 and which == 0;
                try self.marker(ctx, s, m, vertex, stroke_width, is_start);
            }
        }
    }

    fn marker(self: *Renderer, ctx: Ctx, s: *const Style, m: *Element, vertex: path.Vertex, stroke_width: f64, is_start: bool) Error!void {
        if (ctx.depth + 1 >= max_depth or self.budget == 0) return;
        const v = ctx.view;
        const w = v.resolve(m.get("markerWidth"), .x) orelse 3;
        const h = v.resolve(m.get("markerHeight"), .y) orelse 3;
        if (!(w > 0 and h > 0)) return;
        var angle: f64 = 0;
        const orient = m.get("orient") orelse "0";
        if (std.mem.eql(u8, orient, "auto") or std.mem.eql(u8, orient, "auto-start-reverse")) {
            const in = direction(vertex.in);
            const out = direction(vertex.out);
            // Halfway between the way in and the way out.
            var sum = if (in != null and out != null) in.?.add(out.?) else in orelse out orelse Point{ .x = 1, .y = 0 };
            if (sum.length() < 1e-9) sum = .{ .x = -in.?.y, .y = in.?.x };
            angle = std.math.atan2(sum.y, sum.x);
            if (is_start and orient.len > 4) angle += std.math.pi;
        } else angle = @import("../value/length.zig").angle(orient) orelse 0;

        var matrix = ctx.matrix.mul(.translate(vertex.at.x, vertex.at.y)).mul(.rotation(angle));
        const units_text = m.get("markerUnits") orelse "strokeWidth";
        if (!std.mem.eql(u8, units_text, "userSpaceOnUse")) matrix = matrix.mul(.scaling(stroke_width, stroke_width));
        var fit: Matrix = .identity;
        var view = v;
        view.width = w;
        view.height = h;
        if (m.get("viewBox")) |t| if (ViewBox.parse(t)) |box| {
            fit = geometry.viewBoxTransform(box, .parse(m.get("preserveAspectRatio")), 0, 0, w, h) orelse return;
            view.width = box.width;
            view.height = box.height;
        };
        const ref = fit.apply(.{ .x = refPart(m.get("refX"), view, .x), .y = refPart(m.get("refY"), view, .y) });
        matrix = matrix.mul(.translate(-ref.x, -ref.y));

        const ms = try self.styleOf(m);
        var inner: Ctx = .{ .target = ctx.target, .matrix = matrix.mul(fit), .view = view, .clip = ctx.clip, .depth = ctx.depth + 1, .context_fill = s.get("fill"), .context_stroke = s.get("stroke") };
        inner.view.font_size = ms.font_size;
        if (!hidesOverflow(ms, hasOverflow(m))) return self.children(inner, m, ms);
        // Clip to the marker's rectangle, which may be turned.
        const box = deviceRect(matrix, 0, 0, w, h);
        const area = ctx.clip.intersect(.{ .x0 = box.x0 - 1, .y0 = box.y0 - 1, .x1 = box.x1 + 1, .y1 = box.y1 + 1 });
        if (area.isEmpty()) return;
        const layer = try Surface.init(self.gpa, area);
        defer layer.deinit(self.gpa);
        inner.target = layer;
        inner.clip = area;
        try self.children(inner, m, ms);
        var rectangle = try rectOutline(self.gpa, 0, 0, w, h);
        defer rectangle.deinit();
        var polygons = try self.polygonsOf(rectangle, matrix);
        defer polygons.deinit(self.gpa);
        const mask = try raster.coverage(self.gpa, polygons, .nonzero, area);
        defer mask.deinit(self.gpa);
        multiply(layer, mask);
        ctx.target.composite(layer, 255, .normal);
    }

    fn refPart(text: ?[]const u8, view: Viewport, axis: Viewport.Axis) f64 {
        return originPart(text orelse "0", view, axis);
    }

    fn direction(p: Point) ?Point {
        const l = p.length();
        return if (l > 1e-12) p.scale(1 / l) else null;
    }

    /// The box of what an element draws, in the coordinates `matrix` takes it to.
    fn bounds(self: *Renderer, e: *Element, view: Viewport, matrix: Matrix, depth: u8) Error!Box {
        var box: Box = .none;
        const tag = tagOf(e) orelse return box;
        if (depth >= max_depth or self.budget == 0) return box;
        self.budget -= 1;
        switch (tag) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => {
                var outline = (try geometry.shape(self.gpa, e, &(try self.styleOf(e)).geometry, view)) orelse return box;
                defer outline.deinit();
                outline.transformBy(matrix);
                return outline.bounds();
            },
            .image => {
                const g = &(try self.styleOf(e)).geometry;
                const x = view.resolve(g.of(e, "x"), .x) orelse 0;
                const y = view.resolve(g.of(e, "y"), .y) orelse 0;
                const w = view.resolve(g.of(e, "width"), .x) orelse 0;
                const h = view.resolve(g.of(e, "height"), .y) orelse 0;
                if (w > 0 and h > 0) for ([_]Point{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } }) |p| box.add(matrix.apply(p));
            },
            .use => {
                const target = (try self.referenced(e, e.href() orelse return box)) orelse return box;
                var up: ?*Element = e;
                while (up) |u| : (up = u.parent) if (u == target) return box;
                const inner = matrix.mul(.translate(view.attr(e, "x", .x, 0), view.attr(e, "y", .y, 0)));
                return self.bounds(target, view, inner.mul(geometry.elementTransform(target, "transform")), depth + 1);
            },
            .text => {
                var laid = (try self.layoutText(e, try self.styleOf(e), view)) orelse return box;
                defer laid.deinit();
                if (!laid.box.isEmpty()) for ([_]Point{ .{ .x = laid.box.x0, .y = laid.box.y0 }, .{ .x = laid.box.x1, .y = laid.box.y0 }, .{ .x = laid.box.x1, .y = laid.box.y1 }, .{ .x = laid.box.x0, .y = laid.box.y1 } }) |p| box.add(matrix.apply(p));
            },
            .g, .a, .svg, .symbol, .@"switch", .clipPath => {
                var it = e.childElements();
                while (it.next()) |child| {
                    if (!self.passes(child)) continue;
                    box.merge(try self.bounds(child, view, matrix.mul(geometry.elementTransform(child, "transform")), depth + 1));
                    if (tag == .@"switch") break;
                }
            },
            else => {},
        }
        return box;
    }

    /// Cuts `layer` to a basic shape laid in a box of `of`. A shape in error cuts nothing.
    fn applyShape(self: *Renderer, ctx: Ctx, clip: basic_shape.Split, of: *Element, s: *const Style, layer: Surface) Error!void {
        var box: Box = .{ .x0 = 0, .y0 = 0, .x1 = ctx.view.width, .y1 = ctx.view.height };
        if (clip.reference != .view) {
            box = try self.bounds(of, ctx.view, .identity, ctx.depth);
            if (box.isEmpty()) return @memset(layer.pixels, .{ 0, 0, 0, 0 });
            if (clip.reference == .stroke and !std.mem.eql(u8, s.get("stroke"), "none")) {
                const half = @max(0, ctx.view.resolve(s.get("stroke-width"), .other) orelse 1) / 2;
                box = .{ .x0 = box.x0 - half, .y0 = box.y0 - half, .x1 = box.x1 + half, .y1 = box.y1 + half };
            }
        }
        var outline: Outline = .init(self.gpa);
        defer outline.deinit();
        const rule = (try basic_shape.outline(self.gpa, clip.shape, box, ctx.view, &outline)) orelse return;
        var polygons = try self.polygonsOf(outline, ctx.matrix);
        defer polygons.deinit(self.gpa);
        const mask = try raster.coverage(self.gpa, polygons, rule, layer.area);
        defer mask.deinit(self.gpa);
        multiply(layer, mask);
    }

    /// Cuts `layer` to the shape of a `clipPath` applied to `of`.
    fn applyClip(self: *Renderer, ctx: Ctx, clip: *Element, of: *Element, layer: Surface) Error!void {
        if (ctx.depth >= max_depth) return;
        var matrix = ctx.matrix.mul(geometry.elementTransform(clip, "transform"));
        if (clip.get("clipPathUnits")) |u| if (std.mem.eql(u8, u, "objectBoundingBox")) {
            const box = try self.bounds(of, ctx.view, .identity, ctx.depth);
            if (box.isEmpty() or !(box.width() > 0 and box.height() > 0)) return @memset(layer.pixels, .{ 0, 0, 0, 0 });
            matrix = matrix.mul(.{ .a = box.width(), .d = box.height(), .e = box.x0, .f = box.y0 });
        };
        const clip_style = try self.styleOf(clip);
        const stencil = try Surface.init(self.gpa, layer.area);
        defer stencil.deinit(self.gpa);
        var inner = ctx;
        inner.target = stencil;
        inner.matrix = matrix;
        inner.clip = layer.area;
        inner.depth += 1;
        var it = clip.childElements();
        while (it.next()) |child| try self.clipChild(inner, child, clip_style, false);
        // A clip path may itself be clipped.
        if (try self.viaUrl(clip, clip_style.get("clip-path"), .clipPath)) |next| if (next != clip) {
            var outer = ctx;
            outer.depth += 1;
            try self.applyClip(outer, next, of, stencil);
        };
        for (layer.pixels, stencil.pixels) |*p, m| p.* = surface.scale(p.*, m[3]);
    }

    fn clipChild(self: *Renderer, ctx: Ctx, e: *Element, parent: *const Style, used: bool) Error!void {
        const tag = e.tag() orelse return;
        if (self.budget == 0 or !self.passes(e)) return;
        self.budget -= 1;
        const s = try self.arena.create(Style);
        s.* = try self.compute(e, parent);
        if (std.mem.eql(u8, s.get("display"), "none")) return;
        var inner = ctx;
        inner.view.font_size = s.font_size;
        inner.matrix = ctx.matrix.mul(localTransform(e, s, ctx.view));
        const own = try self.viaUrl(e, s.get("clip-path"), .clipPath);
        var target = ctx.target;
        var layer: ?Surface = null;
        defer if (layer) |l| l.deinit(self.gpa);
        if (own != null) {
            layer = try Surface.init(self.gpa, ctx.target.area);
            target = layer.?;
            inner.target = target;
        }
        switch (tag) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => if (std.mem.eql(u8, s.get("visibility"), "visible")) {
                var outline = (try geometry.shape(self.gpa, e, &s.geometry, inner.view)) orelse return;
                defer outline.deinit();
                var polygons = try self.polygonsOf(outline, inner.matrix);
                defer polygons.deinit(self.gpa);
                const rule: raster.Rule = if (std.mem.eql(u8, s.get("clip-rule"), "evenodd")) .evenodd else .nonzero;
                try self.fillPolygons(inner, polygons, rule, .{ .solid = .{ 255, 255, 255, 255 } }, 1, false);
            },
            .text => {
                var laid = (try self.layoutText(e, s, inner.view)) orelse return;
                defer laid.deinit();
                for (laid.spans) |span| {
                    var polygons = try self.polygonsOf(span.outline, inner.matrix);
                    defer polygons.deinit(self.gpa);
                    try self.fillPolygons(inner, polygons, .nonzero, .{ .solid = .{ 255, 255, 255, 255 } }, 1, false);
                }
            },
            .use => if (!used) {
                const referenced_ = (try self.referenced(e, e.href() orelse return)) orelse return;
                inner.matrix = inner.matrix.mul(.translate(inner.view.attr(e, "x", .x, 0), inner.view.attr(e, "y", .y, 0)));
                try self.clipChild(inner, referenced_, s, true);
            },
            else => {},
        }
        if (own) |c| {
            var at = ctx;
            at.depth += 1;
            try self.applyClip(at, c, e, target);
            ctx.target.composite(target, 255, .normal);
        }
    }

    fn applyMask(self: *Renderer, ctx: Ctx, mask: *Element, of: *Element, layer: Surface) Error!void {
        if (ctx.depth >= max_depth) return;
        const box = try self.bounds(of, ctx.view, .identity, ctx.depth);
        const u = units(mask.get("maskUnits"), true, box, ctx.view) orelse return @memset(layer.pixels, .{ 0, 0, 0, 0 });
        const x = u.view.resolve(mask.get("x") orelse "-10%", .x) orelse 0;
        const y = u.view.resolve(mask.get("y") orelse "-10%", .y) orelse 0;
        const w = u.view.resolve(mask.get("width") orelse "120%", .x) orelse 0;
        const h = u.view.resolve(mask.get("height") orelse "120%", .y) orelse 0;
        if (!(w > 0 and h > 0)) return @memset(layer.pixels, .{ 0, 0, 0, 0 });

        var matrix = ctx.matrix;
        if (mask.get("maskContentUnits")) |t| if (std.mem.eql(u8, t, "objectBoundingBox")) {
            if (box.isEmpty()) return @memset(layer.pixels, .{ 0, 0, 0, 0 });
            matrix = matrix.mul(.{ .a = box.width(), .d = box.height(), .e = box.x0, .f = box.y0 });
        };
        const picture = try Surface.init(self.gpa, layer.area);
        defer picture.deinit(self.gpa);
        const mask_style = try self.styleOf(mask);
        var inner = ctx;
        inner.target = picture;
        inner.matrix = matrix;
        inner.clip = layer.area;
        inner.depth += 1;
        try self.children(inner, mask, mask_style);
        if (try self.viaUrl(mask, mask_style.get("mask"), .mask)) |next| if (next != mask) try self.applyMask(inner, next, of, picture);

        var region = try rectOutline(self.gpa, x, y, w, h);
        defer region.deinit();
        var polygons = try self.polygonsOf(region, ctx.matrix.mul(u.matrix));
        defer polygons.deinit(self.gpa);
        const inside = try raster.coverage(self.gpa, polygons, .nonzero, layer.area);
        defer inside.deinit(self.gpa);
        const alpha = std.mem.eql(u8, mask_style.get("mask-type"), "alpha");
        var row = layer.area.y0;
        while (row < layer.area.y1) : (row += 1) {
            for (layer.row(row, layer.area.x0, layer.area.x1), picture.row(row, layer.area.x0, layer.area.x1), 0..) |*p, m, i| {
                // Luminance of the premultiplied colour, which is luminance times alpha.
                var value: u32 = if (alpha) m[3] else (@as(u32, m[0]) * 2126 + @as(u32, m[1]) * 7152 + @as(u32, m[2]) * 722 + 5000) / 10000;
                value = surface.mul255(value, inside.at(layer.area.x0 + @as(i32, @intCast(i)), row));
                p.* = surface.scale(p.*, @intCast(value));
            }
        }
    }

    fn image(self: *Renderer, ctx: Ctx, e: *Element, s: *const Style) Error!void {
        if (!std.mem.eql(u8, s.get("visibility"), "visible")) return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const href = std.mem.trim(u8, e.href() orelse return, " \t\r\n");
        const name = if (std.ascii.startsWithIgnoreCase(href, "data:")) href else try self.relative(e, href);
        const bytes: []const u8 = if (std.ascii.startsWithIgnoreCase(href, "data:"))
            (try decodeDataUri(arena, href)) orelse return
        else if (self.options.resolver) |r| blk: {
            const got = (try r.fetch(r.context, self.gpa, name)) orelse return;
            defer self.gpa.free(got);
            break :blk try arena.dupe(u8, got);
        } else return;

        const v = ctx.view;
        const x = v.resolve(s.geometry.of(e, "x"), .x) orelse 0;
        const y = v.resolve(s.geometry.of(e, "y"), .y) orelse 0;
        var w = v.resolve(s.geometry.of(e, "width"), .x);
        var h = v.resolve(s.geometry.of(e, "height"), .y);
        const ratio: AspectRatio = .parse(e.get("preserveAspectRatio"));

        const is_png = std.mem.startsWith(u8, bytes, "\x89PNG");
        const is_jpeg = std.mem.startsWith(u8, bytes, "\xff\xd8");
        if (!is_png and !is_jpeg) return self.svgImage(ctx, bytes, x, y, w, h, ratio);

        const picture = (if (is_png) png.decode(arena, bytes, self.options.max_pixels) else jpeg.decode(arena, bytes, self.options.max_pixels)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const pw: f64 = @floatFromInt(picture.width);
        const ph: f64 = @floatFromInt(picture.height);
        if (w == null and h == null) {
            w = pw;
            h = ph;
        }
        const width = w orelse h.? * pw / ph;
        const height = h orelse width * ph / pw;
        const fit = geometry.viewBoxTransform(.{ .x = 0, .y = 0, .width = pw, .height = ph }, ratio, x, y, width, height) orelse return;
        const inverse = ctx.matrix.mul(fit).invert() orelse return;

        const pixels = try arena.alloc(Pixel, picture.pixels.len / 4);
        for (pixels, 0..) |*p, i| {
            const c = picture.pixels[i * 4 ..][0..4];
            p.* = paint_.premultiply(.{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] });
        }
        const rendering = s.get("image-rendering");
        const paint: Paint = .{ .picture = .{
            .inverse = inverse,
            .pixels = pixels,
            .width = picture.width,
            .height = picture.height,
            .repeat = false,
            .smooth = !std.mem.eql(u8, rendering, "pixelated") and !std.mem.eql(u8, rendering, "crisp-edges"),
        } };
        // The part of the rectangle the picture covers.
        var area = try rectOutline(self.gpa, x, y, width, height);
        defer area.deinit();
        var placed = try rectOutline(self.gpa, 0, 0, pw, ph);
        defer placed.deinit();
        placed.transformBy(fit);
        const a = area.bounds();
        const b = placed.bounds();
        var seen = try rectOutline(self.gpa, @max(a.x0, b.x0), @max(a.y0, b.y0), @min(a.x1, b.x1) - @max(a.x0, b.x0), @min(a.y1, b.y1) - @max(a.y0, b.y0));
        defer seen.deinit();
        var polygons = try self.polygonsOf(seen, ctx.matrix);
        defer polygons.deinit(self.gpa);
        try self.fillPolygons(ctx, polygons, .nonzero, paint, 1, false);
    }

    /// An SVG picture inside a picture: a document of its own, drawn in a viewport here.
    fn svgImage(self: *Renderer, ctx: Ctx, bytes: []const u8, x: f64, y: f64, w: ?f64, h: ?f64, ratio: AspectRatio) Error!void {
        if (ctx.depth + 8 >= max_depth) return;
        const document = dom.Document.parse(self.gpa, bytes, .{}, null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer document.destroy();
        const root = document.root;
        if (root.tag() != .svg) return;
        const size = intrinsicSize(root, self.options);
        const width = w orelse size.width;
        const height = h orelse size.height;
        if (!(width > 0 and height > 0)) return;
        const box: ViewBox = (if (root.get("viewBox")) |t| ViewBox.parse(t) else null) orelse .{ .x = 0, .y = 0, .width = size.width, .height = size.height };
        const fit = geometry.viewBoxTransform(box, ratio, x, y, width, height) orelse return;

        var child: Renderer = .{
            .gpa = self.gpa,
            .arena = self.arena,
            .options = self.options,
            .budget = self.budget,
            .root = root,
        };
        defer child.deinit();
        // A picture's own pictures are only those it carries.
        child.options.resolver = null;
        _ = try child.addSource(document, "");
        var clip = ctx.clip.intersect(deviceRect(ctx.matrix, x, y, width, height));
        if (clip.isEmpty()) clip = .empty;
        const style = try child.styleOf(root);
        const inner: Ctx = .{ .target = ctx.target, .matrix = ctx.matrix.mul(fit), .view = .{ .width = box.width, .height = box.height }, .clip = clip, .depth = ctx.depth + 8 };
        try child.children(inner, root, style);
        self.budget = child.budget;
    }
};

fn rectOutline(gpa: Allocator, x: f64, y: f64, w: f64, h: f64) Allocator.Error!Outline {
    var o: Outline = .init(gpa);
    errdefer o.deinit();
    if (w > 0 and h > 0) {
        try o.moveTo(.{ .x = x, .y = y });
        try o.lineTo(.{ .x = x + w, .y = y });
        try o.lineTo(.{ .x = x + w, .y = y + h });
        try o.lineTo(.{ .x = x, .y = y + h });
        try o.close();
    }
    return o;
}

fn multiply(layer: Surface, mask: raster.Mask) void {
    var y = layer.area.y0;
    while (y < layer.area.y1) : (y += 1) {
        for (layer.row(y, layer.area.x0, layer.area.x1), 0..) |*p, i| p.* = surface.scale(p.*, mask.at(layer.area.x0 + @as(i32, @intCast(i)), y));
    }
}

fn byte(v: f64) u8 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
}

/// A number from 0 to 1, or a percentage.
fn unit(text: []const u8, default: f64) f64 {
    var t = std.mem.trim(u8, text, " \t\r\n");
    var percent = false;
    if (std.mem.endsWith(u8, t, "%")) {
        percent = true;
        t = t[0 .. t.len - 1];
    }
    const v = scan.number(t) orelse return default;
    return std.math.clamp(if (percent) v / 100 else v, 0, 1);
}

const Url = struct { href: []const u8, fallback: []const u8 };

/// `url(#a)`, `url("#a")`, with whatever follows as the fallback.
fn parseUrl(value: []const u8) ?Url {
    const t = std.mem.trim(u8, value, " \t\r\n");
    if (!std.ascii.startsWithIgnoreCase(t, "url(")) return null;
    const close = std.mem.indexOfScalar(u8, t, ')') orelse return null;
    var inside = std.mem.trim(u8, t[4..close], " \t\r\n");
    if (inside.len >= 2 and (inside[0] == '"' or inside[0] == '\'') and inside[inside.len - 1] == inside[0]) inside = inside[1 .. inside.len - 1];
    return .{ .href = inside, .fallback = std.mem.trim(u8, t[close + 1 ..], " \t\r\n") };
}

/// The bytes of a `data:` URI (RFC 2397).
fn decodeDataUri(arena: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    const comma = std.mem.indexOfScalar(u8, uri, ',') orelse return null;
    const head = uri["data:".len..comma];
    const body = uri[comma + 1 ..];
    // Percent escapes first; base64 data is often broken into lines as well.
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const base64 = std.mem.endsWith(u8, head, ";base64");
    while (i < body.len) : (i += 1) {
        var c = body[i];
        if (c == '%' and i + 2 < body.len) {
            if (std.fmt.parseInt(u8, body[i + 1 .. i + 3], 16)) |v| {
                c = v;
                i += 2;
            } else |_| {}
        }
        if (base64 and (std.ascii.isWhitespace(c) or c == '=')) continue;
        try text.append(arena, c);
    }
    if (!base64) return text.items;
    const decoder = std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(text.items) catch return null;
    const out = try arena.alloc(u8, size);
    decoder.decode(out, text.items) catch return null;
    return out;
}

test {
    _ = @import("render_test.zig");
    _ = filter_;
    _ = basic_shape;
    _ = @import("wrap.zig");
    _ = woff;
    _ = @import("../text/indic.zig");
    _ = @import("fuzz_test.zig");
}
