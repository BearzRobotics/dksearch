// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! EPUB rules: OCF container (EPUB 3.3 §4), package (§5), content documents
//! (§6), navigation (§7), layout (§8) and media overlays (§9). EPUB 2.0.1
//! packages get the rules the two versions share.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../limits.zig").Limits;
const xmldoc = @import("../xmldoc.zig");
const zip = @import("../zip.zig");
const fold = @import("../unicode/fold.zig");
const Epub = @import("../formats/epub/epub.zig").Epub;
const package = @import("../formats/epub/package.zig");
const content = @import("../formats/epub/content.zig");
const nav = @import("../formats/epub/nav.zig");
const rendering = @import("../formats/epub/rendering.zig");
const encryption_xml = @import("../formats/epub/encryption.zig");
const css = @import("../css/parser.zig");
const extensions = @import("extensions.zig");
const validate = @import("../validate.zig");
const Collector = validate.Collector;

const OOM = mem.Allocator.Error;
/// The first link of each href in a document.
const Links = std.StringHashMapUnmanaged(content.Reference);
/// Most references and ids kept at once.
const max_kept = 500_000;
const ops_ns = "http://www.idpf.org/2007/ops";
const mathml_ns = "http://www.w3.org/1998/Math/MathML";

pub fn check(gpa: mem.Allocator, c: *Collector, bytes: []const u8, limits: Limits, diag: *Diagnostic) Error!void {
    var epub = try Epub.open(gpa, bytes, limits, diag);
    defer epub.deinit();
    // Checking reads every file; the total stays bounded.
    epub.archive.metered = true;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var k: Checker = .{ .gpa = gpa, .a = scratch.allocator(), .c = c, .epub = &epub, .pkg = &epub.package, .limits = limits };

    try k.container();
    try k.encryption();
    try k.fileNames();
    try k.metadata();
    try k.manifest();
    try k.spine();
    try k.collections();
    try k.layoutAndPrefixes();
    try k.documents();
    try k.remoteItems();
    try k.navigation();
    try k.dataNavigation();
    try k.reachability();
    try k.overlays();
    if (k.epub3()) try extensions.check(&k);
}

const Document = struct {
    /// The `content` of the first viewport meta.
    viewport_meta: ?[]const u8 = null,
    switches: bool = false,
    ids: std.StringHashMapUnmanaged(void) = .empty,
    references: []const content.Reference = &.{},
    scripted: bool = false,
    svg: bool = false,
    mathml: bool = false,
    has_viewport: bool = false,
};

