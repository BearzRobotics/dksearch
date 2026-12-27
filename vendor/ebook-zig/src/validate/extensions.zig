// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Rules of the EPUB extension specifications that look inside files: EPUB
//! Indexes 1.0, Dictionaries and Glossaries 1.0 (with search key maps),
//! Previews 1.0 and Multiple-Rendition Publications 1.1. Their rules for
//! `collection` elements are in `epub.zig`.
//!
//! A rule applies only to a publication that says it follows the
//! specification, by `dc:type`, a manifest property, a collection role or a
//! rendition attribute: `epub:type="index"` alone is common in books that
//! follow none of this.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const xmldoc = @import("../xmldoc.zig");
const fold = @import("../unicode/fold.zig");
const package = @import("../formats/epub/package.zig");
const content = @import("../formats/epub/content.zig");
const ocf = @import("../formats/epub/ocf.zig");

const OOM = mem.Allocator.Error;
const ops_ns = "http://www.idpf.org/2007/ops";
const rendition_ns = "http://www.idpf.org/2013/rendition";
const metadata_ns = "http://www.idpf.org/2013/metadata";
const skm_type = "application/vnd.epub.search-key-map+xml";
const mapping_path = "META-INF/container.xml";
const metadata_path = "META-INF/metadata.xml";

/// `k` is the checker of `epub.zig`.
pub fn check(k: anytype) Error!void {
    try publications(k);
    try renditions(k);
}

/// What the content documents hold, by manifest item.
const Facts = struct {
    parsed: bool = false,
    index: bool = false,
    dictionary: bool = false,
    ids: std.StringHashMapUnmanaged(void) = .empty,
};

