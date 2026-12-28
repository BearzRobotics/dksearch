//! Starting documents (docs/decisions/0121), as Word files dksearch writes itself: a Michigan pleading, an essay and
//! a book. What a person must fill in stands in square brackets. A project gives the title and the list of sources.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ziparchive = @import("ziparchive.zig");
const projects = @import("projects.zig");

pub const Kind = enum {
    pleading,
    essay,
    book,

    pub fn title(self: Kind) []const u8 {
        return switch (self) {
            .pleading => "Michigan pleading",
            .essay => "Essay",
            .book => "Book",
        };
    }
};

const Doc = struct {
    arena: Allocator,
    body: std.ArrayList(u8) = .empty,

    fn text(self: *Doc, s: []const u8) Allocator.Error!void {
        for (s) |c| switch (c) {
            '&' => try self.body.appendSlice(self.arena, "&amp;"),
            '<' => try self.body.appendSlice(self.arena, "&lt;"),
            '>' => try self.body.appendSlice(self.arena, "&gt;"),
            '\t' => try self.body.appendSlice(self.arena, "</w:t><w:tab/><w:t xml:space=\"preserve\">"),
            0...8, 10...0x1f => try self.body.append(self.arena, ' '),
            else => try self.body.append(self.arena, c),
        };
    }

    /// A paragraph in the named style.
    fn p(self: *Doc, look: []const u8, s: []const u8) Allocator.Error!void {
        try self.body.print(self.arena, "<w:p><w:pPr><w:pStyle w:val=\"{s}\"/></w:pPr><w:r><w:t xml:space=\"preserve\">", .{look});
        try self.text(s);
        try self.body.appendSlice(self.arena, "</w:t></w:r></w:p>");
    }

    fn pageBreak(self: *Doc) Allocator.Error!void {
        try self.body.appendSlice(self.arena, "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>");
    }
};

fn style(arena: Allocator, out: *std.ArrayList(u8), font: []const u8, id: []const u8, name: []const u8, paragraph: []const u8, run: []const u8) Allocator.Error!void {
    try out.print(arena, "<w:style w:type=\"paragraph\" w:styleId=\"{s}\"><w:name w:val=\"{s}\"/><w:qFormat/><w:pPr>{s}</w:pPr><w:rPr><w:rFonts w:ascii=\"{s}\" w:hAnsi=\"{s}\" w:cs=\"{s}\"/>{s}</w:rPr></w:style>", .{ id, name, paragraph, font, font, font, run });
}

fn styles(arena: Allocator, kind: Kind) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const font = if (kind == .book) "EB Garamond" else "Times New Roman";
    try out.print(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:styles xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii=\"{s}\" w:hAnsi=\"{s}\" w:cs=\"{s}\"/><w:sz w:val=\"{d}\"/></w:rPr></w:rPrDefault></w:docDefaults>", .{ font, font, font, @as(u32, if (kind == .book) 22 else 24) });
    const double = "<w:spacing w:line=\"480\" w:lineRule=\"auto\"/>";
    const body_paragraph = switch (kind) {
        .pleading, .essay => double ++ "<w:ind w:firstLine=\"720\"/>",
        .book => "<w:spacing w:line=\"264\" w:lineRule=\"auto\"/><w:ind w:firstLine=\"360\"/><w:jc w:val=\"both\"/>",
    };
    try style(arena, &out, font, "Normal", "Normal", "", "");
    try style(arena, &out, font, "Body", "Body Text", body_paragraph, "");
    try style(arena, &out, font, "Title", "Title", "<w:spacing w:before=\"240\" w:after=\"240\"/><w:jc w:val=\"center\"/>", "<w:b/><w:sz w:val=\"32\"/>");
    try style(arena, &out, font, "Centre", "Centered", "<w:jc w:val=\"center\"/>", "");
    try style(arena, &out, font, "Heading1", "heading 1", "<w:keepNext/><w:spacing w:before=\"240\" w:after=\"240\"/><w:jc w:val=\"center\"/><w:outlineLvl w:val=\"0\"/>", "<w:b/>");
    try style(arena, &out, font, "Heading2", "heading 2", "<w:keepNext/><w:spacing w:before=\"240\" w:after=\"120\"/><w:outlineLvl w:val=\"1\"/>", "<w:b/>");
    try style(arena, &out, font, "Caption", "Court Caption", "<w:tabs><w:tab w:val=\"left\" w:pos=\"720\"/><w:tab w:val=\"left\" w:pos=\"5040\"/></w:tabs>", "");
    try style(arena, &out, font, "Numbered", "Numbered Allegation", double ++ "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr>", "");
    try style(arena, &out, font, "Entry", "Bibliography", "<w:spacing w:after=\"240\"/><w:ind w:left=\"720\" w:hanging=\"720\"/>", "");
    try out.appendSlice(arena, "</w:styles>");
    return out.items;
}

