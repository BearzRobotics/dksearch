// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The EPUB package document (OPF): metadata, manifest, spine, guide.
//!
//! References:
//! - EPUB 3.3, W3C Recommendation, §5 "Package document" (§5.5 metadata,
//!   §5.6 manifest, §5.7 spine) and §3.3 "Resource locations" (relative
//!   references resolve against the package document).
//! - OPF 2.0.1 (IDPF), §2.1-2.6 (metadata, manifest, spine, guide).
//!
//! Parsing, not validation. The result keeps what the file says, including
//! things a validator would reject (a spine `idref` with no manifest item, a
//! repeated id), so a later validation pass and the reading system can decide:
//!
//! - an `Itemref` whose `idref` names no item has `item == null`;
//! - ids are not checked for uniqueness; `findItem` returns the first match;
//! - `<link>`, `<meta>` and Dublin Core elements keep every attribute;
//! - elements this parser does not interpret inside `metadata` are counted in
//!   `ignored_metadata_elements`, never silently dropped.
//!
//! `bindings` (EPUB 3.3 §E.1, deprecated) and `collection` (§5.7, the
//! role, id, title, links and nested collections) are read.
//!
//! Not parsed yet (see docs/standards.md): the
//! `prefix` vocabulary mechanism beyond keeping the raw attribute, and meta
//! refinement resolution (`refines` is kept as written).

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const zip = @import("../../zip.zig");

pub const opf_ns = "http://www.idpf.org/2007/opf";
pub const dc_ns = "http://purl.org/dc/elements/1.1/";

pub const Version = enum {
    /// EPUB 2.0.1: `version="2.0"`. Also any other number below 3: EPUB
    /// Reading Systems 3.3 requires attempting to process those, and some
    /// producers of old OEB-style packages wrote "1.0". `Package.version_text`
    /// keeps what was written so validation can still report it.
    epub2,
    /// EPUB 3.0 to 3.3: `version="3.0"` (3.1 drafts used "3.1").
    epub3,
};

pub const Direction = enum { default, ltr, rtl };

/// An attribute kept as written.
pub const Attr = struct {
    /// Namespace URI; empty for no namespace.
    uri: []const u8,
    /// The name as written, with prefix.
    name: []const u8,
    value: []const u8,
};

/// A `dc:*` element. `term` is the local name (`title`, `creator`, ...).
pub const DcElement = struct {
    term: []const u8,
    /// Text content with leading and trailing white space removed.
    value: []const u8,
    id: []const u8,
    lang: []const u8,
    /// All attributes, including `id`; EPUB 2 puts `opf:role`, `opf:file-as`,
    /// `opf:scheme` and `opf:event` here.
    attrs: []const Attr,
};

/// An `opf:meta` element. EPUB 3 uses `property`/`refines`/`scheme` and text
/// content; EPUB 2 uses `name` and `content`. Absent attributes are "".
pub const Meta = struct {
    property: []const u8,
    refines: []const u8,
    id: []const u8,
    scheme: []const u8,
    name: []const u8,
    content: []const u8,
    value: []const u8,
    attrs: []const Attr,
};

/// An `opf:link` element of the metadata (EPUB 3 §5.5.6).
pub const Link = struct {
    href: []const u8,
    rel: []const u8,
    media_type: []const u8,
    properties: []const u8,
    refines: []const u8,
    id: []const u8,
};

/// Values stated about the publication as a whole for one property of one
/// vocabulary; see `Package.statements`.
pub const Statements = struct {
    package: *const Package,
    vocabulary: []const u8,
    reference: []const u8,
    meta: usize = 0,
    link: usize = 0,

    pub fn next(s: *Statements) ?[]const u8 {
        const p = s.package;
        while (s.meta < p.metas.len) {
            const m = &p.metas[s.meta];
            s.meta += 1;
            if (m.refines.len != 0) continue;
            // EPUB 3 uses `property` and text; EPUB 2 `name` and `content`.
            const epub3 = m.property.len != 0;
            const name = if (epub3) m.property else m.name;
            const found = p.referenceIn(name, s.vocabulary) orelse continue;
            if (mem.eql(u8, found, s.reference)) return if (epub3) m.value else m.content;
        }
        while (s.link < p.links.len) {
            const l = &p.links[s.link];
            s.link += 1;
            if (l.refines.len != 0) continue;
            var rels = mem.tokenizeAny(u8, l.rel, " \t\r\n");
            while (rels.next()) |rel| {
                const found = p.referenceIn(rel, s.vocabulary) orelse continue;
                if (mem.eql(u8, found, s.reference)) return l.href;
            }
        }
        return null;
    }
};

/// The `meta` elements that refine one element; see `Package.refinements`.
pub const Refinements = struct {
    metas: []const Meta,
    id: []const u8,

    pub fn next(r: *Refinements) ?*const Meta {
        while (r.metas.len != 0) {
            const m = &r.metas[0];
            r.metas = r.metas[1..];
            if (m.refines.len == r.id.len + 1 and m.refines[0] == '#' and mem.eql(u8, m.refines[1..], r.id)) return m;
        }
        return null;
    }
};

/// EPUB 3.3 D.1.5: prefixes usable in a package without being declared.
const reserved_prefixes = [_][2][]const u8{
    .{ "a11y", "http://www.idpf.org/epub/vocab/package/a11y/#" },
    .{ "dcterms", "http://purl.org/dc/terms/" },
    .{ "marc", "http://id.loc.gov/vocabulary/" },
    .{ "media", "http://www.idpf.org/epub/vocab/overlays/#" },
    .{ "onix", "http://www.editeur.org/ONIX/book/codelists/current.html#" },
    .{ "rendition", "http://www.idpf.org/vocab/rendition/#" },
    .{ "schema", "http://schema.org/" },
    .{ "xsd", "http://www.w3.org/2001/XMLSchema#" },
};

