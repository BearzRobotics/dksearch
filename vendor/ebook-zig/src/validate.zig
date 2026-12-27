// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Checks a publication against rules of its format and says what is wrong
//! (SPEC §7, decision 0006). Reading is forgiving; this is where the rules are
//! applied.
//!
//! This is a subset of the rules, mostly EPUB's. A report without errors does
//! not mean the publication conforms. docs/standards.md says how it compares
//! with EPUBCheck's tests.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Category = diagnostics.Category;
const Limits = @import("limits.zig").Limits;
const detect = @import("detect.zig");
const zip = @import("zip.zig");
const shown = @import("text.zig");
const publication = @import("publication.zig");
const epub_rules = @import("validate/epub.zig");

pub const Severity = enum { @"error", warning };

pub const Rule = enum {
    unreadable,
    mimetype,
    file_name,
    file_name_collision,
    required_metadata,
    unique_identifier,
    modified_date,
    duplicate_id,
    manifest_item,
    duplicate_href,
    missing_resource,
    undeclared_resource,
    unlisted_file,
    remote_resource,
    bad_url,
    fallback,
    spine,
    navigation_document,
    ncx,
    cover_image,
    property_value,
    unknown_prefix,
    rendition,
    document_malformed,
    missing_fragment,
    hyperlink_target,
    property_undeclared,
    property_unused,
    viewport,
    media_overlay,
    foreign_resource,
    css,
    doctype,
    container_file,
    collection,
    extension,
    multiple_renditions,
    dictionary_type,

    pub const Info = struct {
        id: []const u8,
        severity: Severity,
        category: Category,
        message: []const u8,
        remedy: []const u8,
    };

    pub fn info(rule: Rule) Info {
        const e: Severity = .@"error";
        return switch (rule) {
            .unreadable => .{ .id = "EBZ-VAL-001", .severity = e, .category = .invalid_publication, .message = "the publication cannot be read", .remedy = "see the detail" },
            .mimetype => .{ .id = "EBZ-VAL-002", .severity = e, .category = .invalid_publication, .message = "the mimetype file is missing or not as OCF requires", .remedy = "make 'mimetype' the first entry, stored, holding application/epub+zip" },
            .file_name => .{ .id = "EBZ-VAL-003", .severity = e, .category = .invalid_publication, .message = "file name uses a forbidden character", .remedy = "rename the file" },
            .file_name_collision => .{ .id = "EBZ-VAL-004", .severity = e, .category = .invalid_publication, .message = "two file names differ only in case or Unicode normalization", .remedy = "rename one of them" },
            .required_metadata => .{ .id = "EBZ-VAL-005", .severity = e, .category = .invalid_publication, .message = "required metadata is missing or empty", .remedy = "add dc:identifier, dc:title and dc:language" },
            .unique_identifier => .{ .id = "EBZ-VAL-006", .severity = e, .category = .invalid_publication, .message = "unique-identifier does not name a dc:identifier", .remedy = "point it at the id of a dc:identifier" },
            .modified_date => .{ .id = "EBZ-VAL-007", .severity = e, .category = .invalid_publication, .message = "dcterms:modified must appear once as CCYY-MM-DDThh:mm:ssZ", .remedy = "add or correct the date" },
            .duplicate_id => .{ .id = "EBZ-VAL-008", .severity = e, .category = .invalid_publication, .message = "an id is used twice in one document", .remedy = "make ids unique" },
            .manifest_item => .{ .id = "EBZ-VAL-009", .severity = e, .category = .invalid_publication, .message = "manifest item is incomplete or its href is not allowed", .remedy = "give id, href without a fragment, and media-type" },
            .duplicate_href => .{ .id = "EBZ-VAL-010", .severity = e, .category = .invalid_publication, .message = "two manifest items name the same resource", .remedy = "list each resource once" },
            .missing_resource => .{ .id = "EBZ-VAL-011", .severity = e, .category = .missing_resource, .message = "referenced resource is not in the publication", .remedy = "add the file or remove the reference" },
            .undeclared_resource => .{ .id = "EBZ-VAL-012", .severity = e, .category = .invalid_publication, .message = "resource is used but not listed in the manifest", .remedy = "add a manifest item" },
            .unlisted_file => .{ .id = "EBZ-VAL-013", .severity = .warning, .category = .warning, .message = "file in the container is not listed in the manifest", .remedy = "list it or remove it" },
            .remote_resource => .{ .id = "EBZ-VAL-014", .severity = e, .category = .invalid_publication, .message = "this kind of resource may not be remote", .remedy = "put it inside the publication" },
            .bad_url => .{ .id = "EBZ-VAL-015", .severity = e, .category = .invalid_publication, .message = "URL is not allowed here", .remedy = "use a relative path inside the publication" },
            .fallback => .{ .id = "EBZ-VAL-016", .severity = e, .category = .invalid_publication, .message = "manifest fallback chain is broken or circular", .remedy = "point fallback at an existing item, without loops" },
            .spine => .{ .id = "EBZ-VAL-017", .severity = e, .category = .invalid_publication, .message = "spine breaks a rule", .remedy = "see the detail" },
            .navigation_document => .{ .id = "EBZ-VAL-018", .severity = e, .category = .invalid_publication, .message = "navigation document breaks a rule", .remedy = "see the detail" },
            .ncx => .{ .id = "EBZ-VAL-019", .severity = e, .category = .invalid_publication, .message = "NCX breaks a rule", .remedy = "see the detail" },
            .cover_image => .{ .id = "EBZ-VAL-020", .severity = e, .category = .invalid_publication, .message = "cover-image must be one image", .remedy = "mark one image item only" },
            .property_value => .{ .id = "EBZ-VAL-021", .severity = e, .category = .invalid_publication, .message = "attribute or property has a value that is not allowed", .remedy = "use one of the defined values" },
            .unknown_prefix => .{ .id = "EBZ-VAL-022", .severity = e, .category = .invalid_publication, .message = "property uses an undeclared prefix", .remedy = "declare it in the prefix attribute" },
            .rendition => .{ .id = "EBZ-VAL-023", .severity = e, .category = .invalid_publication, .message = "rendition property is repeated or conflicting", .remedy = "state each rendition property once" },
            .document_malformed => .{ .id = "EBZ-VAL-024", .severity = e, .category = .malformed_document, .message = "document is not well formed", .remedy = "correct the markup" },
            .missing_fragment => .{ .id = "EBZ-VAL-025", .severity = e, .category = .missing_resource, .message = "link points at an id that does not exist", .remedy = "correct the fragment" },
            .hyperlink_target => .{ .id = "EBZ-VAL-026", .severity = e, .category = .invalid_publication, .message = "hyperlink leads to something that is not part of the reading order", .remedy = "add the document to the spine" },
            .property_undeclared => .{ .id = "EBZ-VAL-027", .severity = e, .category = .invalid_publication, .message = "document uses a feature its manifest item does not declare", .remedy = "add the property to the item" },
            .property_unused => .{ .id = "EBZ-VAL-028", .severity = e, .category = .invalid_publication, .message = "manifest item declares a feature its document does not use", .remedy = "remove the property" },
            .viewport => .{ .id = "EBZ-VAL-029", .severity = e, .category = .invalid_publication, .message = "fixed-layout page does not give its size", .remedy = "add a viewport meta or an SVG viewBox" },
            .media_overlay => .{ .id = "EBZ-VAL-030", .severity = e, .category = .invalid_publication, .message = "media overlay breaks a rule", .remedy = "see the detail" },
            .foreign_resource => .{ .id = "EBZ-VAL-031", .severity = e, .category = .invalid_publication, .message = "resource is not a core media type and has no fallback", .remedy = "use a core media type or add a fallback" },
            .css => .{ .id = "EBZ-VAL-032", .severity = e, .category = .invalid_publication, .message = "style sheet breaks a rule", .remedy = "see the detail" },
            .doctype => .{ .id = "EBZ-VAL-033", .severity = e, .category = .invalid_publication, .message = "document type declaration is not allowed", .remedy = "remove the external identifier or entity declaration" },
            .container_file => .{ .id = "EBZ-VAL-034", .severity = e, .category = .invalid_publication, .message = "a file in META-INF breaks a rule", .remedy = "see the detail" },
            .collection => .{ .id = "EBZ-VAL-035", .severity = e, .category = .invalid_publication, .message = "a collection breaks a rule", .remedy = "see the detail" },
            .extension => .{ .id = "EBZ-VAL-036", .severity = e, .category = .invalid_publication, .message = "breaks a rule of the index, dictionary or preview specification", .remedy = "see the detail" },
            .multiple_renditions => .{ .id = "EBZ-VAL-037", .severity = e, .category = .invalid_publication, .message = "breaks a rule for multiple renditions", .remedy = "see the detail" },
            .dictionary_type => .{ .id = "EBZ-VAL-038", .severity = .warning, .category = .warning, .message = "holds dictionary parts but does not say it is a dictionary", .remedy = "add dc:type dictionary" },
        };
    }
};