fn publications(k: anytype) Error!void {
    const pkg = k.pkg;
    const path = pkg.path;
    var index_type = false;
    var dictionary_type = false;
    var preview_type = false;
    for (pkg.dc) |e| {
        if (!mem.eql(u8, e.term, "type")) continue;
        if (mem.eql(u8, e.value, "index")) index_type = true;
        if (mem.eql(u8, e.value, "dictionary")) dictionary_type = true;
        if (mem.eql(u8, e.value, "preview")) preview_type = true;
    }

    // Previews §2.5.
    if (preview_type) if (pkg.uniqueIdentifier()) |own| {
        for (pkg.dc) |e| {
            if (mem.eql(u8, e.term, "source") and mem.eql(u8, e.value, own.value))
                try k.add(.extension, path, "a preview has its source's identifier");
        }
    };

    var index_items = false;
    var dictionary_items = false;
    var glossary_items = false;
    var maps = false;
    var glossary_map = false;
    var dictionary_maps: usize = 0;
    for (pkg.items) |*item| {
        const map_type = mem.eql(u8, item.media_type, skm_type);
        const map_property = item.hasProperty("search-key-map");
        if (map_type or map_property) {
            maps = true;
            // Dictionaries §2.4.2 and §2.5.
            const of_dictionary = item.hasProperty("dictionary");
            const of_glossary = item.hasProperty("glossary");
            if (!map_type) try k.add(.extension, path, "a search-key-map item does not have the search key map media type");
            if (!map_property or !(of_dictionary or of_glossary))
                try k.add(.extension, path, "a search key map item needs the properties search-key-map and dictionary or glossary");
            if (of_dictionary) dictionary_maps += 1;
            if (of_glossary) glossary_map = true;
        } else {
            if (item.hasProperty("index")) index_items = true;
            if (item.hasProperty("glossary")) glossary_items = true;
        }
        if (item.hasProperty("dictionary")) dictionary_items = true;
    }
    var index_collections = false;
    var dictionary_collections = false;
    findRoles(pkg.collections, &index_collections, &dictionary_collections, 0);

    if (!dictionary_type and (dictionary_items or dictionary_collections))
        try k.add(.dictionary_type, path, "");
    const dictionary = dictionary_type or dictionary_items or dictionary_collections;
    const indexed = index_type or index_items or index_collections;
    // §2.5.1.2 and §2.5.1.4.3; with several dictionaries each has a collection.
    if (dictionary_type and !dictionary_collections) {
        if (dictionary_maps != 1) try k.print(.extension, path, "{d} dictionary search key maps, one is needed", .{dictionary_maps});
        var sources: usize = 0;
        var targets: usize = 0;
        for (pkg.metas) |m| {
            if (m.refines.len != 0 or m.value.len == 0) continue;
            if (mem.eql(u8, m.property, "source-language")) sources += 1;
            if (mem.eql(u8, m.property, "target-language")) targets += 1;
        }
        if (sources != 1) try k.add(.extension, path, "a dictionary needs one source-language");
        if (targets == 0) try k.add(.extension, path, "a dictionary needs a target-language");
    }
    // §2.5.2.
    if (glossary_map and !glossary_items) try k.add(.extension, path, "no content document has the glossary property");
    if (glossary_items and !glossary_map) try k.add(.extension, path, "a glossary has no search key map");

    if (!dictionary and !indexed and !maps) return;

    var in_index: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try collectionMembers(k, pkg.collections, false, &in_index, 0);

    const facts = try k.a.alloc(Facts, pkg.items.len);
    @memset(facts, .{});
    var any_index = false;
    var any_dictionary = false;
    for (pkg.items, facts, 0..) |*item, *f, i| {
        if (!mem.eql(u8, item.media_type, "application/xhtml+xml") or !try k.isFirst(item, i)) continue;
        const bytes = try k.read(item) orelse continue;
        defer k.gpa.free(bytes);
        var diag: Diagnostic = .{};
        // Faults of the XML are reported with the other documents'.
        var parsed = content.parse(k.gpa, bytes, item.location.archive, k.limits, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed.deinit();
        f.parsed = true;
        const claimed = index_type or item.hasProperty("index") or in_index.contains(@intCast(i));
        try walk(k, f, parsed.document.root, item.location.archive, claimed, dictionary);
        any_index = any_index or f.index;
        any_dictionary = any_dictionary or f.dictionary;
        // Indexes §2.3.2.1.
        if (item.hasProperty("index") and !f.index) try k.add(.extension, item.location.archive, "has the index property but no element of type index");
    }
    // §3.1 of each specification.
    if (index_type and !any_index) try k.add(.extension, path, "no content document holds an index");
    if (dictionary_type and !any_dictionary) try k.add(.extension, path, "no content document holds a dictionary");
    try collectionContent(k, pkg.collections, facts, false, 0);

    for (pkg.items, 0..) |*item, i| {
        if (mem.eql(u8, item.media_type, skm_type) and try k.isFirst(item, i)) try searchKeyMap(k, item, facts);
    }
}

fn hasToken(list: []const u8, token: []const u8) bool {
    var it = mem.tokenizeAny(u8, list, " \t\r\n");
    while (it.next()) |t| if (mem.eql(u8, t, token)) return true;
    return false;
}

fn typed(el: *const xmldoc.Element, token: []const u8) bool {
    return hasToken(el.attrNs(ops_ns, "type") orelse return false, token);
}

fn findRoles(list: []const package.Collection, index: *bool, dictionary: *bool, depth: u32) void {
    if (depth > 16) return;
    for (list) |c| {
        if (hasToken(c.role, "index")) index.* = true;
        if (hasToken(c.role, "dictionary")) dictionary.* = true;
        findRoles(c.children, index, dictionary, depth + 1);
    }
}

/// The items that `index` collections and what they hold link to.
fn collectionMembers(k: anytype, list: []const package.Collection, inside: bool, out: *std.AutoHashMapUnmanaged(u32, void), depth: u32) OOM!void {
    if (depth > 16) return;
    for (list) |c| {
        const index = inside or hasToken(c.role, "index");
        if (index) for (c.links) |href| {
            if (try k.linkItem(href)) |i| try out.put(k.a, i, {});
        };
        try collectionMembers(k, c.children, index, out, depth + 1);
    }
}

/// Indexes §2.3.2.2: what an index collection links to is index content.
/// Dictionaries §3.1: each dictionary has a content document with entries.
fn collectionContent(k: anytype, list: []const package.Collection, facts: []const Facts, inside_index: bool, depth: u32) OOM!void {
    if (depth > 16) return;
    for (list) |c| {
        const index = inside_index or hasToken(c.role, "index");
        const dictionary = hasToken(c.role, "dictionary");
        var seen: usize = 0;
        var dictionaries: usize = 0;
        for (c.links) |href| {
            const i = try k.linkItem(href) orelse continue;
            if (!facts[i].parsed) continue;
            seen += 1;
            if (facts[i].dictionary) dictionaries += 1;
            if (index and !facts[i].index) try k.add(.extension, k.pkg.items[i].location.archive, "is in an index collection and has no element of type index");
        }
        if (dictionary and seen != 0 and dictionaries == 0) try k.add(.extension, k.pkg.path, "a dictionary collection links to no element of type dictionary");
        try collectionContent(k, c.children, facts, index, depth + 1);
    }
}

/// The depth is bounded by `Limits.max_xml_depth`.
fn walk(k: anytype, f: *Facts, el: *const xmldoc.Element, path: []const u8, index_claimed: bool, dictionary: bool) OOM!void {
    if (el.attr("id")) |id| {
        const slot = try f.ids.getOrPut(k.a, id);
        if (!slot.found_existing) slot.key_ptr.* = try k.a.dupe(u8, id);
    }
    var claimed = index_claimed;
    if (el.name.is(content.xhtml_ns, "body") or el.name.is(content.xhtml_ns, "section") or
        el.name.is(content.xhtml_ns, "article") or el.name.is(content.xhtml_ns, "aside") or el.name.is(content.xhtml_ns, "nav"))
    {
        if (typed(el, "index")) {
            f.index = true;
            if (claimed) try indexModel(k, el, path);
            // Checked once, at the outermost.
            claimed = false;
        }
        // Dictionaries §2.2.1.
        if (dictionary and typed(el, "dictionary")) {
            f.dictionary = true;
            var children = el.elements();
            while (children.next()) |child| {
                if (child.name.is(content.xhtml_ns, "article")) break;
            } else try k.add(.extension, path, "a dictionary element holds no article");
        }
    }
    var it = el.elements();
    while (it.next()) |child| try walk(k, f, child, path, claimed, dictionary);
}

const Parts = struct { lists: usize = 0, groups: usize = 0, headnotes: usize = 0 };

/// Indexes §2.2.1 and §2.2.2: one entry list, or groups of one list each.
fn indexModel(k: anytype, el: *const xmldoc.Element, path: []const u8) OOM!void {
    var parts: Parts = .{};
    try indexParts(k, el, path, &parts);
    if (parts.headnotes > 1) try k.add(.extension, path, "an index has more than one head notes");
    if (parts.groups == 0 and parts.lists != 1) try k.print(.extension, path, "an index without groups needs one entry list, it has {d}", .{parts.lists});
    if (parts.groups != 0 and parts.lists != 0) try k.add(.extension, path, "an index has entries outside its groups");
}

fn indexParts(k: anytype, el: *const xmldoc.Element, path: []const u8, parts: *Parts) OOM!void {
    var it = el.elements();
    while (it.next()) |child| {
        if (typed(child, "index-headnotes")) {
            parts.headnotes += 1;
        } else if (typed(child, "index-group")) {
            parts.groups += 1;
            var inner: Parts = .{};
            try indexParts(k, child, path, &inner);
            if (inner.lists != 1 or inner.groups != 0) try k.add(.extension, path, "an index group needs one entry list");
        } else if (typed(child, "index-entry-list") or child.name.is(content.xhtml_ns, "ul")) {
            parts.lists += 1;
        } else try indexParts(k, child, path, parts);
    }
}

/// An XML file of the container that is not a content document. Null when it
/// cannot be read or parsed, which is reported.
fn parseFile(k: anytype, name: []const u8) Error!?xmldoc.Document {
    const entry = k.epub.archive.find(name) orelse return null;
    var diag: Diagnostic = .{};
    const bytes = k.epub.archive.read(k.gpa, entry, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try k.c.diagnostic(.unreadable, diag);
            return null;
        },
    };
    defer k.gpa.free(bytes);
    return xmldoc.parse(k.gpa, bytes, name, k.limits, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try k.c.diagnostic(.document_malformed, diag);
            return null;
        },
    };
}