const Checker = struct {
    gpa: mem.Allocator,
    a: mem.Allocator,
    c: *Collector,
    epub: *Epub,
    pkg: *const package.Package,
    limits: Limits,
    /// Manifest item index by archive path.
    items: std.StringHashMapUnmanaged(u32) = .empty,
    /// Media types of the manifest items that are remote, by URL.
    remote_items: std.StringHashMapUnmanaged([]const u8) = .empty,
    in_spine: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Items some other document links to.
    linked: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// References and ids held from all documents.
    kept: usize = 0,
    /// Whether each item is pre-paginated in the spine; see `fixedLayout`.
    fixed: ?[]const bool = null,
    /// Every id in the package document; see `packageHasId`.
    opf_ids: ?std.StringHashMapUnmanaged(void) = null,
    /// Parsed content documents by item index.
    parsed: std.AutoHashMapUnmanaged(u32, Document) = .empty,

    pub fn epub3(k: *Checker) bool {
        return k.pkg.version == .epub3;
    }

    pub fn add(k: *Checker, rule: validate.Rule, resource: []const u8, detail: []const u8) OOM!void {
        return k.c.add(rule, resource, detail);
    }

    pub fn print(k: *Checker, rule: validate.Rule, resource: []const u8, comptime format: []const u8, args: anytype) OOM!void {
        return k.c.add(rule, resource, try std.fmt.allocPrint(k.a, format, args));
    }

    /// Paths are compared in one Unicode normalization form.
    pub fn norm(k: *Checker, path: []const u8) OOM![]const u8 {
        for (path) |ch| {
            if (ch >= 0x80) break;
        } else return path;
        // Its working memory must not stay in `k.a`.
        const form = try fold.nfdUtf8(k.gpa, path);
        defer k.gpa.free(form);
        return k.a.dupe(u8, form);
    }

    // ------------------------------------------------------- container

    fn container(k: *Checker) Error!void {
        if (k.epub.container.mimetype != .ok) try k.print(.mimetype, "mimetype", "{t}", .{k.epub.container.mimetype});
        const archive = &k.epub.archive;
        // §4.3.3: the mimetype entry has no extra field.
        if (k.epub.container.mimetype == .ok and archive.bytes.len > 30) {
            if (mem.readInt(u16, archive.bytes[28..30], .little) != 0) try k.add(.mimetype, "mimetype", "has an extra field");
        }
        if (k.epub3()) {
            try k.containerFile("META-INF/container.xml", "container");
            try k.containerFile("META-INF/signatures.xml", "signatures");
        }
    }

    /// §4.2.6.3.1 and §4.2.6.3.6. Elements of other namespaces are passed over,
    /// as the specification asks.
    fn containerFile(k: *Checker, path: []const u8, name: []const u8) Error!void {
        const ns = "urn:oasis:names:tc:opendocument:xmlns:container";
        const entry = k.epub.archive.find(path) orelse return;
        var diag: Diagnostic = .{};
        const bytes = k.epub.archive.read(k.gpa, entry, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return k.c.diagnostic(.unreadable, diag),
        };
        defer k.gpa.free(bytes);
        var doc = xmldoc.parse(k.gpa, bytes, path, k.limits, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return k.c.diagnostic(.document_malformed, diag),
        };
        defer doc.deinit();
        const root = doc.root;
        if (!root.name.is(ns, name)) return k.add(.container_file, path, "wrong root element");

        var children = root.elements();
        if (mem.eql(u8, name, "signatures")) {
            while (children.next()) |child| {
                if (child.name.is("http://www.w3.org/2000/09/xmldsig#", "Signature")) return;
            }
            return k.add(.container_file, path, "no Signature");
        }
        if (!mem.eql(u8, root.attr("version") orelse "", "1.0")) try k.add(.container_file, path, "version is not 1.0");
        var lists: usize = 0;
        while (children.next()) |child| {
            if (!mem.eql(u8, child.name.uri, ns)) continue;
            if (mem.eql(u8, child.name.local, "rootfiles")) {
                lists += 1;
                var files = child.elements();
                while (files.next()) |file| {
                    if (mem.eql(u8, file.name.uri, ns) and !mem.eql(u8, file.name.local, "rootfile")) try k.add(.container_file, path, file.name.local);
                }
            } else if (!mem.eql(u8, child.name.local, "links")) try k.add(.container_file, path, child.name.local);
        }
        if (lists != 1) try k.add(.container_file, path, "there must be one rootfiles");
    }

    /// §3.6: only audio, video, fonts and what scripts fetch may be outside the
    /// container. Some types are none of those however they are used; for the
    /// others the references say.
    fn remoteItems(k: *Checker) OOM!void {
        var documents_ = k.parsed.valueIterator();
        while (documents_.next()) |d| if (d.scripted) return;
        for (k.pkg.items) |*item| {
            if (item.location != .remote) continue;
            if (std.ascii.startsWithIgnoreCase(item.href, "data:") or std.ascii.startsWithIgnoreCase(item.href, "file:")) continue;
            for ([_][]const u8{ "application/xhtml+xml", "text/css", "image/jpeg", "image/png", "image/gif", "image/webp" }) |never| {
                if (!mem.eql(u8, item.media_type, never)) continue;
                // A reference to it may have said so already.
                for (k.c.findings.items) |f| {
                    if (f.rule == .remote_resource and mem.eql(u8, f.detail, item.href)) break;
                } else try k.add(.remote_resource, k.pkg.path, item.href);
            }
        }
    }

    /// §4.2.6.3.2: ids and the compression property.
    fn encryption(k: *Checker) Error!void {
        const path = encryption_xml.path;
        if (!k.epub3() or k.epub.encryption == null) return;
        var diag: Diagnostic = .{};
        const bytes = k.epub.archive.readByName(k.gpa, path, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return k.c.diagnostic(.unreadable, diag),
        };
        defer k.gpa.free(bytes);
        var doc = xmldoc.parse(k.gpa, bytes, path, k.limits, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return k.c.diagnostic(.document_malformed, diag),
        };
        defer doc.deinit();
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        try k.encryptionElement(&ids, doc.root);
    }

    fn encryptionElement(k: *Checker, ids: *std.StringHashMapUnmanaged(void), el: *const xmldoc.Element) OOM!void {
        if (k.c.truncated) return;
        const path = encryption_xml.path;
        if (el.attr("Id")) |id| try k.unique(ids, try k.a.dupe(u8, id), path);
        if (el.name.is("http://www.idpf.org/2016/encryption#compression", "Compression")) {
            const method = el.attr("Method") orelse "";
            if (!mem.eql(u8, method, "0") and !mem.eql(u8, method, "8")) try k.add(.property_value, path, "Compression Method");
            const length = std.fmt.parseInt(u64, el.attr("OriginalLength") orelse "", 10) catch 0;
            if (length == 0) try k.add(.property_value, path, "Compression OriginalLength");
        }
        var it = el.elements();
        while (it.next()) |child| try k.encryptionElement(ids, child);
    }

    /// §4.2.3.
    fn fileNames(k: *Checker) OOM!void {
        var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (k.epub.archive.entries) |e| {
            const name = e.name;
            if (e.name_problem) |p| {
                try k.print(.file_name, name, "{t}", .{p});
                continue;
            }
            var parts = mem.splitScalar(u8, mem.trimEnd(u8, name, "/"), '/');
            while (parts.next()) |part| {
                if (part.len > 255) try k.add(.file_name, name, "longer than 255 bytes");
                if (part.len != 0 and part[part.len - 1] == '.') try k.add(.file_name, name, "ends with a full stop");
                var view = std.unicode.Utf8View.init(part) catch continue;
                var it = view.iterator();
                while (it.nextCodepoint()) |ch| if (forbidden(ch)) {
                    try k.print(.file_name, name, "U+{X:0>4}", .{ch});
                    break;
                };
            }
            if (e.isDirectory()) continue;
            const folded = try fold.key(k.gpa, name);
            defer k.gpa.free(folded);
            const slot = try seen.getOrPut(k.a, folded);
            if (slot.found_existing) {
                try k.add(.file_name_collision, name, slot.value_ptr.*);
            } else {
                slot.key_ptr.* = try k.a.dupe(u8, folded);
                slot.value_ptr.* = name;
            }
        }
    }

    fn forbidden(ch: u21) bool {
        return switch (ch) {
            '"', '*', ':', '<', '>', '?', '\\', '|', 0x7f => true,
            0...0x1f, 0x80...0x9f => true,
            0xE000...0xF8FF, 0xFDD0...0xFDEF, 0xFFF0...0xFFFF => true,
            // A deprecated tag; other tags are used in emoji sequences.
            0xE0001 => true,
            // Supplementary private use, and the last two of each plane.
            0xF0000...0x10FFFF => true,
            else => ch >= 0x1FFFE and ch & 0xFFFE == 0xFFFE,
        };
    }

    // -------------------------------------------------------- metadata

    fn metadata(k: *Checker) OOM!void {
        const pkg = k.pkg;
        const path = pkg.path;
        for ([_][]const u8{ "identifier", "title", "language" }) |term| {
            var found = false;
            for (pkg.dc) |e| if (mem.eql(u8, e.term, term)) {
                found = true;
                if (e.value.len == 0) try k.print(.required_metadata, path, "empty dc:{s}", .{e.term});
            };
            if (!found) try k.print(.required_metadata, path, "no dc:{s}", .{term});
        }
        if (pkg.uniqueIdentifier() == null) try k.add(.unique_identifier, path, pkg.unique_identifier);
        if (k.epub3()) {
            var n: usize = 0;
            var modified = pkg.statements("http://purl.org/dc/terms/", "modified");
            while (modified.next()) |value| {
                n += 1;
                if (!k.isDateTime(value)) try k.add(.modified_date, path, value);
            }
            if (n != 1) try k.print(.modified_date, path, "{d} dcterms:modified", .{n});
        }

        var ids: std.StringHashMapUnmanaged(void) = .empty;
        for (pkg.dc) |e| try k.unique(&ids, e.id, path);
        for (pkg.metas) |e| try k.unique(&ids, e.id, path);
        for (pkg.links) |e| try k.unique(&ids, e.id, path);
        for (pkg.items) |e| try k.unique(&ids, e.id, path);
        for (pkg.spine) |e| try k.unique(&ids, e.id, path);

        // §5.5.6: a linked resource inside the container says what it is.
        if (k.epub3()) for (pkg.links) |link| {
            if (link.media_type.len != 0 or link.href.len == 0 or link.href[0] == '#') continue;
            const base = path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];
            if (try package.resolveHref(k.a, base, link.href) == .archive) try k.add(.property_value, path, "local link without media-type");
        };

        for (pkg.metas) |m| {
            if (m.property.len != 0 and m.value.len == 0) try k.add(.property_value, path, "meta property without a value");
            if (m.refines.len > 1 and m.refines[0] == '#' and !ids.contains(m.refines[1..]) and !try k.packageHasId(m.refines[1..]))
                try k.add(.missing_fragment, path, m.refines);
        }
    }

    /// Whether any element of the package document has this id (§5.5.3: a
    /// `refines` may point at any element of it, such as `package`, `manifest`,
    /// `spine` or a `collection`). The ids are read once, when first needed;
    /// if the document cannot be read again the id is taken as present.
    fn packageHasId(k: *Checker, id: []const u8) OOM!bool {
        if (k.opf_ids == null) {
            var found: std.StringHashMapUnmanaged(void) = .empty;
            const entry = k.epub.archive.find(k.pkg.path) orelse return true;
            var diag: Diagnostic = .{};
            const bytes = k.epub.archive.read(k.gpa, entry, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return true,
            };
            defer k.gpa.free(bytes);
            var doc = xmldoc.parse(k.gpa, bytes, k.pkg.path, k.limits, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return true,
            };
            defer doc.deinit();
            try k.collectIds(&found, doc.root);
            k.opf_ids = found;
        }
        return k.opf_ids.?.contains(id);
    }

    fn collectIds(k: *Checker, found: *std.StringHashMapUnmanaged(void), el: *const xmldoc.Element) OOM!void {
        if (el.attr("id")) |value| try found.put(k.a, try k.a.dupe(u8, value), {});
        var it = el.elements();
        while (it.next()) |child| try k.collectIds(found, child);
    }

    fn unique(k: *Checker, ids: *std.StringHashMapUnmanaged(void), id: []const u8, path: []const u8) OOM!void {
        if (id.len == 0) return;
        if ((try ids.getOrPut(k.a, id)).found_existing) try k.add(.duplicate_id, path, id);
    }

    pub fn isDateTime(_: *const Checker, value: []const u8) bool {
        const shape = "0000-00-00T00:00:00Z";
        if (value.len != shape.len) return false;
        for (value, shape) |v, s| {
            if (s == '0') {
                if (!std.ascii.isDigit(v)) return false;
            } else if (v != s) return false;
        }
        return true;
    }

    // -------------------------------------------------------- manifest

    fn manifest(k: *Checker) OOM!void {
        const pkg = k.pkg;
        const path = pkg.path;
        var covers: usize = 0;
        var navs: usize = 0;
        for (pkg.items, 0..) |*item, i| {
            if (item.id.len == 0 or item.href.len == 0 or item.media_type.len == 0) try k.add(.manifest_item, path, item.href);
            if (mem.indexOfScalar(u8, item.href, '#') != null) try k.add(.manifest_item, path, item.href);
            switch (item.location) {
                .archive => |p| {
                    const slot = try k.items.getOrPut(k.a, try k.norm(p));
                    if (slot.found_existing) try k.add(.duplicate_href, path, item.href) else slot.value_ptr.* = @intCast(i);
                    if (mem.eql(u8, p, pkg.path)) try k.add(.manifest_item, path, "lists the package document itself");
                    if (mem.startsWith(u8, p, "META-INF/")) try k.add(.manifest_item, path, "lists a file of META-INF");
                    if (try k.epub.archive.findNormalized(k.gpa, p) == null) try k.add(.missing_resource, path, p);
                },
                .remote => {
                    if (std.ascii.startsWithIgnoreCase(item.href, "data:") or std.ascii.startsWithIgnoreCase(item.href, "file:")) {
                        try k.add(.bad_url, path, item.href[0..5]);
                    } else {
                        // Whether it may be remote depends on how it is used.
                        const slot = try k.remote_items.getOrPut(k.a, withoutFragment(item.href));
                        if (slot.found_existing) try k.add(.duplicate_href, path, item.href) else slot.value_ptr.* = item.media_type;
                    }
                },
                .invalid => try k.add(.bad_url, path, item.href),
            }
            if (item.fallback.len != 0) try k.fallbackChain(item);
            var words = mem.tokenizeAny(u8, item.properties, " \t\r\n");
            while (words.next()) |word| {
                if (mem.indexOfScalar(u8, word, ':') != null) {
                    // The rendition vocabulary has nothing for manifest items.
                    if (mem.startsWith(u8, word, "rendition:")) try k.add(.property_value, path, word);
                    continue;
                }
                for ([_][]const u8{ "cover-image", "mathml", "nav", "remote-resources", "scripted", "svg", "switch", "data-nav", "dictionary", "glossary", "index", "search-key-map" }) |known| {
                    if (mem.eql(u8, word, known)) break;
                } else try k.add(.property_value, path, word);
            }
            if (item.hasProperty("cover-image")) {
                covers += 1;
                if (!mem.startsWith(u8, item.media_type, "image/")) try k.add(.cover_image, path, item.href);
            }
            if (item.hasProperty("nav")) {
                navs += 1;
                if (!mem.eql(u8, item.media_type, "application/xhtml+xml")) try k.add(.navigation_document, path, "is not XHTML");
            }
            if (item.media_overlay.len != 0) {
                const o = pkg.findItem(item.media_overlay);
                if (o == null or !mem.eql(u8, o.?.media_type, "application/smil+xml")) try k.add(.media_overlay, path, item.media_overlay);
            }
        }
        if (covers > 1) try k.add(.cover_image, path, "more than one");
        if (k.epub3() and navs != 1) try k.print(.navigation_document, path, "{d} items have the nav property", .{navs});

        try k.obfuscation();

        // Files the manifest does not mention.
        var packages: std.StringHashMapUnmanaged(void) = .empty;
        for (k.epub.container.rootfiles) |r| try packages.put(k.a, r.full_path, {});
        for (k.epub.archive.entries) |e| {
            if (e.isDirectory() or mem.startsWith(u8, e.name, "META-INF/") or mem.eql(u8, e.name, "mimetype")) continue;
            if (k.items.contains(try k.norm(e.name))) continue;
            const is_package = packages.contains(e.name);
            // Other renditions have manifests of their own.
            if (!is_package and k.epub.container.rootfiles.len == 1) try k.add(.unlisted_file, e.name, "");
        }
    }

    /// §4.4.5: only fonts are obfuscated. Needs the manifest map.
    fn obfuscation(k: *Checker) OOM!void {
        const enc = k.epub.encryption orelse return;
        if (!k.epub3()) return;
        for (enc.entries) |e| {
            if (!mem.eql(u8, e.algorithm, encryption_xml.idpf_obfuscation)) continue;
            const target = e.resource orelse continue;
            const i = k.items.get(try k.norm(target)) orelse continue;
            if (!isCoreFont(k.pkg.items[i].media_type)) try k.add(.property_value, encryption_xml.path, "obfuscated resource is not a core font");
        }
    }

    fn fallbackChain(k: *Checker, item: *const package.Item) OOM!void {
        var current = item;
        for (0..package.max_fallback_chain) |_| {
            if (current.fallback.len == 0) return;
            current = k.pkg.findItem(current.fallback) orelse return k.add(.fallback, k.pkg.path, current.fallback);
            if (current == item) break;
        }
        try k.add(.fallback, k.pkg.path, item.id);
    }

    /// §5.8.1: every `collection` has a role of NMTOKENs or absolute URLs with
    /// a fragment, and holds collections, links, or both in that order. What a
    /// role asks of its links is for the specification of that role.
    fn collections(k: *Checker) OOM!void {
        if (!k.epub3()) return;
        try k.collectionBasic(k.pkg.collections, 0);
        try k.collectionList(k.pkg.collections);
    }

    fn collectionList(k: *Checker, list: []const package.Collection) OOM!void {
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        try k.collectionLevel(list, null, 0, &keys);
    }

    /// Whether the role attribute names `role` among its tokens.
    fn hasRole(c: package.Collection, role: []const u8) bool {
        var roles = mem.tokenizeAny(u8, c.role, " \t\r\n");
        while (roles.next()) |r| if (mem.eql(u8, r, role)) return true;
        return false;
    }

    /// The manifest item a collection `link` names, if it names one in the
    /// publication.
    pub fn linkItem(k: *Checker, href: []const u8) OOM!?u32 {
        // `Package.dir` is the text direction, not the folder.
        const base = k.pkg.path[0 .. mem.lastIndexOfScalar(u8, k.pkg.path, '/') orelse 0];
        const where = try package.resolveHref(k.a, base, href);
        return switch (where) {
            .archive => |t| k.items.get(try k.norm(t)),
            else => null,
        };
    }

    fn isContentDocument(k: *Checker, i: u32) bool {
        const t = k.pkg.items[i].media_type;
        return mem.eql(u8, t, "application/xhtml+xml") or mem.eql(u8, t, "image/svg+xml");
    }

    /// The rules the extension specifications put on the roles they define:
    /// EPUB Indexes 1.0 §2.3.2.2 (`index`, `index-group`), EPUB Dictionaries
    /// and Search Key Maps 1.0 §2.5.1.3 (`dictionary`), EPUB Manifest Role
    /// §2.2 (`manifest`) and EPUB Previews 1.0 §3.4 (`preview`).
    fn collectionLevel(k: *Checker, list: []const package.Collection, parent: ?package.Collection, depth: u32, search_maps: *std.StringHashMapUnmanaged(void)) OOM!void {
        if (depth > 16) return;
        const path = k.pkg.path;
        var manifests: usize = 0;
        for (list) |c| {
            if (hasRole(c, "manifest")) manifests += 1;
        }
        if (manifests > 1) try k.add(.collection, path, "a collection holds more than one manifest collection");
        for (list) |c| {
            if (parent == null and hasRole(c, "manifest")) try k.add(.collection, path, "a manifest collection is not inside another collection");
            if (hasRole(c, "index-group") and (parent == null or !hasRole(parent.?, "index"))) try k.add(.collection, path, "an index-group is not inside an index collection");
            if (hasRole(c, "index")) {
                for (c.children) |child| if (!hasRole(child, "index-group")) try k.add(.collection, path, "a collection inside an index must have the role index-group");
            }
            if (hasRole(c, "index-group") and c.children.len != 0) try k.add(.collection, path, "an index-group holds a collection");
            if (hasRole(c, "index") or hasRole(c, "index-group")) {
                for (c.links) |href| {
                    const i = try k.linkItem(href) orelse continue;
                    if (!k.isContentDocument(i)) try k.print(.collection, path, "link '{s}' of an index is not a content document", .{shortened(href)});
                }
            }
            if (hasRole(c, "dictionary")) {
                if (c.children.len != 0) try k.add(.collection, path, "a dictionary collection holds a collection");
                var maps: usize = 0;
                for (c.links) |href| {
                    const i = try k.linkItem(href) orelse continue;
                    const item = k.pkg.items[i];
                    if (mem.eql(u8, item.media_type, "application/vnd.epub.search-key-map+xml")) {
                        maps += 1;
                        if (!item.hasProperty("search-key-map") or !item.hasProperty("dictionary")) try k.print(.collection, path, "search key map '{s}' lacks the properties search-key-map and dictionary", .{shortened(href)});
                        if ((try search_maps.getOrPut(k.a, try k.a.dupe(u8, item.href))).found_existing) try k.print(.collection, path, "search key map '{s}' is in two dictionaries", .{shortened(href)});
                    } else if (!k.isContentDocument(i)) {
                        try k.print(.collection, path, "link '{s}' of a dictionary is neither a content document nor its search key map", .{shortened(href)});
                    }
                }
                if (maps != 1) try k.add(.collection, path, "a dictionary collection needs exactly one search key map link");
            }
            if (hasRole(c, "manifest")) {
                if (c.children.len != 0) try k.add(.collection, path, "a manifest collection holds a collection");
                if (c.links.len == 0) try k.add(.collection, path, "a manifest collection has no link");
                for (c.links) |href| if ((try k.linkItem(href)) == null) try k.print(.collection, path, "manifest link '{s}' names no resource of the publication", .{shortened(href)});
            }
            if (hasRole(c, "preview")) {
                var has_manifest = false;
                for (c.children) |child| if (hasRole(child, "manifest")) {
                    has_manifest = true;
                };
                if (!has_manifest) try k.add(.collection, path, "a preview collection has no manifest collection");
                for (c.links) |href| {
                    if (mem.indexOf(u8, href, "#epubcfi(") != null) try k.print(.collection, path, "preview link '{s}' uses a canonical fragment identifier", .{shortened(href)});
                    const i = try k.linkItem(href) orelse {
                        try k.print(.collection, path, "preview link '{s}' names no resource of the publication", .{shortened(href)});
                        continue;
                    };
                    if (!k.isContentDocument(i)) try k.print(.collection, path, "preview link '{s}' is not a content document", .{shortened(href)});
                }
            }
            try k.collectionLevel(c.children, c, depth + 1, search_maps);
        }
    }

    fn collectionBasic(k: *Checker, list: []const package.Collection, depth: u32) OOM!void {
        if (depth > 16) return;
        const path = k.pkg.path;
        for (list) |c| {
            var roles = mem.tokenizeAny(u8, c.role, " \t\r\n");
            if (roles.peek() == null) try k.add(.collection, path, "has no role");
            while (roles.next()) |role| {
                if (!collectionRole(role)) try k.print(.collection, path, "role '{s}' is not an NMTOKEN or an absolute URL with a fragment", .{shortened(role)});
            }
            if (!c.well_formed) try k.print(.collection, path, "'{s}' does not hold collections and then links, one or more", .{shortened(c.role)});
            for (c.links) |href| if (href.len == 0) try k.add(.collection, path, "a link has no href");
            try k.collectionBasic(c.children, depth + 1);
        }
    }

    fn spine(k: *Checker) OOM!void {
        const pkg = k.pkg;
        const path = pkg.path;
        if (pkg.spine.len == 0) try k.add(.spine, path, "is empty");
        var linear = false;
        for (pkg.spine) |ref| {
            linear = linear or ref.linear;
            const i = ref.item orelse {
                try k.print(.spine, path, "no item has the id '{s}'", .{ref.idref});
                continue;
            };
            if ((try k.in_spine.getOrPut(k.a, i)).found_existing) try k.print(.spine, path, "'{s}' appears twice", .{ref.idref});
            const item = &pkg.items[i];
            if (item.location == .remote) try k.add(.remote_resource, path, item.href);
            // EPUB 2 also counts DTBook as a content document.
            if (!package.isContentDocument(item.media_type) and pkg.contentDocument(item) == null and
                !(!k.epub3() and mem.eql(u8, item.media_type, "application/x-dtbook+xml")))
                try k.print(.spine, path, "'{s}' is not a content document and has no fallback to one", .{ref.idref});
        }
        if (pkg.spine.len != 0 and !linear) try k.add(.spine, path, "no linear item");

        if (!k.epub3()) {
            var packages: usize = 0;
            for (k.epub.container.rootfiles) |r| packages += @intFromBool(mem.eql(u8, r.media_type, "application/oebps-package+xml"));
            if (packages > 1) try k.add(.property_value, "META-INF/container.xml", "EPUB 2 has one package document");
        }
        const base = path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];
        for (pkg.guide) |ref| {
            switch (try package.resolveHref(k.a, base, ref.href)) {
                .archive => |t| {
                    const i = k.items.get(try k.norm(t)) orelse {
                        try k.add(.undeclared_resource, path, ref.href);
                        continue;
                    };
                    if (!package.isContentDocument(pkg.items[i].media_type)) try k.add(.hyperlink_target, path, ref.href);
                },
                .remote, .invalid => try k.add(.bad_url, path, ref.href),
            }
        }

        if (pkg.spine_toc.len != 0) {
            const ncx = pkg.findItem(pkg.spine_toc);
            if (ncx == null or !mem.eql(u8, ncx.?.media_type, "application/x-dtbncx+xml")) try k.add(.ncx, path, "spine toc does not name an NCX item");
        } else if (!k.epub3()) try k.add(.ncx, path, "EPUB 2 requires spine toc");
    }

    fn layoutAndPrefixes(k: *Checker) OOM!void {
        const pkg = k.pkg;
        const path = pkg.path;
        const rendition = "http://www.idpf.org/vocab/rendition/#";
        const allowed = [_]struct { []const u8, []const []const u8 }{
            .{ "layout", &.{ "reflowable", "pre-paginated", "roll" } },
            .{ "orientation", &.{ "auto", "landscape", "portrait" } },
            .{ "spread", &.{ "auto", "none", "landscape", "portrait", "both" } },
            .{ "flow", &.{ "auto", "paginated", "scrolled-continuous", "scrolled-doc" } },
        };
        for (allowed) |property| {
            var it = pkg.statements(rendition, property[0]);
            var n: usize = 0;
            while (it.next()) |value| {
                n += 1;
                for (property[1]) |v| {
                    if (mem.eql(u8, v, value)) break;
                } else try k.add(.property_value, path, value);
            }
            if (n > 1) try k.add(.rendition, path, property[0]);
        }
        for (pkg.spine) |ref| {
            var counts: [4]u8 = @splat(0);
            var tokens = mem.tokenizeAny(u8, ref.properties, " \t\r\n");
            while (tokens.next()) |token| {
                try k.prefix(token);
                const name = pkg.referenceIn(token, rendition) orelse token;
                for ([_][]const u8{ "layout-", "orientation-", "spread-", "page-spread-" }, &counts) |p, *n| {
                    if (mem.startsWith(u8, name, p)) n.* +|= 1;
                }
            }
            // The prefixed and bare page-spread properties may both be given.
            for (counts[0..3]) |n| if (n > 1) try k.add(.rendition, path, ref.idref);
        }
        for (pkg.metas) |m| if (m.property.len != 0) try k.prefix(m.property);
        for (pkg.items) |item| {
            var tokens = mem.tokenizeAny(u8, item.properties, " \t\r\n");
            while (tokens.next()) |token| try k.prefix(token);
        }
    }

    fn prefix(k: *Checker, property: []const u8) OOM!void {
        const colon = mem.indexOfScalar(u8, property, ':') orelse return;
        if (k.pkg.vocabulary(property[0..colon]) == null) try k.add(.unknown_prefix, k.pkg.path, property);
    }

    // ------------------------------------------------------- documents

    /// Whether this is the item that stands for its file. A manifest may name
    /// one file any number of times; it is checked once.
    pub fn isFirst(k: *Checker, item: *const package.Item, i: usize) OOM!bool {
        if (item.location != .archive) return false;
        return k.items.get(try k.norm(item.location.archive)) == @as(u32, @intCast(i));
    }

    pub fn read(k: *Checker, item: *const package.Item) Error!?[]u8 {
        if (item.location != .archive or try k.epub.archive.findNormalized(k.gpa, item.location.archive) == null) return null;
        var diag: Diagnostic = .{};
        return k.epub.readItem(k.gpa, item, &diag) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // Protected resources are not a fault of the publication.
            error.Unsupported => null,
            else => {
                try k.c.diagnostic(.unreadable, diag);
                return null;
            },
        };
    }

    /// §3.9 and appendix B.
    fn doctype(k: *Checker, item: *const package.Item, bytes: []const u8) OOM!void {
        const allowed = [_]struct { []const u8, []const u8, []const u8 }{
            .{ "image/svg+xml", "-//W3C//DTD SVG 1.1//EN", "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd" },
            .{ "application/x-dtbncx+xml", "-//NISO//DTD ncx 2005-1//EN", "http://www.daisy.org/z3986/2005/ncx-2005-1.dtd" },
        };
        var prolog = content.Prolog.init(bytes);
        const text = while (prolog.next()) |found| {
            if (found == .doctype) break found.doctype;
        } else return;
        const path = item.location.archive;
        if (mem.indexOfScalar(u8, text, '[')) |open| {
            var subset = text[open..];
            while (mem.indexOf(u8, subset, "<!ENTITY")) |at| {
                const end = mem.indexOfScalarPos(u8, subset, at, '>') orelse subset.len;
                if (externalEntity(subset[at + "<!ENTITY".len .. end])) try k.add(.doctype, path, "external entity declaration");
                subset = subset[end..];
            }
        }
        // `name [PUBLIC "p" "s" | SYSTEM "s"] [subset]`
        var head = mem.trim(u8, text[0 .. mem.indexOfScalar(u8, text, '[') orelse text.len], " \t\r\n");
        const space = mem.indexOfAny(u8, head, " \t\r\n") orelse return;
        head = mem.trimStart(u8, head[space..], " \t\r\n");
        if (!mem.startsWith(u8, head, "PUBLIC") and !mem.startsWith(u8, head, "SYSTEM")) return;
        // HTML's own way of writing a plain doctype.
        if (mem.indexOf(u8, head, "about:legacy-compat") != null) return;
        for (allowed) |a| {
            if (mem.eql(u8, item.media_type, a[0]) and mem.indexOf(u8, head, a[1]) != null and mem.indexOf(u8, head, a[2]) != null) return;
        }
        try k.add(.doctype, path, "external identifier");
    }

    fn documents(k: *Checker) Error!void {
        // Parse everything first: links need the ids of their targets.
        for (k.pkg.items, 0..) |*item, i| {
            if (!package.isContentDocument(item.media_type) or !try k.isFirst(item, i)) continue;
            if (k.kept >= max_kept) {
                k.c.truncated = true;
                break;
            }
            const bytes = try k.read(item) orelse continue;
            defer k.gpa.free(bytes);
            var diag: Diagnostic = .{};
            var parsed = content.parse(k.gpa, bytes, item.location.archive, k.limits, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try k.c.diagnostic(.document_malformed, diag);
                    continue;
                },
            };
            defer parsed.deinit();
            var d: Document = .{ .has_viewport = parsed.viewport != null };
            if (k.epub3()) try k.doctype(item, bytes);
            var scratch = std.heap.ArenaAllocator.init(k.gpa);
            defer scratch.deinit();
            try k.scan(&d, &scratch, parsed.document.root, null, item.location.archive);
            // The data navigation document's are checked with it.
            if (k.epub3() and !item.hasProperty("data-nav")) try k.regionNavs(parsed.document.root, item.location.archive);
            d.references = try k.copy(parsed.references);
            k.kept += d.references.len + d.ids.count();
            try k.parsed.put(k.a, @intCast(i), d);
        }

        for (k.pkg.items, 0..) |*item, i| {
            if (k.parsed.get(@intCast(i))) |d| {
                var remote = false;
                for (d.references) |ref| {
                    try k.reference(item.location.archive, ref);
                    if (ref.location == .remote and ref.kind != .link and k.remote_items.contains(withoutFragment(ref.href))) remote = true;
                }
                if (k.epub3()) try k.properties(item, d, remote);
            }
            if (mem.eql(u8, item.media_type, "text/css") and try k.isFirst(item, i)) {
                const bytes = try k.read(item) orelse continue;
                defer k.gpa.free(bytes);
                var diag: Diagnostic = .{};
                var sheet = content.parseStylesheet(k.gpa, bytes, item.location.archive, k.limits, &diag) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        try k.c.diagnostic(.document_malformed, diag);
                        continue;
                    },
                };
                defer sheet.deinit();
                if (k.epub3()) {
                    // UTF-16 starts with a byte order mark; else a label.
                    const label = "@charset \"";
                    if (mem.startsWith(u8, bytes, label)) {
                        const rest = bytes[label.len..];
                        const value = rest[0 .. mem.indexOfScalar(u8, rest, '"') orelse 0];
                        if (!std.ascii.eqlIgnoreCase(value, "utf-8") and !std.ascii.eqlIgnoreCase(value, "utf-16"))
                            try k.add(.css, item.location.archive, "encoding is not UTF-8 or UTF-16");
                    }
                    try k.styleSheet(bytes, item.location.archive);
                }
                var remote = false;
                for (sheet.references) |ref| {
                    try k.reference(item.location.archive, ref);
                    if (ref.location == .remote and k.remote_items.contains(withoutFragment(ref.href))) remote = true;
                }
                if (k.epub3() and remote and !item.hasProperty("remote-resources"))
                    try k.add(.property_undeclared, item.location.archive, "remote-resources");
            }
            if (rasterSignature(item.media_type) != null and try k.isFirst(item, i)) {
                const bytes = try k.read(item) orelse continue;
                defer k.gpa.free(bytes);
                if (!mem.startsWith(u8, bytes, rasterSignature(item.media_type).?))
                    try k.add(.property_value, item.location.archive, "content is not of the declared type");
            }
        }

        // Fixed-layout pages say how big they are (§8.2.2.6).
        const global = rendering.global(k.pkg);
        // Many pages may share one fallback.
        var sized: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (k.pkg.spine) |*ref| {
            if (!k.epub3() or rendering.override(global, k.pkg, ref).layout != .pre_paginated) continue;
            // The page shown may be a fallback of the spine item.
            var i: u32 = ref.item orelse continue;
            for (0..package.max_fallback_chain) |_| {
                const item = &k.pkg.items[i];
                if ((try sized.getOrPut(k.a, i)).found_existing) break;
                if (k.parsed.get(i)) |d| {
                    if (!d.has_viewport) try k.add(.viewport, item.location.archive, "");
                    if (d.viewport_meta) |meta| {
                        if (!viewportSyntax(meta)) try k.add(.viewport, item.location.archive, "width and height are each one positive number");
                    }
                }
                if (item.fallback.len == 0) break;
                const next = k.pkg.findItem(item.fallback) orelse break;
                i = @intCast(next - k.pkg.items.ptr);
            }
        }
    }

    fn copy(k: *Checker, references: []const content.Reference) OOM![]const content.Reference {
        const out = try k.a.alloc(content.Reference, references.len);
        for (references, out) |r, *o| o.* = .{
            .kind = r.kind,
            .href = try k.a.dupe(u8, r.href),
            .location = switch (r.location) {
                .archive => |p| .{ .archive = try k.a.dupe(u8, p) },
                else => r.location,
            },
            .fragment = try k.a.dupe(u8, r.fragment),
        };
        return out;
    }

    /// Ids and the features a document uses. The depth is bounded by
    /// `Limits.max_xml_depth`.
    fn scan(k: *Checker, d: *Document, scratch: *std.heap.ArenaAllocator, el: *const xmldoc.Element, parent: ?*const xmldoc.Element, path: []const u8) OOM!void {
        if (el.attr("id") orelse el.attrNs(xmldoc.xml_namespace, "id")) |raw| {
            const id = mem.trim(u8, raw, " \t\r\n");
            const slot = try d.ids.getOrPut(k.a, id);
            if (slot.found_existing) {
                try k.add(.duplicate_id, path, id);
            } else slot.key_ptr.* = try k.a.dupe(u8, id);
        }
        const name = el.name.local;
        const html = mem.eql(u8, el.name.uri, content.xhtml_ns);
        const svg = mem.eql(u8, el.name.uri, content.svg_ns);
        if (mem.eql(u8, el.name.uri, mathml_ns) and mem.eql(u8, name, "math")) d.mathml = true;
        if (svg and mem.eql(u8, name, "svg")) d.svg = true;
        if ((html or svg) and mem.eql(u8, name, "script") and isJavaScript(el.attr("type") orelse "")) d.scripted = true;
        if (html and mem.eql(u8, name, "form")) d.scripted = true;
        if (el.name.is(ops_ns, "switch")) d.switches = true;
        if (k.epub3()) {
            try k.embedded(scratch, el, parent, path);
            if (html) {
                // HTML: where both are given they agree.
                if (el.attr("lang")) |lang| if (el.attrNs(xmldoc.xml_namespace, "lang")) |xml_lang| {
                    if (!std.ascii.eqlIgnoreCase(lang, xml_lang)) try k.add(.property_value, path, "lang and xml:lang differ");
                };
                if (mem.eql(u8, name, "meta") and d.viewport_meta == null and std.ascii.eqlIgnoreCase(el.attr("name") orelse "", "viewport"))
                    d.viewport_meta = try k.a.dupe(u8, el.attr("content") orelse "");
            }
            if ((html or svg) and mem.eql(u8, name, "style")) {
                const text = try el.textContent(scratch.allocator());
                try k.styleSheet(text, path);
            }
        }
        for (el.attributes) |attr| {
            // Event handler attributes.
            if (attr.name.uri.len == 0 and attr.name.local.len > 2 and mem.startsWith(u8, attr.name.local, "on")) d.scripted = true;
        }
        var it = el.elements();
        while (it.next()) |child| try k.scan(d, scratch, child, el, path);
    }

    /// Foreign resources need a fallback where they are shown (§3.3 to §3.5).
    /// Called for every element.
    fn embedded(k: *Checker, scratch: *std.heap.ArenaAllocator, el: *const xmldoc.Element, parent: ?*const xmldoc.Element, path: []const u8) OOM!void {
        const name = el.name.local;
        if (el.name.is(content.svg_ns, "image")) {
            if (el.attr("href") orelse el.attrNs("http://www.w3.org/1999/xlink", "href")) |url| try k.needs(scratch, path, url, .{});
            return;
        }
        if (el.name.is(mathml_ns, "math")) {
            if (el.attr("altimg")) |url| try k.needs(scratch, path, url, .{});
            return;
        }
        if (!mem.eql(u8, el.name.uri, content.xhtml_ns)) return;
        const in_picture = if (parent) |p| p.name.is(content.xhtml_ns, "picture") else false;
        if (mem.eql(u8, name, "img")) {
            const use: Use = .{ .manifest_fallback = !in_picture };
            if (el.attr("src")) |url| try k.needs(scratch, path, url, use);
            try k.candidates(scratch, path, el.attr("srcset") orelse "", use);
        } else if (mem.eql(u8, name, "source") and in_picture) {
            // A `type` lets the reader skip what it cannot show.
            if (el.attr("type") == null) {
                const use: Use = .{ .manifest_fallback = false };
                if (el.attr("src")) |url| try k.needs(scratch, path, url, use);
                try k.candidates(scratch, path, el.attr("srcset") orelse "", use);
            }
        } else if (mem.eql(u8, name, "input")) {
            if (std.ascii.eqlIgnoreCase(el.attr("type") orelse "", "image")) {
                if (el.attr("src")) |url| try k.needs(scratch, path, url, .{});
            }
        } else if (mem.eql(u8, name, "embed") or mem.eql(u8, name, "iframe")) {
            if (el.attr("src")) |url| try k.needs(scratch, path, url, .{});
        } else if (mem.eql(u8, name, "script")) {
            // Other types are data blocks, which are exempt.
            if (isJavaScript(el.attr("type") orelse "")) {
                if (el.attr("src")) |url| try k.needs(scratch, path, url, .{});
            }
        } else if (mem.eql(u8, name, "object")) {
            // Its content is shown if the object cannot be.
            for (el.children) |child| switch (child) {
                .element => |e| if (!mem.eql(u8, e.name.local, "param")) return,
                .text, .cdata => |t| if (mem.trim(u8, t, " \t\r\n").len != 0) return,
                else => {},
            };
            if (el.attr("data")) |url| try k.needs(scratch, path, url, .{});
        } else if (mem.eql(u8, name, "video") or mem.eql(u8, name, "audio")) {
            const video = name[0] == 'v';
            if (el.attr("poster")) |url| try k.needs(scratch, path, url, .{});
            if (el.attr("src")) |url| return k.needs(scratch, path, url, .{ .video = video });
            // One playable `source` is enough.
            var first: ?[]const u8 = null;
            var it = el.elements();
            while (it.next()) |child| {
                if (!child.name.is(content.xhtml_ns, "source")) continue;
                const url = child.attr("src") orelse continue;
                if (try k.playable(scratch, path, url, .{ .video = video })) return;
                first = first orelse url;
            }
            if (first) |url| try k.add(.foreign_resource, path, shortened(url));
        }
    }

    const Use = struct {
        /// Where a `video` element plays it, all but audio is exempt.
        video: bool = false,
        /// `picture` allows only core media types.
        manifest_fallback: bool = true,
    };

    fn candidates(k: *Checker, scratch: *std.heap.ArenaAllocator, path: []const u8, srcset: []const u8, use: Use) OOM!void {
        var it: content.Srcset = .{ .rest = srcset };
        while (it.next()) |url| {
            if (k.c.truncated) return;
            try k.needs(scratch, path, url, use);
            if (mem.startsWith(u8, url, "data:") and mem.endsWith(u8, url, ";base64")) return;
        }
    }

    fn needs(k: *Checker, scratch: *std.heap.ArenaAllocator, from: []const u8, url: []const u8, use: Use) OOM!void {
        if (!try k.playable(scratch, from, url, use)) try k.add(.foreign_resource, from, shortened(url));
    }

    /// Whether `url` can be shown or has a fallback that can. True when its
    /// type is not known: other rules report missing and unlisted resources.
    fn playable(k: *Checker, scratch: *std.heap.ArenaAllocator, from: []const u8, url: []const u8, use: Use) OOM!bool {
        _ = scratch.reset(.retain_capacity);
        if (std.ascii.startsWithIgnoreCase(url, "data:")) {
            // The media type with its parameters, as far as the comma.
            const type_ = url[5 .. mem.indexOfScalarPos(u8, url, 5, ',') orelse url.len];
            return type_.len == 0 or type_[0] == ';' or isCore(type_) or (use.video and !mem.startsWith(u8, type_, "audio/"));
        }
        const base = from[0 .. mem.lastIndexOfScalar(u8, from, '/') orelse 0];
        var item: *const package.Item = switch (try package.resolveHref(scratch.allocator(), base, url)) {
            .archive => |t| &k.pkg.items[k.items.get(try fold.nfdUtf8(scratch.allocator(), t)) orelse return true],
            .remote => {
                const type_ = k.remote_items.get(withoutFragment(url)) orelse return true;
                return isCore(type_) or isFont(type_) or (use.video and !mem.startsWith(u8, type_, "audio/"));
            },
            .invalid => return true,
        };
        for (0..package.max_fallback_chain) |_| {
            const type_ = item.media_type;
            if (isCore(type_) or isFont(type_) or (use.video and !mem.startsWith(u8, type_, "audio/"))) return true;
            if (!use.manifest_fallback or item.fallback.len == 0) return false;
            item = k.pkg.findItem(item.fallback) orelse return false;
        }
        return false;
    }

    /// §6.3.1.2.
    fn styleSheet(k: *Checker, text: []const u8, path: []const u8) OOM!void {
        var diag: Diagnostic = .{};
        var sheet = css.parse(.stylesheet, k.gpa, text, path, k.limits, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Reported where the sheet is read for its references.
            else => return,
        };
        defer sheet.deinit();
        try k.cssRules(sheet.value, path);
    }

    /// Recursion is bounded by the parser's nesting limit.
    fn cssRules(k: *Checker, rules: []const css.Rule, path: []const u8) OOM!void {
        for (rules) |rule| {
            if (k.c.truncated) return;
            for (rule.declarations) |d| {
                for ([_][]const u8{ "direction", "unicode-bidi" }) |property| {
                    if (std.ascii.eqlIgnoreCase(d.name, property)) try k.add(.css, path, property);
                }
            }
            try k.cssRules(rule.rules, path);
        }
    }

    fn isJavaScript(media_type: []const u8) bool {
        if (media_type.len == 0 or std.ascii.eqlIgnoreCase(media_type, "module")) return true;
        return std.ascii.findIgnoreCase(media_type, "javascript") != null or std.ascii.findIgnoreCase(media_type, "ecmascript") != null;
    }

    fn properties(k: *Checker, item: *const package.Item, d: Document, remote: bool) OOM!void {
        const svg_document = mem.eql(u8, item.media_type, "image/svg+xml");
        const used = [_]struct { []const u8, bool, bool }{
            .{ "scripted", d.scripted, true },
            .{ "svg", d.svg and !svg_document, !svg_document },
            .{ "mathml", d.mathml, true },
            .{ "remote-resources", remote, true },
            .{ "switch", d.switches, true },
        };
        for (used) |u| {
            const name, const uses, const applies = u;
            if (uses and !item.hasProperty(name)) try k.add(.property_undeclared, item.location.archive, name);
            // Scripts may fetch remote resources unseen.
            if (!uses and applies and item.hasProperty(name) and !(mem.eql(u8, name, "remote-resources") and d.scripted))
                try k.add(.property_unused, item.location.archive, name);
        }
    }

    fn reference(k: *Checker, from: []const u8, ref: content.Reference) OOM!void {
        if (ref.href.len == 0 and ref.kind == .css_url) return k.add(.bad_url, from, "empty url()");
        switch (ref.location) {
            .remote => {
                if (std.ascii.startsWithIgnoreCase(ref.href, "file:")) return k.add(.bad_url, from, "file: URL");
                if (std.ascii.startsWithIgnoreCase(ref.href, "data:")) {
                    if (ref.kind == .link) try k.add(.bad_url, from, "data: URL as a link");
                    return;
                }
                if (ref.kind == .link or ref.kind == .metadata) return;
                // Audio, video and fonts may be remote; they are still listed.
                const media_type = k.remote_items.get(withoutFragment(ref.href));
                const allowed = switch (ref.kind) {
                    .media => true,
                    // A font, which may even be SVG, but not a picture.
                    .css_url => media_type == null or !isRasterImage(media_type.?),
                    .other => media_type != null and (mem.startsWith(u8, media_type.?, "audio/") or mem.startsWith(u8, media_type.?, "video/")),
                    .link, .image, .stylesheet, .script => false,
                    .metadata => true,
                };
                if (!allowed) return k.add(.remote_resource, from, ref.href);
                if (media_type == null) try k.add(.undeclared_resource, from, ref.href);
            },
            .invalid => try k.add(.bad_url, from, ref.href),
            .archive => |target| {
                if (ref.href.len == 0) return;
                // A `?` after the `#` belongs to the fragment (RFC 3986 §3.5).
                if (mem.indexOfScalar(u8, withoutFragment(ref.href), '?') != null) try k.add(.bad_url, from, "query in a relative URL");
                if (try k.epub.archive.findNormalized(k.gpa, target) == null) return k.add(.missing_resource, from, ref.href);
                const i = k.items.get(try k.norm(target)) orelse {
                    if (!mem.eql(u8, target, k.pkg.path)) try k.add(.undeclared_resource, from, ref.href);
                    return;
                };
                if (ref.kind != .link) {
                    // Style sheets use `url(#...)` loosely; not checked.
                    if (ref.kind == .css_url) return;
                    return k.fragment(from, i, ref);
                }
                const item = &k.pkg.items[i];
                const dtbook = !k.epub3() and mem.eql(u8, item.media_type, "application/x-dtbook+xml");
                if (!dtbook and !package.isContentDocument(item.media_type) and k.pkg.contentDocument(item) == null) {
                    return k.add(.hyperlink_target, from, ref.href);
                }
                if (!k.in_spine.contains(i)) try k.add(.hyperlink_target, from, ref.href);
                if (!mem.eql(u8, from, item.location.archive)) try k.linked.put(k.a, i, {});
                try k.fragment(from, i, ref);
            },
        }
    }

    fn fragment(k: *Checker, from: []const u8, item: u32, ref: content.Reference) OOM!void {
        const d = k.parsed.get(item) orelse return;
        if (ref.fragment.len == 0) return;
        // Not element ids: CFI, media fragments and SVG views.
        for ([_][]const u8{ "epubcfi(", "svgView(", "t=", "xywh=", "xyn=", "xyr=", "xpointer(" }) |p| {
            if (mem.startsWith(u8, ref.fragment, p)) return;
        }
        const decoded = std.Uri.percentDecodeInPlace(try k.a.dupe(u8, ref.fragment));
        // `id=` is the media fragment's way of naming an element.
        if (d.ids.contains(decoded)) return;
        if (mem.startsWith(u8, decoded, "id=") and d.ids.contains(decoded[3..])) return;
        try k.add(.missing_fragment, from, ref.href);
    }

    /// A page outside the linear order must be reachable by a link.
    fn reachability(k: *Checker) OOM!void {
        var scripted = false;
        var values = k.parsed.valueIterator();
        while (values.next()) |d| scripted = scripted or d.scripted;
        for (k.pkg.spine) |ref| {
            const i = ref.item orelse continue;
            // Reading systems give access to the navigation document themselves.
            if (!ref.linear and k.epub3() and !scripted and !k.linked.contains(i) and !k.pkg.items[i].hasProperty("nav"))
                try k.add(.spine, k.pkg.path, "a non-linear item is not linked from anywhere");
        }
    }

    // ------------------------------------------------------ navigation

    fn navigation(k: *Checker) Error!void {
        var diag: Diagnostic = .{};
        var found: ?nav.Navigation = k.epub.navigation(k.gpa, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                try k.c.diagnostic(if (k.epub3()) .navigation_document else .ncx, diag);
                break :blk null;
            },
        };
        if (found) |*n| {
            defer n.deinit();
            const rule: validate.Rule = if (n.source == .ncx) .ncx else .navigation_document;
            if (n.toc.len == 0) try k.add(rule, k.pkg.path, "no table of contents");
            try k.labels(rule, n.toc);
            // Their links may point into the navigation document itself, so
            // only the text of each entry is looked at.
            try k.labelsOnly(rule, n.page_list);
            try k.labelsOnly(rule, n.landmarks);
            if (rule == .navigation_document) try k.landmarkTypes(n.landmarks);
        }
        try k.ncxDocument();
    }

    /// The data navigation document and its region-based navigation
    /// (EPUB Region-Based Navigation 1.0 §2 and §3).
    fn dataNavigation(k: *Checker) Error!void {
        var found: usize = 0;
        for (k.pkg.items) |*item| {
            if (!item.hasProperty("data-nav")) continue;
            found += 1;
            const path = k.pkg.path;
            if (found == 2) try k.add(.navigation_document, path, "more than one data-nav item");
            if (!mem.eql(u8, item.media_type, "application/xhtml+xml")) {
                try k.add(.navigation_document, path, "the data-nav item is not XHTML");
                continue;
            }
            const bytes = try k.read(item) orelse continue;
            defer k.gpa.free(bytes);
            var diag: Diagnostic = .{};
            // A fault of the XML is reported with the other documents'.
            var parsed = content.parse(k.gpa, bytes, item.location.archive, k.limits, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer parsed.deinit();
            // One pass over the references; each link is then looked up.
            var links: std.StringHashMapUnmanaged(content.Reference) = .empty;
            defer links.deinit(k.gpa);
            for (parsed.references) |ref| {
                if (ref.kind != .link or ref.location != .archive) continue;
                // The first of equal links is the one that counts.
                const slot = try links.getOrPut(k.gpa, ref.href);
                if (!slot.found_existing) slot.value_ptr.* = ref;
            }
            try k.dataNavs(parsed.document.root, item.location.archive, &links);
        }
    }

    fn dataNavs(k: *Checker, el: *const xmldoc.Element, path: []const u8, links: *const Links) OOM!void {
        if (el.name.is(content.xhtml_ns, "nav")) {
            const types = el.attrNs(ops_ns, "type") orelse return k.add(.navigation_document, path, "a data nav has no epub:type");
            var tokens = mem.tokenizeAny(u8, types, " \t\r\n");
            while (tokens.next()) |token| {
                if (!mem.eql(u8, token, "region-based")) continue;
                var children = el.elements();
                const list = children.next();
                if (list == null or !list.?.name.is(content.xhtml_ns, "ol") or children.next() != null)
                    return k.add(.navigation_document, path, "a region-based nav holds one ol");
                return k.regions(list.?, path, links);
            }
            // Components of other types are for whoever defines them.
            return;
        }
        var it = el.elements();
        while (it.next()) |child| try k.dataNavs(child, path, links);
    }

    fn regionNavs(k: *Checker, el: *const xmldoc.Element, path: []const u8) OOM!void {
        if (el.name.is(content.xhtml_ns, "nav")) {
            var tokens = mem.tokenizeAny(u8, el.attrNs(ops_ns, "type") orelse "", " \t\r\n");
            while (tokens.next()) |token| {
                if (!mem.eql(u8, token, "region-based")) continue;
                var children = el.elements();
                const list = children.next();
                if (list == null or !list.?.name.is(content.xhtml_ns, "ol") or children.next() != null)
                    try k.add(.navigation_document, path, "a region-based nav holds one ol");
                break;
            }
        }
        var it = el.elements();
        while (it.next()) |child| try k.regionNavs(child, path);
    }

    fn regions(k: *Checker, list: *const xmldoc.Element, path: []const u8, links: *const Links) OOM!void {
        const broken = "an item of a region-based nav is an a, or a span of two, and then perhaps an ol";
        var items = list.elements();
        while (items.next()) |li| {
            if (!li.name.is(content.xhtml_ns, "li")) {
                try k.add(.navigation_document, path, broken);
                continue;
            }
            var children = li.elements();
            const first = children.next() orelse {
                try k.add(.navigation_document, path, broken);
                continue;
            };
            if (first.name.is(content.xhtml_ns, "a")) {
                try k.region(first, path, links);
            } else if (first.name.is(content.xhtml_ns, "span")) {
                var halves = first.elements();
                var n: usize = 0;
                while (halves.next()) |a| {
                    if (!a.name.is(content.xhtml_ns, "a")) break try k.add(.navigation_document, path, broken);
                    try k.region(a, path, links);
                    n += 1;
                }
                if (n != 2) try k.add(.navigation_document, path, broken);
            } else try k.add(.navigation_document, path, broken);
            const inner = children.next() orelse continue;
            if (!inner.name.is(content.xhtml_ns, "ol") or children.next() != null) {
                try k.add(.navigation_document, path, broken);
            } else try k.regions(inner, path, links);
        }
    }

    /// The link of one region: into a fixed-layout document, with a fragment
    /// of the forms of §3.5 if it is one of theirs.
    fn region(k: *Checker, a: *const xmldoc.Element, path: []const u8, links: *const Links) OOM!void {
        const href = mem.trim(u8, a.attr("href") orelse return k.add(.navigation_document, path, "a region has no href"), " \t\r\n");
        const ref = links.get(href) orelse return;
        const target, const fragment_ = .{ ref.location.archive, ref.fragment };
        if (!regionSyntax(fragment_)) try k.add(.navigation_document, path, href);
        // A missing or unlisted file is reported as any link to one is.
        const i = k.items.get(try k.norm(target)) orelse return;
        if (!try k.fixedLayout(i)) try k.print(.navigation_document, path, "{s} is not in a fixed-layout document", .{shortened(href)});
    }

    /// Whether the item is in the spine and pre-paginated there. The answer
    /// for every item is worked out once.
    fn fixedLayout(k: *Checker, item: u32) OOM!bool {
        if (k.fixed == null) {
            const rendition = "http://www.idpf.org/vocab/rendition/#";
            var all = k.pkg.statements(rendition, "layout");
            const global = if (all.next()) |value| mem.eql(u8, value, "pre-paginated") else false;
            const table = try k.a.alloc(bool, k.pkg.items.len);
            @memset(table, false);
            // The first spine entry of an item decides.
            const seen = try k.a.alloc(bool, k.pkg.items.len);
            @memset(seen, false);
            for (k.pkg.spine) |ref| {
                const index = ref.item orelse continue;
                if (index >= seen.len or seen[index]) continue;
                seen[index] = true;
                table[index] = global;
                var tokens = mem.tokenizeAny(u8, ref.properties, " \t\r\n");
                while (tokens.next()) |token| {
                    const name = k.pkg.referenceIn(token, rendition) orelse token;
                    if (mem.eql(u8, name, "layout-pre-paginated")) {
                        table[index] = true;
                        break;
                    }
                    if (mem.eql(u8, name, "layout-reflowable")) {
                        table[index] = false;
                        break;
                    }
                }
            }
            k.fixed = table;
        }
        return item < k.fixed.?.len and k.fixed.?[item];
    }

    /// The NCX, also when a navigation document takes its place for reading.
    fn ncxDocument(k: *Checker) Error!void {
        const item = k.pkg.findItem(k.pkg.spine_toc) orelse return;
        const bytes = try k.read(item) orelse return;
        defer k.gpa.free(bytes);
        const path = item.location.archive;
        if (k.epub3()) try k.doctype(item, bytes);
        var diag: Diagnostic = .{};
        var doc = xmldoc.parse(k.gpa, bytes, path, k.limits, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return k.c.diagnostic(.ncx, diag),
        };
        defer doc.deinit();
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        const uid = k.pkg.uniqueIdentifier();
        try k.ncxElement(&ids, doc.root, path, if (uid) |u| u.value else null);
    }

    fn ncxElement(k: *Checker, ids: *std.StringHashMapUnmanaged(void), el: *const xmldoc.Element, path: []const u8, uid: ?[]const u8) OOM!void {
        if (k.c.truncated) return;
        if (el.attr("id")) |id| {
            if (id.len == 0 or std.ascii.isDigit(id[0]) or mem.indexOfScalar(u8, id, ' ') != null or mem.indexOfScalar(u8, id, ':') != null)
                try k.add(.ncx, path, "id is not a valid XML name");
            try k.unique(ids, try k.a.dupe(u8, id), path);
        }
        const name = el.name.local;
        if (mem.eql(u8, name, "meta") and mem.eql(u8, el.attr("name") orelse "", "dtb:uid")) {
            if (uid) |value| {
                if (!mem.eql(u8, mem.trim(u8, el.attr("content") orelse "", " \t\r\n"), value)) try k.add(.ncx, path, "dtb:uid differs from the package identifier");
            }
        }
        if (mem.eql(u8, name, "pageTarget")) {
            const kind = el.attr("type") orelse "";
            if (kind.len != 0 and !mem.eql(u8, kind, "front") and !mem.eql(u8, kind, "normal") and !mem.eql(u8, kind, "special"))
                try k.add(.ncx, path, "pageTarget type");
        }
        if (mem.eql(u8, name, "content")) {
            const src = try k.a.dupe(u8, el.attr("src") orelse "");
            const base = path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];
            const hash = mem.indexOfScalar(u8, src, '#');
            switch (try package.resolveHref(k.a, base, src)) {
                .archive => |t| try k.reference(path, .{ .kind = .link, .href = src, .location = .{ .archive = t }, .fragment = if (hash) |h| src[h + 1 ..] else "" }),
                .remote, .invalid => try k.add(.ncx, path, src),
            }
        }
        var it = el.elements();
        while (it.next()) |child| try k.ncxElement(ids, child, path, uid);
    }

    /// §7.4: every link of the landmarks nav has an `epub:type`.
    fn landmarkTypes(k: *Checker, nodes: []const nav.Node) OOM!void {
        for (nodes) |n| {
            if (n.kind.len == 0) try k.add(.navigation_document, k.pkg.path, "landmarks entry without epub:type");
            try k.landmarkTypes(n.children);
        }
    }

    fn labelsOnly(k: *Checker, rule: validate.Rule, nodes: []const nav.Node) OOM!void {
        for (nodes) |n| {
            if (rule == .navigation_document and n.label.len == 0) try k.add(rule, k.pkg.path, "entry without text");
            try k.labelsOnly(rule, n.children);
        }
    }

    fn labels(k: *Checker, rule: validate.Rule, nodes: []const nav.Node) OOM!void {
        for (nodes) |n| {
            if (rule == .navigation_document and n.label.len == 0) try k.add(rule, k.pkg.path, "entry without text");
            if (rule == .navigation_document and n.path == null and n.href.len != 0) try k.add(rule, k.pkg.path, "contents entry leaves the publication");
            try k.labels(rule, n.children);
        }
    }

    // -------------------------------------------------------- overlays

    fn overlays(k: *Checker) Error!void {
        // §9.3.4: one class name each, for the publication as a whole.
        for (k.pkg.metas) |m| {
            if (!mem.eql(u8, m.property, "media:active-class") and !mem.eql(u8, m.property, "media:playback-active-class")) continue;
            const value = mem.trim(u8, m.value, " \t\r\n");
            if (m.refines.len != 0 or value.len == 0 or value[0] == '.' or mem.indexOfAny(u8, value, " \t\r\n") != null)
                try k.add(.media_overlay, k.pkg.path, m.property);
        }
        const media = "http://www.idpf.org/epub/vocab/overlays/#";
        var any = false;
        var parsed_overlays: std.StringHashMapUnmanaged(void) = .empty;
        // Documents that the overlay they name does read.
        var read_by: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (k.pkg.items, 0..) |*item, index| {
            if (!mem.eql(u8, item.media_type, "application/smil+xml") or !try k.isFirst(item, index)) continue;
            any = true;
            const bytes = try k.read(item) orelse continue;
            defer k.gpa.free(bytes);
            const path = item.location.archive;
            var diag: Diagnostic = .{};
            var timing = @import("../smil.zig").parse(k.gpa, bytes, path, k.limits, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try k.c.diagnostic(.media_overlay, diag);
                    continue;
                },
            };
            defer timing.deinit();
            const base = path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];
            var remote_audio = false;
            for (timing.containers) |container_| {
                if (container_.textref.len != 0) try k.overlayText(k.a, base, path, container_.textref);
            }
            var scratch = std.heap.ArenaAllocator.init(k.gpa);
            defer scratch.deinit();
            for (timing.pars) |par| {
                if (k.c.truncated) break;
                _ = scratch.reset(.retain_capacity);
                if (par.text_src.len == 0) {
                    try k.add(.media_overlay, path, "par without text");
                } else {
                    const src = par.text_src;
                    try k.overlayText(scratch.allocator(), base, path, src);
                    // §9.3.5.1: the document names this overlay.
                    switch (try package.resolveHref(scratch.allocator(), base, src)) {
                        .archive => |t| if (k.items.get(try fold.nfdUtf8(scratch.allocator(), t))) |i| {
                            if (mem.eql(u8, k.pkg.items[i].media_overlay, item.id)) try read_by.put(k.a, i, {});
                            if (!mem.eql(u8, k.pkg.items[i].media_overlay, item.id)) try k.add(.media_overlay, k.pkg.path, "a document does not name the overlay that reads it");
                        },
                        .remote, .invalid => {},
                    }
                }
                for (par.clips) |clip| {
                    if (clip.begin_us != null and clip.end_us != null and clip.end_us.? <= clip.begin_us.?)
                        try k.add(.media_overlay, path, "clip ends before it begins");
                    switch (try package.resolveHref(scratch.allocator(), base, clip.src)) {
                        .archive => |t| if (try k.epub.archive.findNormalized(k.gpa, t) == null) {
                            try k.add(.missing_resource, path, clip.src);
                        } else if (k.items.get(try fold.nfdUtf8(scratch.allocator(), t))) |i| {
                            // §9.2.2: overlay audio is a core media type.
                            const type_ = k.pkg.items[i].media_type;
                            if (!mem.startsWith(u8, type_, "audio/") or !isCore(type_)) try k.add(.media_overlay, path, "audio is not a core media type");
                        } else try k.add(.undeclared_resource, path, clip.src),
                        .remote => {
                            remote_audio = true;
                            if (!k.remote_items.contains(withoutFragment(clip.src))) try k.add(.undeclared_resource, path, clip.src);
                        },
                        .invalid => try k.add(.bad_url, path, clip.src),
                    }
                }
            }
            try parsed_overlays.put(k.a, item.id, {});
            if (remote_audio and !item.hasProperty("remote-resources")) try k.add(.property_undeclared, path, "remote-resources");
            if (k.pkg.refinement(item.id, "media:duration") == null) try k.print(.media_overlay, k.pkg.path, "no media:duration for '{s}'", .{item.id});
        }
        for (k.pkg.items, 0..) |*item, i| {
            if (item.media_overlay.len == 0 or !parsed_overlays.contains(item.media_overlay)) continue;
            if (try k.isFirst(item, i) and !read_by.contains(@intCast(i))) try k.add(.media_overlay, k.pkg.path, "a document names an overlay that does not read it");
        }
        if (any) {
            var total = k.pkg.statements(media, "duration");
            if (total.next() == null) try k.add(.media_overlay, k.pkg.path, "no total media:duration");
        }
    }

    fn overlayText(k: *Checker, a: mem.Allocator, base: []const u8, from: []const u8, src: []const u8) OOM!void {
        const hash = mem.indexOfScalar(u8, src, '#');
        switch (try package.resolveHref(a, base, src)) {
            .archive => |t| {
                const i = k.items.get(try fold.nfdUtf8(a, t)) orelse return k.add(.missing_resource, from, src);
                try k.fragment(from, i, .{ .kind = .link, .href = src, .location = .{ .archive = t }, .fragment = if (hash) |h| src[h + 1 ..] else "" });
            },
            .remote, .invalid => try k.add(.bad_url, from, src),
        }
    }
};

