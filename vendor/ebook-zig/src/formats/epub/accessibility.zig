// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The accessibility metadata a package declares (EPUB Accessibility 1.1,
//! https://www.w3.org/TR/epub-a11y-11/). It reports the claims as written; it
//! does not check them against the content.

const package = @import("package.zig");

const schema = "http://schema.org/";
const dcterms = "http://purl.org/dc/terms/";
const a11y = "http://www.idpf.org/epub/vocab/package/a11y/#";

pub const Property = enum {
    access_mode,
    access_mode_sufficient,
    feature,
    hazard,
    summary,
    conforms_to,
    certified_by,
    certifier_credential,
    certifier_report,
};

/// Every value the package gives for `property`, in order: EPUB 3 `meta`,
/// the EPUB 2 `meta name/content` form, and `link` where that is used.
/// Nothing is allocated; the values belong to `pkg`.
pub fn values(pkg: *const package.Package, property: Property) package.Statements {
    return switch (property) {
        .access_mode => pkg.statements(schema, "accessMode"),
        .access_mode_sufficient => pkg.statements(schema, "accessModeSufficient"),
        .feature => pkg.statements(schema, "accessibilityFeature"),
        .hazard => pkg.statements(schema, "accessibilityHazard"),
        .summary => pkg.statements(schema, "accessibilitySummary"),
        .conforms_to => pkg.statements(dcterms, "conformsTo"),
        .certified_by => pkg.statements(a11y, "certifiedBy"),
        .certifier_credential => pkg.statements(a11y, "certifierCredential"),
        .certifier_report => pkg.statements(a11y, "certifierReport"),
    };
}

const std = @import("std");
const testing = std.testing;

test "meta, EPUB 2 meta and link forms; declared prefixes" {
    var pkg = try package.Package.parse(testing.allocator,
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" prefix="s: http://schema.org/">
        \\<metadata>
        \\ <meta property="schema:accessMode">textual</meta>
        \\ <meta property="s:accessMode">visual</meta>
        \\ <meta name="schema:accessMode" content="auditory"/>
        \\ <meta property="schema:accessMode" refines="#x">not-the-publication</meta>
        \\ <link rel="dcterms:conformsTo" href="http://example.com/c"/>
        \\</metadata><manifest/><spine/></package>
    , "p.opf", .{}, null);
    defer pkg.deinit();
    var modes = values(&pkg, .access_mode);
    for ([_][]const u8{ "textual", "visual", "auditory" }) |want| try testing.expectEqualStrings(want, modes.next().?);
    try testing.expect(modes.next() == null);
    var conforms = values(&pkg, .conforms_to);
    try testing.expectEqualStrings("http://example.com/c", conforms.next().?);
    var none = values(&pkg, .hazard);
    try testing.expect(none.next() == null);
}