/// Dictionaries §2.4.4.
fn searchKeyMap(k: anytype, item: *const package.Item, facts: []const Facts) Error!void {
    const bytes = try k.read(item) orelse return;
    defer k.gpa.free(bytes);
    const path = item.location.archive;
    var diag: Diagnostic = .{};
    var doc = xmldoc.parse(k.gpa, bytes, path, k.limits, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return k.c.diagnostic(.document_malformed, diag),
    };
    defer doc.deinit();
    const root = doc.root;
    if (!root.name.is(ops_ns, "search-key-map")) return k.add(.extension, path, "the root is not search-key-map");
    if (root.attrNs(xmldoc.xml_namespace, "lang") == null) try k.add(.extension, path, "search-key-map has no xml:lang");
    const base = path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];
    var groups: usize = 0;
    var it = root.elements();
    while (it.next()) |group| {
        if (k.c.truncated) return;
        if (!group.name.is(ops_ns, "search-key-group")) {
            try k.add(.extension, path, "search-key-map holds something else than search-key-group");
            continue;
        }
        groups += 1;
        if (group.attr("href")) |href| {
            try target(k, path, base, href, facts);
        } else try k.add(.extension, path, "search-key-group has no href");
        var matches: usize = 0;
        var inner = group.elements();
        while (inner.next()) |match| {
            if (!match.name.is(ops_ns, "match")) {
                try k.add(.extension, path, "search-key-group holds something else than match");
                continue;
            }
            matches += 1;
            if (match.attr("href")) |href| try target(k, path, base, href, facts);
            var keys: usize = @intFromBool(match.attr("value") != null);
            var values = match.elements();
            while (values.next()) |value| {
                if (!value.name.is(ops_ns, "value") or value.attr("value") == null) {
                    try k.add(.extension, path, "match holds something else than value elements with a value");
                } else keys += 1;
            }
            if (keys == 0) try k.add(.extension, path, "a match has no search key");
        }
        if (matches == 0) try k.add(.extension, path, "search-key-group has no match");
    }
    if (groups == 0) try k.add(.extension, path, "search-key-map has no search-key-group");
}