/// The core media types of EPUB 3.3 §3.2, and what EPUBCheck 5.4's tests also
/// accept: AVIF, JPEG XL, `text/ecmascript`, and AAC or Opus in MP4.
/// A collection role: an NMTOKEN, or an absolute URL with a fragment.
/// `xywh=`, `xyr=` and `xyn=` fragments: an optional unit, then integers.
/// Other fragments are not looked at.
fn regionSyntax(fragment: []const u8) bool {
    const eq = mem.indexOfScalar(u8, fragment, '=') orelse return true;
    const kind = fragment[0..eq];
    const wywh = mem.eql(u8, kind, "xywh");
    const circle = mem.eql(u8, kind, "xyr");
    if (!wywh and !circle and !mem.eql(u8, kind, "xyn")) return true;
    var rest = fragment[eq + 1 ..];
    for ([_][]const u8{ "pixel:", "percent:" }) |unit| {
        if (mem.startsWith(u8, rest, unit)) {
            rest = rest[unit.len..];
            break;
        }
    }
    var n: usize = 0;
    var numbers = mem.splitScalar(u8, rest, ',');
    while (numbers.next()) |number| : (n += 1) {
        if (number.len == 0) return false;
        for (number) |c| if (!std.ascii.isDigit(c)) return false;
    }
    if (wywh) return n == 4;
    if (circle) return n == 3;
    return n >= 4 and n % 2 == 0;
}

