// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Configurable resource limits for untrusted publications (SPEC §6).
//!
//! Every default is far above what a real publication needs and far below what
//! exhausts a desktop machine. A consumer with tighter needs (an embedded
//! reader, a server) lowers them; nothing here can be disabled by the
//! publication itself.

/// Limits applied while opening and reading a publication.
pub const Limits = struct {
    /// Largest publication file accepted, in bytes.
    max_archive_bytes: u64 = 2 * gib,
    /// Most entries a ZIP central directory may list.
    max_archive_entries: u32 = 100_000,
    /// Longest entry name, in bytes.
    max_name_bytes: u32 = 4096,
    /// Largest single entry after decompression. The size a ZIP header
    /// declares is checked against this before anything is allocated.
    max_entry_bytes: u64 = 512 * mib,
    /// The most that one job may unpack, repeats included: opening a
    /// publication, validating it, or building its audio timeline. This bounds
    /// the work a book can cause by listing a huge resource many times.
    /// Reading resources of an open publication is not counted; each read is
    /// bounded by `max_entry_bytes`. A `zip.Archive` used directly counts
    /// every read unless sealed.
    max_inflated_bytes: u64 = 4 * gib,
    /// Most memory a CB7 comic keeps of its decompressed "solid" blocks, so
    /// that each page does not decompress all those before it again. 0 keeps
    /// nothing.
    max_solid_cache: u64 = 512 * mib,
    /// Largest compressed tar comic once unpacked. It is held whole in memory
    /// while the book is open.
    max_unpacked_tar: u64 = 512 * mib,
    /// XML nesting depth, forwarded to xml-zig's `max_depth`.
    max_xml_depth: u32 = 256,
    /// Largest XML document accepted, forwarded to xml-zig's `max_input_bytes`.
    max_xml_bytes: u64 = 64 * mib,
    /// Largest style sheet accepted. Real ones are far smaller; every byte can
    /// become a token, so this bounds the parser's memory.
    max_css_bytes: u64 = 4 * mib,
    /// Largest text of a MOBI or AZW3 book. Converting it takes up to some
    /// forty times as much memory.
    max_mobi_text: u64 = 64 * mib,
    /// Most memory one parse of CSS may ask for. A sheet of nothing but commas
    /// costs some hundred times its size.
    max_css_memory: u64 = 128 * mib,
    /// Deepest nesting of CSS blocks and functions; bounds recursion.
    max_css_depth: u32 = 128,

    /// Most metadata entries, manifest items, spine entries or guide
    /// references in one package document.
    max_package_entries: u32 = 100_000,
    /// Most segments (clips, or texts without audio) one audio timeline holds,
    /// and most navigation ids it records. Each costs some 150 bytes of memory
    /// kept for as long as the timeline lives, besides the SMIL being parsed
    /// (see docs/security.md). Real books have fewer than 30,000.
    max_timeline_segments: u32 = 262_144,
    /// Most references out of one content document, or entries in one table
    /// of contents.
    max_references: u32 = 200_000,

    const mib: u64 = 1024 * 1024;
    const gib: u64 = 1024 * mib;
};