/// Where a search key map's `href` leads: into a content document, or by a
/// canonical fragment identifier from the package document.
fn target(k: anytype, from: []const u8, base: []const u8, href: []const u8, facts: []const Facts) OOM!void {
    const hash = mem.indexOfScalar(u8, href, '#');
    const fragment = if (hash) |h| href[h + 1 ..] else "";
    const where = try package.resolveHref(k.a, base, href);
    if (where != .archive) return k.add(.extension, from, "a search key map link must be relative");
    if (mem.eql(u8, where.archive, k.pkg.path) and mem.startsWith(u8, fragment, "epubcfi(")) return;
    const i = k.items.get(try k.norm(where.archive)) orelse return k.add(.missing_resource, from, href);
    const media_type = k.pkg.items[i].media_type;
    if (!package.isContentDocument(media_type)) return k.add(.extension, from, "a search key map link does not lead into a content document");
    if (fragment.len == 0 or mem.startsWith(u8, fragment, "epubcfi(") or !facts[i].parsed) return;
    const id = std.Uri.percentDecodeInPlace(try k.a.dupe(u8, fragment));
    if (!facts[i].ids.contains(id)) try k.add(.missing_fragment, from, href);
}

/// Multiple-Rendition Publications 1.1 §3.2.1, §4.4 and §5.
fn renditions(k: anytype) Error!void {
    var doc = try parseFile(k, mapping_path) orelse return;
    defer doc.deinit();
    var packages: usize = 0;
    var selected = false;
    var mappings: usize = 0;
    var lists = doc.root.elements();
    while (lists.next()) |list| {
        if (list.name.is(ocf.container_ns, "rootfiles")) {
            var files = list.elements();
            while (files.next()) |file| {
                if (!file.name.is(ocf.container_ns, "rootfile")) continue;
                if (mem.eql(u8, file.attr("media-type") orelse "", ocf.package_media_type)) packages += 1;
                if (file.attrNs(rendition_ns, "layout")) |v| {
                    selected = true;
                    if (!mem.eql(u8, v, "reflowable") and !mem.eql(u8, v, "pre-paginated")) try k.add(.multiple_renditions, mapping_path, "rendition:layout");
                }
                if (file.attrNs(rendition_ns, "accessMode")) |v| {
                    selected = true;
                    var modes = mem.tokenizeAny(u8, v, " \t\r\n,");
                    if (modes.peek() == null) try k.add(.multiple_renditions, mapping_path, "rendition:accessMode is empty");
                    while (modes.next()) |mode| {
                        for ([_][]const u8{ "auditory", "tactile", "textual", "visual" }) |known| {
                            if (mem.eql(u8, mode, known)) break;
                        } else try k.add(.multiple_renditions, mapping_path, "rendition:accessMode");
                    }
                }
                if (file.attrNs(rendition_ns, "language")) |v| {
                    selected = true;
                    if (!languageTag(v)) try k.add(.multiple_renditions, mapping_path, "rendition:language");
                }
                if (file.attrNs(rendition_ns, "media")) |v| {
                    selected = true;
                    if (!mediaQueries(v)) try k.add(.multiple_renditions, mapping_path, "rendition:media is not a media query of type all");
                }
            }
        } else if (list.name.is(ocf.container_ns, "links")) {
            var links = list.elements();
            while (links.next()) |link| {
                if (!link.name.is(ocf.container_ns, "link") or !hasToken(link.attr("rel") orelse "", "mapping")) continue;
                mappings += 1;
                if (mappings == 2) try k.add(.multiple_renditions, mapping_path, "more than one mapping document");
                if (!mem.eql(u8, link.attr("media-type") orelse "", "application/xhtml+xml")) {
                    try k.add(.multiple_renditions, mapping_path, "the mapping document is not declared as XHTML");
                } else if (mappings == 1) {
                    try mappingDocument(k, link.attr("href") orelse "", packages);
                }
            }
        }
    }
    // Other containers with several rootfiles follow no rules of this kind.
    if (mappings != 0 or (packages > 1 and selected)) try publicationMetadata(k);
}