/// Where a manifest item's `href` points.
pub const Location = union(enum) {
    /// A path inside the archive, normalized and checked safe.
    archive: []const u8,
    /// A URL with a scheme (http:, data:, ...). Never fetched by this library.
    remote,
    /// Not usable: empty, absolute path, `..` above the root, bad `%` escape,
    /// or an unsafe name.
    invalid,
};

pub const Item = struct {
    id: []const u8,
    /// As written.
    href: []const u8,
    media_type: []const u8,
    /// Space-separated, as written (`nav`, `cover-image`, `scripted`, ...).
    properties: []const u8,
    fallback: []const u8,
    media_overlay: []const u8,
    location: Location,

    pub fn hasProperty(i: Item, name: []const u8) bool {
        var it = mem.tokenizeAny(u8, i.properties, " \t\r\n");
        while (it.next()) |p| if (mem.eql(u8, p, name)) return true;
        return false;
    }
};

pub const Itemref = struct {
    idref: []const u8,
    /// `linear="no"` is false; anything else, or absent, is true.
    linear: bool,
    id: []const u8,
    properties: []const u8,
    /// Index into `Package.items`, or null if `idref` names no item.
    item: ?u32,
};

/// A `bindings/mediaType` (deprecated): `handler` is the `id` of the manifest
/// item that handles `media_type`.
pub const Binding = struct {
    media_type: []const u8,
    handler: []const u8,
};

/// A `collection` of the package (EPUB 3.3 §5.7): a role, a title if its
/// metadata has one, links to resources and nested collections. Its other
/// metadata is not read.
pub const Collection = struct {
    role: []const u8,
    id: []const u8,
    title: []const u8,
    /// The `href`s of its `link` elements, as written.
    links: []const []const u8,
    children: []const Collection,
    /// Whether its content follows §5.8.1: at most one `metadata`, first, then
    /// collections, then links, and at least one of those.
    well_formed: bool = true,
};

/// A `guide/reference` of an EPUB 2 package (deprecated in EPUB 3).
pub const Reference = struct {
    type: []const u8,
    title: []const u8,
    href: []const u8,
};