fn collectionRole(role: []const u8) bool {
    var token = true;
    for (role) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_' or ch == ':' or ch >= 0x80)) token = false;
    }
    if (token) return true;
    // `scheme:...#fragment`, with no white space (the caller split on it).
    if (!std.ascii.isAlphabetic(role[0])) return false;
    const colon = mem.indexOfScalar(u8, role, ':') orelse return false;
    for (role[0..colon]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    const hash = mem.indexOfScalar(u8, role, '#') orelse return false;
    return hash > colon and hash + 1 < role.len;
}

/// `[%] name SYSTEM|PUBLIC ...` after `<!ENTITY`; any white space, including
/// line breaks, may separate the words (XML 1.0 §4.2).
fn externalEntity(declaration: []const u8) bool {
    const white = " \t\r\n";
    var rest = mem.trimStart(u8, declaration, white);
    if (mem.startsWith(u8, rest, "%")) rest = mem.trimStart(u8, rest[1..], white);
    rest = rest[mem.indexOfAny(u8, rest, white) orelse return false ..];
    rest = mem.trimStart(u8, rest, white);
    for ([_][]const u8{ "SYSTEM", "PUBLIC" }) |word| {
        if (!mem.startsWith(u8, rest, word)) continue;
        const after = rest[word.len..];
        if (after.len != 0 and mem.indexOfScalar(u8, white ++ "\"'", after[0]) != null) return true;
    }
    return false;
}