fn mappingDocument(k: anytype, href: []const u8, packages: usize) Error!void {
    const where = try package.resolveHref(k.a, "", href);
    if (where != .archive or k.epub.archive.find(where.archive) == null) return k.add(.missing_resource, mapping_path, href);
    const path = where.archive;
    if (k.items.contains(try k.norm(path))) try k.add(.multiple_renditions, k.pkg.path, "the manifest lists the mapping document");
    var doc = try parseFile(k, path) orelse return;
    defer doc.deinit();
    const root = doc.root;
    var version = false;
    var maps: usize = 0;
    var parts = root.elements();
    while (parts.next()) |part| {
        if (part.name.is(content.xhtml_ns, "head")) {
            var metas = part.elements();
            while (metas.next()) |meta| {
                if (!meta.name.is(content.xhtml_ns, "meta")) {
                    try k.add(.multiple_renditions, path, "head holds something else than meta");
                } else if (mem.eql(u8, meta.attr("name") orelse "", "epub.multiple.renditions.version")) {
                    version = mem.eql(u8, meta.attr("content") orelse "", "1.0");
                }
            }
        } else if (part.name.is(content.xhtml_ns, "body")) {
            var navs = part.elements();
            while (navs.next()) |nav| {
                const types = nav.attrNs(ops_ns, "type");
                if (!nav.name.is(content.xhtml_ns, "nav") or types == null) {
                    try k.add(.multiple_renditions, path, "body holds something else than nav elements with an epub:type");
                } else if (hasToken(types.?, "resource-map")) {
                    maps += 1;
                    try resourceMap(k, nav, path, packages);
                }
            }
        }
    }
    if (!version) try k.add(.multiple_renditions, path, "no meta gives epub.multiple.renditions.version 1.0");
    if (maps != 1) try k.print(.multiple_renditions, path, "{d} resource-map navs, one is needed", .{maps});
}

fn resourceMap(k: anytype, nav: *const xmldoc.Element, path: []const u8, packages: usize) OOM!void {
    var lists = nav.elements();
    while (lists.next()) |list| {
        if (k.c.truncated) return;
        if (!list.name.is(content.xhtml_ns, "ul")) {
            try k.add(.multiple_renditions, path, "a resource map holds something else than ul");
            continue;
        }
        var n: usize = 0;
        var items = list.elements();
        while (items.next()) |li| {
            n += 1;
            var children = li.elements();
            const a = children.next();
            if (!li.name.is(content.xhtml_ns, "li") or a == null or !a.?.name.is(content.xhtml_ns, "a") or children.next() != null) {
                try k.add(.multiple_renditions, path, "an item of a resource map is one li holding one a");
                continue;
            }
            if (a.?.attr("href") == null or !isEmpty(a.?)) try k.add(.multiple_renditions, path, "an a of a resource map is empty and has an href");
        }
        // §5.4.3: an item for each rendition.
        if (n < packages) try k.add(.multiple_renditions, path, "a mapping does not name every rendition");
    }
}