pub const Finding = struct {
    rule: Rule,
    /// The file the finding is in; "" for the publication as a whole.
    resource: []const u8,
    /// What in particular; may be "".
    detail: []const u8,

    pub fn format(f: Finding, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const i = f.rule.info();
        try w.print("{t} {s}: {s}", .{ i.severity, i.id, i.message });
        if (f.resource.len != 0) try w.print(" ({s})", .{f.resource});
        if (f.detail.len != 0) try w.print(": {s}", .{f.detail});
    }
};

/// A report keeps this many findings, so a hostile file cannot make it huge.
/// Errors are kept in preference to warnings; the totals still count every
/// finding (`Report.count`).
pub const max_findings = 1000;

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    format: detect.Format,
    findings: []const Finding,
    /// More was found than `max_findings`; `findings` lacks some.
    truncated: bool,
    /// How many findings of each severity there were, kept or not.
    total_errors: usize,
    total_warnings: usize,

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// How many findings of `severity` were found, including those cut from
    /// `findings`.
    pub fn count(r: *const Report, severity: Severity) usize {
        return switch (severity) {
            .@"error" => r.total_errors,
            .warning => r.total_warnings,
        };
    }

    pub fn has(r: *const Report, rule: Rule) bool {
        for (r.findings) |f| if (f.rule == rule) return true;
        return false;
    }
};