fn isCore(media_type: []const u8) bool {
    const semicolon = mem.indexOfScalar(u8, media_type, ';');
    const essence = mem.trim(u8, media_type[0 .. semicolon orelse media_type.len], " ");
    const parameters = if (semicolon) |s| media_type[s + 1 ..] else "";
    // For audio the codec is part of the type.
    if (std.ascii.eqlIgnoreCase(essence, "audio/ogg")) return codecsAre(parameters, &.{"opus"});
    if (std.ascii.eqlIgnoreCase(essence, "audio/mp4")) {
        if (mem.trim(u8, parameters, " ").len == 0) return true;
        return codecsAre(parameters, &.{ "mp4a", "aac", "opus" });
    }
    for ([_][]const u8{
        "image/gif",              "image/jpeg",             "image/png",       "image/svg+xml",
        "image/webp",             "audio/mpeg",             "text/css",        "application/xhtml+xml",
        "application/javascript", "application/ecmascript", "text/javascript", "application/x-dtbncx+xml",
        "application/smil+xml",   "image/avif",             "image/jxl",       "text/ecmascript",
    }) |core| if (std.ascii.eqlIgnoreCase(essence, core)) return true;
    return isCoreFont(essence);
}

/// Whether the `codecs` parameter among `parameters` (`;`-separated, the value
/// possibly quoted) names only codecs that start with one of `allowed`. A
/// `base64` marker of a data URL is ignored.
fn codecsAre(parameters: []const u8, allowed: []const []const u8) bool {
    var parts = mem.splitScalar(u8, parameters, ';');
    while (parts.next()) |part| {
        const text = mem.trim(u8, part, " \t");
        const equals = mem.indexOfScalar(u8, text, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(mem.trim(u8, text[0..equals], " \t"), "codecs")) continue;
        const value = mem.trim(u8, mem.trim(u8, text[equals + 1 ..], " \t"), "\"'");
        var codecs = mem.tokenizeAny(u8, value, ", ");
        var any = false;
        while (codecs.next()) |codec| {
            any = true;
            for (allowed) |a| {
                if (std.ascii.startsWithIgnoreCase(codec, a)) break;
            } else return false;
        }
        return any;
    }
    return false;
}