const numbering = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:numbering xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:abstractNum w:abstractNumId=\"0\"><w:lvl w:ilvl=\"0\"><w:start w:val=\"1\"/><w:numFmt w:val=\"decimal\"/><w:lvlText w:val=\"%1.\"/><w:pPr><w:ind w:firstLine=\"720\"/></w:pPr></w:lvl></w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num></w:numbering>";

fn sources(d: *Doc, heading: []const u8, project: ?projects.Project) Allocator.Error!void {
    try d.p("Heading1", heading);
    const list = if (project) |p| p.sources else &.{};
    if (list.len == 0) try d.p("Entry", "[Sources]");
    for (list) |s| {
        const line = if (s.cite.len > 0 and !std.mem.eql(u8, s.cite, s.title)) try std.fmt.allocPrint(d.arena, "{s}. {s}.", .{ s.title, s.cite }) else try std.fmt.allocPrint(d.arena, "{s}.", .{s.title});
        try d.p("Entry", line);
    }
}

fn pleading(d: *Doc, name: []const u8) Allocator.Error!void {
    // The caption's parts are those of MCR 2.113(C)(1) and (2).
    try d.p("Centre", "STATE OF MICHIGAN");
    try d.p("Centre", "IN THE [NUMBER] JUDICIAL CIRCUIT COURT FOR THE COUNTY OF [COUNTY]");
    try d.p("Caption", "");
    try d.p("Caption", "[PLAINTIFF\u{2019}S NAME, and every other plaintiff],");
    try d.p("Caption", "\tPlaintiff,");
    try d.p("Caption", "v\t\tCase No. [year]-[number]-[case-type code]");
    try d.p("Caption", "\t\tHon. [judge, once one is assigned]");
    try d.p("Caption", "[DEFENDANT\u{2019}S NAME, and every other defendant],");
    try d.p("Caption", "\tDefendant.");
    try d.p("Caption", "_________________________________/");
    try d.p("Caption", "[Attorney\u{2019}s name (bar number), business address, telephone; or your own name, address and telephone if you have no attorney]");
    try d.p("Caption", "[Name and bar number of each other attorney who has appeared]");
    try d.p("Caption", "_________________________________/");
    try d.p("Title", if (name.len > 0) name else "[NAME OF THIS PLEADING]");
    try d.p("Body", "[In a complaint keep one of these two statements and delete the other (MCR 2.113(C)(2)):]");
    try d.p("Body", "There is no other pending or resolved civil action arising out of the transaction or occurrence alleged in the complaint.");
    try d.p("Body", "A civil action between these parties or other parties arising out of the transaction or occurrence alleged in the complaint has been previously filed in [court], where it was given docket number [number] and was assigned to Judge [name]. The action [remains] [is no longer] pending.");
    try d.p("Heading2", "PARTIES AND JURISDICTION");
    try d.p("Numbered", "[Plaintiff resides in \u{2026}]");
    try d.p("Numbered", "[Defendant \u{2026}]");
    try d.p("Heading2", "FACTS");
    try d.p("Numbered", "[One set of circumstances to a paragraph.]");
    try d.p("Heading2", "COUNT I \u{2014} [NAME OF THE CLAIM]");
    try d.p("Numbered", "[\u{2026}]");
    try d.p("Heading2", "RELIEF REQUESTED");
    try d.p("Body", "WHEREFORE, [the party] asks the Court to [\u{2026}].");
    try d.p("Normal", "");
    try d.p("Normal", "Date: __________                         ______________________________");
    try d.p("Normal", "                                                           [Name, bar number]");
}