pub const Package = struct {
    arena: std.heap.ArenaAllocator,
    /// Archive path of this package document.
    path: []const u8,
    version: Version,
    /// The `version` attribute as written.
    version_text: []const u8,
    /// `unique-identifier`: the id of the `dc:identifier` that identifies the book.
    unique_identifier: []const u8,
    id: []const u8,
    lang: []const u8,
    /// The `dir` attribute as written.
    dir: []const u8,
    /// The `prefix` attribute as written (vocabulary declarations).
    prefix: []const u8,
    dc: []const DcElement,
    metas: []const Meta,
    links: []const Link,
    ignored_metadata_elements: u32,
    items: []const Item,
    /// `spine@toc`: id of the NCX item (EPUB 2; allowed in EPUB 3 for compatibility).
    spine_toc: []const u8,
    page_progression_direction: Direction,
    spine: []const Itemref,
    guide: []const Reference,
    bindings: []const Binding = &.{},
    collections: []const Collection = &.{},
    item_index: std.StringHashMapUnmanaged(u32),
    /// Declared prefixes; of repeated ones the first counts.
    prefix_index: std.StringHashMapUnmanaged([]const u8),
    /// The first refining `meta` for each id and property.
    refinement_index: std.StringHashMapUnmanaged(u32),

    /// Parses `bytes`, the contents of the package document found at `path`.
    pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Package {
        var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
        defer doc.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const root = doc.root;
        if (!root.name.is(opf_ns, "package")) return invalid(diag, path, "root element is not package in the OPF namespace");
        const version_text = root.attr("version") orelse return invalid(diag, path, "package has no version attribute");
        const version = parseVersion(version_text) orelse {
            Diagnostic.report(diag, .epub_version_unsupported, path, null);
            Diagnostic.locate(diag, 0, 0, version_text);
            return error.UnsupportedVersion;
        };

        const manifest_el = root.childNs(opf_ns, "manifest") orelse return invalid(diag, path, "no manifest element");
        const spine_el = root.childNs(opf_ns, "spine") orelse return invalid(diag, path, "no spine element");
        const base = baseDir(path);

        var pkg: Package = .{
            // `arena` moves into the package last: its allocator points at this
            // local until then.
            .arena = undefined,
            .path = try a.dupe(u8, path),
            .version = version,
            .version_text = try a.dupe(u8, version_text),
            .unique_identifier = try idAttr(a, root, "unique-identifier"),
            .id = try idAttr(a, root, "id"),
            .lang = try a.dupe(u8, root.attrNs(xmldoc.xml_namespace, "lang") orelse ""),
            .dir = try a.dupe(u8, root.attr("dir") orelse ""),
            .prefix = try a.dupe(u8, root.attr("prefix") orelse ""),
            .dc = &.{},
            .metas = &.{},
            .links = &.{},
            .ignored_metadata_elements = 0,
            .items = &.{},
            .spine_toc = try idAttr(a, spine_el, "toc"),
            .page_progression_direction = parseDirection(spine_el.attr("page-progression-direction")),
            .spine = &.{},
            .guide = &.{},
            .item_index = .empty,
            .prefix_index = .empty,
            .refinement_index = .empty,
        };

        for ([_]?*const xmldoc.Element{ root.childNs(opf_ns, "metadata"), manifest_el, spine_el, root.childNs(opf_ns, "guide") }) |list| {
            var children = (list orelse continue).elements();
            var n: u32 = 0;
            while (children.next()) |_| : (n += 1) {
                if (n == limits.max_package_entries) {
                    Diagnostic.report(diag, .limit_package_entries, path, null);
                    return error.LimitExceeded;
                }
            }
        }
        if (root.childNs(opf_ns, "metadata")) |metadata_el| try pkg.readMetadata(a, metadata_el);
        try pkg.buildIndexes(a);

        var items: std.ArrayList(Item) = .empty;
        var it = manifest_el.elements();
        while (it.next()) |el| {
            if (!el.name.is(opf_ns, "item")) continue;
            const href = el.attr("href") orelse "";
            try items.append(a, .{
                .id = try idAttr(a, el, "id"),
                .href = try a.dupe(u8, href),
                .media_type = try a.dupe(u8, el.attr("media-type") orelse ""),
                .properties = try a.dupe(u8, el.attr("properties") orelse ""),
                .fallback = try idAttr(a, el, "fallback"),
                .media_overlay = try idAttr(a, el, "media-overlay"),
                .location = try resolveHref(a, base, href),
            });
        }
        pkg.items = items.items;
        try pkg.item_index.ensureTotalCapacity(a, @intCast(items.items.len));
        for (items.items, 0..) |item, i| {
            const slot = pkg.item_index.getOrPutAssumeCapacity(item.id);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i); // first one wins
        }

        var refs: std.ArrayList(Itemref) = .empty;
        it = spine_el.elements();
        while (it.next()) |el| {
            if (!el.name.is(opf_ns, "itemref")) continue;
            const idref = mem.trim(u8, el.attr("idref") orelse "", " \t\r\n");
            const linear = el.attr("linear") orelse "yes";
            try refs.append(a, .{
                .idref = try a.dupe(u8, idref),
                .linear = !mem.eql(u8, linear, "no"),
                .id = try idAttr(a, el, "id"),
                .properties = try a.dupe(u8, el.attr("properties") orelse ""),
                .item = pkg.item_index.get(idref),
            });
        }
        pkg.spine = refs.items;

        if (root.childNs(opf_ns, "guide")) |guide_el| {
            var guide: std.ArrayList(Reference) = .empty;
            it = guide_el.elements();
            while (it.next()) |el| {
                if (!el.name.is(opf_ns, "reference")) continue;
                try guide.append(a, .{
                    .type = try a.dupe(u8, el.attr("type") orelse ""),
                    .title = try a.dupe(u8, el.attr("title") orelse ""),
                    .href = try a.dupe(u8, el.attr("href") orelse ""),
                });
            }
            pkg.guide = guide.items;
        }
        if (root.childNs(opf_ns, "bindings")) |bindings_el| {
            var bindings: std.ArrayList(Binding) = .empty;
            it = bindings_el.elements();
            while (it.next()) |el| {
                if (!el.name.is(opf_ns, "mediaType")) continue;
                if (bindings.items.len == limits.max_package_entries) {
                    Diagnostic.report(diag, .limit_package_entries, path, null);
                    return error.LimitExceeded;
                }
                try bindings.append(a, .{
                    .media_type = try a.dupe(u8, el.attr("media-type") orelse ""),
                    .handler = try idAttr(a, el, "handler"),
                });
            }
            pkg.bindings = bindings.items;
        }
        var budget: u32 = limits.max_package_entries;
        pkg.collections = try readCollections(a, root, &budget) orelse {
            Diagnostic.report(diag, .limit_package_entries, path, null);
            return error.LimitExceeded;
        };
        pkg.arena = arena;
        return pkg;
    }

    /// The `collection` children of `parent`; null if there are more than
    /// `budget` collections and links altogether. The nesting is bounded by the
    /// depth of the XML.
    fn readCollections(a: mem.Allocator, parent: *const xmldoc.Element, budget: *u32) mem.Allocator.Error!?[]const Collection {
        var out: std.ArrayList(Collection) = .empty;
        var it = parent.elements();
        while (it.next()) |el| {
            if (!el.name.is(opf_ns, "collection")) continue;
            if (budget.* == 0) return null;
            budget.* -= 1;
            var links: std.ArrayList([]const u8) = .empty;
            var title: []const u8 = "";
            var parts = el.elements();
            var well_formed = true;
            var metadata_seen = false;
            var others: usize = 0;
            while (parts.next()) |part| {
                if (part.name.is(opf_ns, "link")) {
                    if (budget.* == 0) return null;
                    budget.* -= 1;
                    others += 1;
                    try links.append(a, try a.dupe(u8, part.attr("href") orelse ""));
                } else if (part.name.is(opf_ns, "collection")) {
                    // Collections come before links.
                    if (links.items.len != 0) well_formed = false;
                    others += 1;
                } else if (!part.name.is(opf_ns, "metadata")) {
                    well_formed = false;
                } else if (metadata_seen or others != 0) {
                    well_formed = false;
                }
                if (part.name.is(opf_ns, "metadata")) metadata_seen = true;
                if (part.name.is(opf_ns, "metadata") and title.len == 0) {
                    var meta = part.elements();
                    while (meta.next()) |m| {
                        if (mem.eql(u8, m.name.uri, dc_ns) and mem.eql(u8, m.name.local, "title")) {
                            title = try text(a, m);
                            break;
                        }
                    }
                }
            }
            try out.append(a, .{
                .role = try a.dupe(u8, el.attr("role") orelse ""),
                .id = try idAttr(a, el, "id"),
                .title = title,
                .links = links.items,
                .children = try readCollections(a, el, budget) orelse return null,
                .well_formed = well_formed and others != 0,
            });
        }
        return out.items;
    }

    pub fn deinit(p: *Package) void {
        p.arena.deinit();
        p.* = undefined;
    }

    fn readMetadata(p: *Package, a: mem.Allocator, el: *const xmldoc.Element) mem.Allocator.Error!void {
        var dc: std.ArrayList(DcElement) = .empty;
        var metas: std.ArrayList(Meta) = .empty;
        var links: std.ArrayList(Link) = .empty;
        try p.readMetadataChildren(a, el, true, &dc, &metas, &links);
        p.dc = dc.items;
        p.metas = metas.items;
        p.links = links.items;
    }

    /// The children of `metadata`. The deprecated `dc-metadata` and
    /// `x-metadata` wrappers (OPF 2.0.1 §2.2: "Reading Systems must allow the
    /// specification of the deprecated dc-metadata and x-metadata elements")
    /// are read as if their children were direct children of `metadata`; they
    /// are looked into once, so the depth is bounded.
    fn readMetadataChildren(p: *Package, a: mem.Allocator, el: *const xmldoc.Element, top: bool, dc: *std.ArrayList(DcElement), metas: *std.ArrayList(Meta), links: *std.ArrayList(Link)) mem.Allocator.Error!void {
        var it = el.elements();
        while (it.next()) |child| {
            if (top and child.name.is(opf_ns, "dc-metadata") or top and child.name.is(opf_ns, "x-metadata")) {
                try p.readMetadataChildren(a, child, false, dc, metas, links);
                continue;
            }
            if (mem.eql(u8, child.name.uri, dc_ns)) {
                try dc.append(a, .{
                    .term = try a.dupe(u8, child.name.local),
                    .value = try text(a, child),
                    .id = try idAttr(a, child, "id"),
                    .lang = try a.dupe(u8, child.attrNs(xmldoc.xml_namespace, "lang") orelse ""),
                    .attrs = try copyAttrs(a, child),
                });
            } else if (child.name.is(opf_ns, "meta")) {
                try metas.append(a, .{
                    .property = try a.dupe(u8, child.attr("property") orelse ""),
                    .refines = try a.dupe(u8, child.attr("refines") orelse ""),
                    .id = try idAttr(a, child, "id"),
                    .scheme = try a.dupe(u8, child.attr("scheme") orelse ""),
                    .name = try a.dupe(u8, child.attr("name") orelse ""),
                    .content = try a.dupe(u8, child.attr("content") orelse ""),
                    .value = try text(a, child),
                    .attrs = try copyAttrs(a, child),
                });
            } else if (child.name.is(opf_ns, "link")) {
                try links.append(a, .{
                    .href = try a.dupe(u8, child.attr("href") orelse ""),
                    .rel = try a.dupe(u8, child.attr("rel") orelse ""),
                    .media_type = try a.dupe(u8, child.attr("media-type") orelse ""),
                    .properties = try a.dupe(u8, child.attr("properties") orelse ""),
                    .refines = try a.dupe(u8, child.attr("refines") orelse ""),
                    .id = try idAttr(a, child, "id"),
                });
            } else {
                p.ignored_metadata_elements += 1;
            }
        }
    }

    fn buildIndexes(p: *Package, a: mem.Allocator) mem.Allocator.Error!void {
        var tokens = mem.tokenizeAny(u8, p.prefix, " \t\r\n");
        while (tokens.next()) |token| {
            if (token[token.len - 1] != ':') continue;
            const url = tokens.next() orelse break;
            const slot = try p.prefix_index.getOrPut(a, token[0 .. token.len - 1]);
            if (!slot.found_existing) slot.value_ptr.* = url;
        }
        for (p.metas, 0..) |m, i| {
            if (m.refines.len < 2 or m.refines[0] != '#') continue;
            const key = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ m.refines[1..], m.property });
            const slot = try p.refinement_index.getOrPut(a, key);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
        }
    }

    /// The first `meta` that refines `id` with `property`. Unlike
    /// `refinements`, this does not scan the metadata.
    pub fn refinement(p: *const Package, id: []const u8, property: []const u8) ?*const Meta {
        var buffer: [512]u8 = undefined;
        if (id.len == 0) return null;
        const key = std.fmt.bufPrint(&buffer, "{s}\x00{s}", .{ id, property }) catch return null;
        return &p.metas[p.refinement_index.get(key) orelse return null];
    }

    /// The vocabulary URL a prefix stands for: as declared in `prefix`
    /// (D.1.4), else the reserved meaning.
    pub fn vocabulary(p: *const Package, prefix_name: []const u8) ?[]const u8 {
        if (p.prefix_index.get(prefix_name)) |url| return url;
        for (reserved_prefixes) |r| if (mem.eql(u8, r[0], prefix_name)) return r[1];
        return null;
    }

    /// For a property such as `schema:accessMode`, the part after the colon
    /// if its prefix stands for `vocabulary_url`; else null.
    pub fn referenceIn(p: *const Package, property: []const u8, vocabulary_url: []const u8) ?[]const u8 {
        const colon = mem.indexOfScalar(u8, property, ':') orelse return null;
        const url = p.vocabulary(property[0..colon]) orelse return null;
        return if (mem.eql(u8, url, vocabulary_url)) property[colon + 1 ..] else null;
    }

    /// What the metadata says about the publication for one property, such as
    /// (`http://schema.org/`, `accessMode`).
    pub fn statements(p: *const Package, vocabulary_url: []const u8, reference: []const u8) Statements {
        return .{ .package = p, .vocabulary = vocabulary_url, .reference = reference };
    }

    /// The `meta` elements with `refines="#id"` (§5.3.6): the role of a
    /// creator, the type of an identifier and so on.
    pub fn refinements(p: *const Package, id: []const u8) Refinements {
        return .{ .metas = if (id.len == 0) &.{} else p.metas, .id = id };
    }

    /// The item to present for `item`: itself if it is an XHTML or SVG content
    /// document, else the first one on its manifest fallback chain (§3.5.1).
    /// Null if there is none, including when the chain loops.
    pub fn contentDocument(p: *const Package, item: *const Item) ?*const Item {
        var current = item;
        for (0..max_fallback_chain) |_| {
            if (isContentDocument(current.media_type)) return current;
            if (current.fallback.len == 0) return null;
            current = p.findItem(current.fallback) orelse return null;
        }
        return null;
    }

    /// The first manifest item with this id.
    pub fn findItem(p: *const Package, id: []const u8) ?*const Item {
        const i = p.item_index.get(id) orelse return null;
        return &p.items[i];
    }

    /// First `dc:<term>` element, in document order.
    pub fn firstDc(p: *const Package, term: []const u8) ?*const DcElement {
        for (p.dc) |*e| if (mem.eql(u8, e.term, term)) return e;
        return null;
    }

    /// The `dc:identifier` named by `unique-identifier`, if any. A book with
    /// several identifiers and a dangling reference gets null, not a guess.
    pub fn uniqueIdentifier(p: *const Package) ?*const DcElement {
        if (p.unique_identifier.len == 0) return null;
        for (p.dc) |*e| {
            if (mem.eql(u8, e.term, "identifier") and mem.eql(u8, e.id, p.unique_identifier)) return e;
        }
        return null;
    }
};

