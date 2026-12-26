// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Parser options and the set of Markdown extensions.

/// Extensions beyond CommonMark. All are off by default, which gives plain
/// CommonMark 0.31.2. `gfm` turns on the GitHub Flavored Markdown ones.
pub const Extensions = packed struct {
    /// Pipe tables (GFM).
    tables: bool = false,
    /// `~text~` and `~~text~~` (GFM).
    strikethrough: bool = false,
    /// `- [ ] item` and `- [x] item` (GFM).
    task_lists: bool = false,
    /// Bare `https://...`, `www....` and e-mail addresses become links (GFM).
    autolinks: bool = false,
    /// Raw HTML for the nine tags GFM disallows (`<script>`, `<style>`, ...) is
    /// shown as text. This is not a sanitiser; see `html.Options.safe`.
    tagfilter: bool = false,
    /// `[^label]` references and `[^label]: text` definitions.
    footnotes: bool = false,
    /// A `---` ... `---` block at the very start is kept apart as front matter.
    front_matter: bool = false,
    /// `Term` followed by lines that start with `: definition`.
    definition_lists: bool = false,

    pub const gfm: Extensions = .{ .tables = true, .strikethrough = true, .task_lists = true, .autolinks = true, .tagfilter = true };
    /// Everything this library supports.
    pub const all: Extensions = .{
        .tables = true,
        .strikethrough = true,
        .task_lists = true,
        .autolinks = true,
        .tagfilter = true,
        .footnotes = true,
        .front_matter = true,
        .definition_lists = true,
    };
};

pub const Options = struct {
    /// Longest accepted input, in bytes, line endings included.
    max_bytes: usize = 64 * 1024 * 1024,
    /// Longest accepted line, in bytes, not counting its ending.
    max_line_bytes: usize = 4 * 1024 * 1024,
    /// Most nodes the tree may have. This is what bounds memory: allow about
    /// 250 bytes for each (about 1 GB at the default). Ordinary text needs one
    /// node for some tens of bytes, dense markup one for a few bytes.
    max_nodes: usize = 4_000_000,
    /// Most empty cells added, in the whole document, to table rows that are
    /// shorter than their header. Without a limit, memory grows with columns
    /// times rows. A table ends before the row that would pass the limit.
    max_padded_cells: usize = 512 * 1024,
    extensions: Extensions = .{},
};
