// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! ebook-zig: standards-driven digital publication library.
//! See ai/SPEC.md for scope and docs/architecture.md for the current state.

pub const diagnostics = @import("diagnostics.zig");
pub const limits = @import("limits.zig");
pub const zip = @import("zip.zig");
pub const detect = @import("detect.zig");
pub const publication = @import("publication.zig");
pub const Publication = publication.Publication;
/// Content documents as blocks with computed styles (`Publication.blocks`).
pub const blocks = @import("blocks.zig");
pub const style = @import("style/style.zig");
pub const css = struct {
    pub const tokenizer = @import("css/tokenizer.zig");
    pub const parser = @import("css/parser.zig");
    pub const references = @import("css/references.zig");
};
pub const epub = struct {
    pub const ocf = @import("formats/epub/ocf.zig");
    pub const package = @import("formats/epub/package.zig");
    pub const nav = @import("formats/epub/nav.zig");
    pub const encryption = @import("formats/epub/encryption.zig");
    pub const obfuscation = @import("formats/epub/obfuscation.zig");
    pub const content = @import("formats/epub/content.zig");
    pub const rendering = @import("formats/epub/rendering.zig");
    pub const accessibility = @import("formats/epub/accessibility.zig");
    pub const Epub = @import("formats/epub/epub.zig").Epub;
};
pub const mobi = struct {
    pub const index = @import("formats/mobi/index.zig");
    pub const kf8 = @import("formats/mobi/kf8.zig");
    pub const palmdb = @import("formats/mobi/palmdb.zig");
    pub const markup = @import("formats/mobi/markup.zig");
    pub const huffcdic = @import("formats/mobi/huffcdic.zig");
    pub const Mobi = @import("formats/mobi/mobi.zig").Mobi;
};
pub const fb2 = @import("formats/fb2/fb2.zig");
pub const comic = @import("formats/comic/comic.zig");
pub const rar = @import("rar.zig");
pub const sevenz = @import("sevenz.zig");
pub const tar = @import("tar.zig");
pub const lzma = @import("lzma.zig");
/// Saved reading positions and highlights.
pub const position = @import("position.zig");
pub const smil = @import("smil.zig");
pub const playback = @import("playback.zig");
pub const validate = @import("validate.zig");
pub const daisy = struct {
    pub const smil = @import("smil.zig");
    pub const daisy3 = @import("formats/daisy/daisy3.zig");
    pub const resources = @import("formats/daisy/resources.zig");
    pub const bookmarks = @import("formats/daisy/bookmarks.zig");
    pub const distinfo = @import("formats/daisy/distinfo.zig");
    pub const ncc = @import("formats/daisy/ncc.zig");
    pub const Book = @import("formats/daisy/book.zig").Book;
};
pub const xmldoc = @import("xmldoc.zig");

pub const Diagnostic = diagnostics.Diagnostic;
pub const Code = diagnostics.Code;
pub const Category = diagnostics.Category;
pub const Error = diagnostics.Error;
pub const Limits = limits.Limits;
pub const Format = detect.Format;
pub const detectFormat = detect.detect;

test {
    _ = diagnostics;
    _ = limits;
    _ = zip;
    _ = detect;
    _ = css.tokenizer;
    _ = css.parser;
    _ = css.references;
    _ = epub.ocf;
    _ = epub.package;
    _ = epub.nav;
    _ = epub.encryption;
    _ = epub.obfuscation;
    _ = epub.content;
    _ = publication;
    _ = mobi.index;
    _ = mobi.kf8;
    _ = playback;
    _ = @import("position_test.zig");
    _ = @import("style/style_test.zig");
    _ = comic;
    _ = rar;
    _ = sevenz;
    _ = tar;
    _ = lzma;
    _ = @import("bzip2.zig");
    _ = @import("ppmd.zig");
    _ = @import("filters.zig");
    _ = @import("compressed.zig");
    _ = @import("formats/fb2/charset.zig");
    _ = @import("formats/fb2/fb2_test.zig");
    _ = @import("formats/comic/comic_test.zig");
    _ = validate;
    _ = @import("validate_test.zig");
    _ = @import("validate/extensions.zig");
    _ = @import("hardening_test.zig");
    _ = @import("unicode/fold.zig");
    _ = daisy.daisy3;
    _ = @import("publication_test.zig");
    _ = epub.rendering;
    _ = epub.accessibility;
    _ = @import("formats/epub/epub.zig");
    _ = mobi.palmdb;
    _ = mobi.markup;
    _ = mobi.huffcdic;
    _ = @import("formats/mobi/mobi.zig");
    _ = daisy.smil;
    _ = daisy.ncc;
    _ = daisy.resources;
    _ = daisy.bookmarks;
    _ = daisy.distinfo;
    _ = @import("formats/daisy/book.zig");
    _ = xmldoc;
    _ = @import("text.zig");
    _ = @import("blocks_test.zig");
    _ = @import("fuzz_test.zig");
    _ = @import("formats/mobi/split.zig");
}