/// Real fallback chains are one or two long; a loop ends here too.
pub const max_fallback_chain = 32;

/// Longest path `resolveHref` produces. Real ones are far shorter; each
/// reference keeps its own copy, so this bounds their memory.
pub const max_path_bytes = 1024;

pub fn isContentDocument(media_type: []const u8) bool {
    return mem.eql(u8, media_type, "application/xhtml+xml") or mem.eql(u8, media_type, "image/svg+xml");
}

test "ids are compared without surrounding white space" {
    var p = try Package.parse(std.testing.allocator,
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0"><manifest><item id=" a " href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a "/></spine></package>
    , "p.opf", .{}, null);
    defer p.deinit();
    try std.testing.expectEqual(0, p.spine[0].item.?);
}

test "refinements, prefixes and fallback chains" {
    var p = try Package.parse(std.testing.allocator,
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" prefix="foaf: http://xmlns.com/foaf/spec/">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\ <dc:creator id="c">A</dc:creator>
        \\ <meta refines="#c" property="role">aut</meta><meta refines="#other" property="role">ill</meta>
        \\</metadata><manifest>
        \\ <item id="p" href="p.psd" media-type="image/vnd.adobe.photoshop" fallback="j"/>
        \\ <item id="j" href="j.jpg" media-type="image/jpeg" fallback="x"/>
        \\ <item id="x" href="x.xhtml" media-type="application/xhtml+xml"/>
        \\ <item id="l1" href="a.bin" media-type="a/b" fallback="l2"/>
        \\ <item id="l2" href="b.bin" media-type="a/b" fallback="l1"/>
        \\</manifest><spine/></package>
    , "p.opf", .{}, null);
    defer p.deinit();
    var r = p.refinements("c");
    try std.testing.expectEqualStrings("aut", r.next().?.value);
    try std.testing.expect(r.next() == null);
    try std.testing.expectEqualStrings("http://xmlns.com/foaf/spec/", p.vocabulary("foaf").?);
    try std.testing.expectEqualStrings("http://schema.org/", p.vocabulary("schema").?);
    try std.testing.expect(p.vocabulary("nope") == null);
    try std.testing.expectEqualStrings("x", p.contentDocument(&p.items[0]).?.id);
    try std.testing.expect(p.contentDocument(&p.items[3]) == null);
}