/// The document as the bytes of a `.docx`.
pub fn make(arena: Allocator, kind: Kind, project: ?projects.Project) Allocator.Error![]const u8 {
    var d: Doc = .{ .arena = arena };
    const name = if (project) |p| p.title else "";
    switch (kind) {
        .pleading => try pleading(&d, ""),
        .essay => {
            try d.p("Title", if (name.len > 0) name else "[Title]");
            try d.p("Centre", "[Your name]");
            try d.p("Centre", "[Date]");
            try d.p("Body", "[Introduction: the question and what you hold.]");
            try d.p("Heading2", "[First point]");
            try d.p("Body", "[\u{2026}]");
            try d.p("Heading2", "The strongest objection");
            try d.p("Body", "[Put the other side as its best defender would, then answer it.]");
            try d.p("Heading2", "Conclusion");
            try d.p("Body", "[\u{2026}]");
            try d.pageBreak();
            try sources(&d, "Bibliography", project);
        },
        .book => {
            try d.p("Title", if (name.len > 0) name else "[Title]");
            try d.p("Centre", "[Author]");
            try d.pageBreak();
            try d.p("Centre", "Copyright \u{a9} [year] [author]");
            try d.pageBreak();
            try d.p("Heading1", "Contents");
            try d.p("Normal", "[Insert the table of contents here from your word processor: it reads the chapter headings.]");
            try d.pageBreak();
            for ([_][]const u8{ "Chapter 1", "Chapter 2" }) |chapter| {
                try d.p("Heading1", chapter);
                try d.p("Body", "[\u{2026}]");
                try d.pageBreak();
            }
            try sources(&d, "Sources", project);
        },
    }
    // Letter paper with inch margins; a book at 6 by 9 inches.
    const page = if (kind == .book) "<w:pgSz w:w=\"8640\" w:h=\"12960\"/><w:pgMar w:top=\"1080\" w:right=\"1080\" w:bottom=\"1080\" w:left=\"1080\" w:footer=\"720\"/>" else "<w:pgSz w:w=\"12240\" w:h=\"15840\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\" w:footer=\"720\"/>";
    const document = try std.mem.concat(arena, u8, &.{
        "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><w:body>",
        d.body.items,
        "<w:sectPr><w:footerReference w:type=\"default\" r:id=\"rIdF\"/>",
        page,
        "</w:sectPr></w:body></w:document>",
    });
    return ziparchive.storedZip(arena, &.{
        .{ "[Content_Types].xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/><Override PartName=\"/word/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml\"/><Override PartName=\"/word/numbering.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml\"/><Override PartName=\"/word/footer1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml\"/></Types>" },
        .{ "_rels/.rels", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/></Relationships>" },
        .{ "word/_rels/document.xml.rels", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rIdS\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/><Relationship Id=\"rIdN\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering\" Target=\"numbering.xml\"/><Relationship Id=\"rIdF\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer\" Target=\"footer1.xml\"/></Relationships>" },
        .{ "word/styles.xml", try styles(arena, kind) },
        .{ "word/numbering.xml", numbering },
        .{ "word/footer1.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:ftr xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:p><w:pPr><w:jc w:val=\"center\"/></w:pPr><w:fldSimple w:instr=\" PAGE \"><w:r><w:t>1</w:t></w:r></w:fldSimple></w:p></w:ftr>" },
        .{ "word/document.xml", document },
    });
}

test "each template is a Word file, filled from the project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: projects.Project = .{ .title = "Travel & <rights>", .sources = &.{.{ .id = 1, .title = "Crandall v. Nevada", .cite = "73 U.S. 35" }} };
    for ([_]Kind{ .pleading, .essay, .book }) |kind| {
        const file = try make(a, kind, p);
        try std.testing.expect(std.mem.startsWith(u8, file, "PK"));
        try std.testing.expect((std.mem.indexOf(u8, file, "Crandall v. Nevada. 73 U.S. 35.") != null) == (kind != .pleading));
        try std.testing.expect(std.mem.indexOf(u8, file, "<rights>") == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, try make(a, .pleading, null), "STATE OF MICHIGAN") != null);
}