fn isCoreFont(media_type: []const u8) bool {
    for ([_][]const u8{ "font/ttf", "font/otf", "font/woff", "font/woff2", "application/font-sfnt", "application/vnd.ms-opentype", "application/font-woff" }) |core| {
        if (std.ascii.eqlIgnoreCase(media_type, core)) return true;
    }
    return false;
}

/// Any font is exempt from fallbacks (§3.4).
fn isFont(media_type: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(media_type, "font/") or std.ascii.findIgnoreCase(media_type, "font") != null;
}

/// §8.2.2.6: at most one width and one height, each a positive number or the
/// matching `device-` keyword.
fn viewportSyntax(meta: []const u8) bool {
    var seen: [2]bool = @splat(false);
    var it = mem.tokenizeAny(u8, meta, ",;");
    while (it.next()) |part| {
        const equals = mem.indexOfScalar(u8, part, '=') orelse continue;
        const key = mem.trim(u8, part[0..equals], " \t\r\n");
        const value = mem.trim(u8, part[equals + 1 ..], " \t\r\n");
        for ([_][]const u8{ "width", "height" }, [_][]const u8{ "device-width", "device-height" }, &seen) |name, keyword, *s| {
            if (!std.ascii.eqlIgnoreCase(key, name)) continue;
            if (s.*) return false;
            s.* = true;
            if (std.ascii.eqlIgnoreCase(value, keyword)) continue;
            for (value) |c| if (!std.ascii.isDigit(c) and c != '.' and c != '+') return false;
            const number = std.fmt.parseFloat(f64, value) catch return false;
            if (!(number > 0)) return false;
        }
    }
    return true;
}