fn parseVersion(text_: []const u8) ?Version {
    if (mem.eql(u8, text_, "3.0") or mem.eql(u8, text_, "3.1")) return .epub3;
    const number = std.fmt.parseFloat(f32, text_) catch return null;
    return if (number >= 0 and number < 3) .epub2 else null;
}

test "versions below 3.0 are processed; unknown later ones are not" {
    for ([_][]const u8{ "0", "1.0", "1.2", "2.0" }) |v| try std.testing.expectEqual(Version.epub2, parseVersion(v).?);
    for ([_][]const u8{ "3.0", "3.1" }) |v| try std.testing.expectEqual(Version.epub3, parseVersion(v).?);
    for ([_][]const u8{ "", "x", "-1", "nan", "3.5", "4.0" }) |v| try std.testing.expect(parseVersion(v) == null);
}

fn invalid(diag: ?*Diagnostic, path: []const u8, why: []const u8) Error {
    Diagnostic.report(diag, .epub_package_invalid, path, null);
    Diagnostic.locate(diag, 0, 0, why);
    return error.InvalidPublication;
}

fn parseDirection(v: ?[]const u8) Direction {
    const s = v orelse return .default;
    if (mem.eql(u8, s, "ltr")) return .ltr;
    if (mem.eql(u8, s, "rtl")) return .rtl;
    return .default;
}

fn text(a: mem.Allocator, el: *const xmldoc.Element) mem.Allocator.Error![]const u8 {
    const raw = try el.textContent(a);
    return mem.trim(u8, raw, " \t\r\n");
}

/// An attribute of type ID or IDREF, whose surrounding white space is not
/// part of the value (XML 1.0 §3.3.3).
fn idAttr(a: mem.Allocator, el: *const xmldoc.Element, name: []const u8) mem.Allocator.Error![]const u8 {
    return a.dupe(u8, mem.trim(u8, el.attr(name) orelse "", " \t\r\n"));
}