/// Collects findings; used by the rule modules.
pub const Collector = struct {
    a: mem.Allocator,
    findings: std.ArrayList(Finding) = .empty,
    truncated: bool = false,
    total_errors: usize = 0,
    total_warnings: usize = 0,
    /// Warnings among `findings`, so a full list of errors is not searched.
    warnings_kept: usize = 0,

    pub fn add(c: *Collector, rule: Rule, resource: []const u8, detail: []const u8) mem.Allocator.Error!void {
        const is_error = rule.info().severity == .@"error";
        if (is_error) c.total_errors += 1 else c.total_warnings += 1;
        if (c.findings.items.len >= max_findings) {
            c.truncated = true;
            // An error takes the place of the last warning kept; the warning
            // was already counted.
            if (!is_error or c.warnings_kept == 0) return;
            c.warnings_kept -= 1;
            var i = c.findings.items.len;
            while (i > 0) : (i -= 1) {
                if (c.findings.items[i - 1].rule.info().severity == .warning) break;
            } else return;
            _ = c.findings.orderedRemove(i - 1);
        }
        // Both come from the book and are likely to be printed.
        const finding: Finding = .{ .rule = rule, .resource = try shown.clean(c.a, try c.a.dupe(u8, resource), .one), .detail = try shown.clean(c.a, try c.a.dupe(u8, detail), .one) };
        try c.findings.append(c.a, finding);
        if (!is_error) c.warnings_kept += 1;
    }

    pub fn diagnostic(c: *Collector, rule: Rule, d: Diagnostic) mem.Allocator.Error!void {
        const text = try std.fmt.allocPrint(c.a, "{f}", .{d});
        try c.add(rule, d.resource(), text);
    }
};

/// Validates the publication in `bytes`. A publication too broken to open is a
/// finding, not an error.
pub fn validate(gpa: mem.Allocator, bytes: []const u8, limits: Limits) error{OutOfMemory}!Report {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var c: Collector = .{ .a = arena.allocator() };
    var format = try detect.detect(gpa, bytes, limits);

    // An EPUB with a broken mimetype is still to be checked as an EPUB.
    if (format == .zip) {
        if (zip.Archive.open(gpa, bytes, limits, null)) |opened| {
            var archive = opened;
            defer archive.deinit();
            if (archive.find("META-INF/container.xml") != null) format = .epub;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    var diag: Diagnostic = .{};
    const outcome: Error!void = if (format == .epub)
        epub_rules.check(gpa, &c, bytes, limits, &diag)
    else
        checkOther(gpa, &c, bytes, limits, &diag);
    outcome catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (diag.code != null) try c.diagnostic(.unreadable, diag) else try c.add(.unreadable, "", @errorName(err));
        },
    };
    return .{ .arena = arena, .format = format, .findings = c.findings.items, .truncated = c.truncated, .total_errors = c.total_errors, .total_warnings = c.total_warnings };
}

/// Every format but EPUB: what reading it turns up.
fn checkOther(gpa: mem.Allocator, c: *Collector, bytes: []const u8, limits: Limits, diag: *Diagnostic) Error!void {
    var p = try publication.Publication.open(gpa, bytes, limits, diag);
    defer p.deinit();
    // Overlays are read one after another; the total stays bounded.
    if (p.containerArchive()) |a| a.metered = true;
    if (p.problem) |d| try c.diagnostic(.unreadable, d);
    // A comic need not say anything about itself.
    if (p.metadata.titles.len == 0 and p.source != .comic) try c.add(.required_metadata, "", "no title");
    try checkTargets(c, p.toc);
    try checkTargets(c, p.page_list);

    // Every resource must be there to be read.
    for (p.resources) |r| {
        const archive = switch (p.source) {
            .daisy3 => |*d| &d.archive,
            else => break,
        };
        if (r.local and try archive.findIgnoreCase(r.path) == null) try c.add(.missing_resource, r.path, "listed in the manifest");
    }
    // Overlays must parse.
    for (p.sections) |s| {
        const index = s.overlay orelse continue;
        var d: Diagnostic = .{};
        const data = p.read(gpa, index, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try c.diagnostic(.missing_resource, d);
                continue;
            },
        };
        defer gpa.free(data);
        var timing = @import("smil.zig").parse(gpa, data, p.resources[index].path, limits, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try c.diagnostic(.media_overlay, d);
                continue;
            },
        };
        timing.deinit();
    }
}

fn checkTargets(c: *Collector, nodes: []const publication.Node) mem.Allocator.Error!void {
    for (nodes) |n| {
        if (n.target == null and n.children.len == 0) try c.add(.missing_resource, "", n.label);
        try checkTargets(c, n.children);
    }
}