fn rasterSignature(media_type: []const u8) ?[]const u8 {
    if (mem.eql(u8, media_type, "image/png")) return "\x89PNG";
    if (mem.eql(u8, media_type, "image/jpeg")) return "\xff\xd8\xff";
    if (mem.eql(u8, media_type, "image/gif")) return "GIF8";
    return null;
}

fn isRasterImage(media_type: []const u8) bool {
    return mem.startsWith(u8, media_type, "image/") and !mem.eql(u8, media_type, "image/svg+xml");
}

/// For a finding: a `data:` URL may be the whole document.
fn shortened(url: []const u8) []const u8 {
    var end: usize = @min(url.len, 80);
    while (end < url.len and end > 0 and url[end] & 0xc0 == 0x80) end -= 1;
    return url[0..end];
}

fn withoutFragment(url: []const u8) []const u8 {
    return url[0 .. mem.indexOfScalar(u8, url, '#') orelse url.len];
}

test "core audio types: codecs in any spelling" {
    const testing = std.testing;
    for ([_][]const u8{ "audio/ogg;codecs=opus", "audio/ogg; codecs=opus", "audio/ogg;codecs=\"opus\"", "audio/OGG;Codecs=Opus", "audio/mp4", "audio/mp4;codecs=mp4a.40.2", "audio/mp4; codecs=\"opus\"", "audio/mpeg", "image/png;base64" }) |good| {
        testing.expect(isCore(good)) catch |err| {
            std.debug.print("rejected: {s}\n", .{good});
            return err;
        };
    }
    for ([_][]const u8{ "audio/ogg", "audio/ogg;codecs=vorbis", "audio/ogg;codecs=\"opus,vorbis\"", "audio/ogg;base64", "audio/mp4;codecs=ac-3", "audio/x-foo" }) |bad| {
        testing.expect(!isCore(bad)) catch |err| {
            std.debug.print("accepted: {s}\n", .{bad});
            return err;
        };
    }
}

test "external entity declarations" {
    const testing = std.testing;
    try testing.expect(externalEntity(" e SYSTEM 'x'"));
    try testing.expect(externalEntity("\ne\n\tSYSTEM\n'x'"));
    try testing.expect(externalEntity(" % e PUBLIC \"p\" \"x\""));
    try testing.expect(externalEntity(" e SYSTEM\"x\""));
    try testing.expect(!externalEntity(" e 'SYSTEM x'"));
    try testing.expect(!externalEntity(" e \"x\""));
    try testing.expect(!externalEntity(" e SYSTEMS 'x'"));
    try testing.expect(!externalEntity(""));
    try testing.expect(!externalEntity(" e"));
}