fn copyAttrs(a: mem.Allocator, el: *const xmldoc.Element) mem.Allocator.Error![]const Attr {
    const out = try a.alloc(Attr, el.attributes.len);
    for (el.attributes, out) |src, *dst| dst.* = .{
        .uri = try a.dupe(u8, src.name.uri),
        .name = try a.dupe(u8, src.name.qualified),
        .value = try a.dupe(u8, src.value),
    };
    return out;
}

/// The directory part of an archive path, without the trailing slash.
fn baseDir(path: []const u8) []const u8 {
    const i = mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..i];
}

/// The index of the ":" that ends a URL scheme at the start of `href`, if it
/// has one.
fn schemeEnd(href: []const u8) ?usize {
    for (href, 0..) |c, i| {
        if (std.ascii.isAlphabetic(c)) continue;
        if (i > 0 and (std.ascii.isDigit(c) or c == '+' or c == '-' or c == '.')) continue;
        return if (c == ':') i else null;
    }
    return null;
}

/// Resolves a reference found in the document at archive path `own` (a
/// navigation document, an NCX, the package document). Like `resolveHref`
/// against its directory, but a reference that is only a fragment ("#toc")
/// names `own` itself (RFC 3986 §4.2, §5.2.2).
pub fn resolveRef(a: mem.Allocator, own: []const u8, href: []const u8) mem.Allocator.Error!Location {
    if (mem.startsWith(u8, mem.trimStart(u8, href, " \t\r\n\x0c"), "#")) return .{ .archive = try a.dupe(u8, own) };
    return resolveHref(a, baseDir(own), href);
}

/// Resolves a manifest `href` against the package document's directory
/// (EPUB 3.3 §3.3; RFC 3986 §5.2 for the relative-reference rules). Query and
/// fragment are dropped; percent escapes are decoded; `.` and `..` segments
/// are removed. The result never leaves the archive root.
pub fn resolveHref(a: mem.Allocator, base: []const u8, href_raw: []const u8) mem.Allocator.Error!Location {
    // Leading and trailing white space is not part of a URL (the WHATWG URL
    // Standard strips it before parsing).
    const href = mem.trim(u8, href_raw, " \t\r\n\x0c");
    // A scheme is a letter, then letters, digits, "+", "-", "." up to the
    // first ":" (RFC 3986 §3.1). Anything else before a ":" makes the first
    // segment of a relative path, which is how browsers read it too.
    if (schemeEnd(href)) |i| return if (i > 0) .remote else .invalid;
    const end = mem.indexOfAny(u8, href, "?#") orelse href.len;
    const rel = href[0..end];
    if (rel.len == 0 or rel[0] == '/') return .invalid;

    var decoded: [3 * max_path_bytes]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < rel.len) : (n += 1) {
        if (n == decoded.len) return .invalid;
        if (rel[i] == '%') {
            if (i + 2 >= rel.len) return .invalid;
            const hi = std.fmt.charToDigit(rel[i + 1], 16) catch return .invalid;
            const lo = std.fmt.charToDigit(rel[i + 2], 16) catch return .invalid;
            decoded[n] = hi * 16 + lo;
            i += 3;
        } else {
            decoded[n] = rel[i];
            i += 1;
        }
    }

    // The base directory then the relative path, built in place.
    var out: [max_path_bytes]u8 = undefined;
    var len: usize = 0;
    for ([_][]const u8{ base, decoded[0..n] }, 0..) |source, which| {
        var parts = mem.splitScalar(u8, source, '/');
        while (parts.next()) |s| {
            if (s.len == 0 or (which == 1 and mem.eql(u8, s, "."))) continue;
            if (which == 1 and mem.eql(u8, s, "..")) {
                if (len == 0) return .invalid;
                len = mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
                continue;
            }
            const slash = @intFromBool(len != 0);
            if (s.len + slash > out.len - len) return .invalid;
            if (slash != 0) out[len] = '/';
            @memcpy(out[len + slash ..][0..s.len], s);
            len += slash + s.len;
        }
    }
    if (len == 0 or zip.checkName(out[0..len]) != null) return .invalid;
    return .{ .archive = try a.dupe(u8, out[0..len]) };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const opf2 =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="2.0">
    \\  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
    \\    <dc:title>  A Title
    \\    </dc:title>
    \\    <dc:creator opf:role="aut" opf:file-as="Doe, Jane">Jane Doe</dc:creator>
    \\    <dc:identifier id="bookid">urn:uuid:1</dc:identifier>
    \\    <dc:identifier id="other">isbn:2</dc:identifier>
    \\    <dc:language>en</dc:language>
    \\    <meta name="cover" content="cover-img"/>
    \\    <x:odd xmlns:x="urn:x"/>
    \\  </metadata>
    \\  <manifest>
    \\    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    \\    <item id="c1" href="text/ch%201.xhtml" media-type="application/xhtml+xml"/>
    \\    <item id="cover-img" href="../img/cover.png#x" media-type="image/png"/>
    \\    <item id="web" href="http://example.com/a.css" media-type="text/css"/>
    \\  </manifest>
    \\  <spine toc="ncx" page-progression-direction="rtl">
    \\    <itemref idref="c1"/>
    \\    <itemref idref="ghost" linear="no"/>
    \\  </spine>
    \\  <guide><reference type="cover" title="Cover" href="text/ch%201.xhtml"/></guide>
    \\</package>
;