fn isEmpty(el: *const xmldoc.Element) bool {
    for (el.children) |child| switch (child) {
        .element => return false,
        .text, .cdata => |t| if (mem.trim(u8, t, " \t\r\n").len != 0) return false,
        else => {},
    };
    return true;
}

fn publicationMetadata(k: anytype) Error!void {
    var doc = try parseFile(k, metadata_path) orelse return;
    defer doc.deinit();
    const root = doc.root;
    if (!root.name.is(metadata_ns, "metadata")) return k.add(.multiple_renditions, metadata_path, "the root is not metadata");
    const unique = root.attr("unique-identifier");
    var identifier = false;
    var modified: usize = 0;
    var it = root.elements();
    while (it.next()) |el| {
        if (el.name.is(package.dc_ns, "identifier")) {
            if (unique == null or mem.eql(u8, el.attr("id") orelse "", unique.?)) identifier = true;
        } else if (el.name.is(metadata_ns, "meta")) {
            if (el.attr("name") != null) try k.add(.multiple_renditions, metadata_path, "an OPF 2 meta element");
            if (mem.eql(u8, el.attr("property") orelse "", "dcterms:modified") and el.attr("refines") == null) {
                modified += 1;
                const value = try el.textContent(k.a);
                if (!k.isDateTime(mem.trim(u8, value, " \t\r\n"))) try k.add(.modified_date, metadata_path, value);
            }
        }
    }
    if (!identifier) try k.add(.multiple_renditions, metadata_path, "no unique dc:identifier");
    if (modified != 1) try k.print(.modified_date, metadata_path, "{d} dcterms:modified", .{modified});
}

/// The shape of a BCP 47 tag: subtags of up to eight letters and digits.
fn languageTag(value: []const u8) bool {
    var parts = mem.splitScalar(u8, value, '-');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 8) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

/// A list of media queries (Media Queries 3) whose media type, if any, is
/// `all`. What the parentheses hold is only checked to be balanced.
fn mediaQueries(value: []const u8) bool {
    var rest = mem.trim(u8, value, " \t\r\n");
    while (true) {
        rest = mediaQuery(rest) orelse return false;
        if (rest.len == 0) return true;
        if (rest[0] != ',') return false;
        rest = mem.trimStart(u8, rest[1..], " \t\r\n");
    }
}

/// What follows one query, or null if there is none at the start.
fn mediaQuery(value: []const u8) ?[]const u8 {
    var rest = value;
    _ = keyword(&rest, "only") or keyword(&rest, "not");
    if (!keyword(&rest, "all") and !parenthesized(&rest)) return null;
    while (keyword(&rest, "and")) {
        if (!parenthesized(&rest)) return null;
    }
    return rest;
}

fn keyword(rest: *[]const u8, word: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(rest.*, word)) return false;
    const after = rest.*[word.len..];
    if (after.len != 0 and (std.ascii.isAlphanumeric(after[0]) or after[0] == '-')) return false;
    rest.* = mem.trimStart(u8, after, " \t\r\n");
    return true;
}

fn parenthesized(rest: *[]const u8) bool {
    if (rest.len == 0 or rest.*[0] != '(') return false;
    var depth: usize = 0;
    for (rest.*, 0..) |c, i| {
        if (c == '(') depth += 1;
        if (c != ')') continue;
        depth -= 1;
        if (depth == 0) {
            if (mem.trim(u8, rest.*[1..i], " \t\r\n").len == 0) return false;
            rest.* = mem.trimStart(u8, rest.*[i + 1 ..], " \t\r\n");
            return true;
        }
    }
    return false;
}

test "media queries of rendition selection" {
    for ([_][]const u8{ "all", "(min-width: 1920px)", "not all and (color)", "only all and (orientation: portrait), (color)" }) |good| {
        try std.testing.expect(mediaQueries(good));
    }
    for ([_][]const u8{ "", "syntaxerror", "screen", "(min-width: 1", "all and", "()", "color, min-width: 1024", "all,", "allx" }) |bad| {
        try std.testing.expect(!mediaQueries(bad));
    }
}