test "EPUB 2 package" {
    var p = try Package.parse(testing.allocator, opf2, "OEBPS/content.opf", .{}, null);
    defer p.deinit();
    try testing.expectEqual(Version.epub2, p.version);
    try testing.expectEqualStrings("A Title", p.firstDc("title").?.value);
    const creator = p.firstDc("creator").?;
    try testing.expectEqualStrings("opf:role", creator.attrs[0].name);
    try testing.expectEqualStrings("aut", creator.attrs[0].value);
    try testing.expectEqualStrings("urn:uuid:1", p.uniqueIdentifier().?.value);
    try testing.expectEqual(@as(usize, 1), p.metas.len);
    try testing.expectEqualStrings("cover", p.metas[0].name);
    try testing.expectEqual(@as(u32, 1), p.ignored_metadata_elements);

    try testing.expectEqual(@as(usize, 4), p.items.len);
    try testing.expectEqualStrings("OEBPS/toc.ncx", p.items[0].location.archive);
    try testing.expectEqualStrings("OEBPS/text/ch 1.xhtml", p.items[1].location.archive);
    try testing.expectEqualStrings("img/cover.png", p.items[2].location.archive);
    try testing.expect(p.items[3].location == .remote);

    try testing.expectEqualStrings("ncx", p.spine_toc);
    try testing.expectEqual(Direction.rtl, p.page_progression_direction);
    try testing.expectEqual(@as(usize, 2), p.spine.len);
    try testing.expectEqual(@as(?u32, 1), p.spine[0].item);
    try testing.expect(p.spine[0].linear);
    try testing.expectEqual(@as(?u32, null), p.spine[1].item); // dangling idref kept
    try testing.expect(!p.spine[1].linear);
    try testing.expectEqual(@as(usize, 1), p.guide.len);
}

test "EPUB 3 package with refinements, links and properties" {
    const opf3 =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id" xml:lang="fr" dir="ltr" prefix="a11y: http://x/">
        \\  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:identifier id="id">x</dc:identifier>
        \\    <dc:title id="t" xml:lang="de">Titel</dc:title>
        \\    <meta property="title-type" refines="#t">main</meta>
        \\    <meta property="dcterms:modified">2024-01-01T00:00:00Z</meta>
        \\    <link rel="record" href="meta.xml" media-type="application/marcxml+xml"/>
        \\  </metadata>
        \\  <manifest>
        \\    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav scripted"/>
        \\  </manifest>
        \\  <spine><itemref idref="nav" id="r1" properties="page-spread-left"/></spine>
        \\</package>
    ;
    var p = try Package.parse(testing.allocator, opf3, "content.opf", .{}, null);
    defer p.deinit();
    try testing.expectEqual(Version.epub3, p.version);
    try testing.expectEqualStrings("fr", p.lang);
    try testing.expectEqualStrings("de", p.firstDc("title").?.lang);
    try testing.expectEqualStrings("#t", p.metas[0].refines);
    try testing.expectEqualStrings("main", p.metas[0].value);
    try testing.expectEqualStrings("meta.xml", p.links[0].href);
    try testing.expect(p.items[0].hasProperty("nav"));
    try testing.expect(p.items[0].hasProperty("scripted"));
    try testing.expect(!p.items[0].hasProperty("scr"));
    try testing.expectEqualStrings("nav.xhtml", p.items[0].location.archive);
    try testing.expectEqualStrings("page-spread-left", p.spine[0].properties);
    try testing.expectEqual(Direction.default, p.page_progression_direction);
}

test "invalid packages and versions" {
    var d: Diagnostic = .{};
    const bad = [_][]const u8{
        "<package version='3.0'><manifest/><spine/></package>", // no namespace
        "<package xmlns='http://www.idpf.org/2007/opf'><manifest/><spine/></package>", // no version
        "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><spine/></package>", // no manifest
        "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><manifest/></package>", // no spine
        "<html/>",
    };
    for (bad) |s| {
        try testing.expectError(error.InvalidPublication, Package.parse(testing.allocator, s, "p.opf", .{}, &d));
        try testing.expectEqual(diagnostics.Code.epub_package_invalid, d.code.?);
    }
    try testing.expectError(error.UnsupportedVersion, Package.parse(testing.allocator, "<package xmlns='http://www.idpf.org/2007/opf' version='4.0'><manifest/><spine/></package>", "p.opf", .{}, &d));
    try testing.expectEqual(diagnostics.Code.epub_version_unsupported, d.code.?);
    try testing.expectError(error.MalformedDocument, Package.parse(testing.allocator, "<package", "p.opf", .{}, &d));
}

test "legacy version 1.0 is read as EPUB 2 and keeps its text" {
    var p = try Package.parse(testing.allocator, "<package xmlns='http://www.idpf.org/2007/opf' version='1.0'><manifest/><spine/></package>", "p.opf", .{}, null);
    defer p.deinit();
    try testing.expectEqual(Version.epub2, p.version);
    try testing.expectEqualStrings("1.0", p.version_text);
}

test "minimal package has empty metadata" {
    var p = try Package.parse(testing.allocator, "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><manifest/><spine/></package>", "p.opf", .{}, null);
    defer p.deinit();
    try testing.expect(p.uniqueIdentifier() == null);
    try testing.expect(p.firstDc("title") == null);
    try testing.expectEqual(@as(usize, 0), p.items.len);
}

test "href resolution" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "OEBPS", "a.xhtml", "OEBPS/a.xhtml" },
        .{ "OEBPS", "./a/./b.xhtml", "OEBPS/a/b.xhtml" },
        .{ "OEBPS/x", "../a.xhtml", "OEBPS/a.xhtml" },
        .{ "", "a.xhtml", "a.xhtml" },
        .{ "OEBPS", "a%20b.xhtml?q=1#frag", "OEBPS/a b.xhtml" },
        .{ "OEBPS", "a//b", "OEBPS/a/b" },
        .{ "OEBPS", "caf%C3%A9.xhtml", "OEBPS/café.xhtml" },
        // Surrounding white space is not part of the reference.
        .{ "OEBPS", "c.xhtml ", "OEBPS/c.xhtml" },
        .{ "OEBPS", " \t\nc.xhtml#x\r\n", "OEBPS/c.xhtml" },
        // Not a scheme: the first segment of a path that has a colon.
        .{ "OEBPS", "1:intro.xhtml", "OEBPS/1:intro.xhtml" },
        .{ "OEBPS", "_a:b.xhtml", "OEBPS/_a:b.xhtml" },
        .{ "OEBPS", "第1:x.xhtml", "OEBPS/第1:x.xhtml" },
        .{ "OEBPS", "my%20chapter:1.xhtml", "OEBPS/my chapter:1.xhtml" },
    };
    for (ok) |c| try testing.expectEqualStrings(c[2], (try resolveHref(a, c[0], c[1])).archive);

    const invalid_cases = [_][]const u8{ "", "#frag", "/abs", "../../x", "%zz", "a%2", "a%", "%2e%2e/%2e%2e/x", "a%5Cb", "a%00b", ":x", "%C3" };
    for (invalid_cases) |h| {
        const loc = try resolveHref(a, "OEBPS", h);
        try testing.expect(loc == .invalid);
    }
    // ".." exactly reaching the root is fine; one more is not.
    try testing.expectEqualStrings("x", (try resolveHref(a, "OEBPS", "../x")).archive);
    try testing.expect((try resolveHref(a, "OEBPS", "../../x")) == .invalid);

    for ([_][]const u8{ "http://a/b", "https://a", "data:text/plain,x", "mailto:a@b", "urn:x:y", "file:///etc/passwd", "a+b-c.d:x", "x1:y", "  http://a/b" }) |h| {
        try testing.expect((try resolveHref(a, "OEBPS", h)) == .remote);
    }
    // A colon after a slash is part of a path, not a scheme.
    try testing.expectEqualStrings("OEBPS/a/b:c", (try resolveHref(a, "OEBPS", "a/b:c")).archive);
}

test "a reference that is only a fragment names its own document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "#toc", "#", " #x", "#%C3%A9" }) |h| {
        try testing.expectEqualStrings("OEBPS/nav.xhtml", (try resolveRef(a, "OEBPS/nav.xhtml", h)).archive);
    }
    try testing.expectEqualStrings("nav.xhtml", (try resolveRef(a, "nav.xhtml", "#toc")).archive);
    try testing.expectEqualStrings("OEBPS/a.xhtml", (try resolveRef(a, "OEBPS/nav.xhtml", "a.xhtml#x")).archive);
    try testing.expectEqualStrings("a.xhtml", (try resolveRef(a, "nav.xhtml", "a.xhtml")).archive);
    try testing.expect((try resolveRef(a, "OEBPS/nav.xhtml", "")) == .invalid);
    try testing.expect((try resolveRef(a, "OEBPS/nav.xhtml", "http://x/#y")) == .remote);
}

test "bindings and collections" {
    const opf =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        \\  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">x</dc:identifier></metadata>
        \\  <manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\  <spine><itemref idref="a"/></spine>
        \\  <bindings><mediaType media-type="image/x-foo" handler="a"/><other/></bindings>
        \\  <collection role="index" id="c1"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Index</dc:title></metadata>
        \\    <link href="a.xhtml"/><collection role="index-group"><link href="b.xhtml"/><link href="c.xhtml"/></collection></collection>
        \\  <collection role="dictionary"/>
        \\</package>
    ;
    var p = try Package.parse(testing.allocator, opf, "content.opf", .{}, null);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.bindings.len);
    try testing.expectEqualStrings("image/x-foo", p.bindings[0].media_type);
    try testing.expectEqualStrings("a", p.bindings[0].handler);
    try testing.expectEqual(@as(usize, 2), p.collections.len);
    try testing.expectEqualStrings("index", p.collections[0].role);
    try testing.expectEqualStrings("c1", p.collections[0].id);
    try testing.expectEqualStrings("Index", p.collections[0].title);
    try testing.expectEqualStrings("a.xhtml", p.collections[0].links[0]);
    try testing.expectEqual(@as(usize, 2), p.collections[0].children[0].links.len);
    try testing.expectEqualStrings("dictionary", p.collections[1].role);
    // Too many collections is a limit, not a crash.
    try testing.expectError(error.LimitExceeded, Package.parse(testing.allocator, opf, "content.opf", .{ .max_package_entries = 3 }, null));
}

test "deprecated dc-metadata and x-metadata wrappers are read (OPF 2.0.1 section 2.2)" {
    const doc =
        \\<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\ <dc-metadata><dc:title>Wrapped</dc:title><dc:identifier id="id">urn:x</dc:identifier></dc-metadata>
        \\ <x-metadata><meta name="cover" content="c"/></x-metadata>
        \\ <dc:language>en</dc:language>
        \\</metadata><manifest/><spine/></package>
    ;
    var p = try Package.parse(testing.allocator, doc, "content.opf", .{}, null);
    defer p.deinit();
    try testing.expectEqualStrings("Wrapped", p.firstDc("title").?.value);
    try testing.expectEqualStrings("urn:x", p.uniqueIdentifier().?.value);
    try testing.expectEqualStrings("en", p.firstDc("language").?.value);
    try testing.expectEqualStrings("cover", p.metas[0].name);
    try testing.expectEqual(@as(u32, 0), p.ignored_metadata_elements);
}
