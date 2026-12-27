//! Conformance and robustness tests. Cases come from the XML 1.0 (Fifth
//! Edition) text, https://www.w3.org/TR/xml/ , with the production they test
//! named. The W3C XML conformance suite is not vendored; `zig build conformance`
//! runs it (see bench/conformance.zig).

const std = @import("std");
const xml = @import("root.zig");
const testing = std.testing;
const Io = std.Io;

fn drain(src: []const u8, options: xml.Options) xml.Error!void {
    var r: Io.Reader = .fixed(src);
    return drainReader(&r, options);
}

fn drainReader(r: *Io.Reader, options: xml.Options) xml.Error!void {
    var rd = xml.Reader.init(testing.allocator, r, options, null);
    defer rd.deinit();
    while (true) if (try rd.next() == .end_of_document) return;
}

const valid = [_][]const u8{
    "<a/>",
    "<a></a>",
    "<?xml version=\"1.0\"?><a/>",
    "<?xml version='1.0' encoding='utf-8' standalone='yes'?><a/>",
    "\xEF\xBB\xBF<a/>", // a UTF-8 byte order mark
    "<a b='1' c=\"2\"/>",
    "<a  b = '1'\n c\t=\t'2' />",
    "<a>text &lt;&gt;&amp;&quot;&apos; &#65;&#x41;&#x1F600;</a>",
    "<a><![CDATA[ <not> & markup ]]></a>",
    "<a><!-- a comment --></a>",
    "<a><?target some data?></a>",
    "<a><?target?></a>",
    "<!-- before --><a/><!-- after -->",
    "<?pi x?><a/><?pi y?>",
    "<!DOCTYPE a><a/>",
    "<!DOCTYPE a SYSTEM \"a.dtd\"><a/>",
    "<!DOCTYPE a [ <!ENTITY e \"v\"> <!-- ] > --> ]><a/>",
    "<a>\r\n</a>",
    "<é/>",
    "<日本語 属性='値'/>",
    "<a:b xmlns:a='urn:x'/>",
    "<a xmlns='urn:x'><b/></a>",
    "<a xmlns:p='urn:1'><b xmlns:p='urn:2'><p:c/></b></a>",
    "<a x:y='1' xmlns:x='urn:x'/>",
    "<a xml:lang='en'/>",
    "<a>]]</a>",
    "<a>]&gt;</a>",
    "<a>x]]&gt;y</a>",
    "<a b='>'/>",
    "<a b=\"'\"/>",
    "<a>\n\n</a>\n\n",
    "  \n<a/>  \n",
    "<?xml\tversion='1.0'\n\tencoding='UTF-8'?><a/>",
    "<?xml version='1.7'?><a/>", // legal in the fifth edition
    "<a:_1 xmlns:a='u'/>",
    "<a:\xC3\xA9 xmlns:a='u'/>",
    "<?xml version='1.0' encoding='US-ASCII'?><a b='&#233;'>&#xE9;</a>",
    "<!DOCTYPE a [ <!--> it's fine --> ]><a/>",
    "<!DOCTYPE a [ <!---> \" ] > --> ]><a/>",
    "<!DOCTYPE a [ <!----> ]><a/>",
    // A processing instruction may hold what would otherwise end the subset or open a string.
    "<!DOCTYPE a [ <?pi ] > \" ' ?> ]><a/>",
    "<!DOCTYPE a [ <?p?> <!ENTITY e '] >'> ]><a/>",
    "<!DOCTYPE\na\nPUBLIC '-//x//EN' 'a.dtd' [\n]\n><a/>",
};

const not_well_formed = [_]struct { src: []const u8, err: xml.Error }{
    .{ .src = "", .err = error.UnexpectedEof },
    .{ .src = "   ", .err = error.UnexpectedEof },
    .{ .src = "text", .err = error.InvalidSyntax },
    .{ .src = "<a>", .err = error.UnexpectedEof },
    .{ .src = "<a", .err = error.UnexpectedEof },
    .{ .src = "<a></b>", .err = error.MismatchedTag },
    .{ .src = "<a><b></a></b>", .err = error.MismatchedTag },
    .{ .src = "<a></a", .err = error.UnexpectedEof },
    .{ .src = "</a>", .err = error.InvalidSyntax },
    .{ .src = "<a/><b/>", .err = error.InvalidSyntax }, // two roots
    .{ .src = "<a/>text", .err = error.InvalidSyntax },
    .{ .src = "text<a/>", .err = error.InvalidSyntax },
    .{ .src = "<a b=1/>", .err = error.InvalidSyntax }, // unquoted value
    .{ .src = "<a b='1/>", .err = error.UnexpectedEof },
    .{ .src = "<a b='1' b='2'/>", .err = error.DuplicateAttribute },
    .{ .src = "<a b='<'/>", .err = error.InvalidSyntax },
    .{ .src = "<a b/>", .err = error.InvalidSyntax },
    .{ .src = "<a b='1'c='2'/>", .err = error.InvalidSyntax }, // no space between attributes
    .{ .src = "<1a/>", .err = error.InvalidName },
    .{ .src = "<a b$='1'/>", .err = error.InvalidName },
    .{ .src = "<a>&</a>", .err = error.UndefinedEntity },
    .{ .src = "<a>&unknown;</a>", .err = error.UndefinedEntity },
    .{ .src = "<a>&amp</a>", .err = error.UndefinedEntity },
    .{ .src = "<a>&#;</a>", .err = error.InvalidCharacterReference },
    .{ .src = "<a>&#xZ;</a>", .err = error.InvalidCharacterReference },
    .{ .src = "<a>&#0;</a>", .err = error.InvalidCharacterReference },
    .{ .src = "<a>&#xD800;</a>", .err = error.InvalidCharacterReference },
    .{ .src = "<a>&#x110000;</a>", .err = error.InvalidCharacterReference },
    .{ .src = "<a>]]></a>", .err = error.InvalidSyntax }, // production 14
    .{ .src = "<a><!-- a -- b --></a>", .err = error.InvalidSyntax }, // production 15
    .{ .src = "<a><!-- a ---></a>", .err = error.InvalidSyntax },
    .{ .src = "<a><!-- open</a>", .err = error.UnexpectedEof },
    .{ .src = "<a><![CDATA[ open</a>", .err = error.UnexpectedEof },
    .{ .src = "<a><?xml version='1.0'?></a>", .err = error.InvalidSyntax }, // declaration not at the start
    .{ .src = " <?xml version='1.0'?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<?xml?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<?xml version='2.0'?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<?xml version='1.1'?><a/>", .err = error.UnsupportedVersion },
    .{ .src = "<?xml version='1.'?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<?xml version='1.0' encoding='shift_jis'?><a/>", .err = error.UnsupportedEncoding },
    .{ .src = "<?xml version='1.0' encoding='utf-16'?><a/>", .err = error.UnsupportedEncoding }, // declared UTF-16 but read as UTF-8
    .{ .src = "\xEF\xBB\xBF<?xml version='1.0' encoding='iso-8859-1'?><a/>", .err = error.UnsupportedEncoding },
    .{ .src = "<?xml encoding='utf-8' version='1.0'?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<?xml version='1.0' standalone='maybe'?><a/>", .err = error.InvalidSyntax },
    .{ .src = "\xFE\xFF\x00<\x00a\x00/", .err = error.UnexpectedEof }, // UTF-16 cut short
    .{ .src = "\xFE\xFF\x00<\x00a\x00/\x00", .err = error.UnexpectedEof },
    .{ .src = "\xFF\xFE<\x00a\x00/\x00>\x00\x3d", .err = error.UnexpectedEof }, // half a code unit
    .{ .src = "\xFE\xFE<a/>", .err = error.UnsupportedEncoding },
    .{ .src = "\x00\x01", .err = error.UnsupportedEncoding },
    .{ .src = "<a>\x01</a>", .err = error.InvalidCharacter }, // production 2
    .{ .src = "<a>\xFF</a>", .err = error.InvalidCharacter },
    .{ .src = "<a>\xEF\xBF\xBE</a>", .err = error.InvalidCharacter },
    .{ .src = "<a x='\x02'/>", .err = error.InvalidCharacter },
    .{ .src = "<a><!-- \x03 --></a>", .err = error.InvalidCharacter },
    .{ .src = "<!DOCTYPE a><!DOCTYPE a><a/>", .err = error.InvalidSyntax },
    .{ .src = "<a><!DOCTYPE a></a>", .err = error.InvalidSyntax },
    .{ .src = "<a/><!DOCTYPE a>", .err = error.InvalidSyntax },
    .{ .src = "<p:a/>", .err = error.UnboundPrefix },
    .{ .src = "<a p:b='1'/>", .err = error.UnboundPrefix },
    .{ .src = "<a xmlns:p='urn:x' xmlns:q='urn:x' p:b='1' q:b='2'/>", .err = error.DuplicateAttribute },
    .{ .src = "<a xmlns:p=''/>", .err = error.InvalidSyntax },
    .{ .src = "<a xmlns:xmlns='urn:x'/>", .err = error.InvalidName },
    // Found by the W3C suite.
    .{ .src = "<?xml version=\"1.0\"encoding=\"UTF-8\"?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<?xml version=\"1.0\"standalone=\"yes\"?><a/>", .err = error.InvalidSyntax },
    .{ .src = "<:foo/>", .err = error.InvalidName },
    .{ .src = "<foo:/>", .err = error.InvalidName },
    .{ .src = "<a:b:c xmlns:a='urn:x' xmlns:b='urn:y'/>", .err = error.InvalidName },
    .{ .src = "<a xmlns:xml='urn:other'/>", .err = error.InvalidSyntax },
    .{ .src = "<a xmlns:yml='http://www.w3.org/XML/1998/namespace'/>", .err = error.InvalidSyntax },
    .{ .src = "<a xmlns:y='http://www.w3.org/2000/xmlns/'/>", .err = error.InvalidSyntax },
    .{ .src = "<?a:b data?><foo/>", .err = error.InvalidName },
    // Namespaces, "Reserved Prefixes and Namespace Names": W3C rmt-ns-e1.0-13c.
    .{ .src = "<xmlns:a/>", .err = error.InvalidName },
    .{ .src = "<!DOCTYPE foo [<!ELEMENT xmlns:foo EMPTY>]><xmlns:foo/>", .err = error.InvalidName },
    .{ .src = "<a:1b xmlns:a='u'/>", .err = error.InvalidName },
    .{ .src = "<a:-b xmlns:a='u'/>", .err = error.InvalidName },
    .{ .src = "<a:.b xmlns:a='u'/>", .err = error.InvalidName },
    .{ .src = "<a xmlns:1='u'/>", .err = error.InvalidName },
    .{ .src = "<a xmlns:p='u' p:\xC2\xB7='1'/>", .err = error.InvalidName }, // U+00B7 cannot start a name
    .{ .src = "<?xml version='1.0' encoding='US-ASCII'?><a>\xC3\xA9</a>", .err = error.InvalidCharacter },
    .{ .src = "<?xml version='1.0' encoding='us-ascii'?><a b='\xC3\xA9'/>", .err = error.InvalidCharacter },
    .{ .src = "<?xml version='1.0' encoding='us-ascii'?><\xC3\xA9/>", .err = error.InvalidCharacter },
    // The declaration itself is checked, though nothing in its internal subset is interpreted.
    .{ .src = "<!DOCTYPEa><a/>", .err = error.InvalidSyntax },
    .{ .src = "<!DOCTYPE><a/>", .err = error.InvalidSyntax },
    .{ .src = "<!DOCTYPE ><a/>", .err = error.InvalidSyntax },
    .{ .src = "<!DOCTYPE a [ ] junk ><a/>", .err = error.InvalidSyntax },
    .{ .src = "<!DOCTYPE a -- a comment -- []><a/>", .err = error.InvalidSyntax },
    .{ .src = "<!DOCTYPE SYSTEM \"x.dtd\"><a/>", .err = error.InvalidSyntax },
    .{ .src = "<!DOCTYPE a [ <!-- a -- b --> ]><a/>", .err = error.InvalidSyntax },
};

test "well-formed documents are accepted" {
    for (valid) |src| {
        errdefer std.debug.print("rejected: {s}\n", .{src});
        try drain(src, .{});
    }
}

test "not well-formed documents are refused with the right error" {
    for (not_well_formed) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.src});
        try testing.expectError(c.err, drain(c.src, .{}));
    }
}

test "without namespace processing prefixes are only names" {
    try drain("<p:a q:b='1'/>", .{ .namespaces = false });
    try testing.expectError(error.DuplicateAttribute, drain("<a b='1' b='2'/>", .{ .namespaces = false }));
}

test "without namespace processing a colon is part of the local name" {
    var doc = try xml.Document.parse(testing.allocator, "<p:r p:x='1' xmlns:p='u'><p:b></p:b></p:r>", .{ .reader = .{ .namespaces = false } }, null);
    defer doc.deinit();
    const b = doc.root.children[0].element;
    for ([_]xml.Name{ doc.root.name, b.name }) |n| {
        try testing.expectEqualStrings(n.qualified, n.local);
        try testing.expectEqualStrings("", n.prefix);
        try testing.expectEqualStrings("", n.uri);
    }
    try testing.expect(doc.root.attrNs("", "x") == null);
    try testing.expectEqualStrings("1", doc.root.attrNs("", "p:x").?);
    try testing.expect(doc.root.childNs("", "b") == null);
    var r: Io.Reader = .fixed("<p:a></p:a>");
    var rd = xml.Reader.init(testing.allocator, &r, .{ .namespaces = false }, null);
    defer rd.deinit();
    _ = try rd.next();
    try testing.expectEqualStrings("p:a", (try rd.next()).end_element.name.local);
}

test "DOCTYPE can be refused" {
    try testing.expectError(error.DoctypeNotAllowed, drain("<!DOCTYPE a><a/>", .{ .doctype = .reject }));
    try drain("<a/>", .{ .doctype = .reject });
}

test "entity declarations are never expanded (a billion-laughs document is only a document)" {
    const bomb =
        \\<!DOCTYPE lolz [
        \\ <!ENTITY lol "lol">
        \\ <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
        \\ <!ENTITY lol3 "&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;">
        \\]>
        \\<lolz>&lol3;</lolz>
    ;
    // The declarations are skipped and the reference is an error: nothing expands.
    try testing.expectError(error.UndefinedEntity, drain(bomb, .{}));
    try drain("<!DOCTYPE a [ <!ENTITY e \"x\"> ]><a/>", .{});
}

test "limits" {
    try testing.expectError(error.LimitExceeded, drain("<a><b><c/></b></a>", .{ .max_depth = 2 }));
    try drain("<a><b/></a>", .{ .max_depth = 2 });
    try testing.expectError(error.LimitExceeded, drain("<abcdefgh/>", .{ .max_name_bytes = 4 }));
    try testing.expectError(error.LimitExceeded, drain("<a x='1' y='2' z='3'/>", .{ .max_attributes = 2 }));
    try testing.expectError(error.LimitExceeded, drain("<a>0123456789</a>", .{ .max_token_bytes = 5 }));
    try testing.expectError(error.LimitExceeded, drain("<a x='0123456789'/>", .{ .max_token_bytes = 5 }));
    try testing.expectError(error.LimitExceeded, drain("<a>some text here</a>", .{ .max_input_bytes = 8 }));
    try drain("<a><?abcd x?></a>", .{ .max_name_bytes = 4 });
    try testing.expectError(error.LimitExceeded, drain("<a><?abcde x?></a>", .{ .max_name_bytes = 4 }));
    // Each kind of token gets exactly max_token_bytes of content, even content that looks
    // like the start of its terminator.
    for ([_][2][]const u8{ .{ "<a>", "</a>" }, .{ "<a><!--", "--></a>" }, .{ "<a><![CDATA[", "]]></a>" }, .{ "<a b='", "'/>" } }) |around| {
        var src_buf: [64]u8 = undefined;
        for ([_][]const u8{ "0123456789", "01234567]]", "012345678]" }) |ten| {
            if (std.mem.endsWith(u8, around[0], "CDATA[") and std.mem.endsWith(u8, ten, "]")) continue;
            try drain(try std.fmt.bufPrint(&src_buf, "{s}{s}{s}", .{ around[0], ten, around[1] }), .{ .max_token_bytes = 10 });
        }
        const eleven = try std.fmt.bufPrint(&src_buf, "{s}0123456789x{s}", .{ around[0], around[1] });
        try testing.expectError(error.LimitExceeded, drain(eleven, .{ .max_token_bytes = 10 }));
    }
    // A processing instruction's target and data share the limit.
    try drain("<a><?p 012345678?></a>", .{ .max_token_bytes = 10 });
    try testing.expectError(error.LimitExceeded, drain("<a><?p 0123456789?></a>", .{ .max_token_bytes = 10 }));
    // Namespace declarations in scope are counted over all open elements, and released again.
    const two: xml.Options = .{ .max_namespace_bindings = 2 };
    try drain("<a xmlns:p='u'><b xmlns:q='v'/><c xmlns:r='w'/></a>", two);
    try testing.expectError(error.LimitExceeded, drain("<a xmlns:p='u'><b xmlns:q='v'><c xmlns='w'/></b></a>", two));
    try drain("<a xmlns:p='u' xmlns:q='v' xmlns:r='w'/>", .{ .max_namespace_bindings = 2, .namespaces = false });
    // All the attributes of a tag together, not only each one.
    try drain("<a x='1234' y='5678'/>", .{ .max_tag_bytes = 11 });
    try testing.expectError(error.LimitExceeded, drain("<a x='1234' y='5678'/>", .{ .max_tag_bytes = 10 }));
    try testing.expectError(error.LimitExceeded, drain("<abcdefgh/>", .{ .max_tag_bytes = 7 }));
    // And all the namespace names of the open elements together ("p" + "1234" twice).
    const nested = "<a xmlns:p='1234'><b xmlns:q='5678'/><c xmlns:r='9012'/></a>";
    try drain(nested, .{ .max_namespace_bytes = 10 });
    try testing.expectError(error.LimitExceeded, drain(nested, .{ .max_namespace_bytes = 9 }));
    // Deeply nested input is refused, not a stack overflow.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..10000) |_| try deep.appendSlice(testing.allocator, "<a>");
    try testing.expectError(error.LimitExceeded, drain(deep.items, .{}));
}

test "line ends are normalized and positions are reported" {
    var r: Io.Reader = .fixed("<a>x\r\ny\rz</a>");
    var rd = xml.Reader.init(testing.allocator, &r, .{}, null);
    defer rd.deinit();
    _ = try rd.next();
    const t = try rd.next();
    try testing.expectEqualStrings("x\ny\nz", t.text);

    var diag: xml.Diagnostic = .{};
    var r2: Io.Reader = .fixed("<a>\n  <b>\n</c>");
    var rd2 = xml.Reader.init(testing.allocator, &r2, .{}, &diag);
    defer rd2.deinit();
    while (true) _ = rd2.next() catch break;
    try testing.expectEqual(@as(u32, 3), diag.line);
    try testing.expect(diag.message.len > 0);
}

test "errors are reported at the fault" {
    const cases = [_]struct { src: []const u8, err: xml.Error, line: u64, column: u64 }{
        // A bad character, not the end of the token or of the document that holds it.
        .{ .src = "<a>\x01\n\n\n</a>", .err = error.InvalidCharacter, .line = 1, .column = 4 },
        .{ .src = "<a>\n12\xFF\n</a>", .err = error.InvalidCharacter, .line = 2, .column = 3 },
        .{ .src = "<a>\xC3(</a>", .err = error.InvalidCharacter, .line = 1, .column = 4 },
        .{ .src = "<a>ab\xEF\xBF\xBE</a>", .err = error.InvalidCharacter, .line = 1, .column = 6 },
        .{ .src = "<a>\xED\xA0\x80</a>", .err = error.InvalidCharacter, .line = 1, .column = 4 },
        .{ .src = "<a b='x\x02y'/>", .err = error.InvalidCharacter, .line = 1, .column = 8 },
        .{ .src = "<a><!--\n\x03--></a>", .err = error.InvalidCharacter, .line = 2, .column = 1 },
        .{ .src = "<?xml version='1.0' encoding='us-ascii'?>\n<a>\xC3\xA9</a>", .err = error.InvalidCharacter, .line = 2, .column = 4 },
        // Names: the first character that does not belong.
        .{ .src = "<a b$='1'/>", .err = error.InvalidName, .line = 1, .column = 5 },
        .{ .src = "<1a/>", .err = error.InvalidName, .line = 1, .column = 2 },
        .{ .src = "<a>\n  <\xC3\xA9! />\n</a>", .err = error.InvalidName, .line = 2, .column = 6 },
        .{ .src = "<a><?p$ x?></a>", .err = error.InvalidName, .line = 1, .column = 7 },
        // Faults found once the whole tag is read point back at the name concerned.
        .{ .src = "<a\n  x='1'\n  x='2'\n>", .err = error.DuplicateAttribute, .line = 3, .column = 3 },
        .{ .src = "<a\n p:x='1'\n y='2'/>", .err = error.UnboundPrefix, .line = 2, .column = 2 },
        .{ .src = "<r><p:a\n\n/></r>", .err = error.UnboundPrefix, .line = 1, .column = 5 },
        .{ .src = "<a\n xmlns:p=''/>", .err = error.InvalidSyntax, .line = 2, .column = 2 },
        // Single bytes.
        .{ .src = "<a b='<'/>", .err = error.InvalidSyntax, .line = 1, .column = 7 },
        .{ .src = "<a b=1/>", .err = error.InvalidSyntax, .line = 1, .column = 6 },
        .{ .src = "<a>]]></a>", .err = error.InvalidSyntax, .line = 1, .column = 6 },
        .{ .src = "<a></b>", .err = error.MismatchedTag, .line = 1, .column = 6 },
        .{ .src = "<a/>\n x", .err = error.InvalidSyntax, .line = 2, .column = 2 },
        .{ .src = "<a/><b/>", .err = error.InvalidSyntax, .line = 1, .column = 6 },
        // Line ends count once, however they are written.
        .{ .src = "<a>\r\n\r\n\r  &x;</a>", .err = error.UndefinedEntity, .line = 4, .column = 3 },
        .{ .src = "<a>&#x4G;</a>", .err = error.InvalidCharacterReference, .line = 1, .column = 8 },
        // The XML declaration and the DOCTYPE are checked after they are read.
        .{ .src = "<?xml version='1.0'\n  standalone='maybe'?><a/>", .err = error.InvalidSyntax, .line = 2, .column = 15 },
        .{ .src = "<?xml version='2.0'?><a/>", .err = error.InvalidSyntax, .line = 1, .column = 16 },
        .{ .src = "<?xml version='1.0' encoding='ebcdic'?><a/>", .err = error.UnsupportedEncoding, .line = 1, .column = 31 },
        .{ .src = "<!DOCTYPE a [\n] junk><a/>", .err = error.InvalidSyntax, .line = 2, .column = 3 },
        // The end of the input: just past the last byte.
        .{ .src = "<a>\n<b>", .err = error.UnexpectedEof, .line = 2, .column = 4 },
        .{ .src = "<a", .err = error.UnexpectedEof, .line = 1, .column = 3 },
    };
    for (cases) |c| {
        var diag: xml.Diagnostic = .{};
        var r: Io.Reader = .fixed(c.src);
        var rd = xml.Reader.init(testing.allocator, &r, .{}, &diag);
        defer rd.deinit();
        const got: xml.Error = while (true) {
            const ev = rd.next() catch |e| break e;
            try testing.expect(ev != .end_of_document);
        };
        errdefer std.debug.print("case: {f} -> {f}\n", .{ std.zig.fmtString(c.src), diag });
        try testing.expectEqual(c.err, got);
        try testing.expectEqual(c.line, diag.line);
        try testing.expectEqual(c.column, diag.column);
    }
}

test "attribute whitespace is normalized, references are not" {
    var r: Io.Reader = .fixed("<a v='x\ty\nz&#10;w'/>");
    var rd = xml.Reader.init(testing.allocator, &r, .{}, null);
    defer rd.deinit();
    const e = try rd.next();
    try testing.expectEqualStrings("x y z\nw", e.start_element.attributes[0].value);
}

test "namespaces resolve through nested scopes and unwind" {
    var r: Io.Reader = .fixed("<a xmlns='urn:d' xmlns:p='urn:1'><b xmlns:p='urn:2' xmlns=''><p:c/></b><p:d/></a>");
    var rd = xml.Reader.init(testing.allocator, &r, .{}, null);
    defer rd.deinit();
    const a = (try rd.next()).start_element;
    try testing.expectEqualStrings("urn:d", a.name.uri);
    const b = (try rd.next()).start_element;
    try testing.expectEqualStrings("", b.name.uri); // xmlns="" undeclares the default
    const c = (try rd.next()).start_element;
    try testing.expect(c.name.is("urn:2", "c"));
    const c_end = (try rd.next()).end_element;
    try testing.expect(c_end.name.is("urn:2", "c"));
    const b_end = (try rd.next()).end_element;
    try testing.expect(b_end.name.is("", "b"));
    const d = (try rd.next()).start_element;
    try testing.expect(d.name.is("urn:1", "d")); // the outer binding is back
    _ = try rd.next();
    const a_end = (try rd.next()).end_element;
    try testing.expect(a_end.name.is("urn:d", "a"));
    try testing.expect(try rd.next() == .end_of_document);
}

test "a failed reader stays failed" {
    // Each of these fails with the element half set up; reading on used to panic.
    for ([_][]const u8{ "<a xmlns:p=''><b></b></a>", "<p:a><b></b></p:a>", "<a x='1' x='2'><b/></a>" }) |src| {
        var r: Io.Reader = .fixed(src);
        var rd = xml.Reader.init(testing.allocator, &r, .{}, null);
        defer rd.deinit();
        const first: xml.Error = while (true) {
            _ = rd.next() catch |e| break e;
        };
        for (0..8) |_| try testing.expectError(first, rd.next());
    }
}

fn drainTwice(gpa: std.mem.Allocator, src: []const u8) !void {
    var r: Io.Reader = .fixed(src);
    var rd = xml.Reader.init(gpa, &r, .{}, null);
    defer rd.deinit();
    while (true) {
        const ev = rd.next() catch |e| {
            try testing.expectError(e, rd.next());
            return e;
        };
        if (ev == .end_of_document) return;
    }
}

test "the reader survives any failed allocation, without leaking" {
    const entities_and_namespaces = "<?xml version='1.0'?><!DOCTYPE r><r xmlns='urn:d' xmlns:p='urn:p' a='1 &amp; 2'><p:b p:c='3' xmlns:q='urn:q'><q:d/>text &#65;<![CDATA[x]]><!--c--><?pi d?></p:b></r>";
    for ([_][]const u8{ sample, entities_and_namespaces }) |src|
        try testing.checkAllAllocationFailures(testing.allocator, drainTwice, .{src});
}

test "read and allocation failures fill the diagnostic too" {
    var buf: [8]u8 = undefined;
    var t = Trickle.init(&buf, "<a>\n<b/></a>", 1, 6);
    var diag: xml.Diagnostic = .{};
    var rd = xml.Reader.init(testing.allocator, &t.interface, .{}, &diag);
    defer rd.deinit();
    while (true) _ = rd.next() catch break;
    try testing.expectEqual(@as(u32, 2), diag.line);
    try testing.expectEqualStrings("the input could not be read", diag.message);

    // The reader on its own (the tree has a fallback of its own, which would hide a gap here).
    var no_memory = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var oom: xml.Diagnostic = .{};
    var source: Io.Reader = .fixed("<a/>");
    var starved = xml.Reader.init(no_memory.allocator(), &source, .{}, &oom);
    defer starved.deinit();
    try testing.expectError(error.OutOfMemory, starved.next());
    try testing.expectEqualStrings("out of memory", oom.message);
    try testing.expect(oom.line == 1 and oom.column >= 1);

    // Whichever allocation fails, in the reader or in the tree.
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index });
        var d: xml.Diagnostic = .{};
        var doc = xml.Document.parse(failing.allocator(), "<a x='1'><b>t</b></a>", .{}, &d) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            try testing.expectEqualStrings("out of memory", d.message);
            try testing.expect(d.line >= 1 and d.column >= 1);
            continue;
        };
        doc.deinit();
        break;
    }
    try testing.expect(index > 3);
}

test "positions count past 32 bits" {
    // Streaming 4 GiB is too slow for a unit test, so start the counters where they used to overflow.
    var diag: xml.Diagnostic = .{};
    var r: Io.Reader = .fixed("<a>   \n\n  </b>");
    var rd = xml.Reader.init(testing.allocator, &r, .{}, &diag);
    defer rd.deinit();
    rd.col = std.math.maxInt(u32) - 1;
    rd.line = std.math.maxInt(u32) - 1;
    while (true) _ = rd.next() catch break;
    try testing.expect(diag.line > std.math.maxInt(u32));
}

test "a character reference cannot go on for ever" {
    try drain("<a>&#0000065;</a>", .{ .max_token_bytes = 16 });
    try testing.expectError(error.LimitExceeded, drain("<a>&#000000000000000000065;</a>", .{ .max_token_bytes = 16 }));
}

test "max_input_bytes counts the bytes of the source, whatever the encoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "<a>12345</a>",
        "<a/>\r\n",
        "<a>\r\n\r\n</a>",
        "\xEF\xBB\xBF<a/>",
        "<?xml version='1.0' encoding='latin1'?><a>\xE9\xE9\xE9</a>",
        try utf16(a, "<a>12345</a>", true, true),
        try utf16(a, "<a>12345</a>", false, true),
        try utf16(a, "<a>\u{1F600}</a>", true, false),
        try utf16(a, "<a>\r\n</a>", false, false),
    }) |src| {
        errdefer std.debug.print("case: {any}\n", .{src});
        // Exactly the length of the document is enough; one byte less never is.
        try drain(src, .{ .max_input_bytes = src.len });
        try testing.expectError(error.LimitExceeded, drain(src, .{ .max_input_bytes = src.len - 1 }));
    }
}

/// A Reader that hands out `chunk` bytes at a time and can fail part-way.
const Trickle = struct {
    data: []const u8,
    pos: usize = 0,
    chunk: usize,
    fail_after: ?usize = null,
    interface: Io.Reader,

    fn init(buffer: []u8, data: []const u8, chunk: usize, fail_after: ?usize) Trickle {
        return .{ .data = data, .chunk = chunk, .fail_after = fail_after, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Trickle = @alignCast(@fieldParentPtr("interface", r));
        if (self.fail_after) |f| if (self.pos >= f) return error.ReadFailed;
        if (self.pos >= self.data.len) return error.EndOfStream;
        var n = @min(self.chunk, self.data.len - self.pos);
        if (self.fail_after) |f| n = @min(n, f - self.pos);
        n = @min(n, @backingInt(limit));
        try w.writeAll(self.data[self.pos..][0..n]);
        self.pos += n;
        return n;
    }
};

const sample =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!-- c --><root xmlns:x="urn:x" a="1"><x:item id='1'>one &amp; two</x:item>
    \\<![CDATA[raw]]><?pi data?><empty/>é日本</root>
;

/// Everything the reader reports, every field of every event, one event to a line.
fn transcript(gpa: std.mem.Allocator, src: *Io.Reader) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var rd = xml.Reader.init(gpa, src, .{}, null);
    defer rd.deinit();
    while (true) {
        const ev = try rd.next();
        try w.print("{s} depth={d}", .{ @tagName(ev), rd.depth() });
        switch (ev) {
            .xml_decl => |d| try w.print(" [{s}] [{s}] {?}", .{ d.version, d.encoding orelse "-", d.standalone }),
            .start_element => |e| {
                try w.print(" empty={}", .{e.empty});
                try printName(w, e.name);
                for (e.attributes) |a| {
                    try printName(w, a.name);
                    try w.print("=[{s}]", .{a.value});
                }
            },
            .end_element => |e| try printName(w, e.name),
            .text, .cdata, .comment, .doctype => |t| try w.print(" [{s}]", .{t}),
            .processing_instruction => |p| try w.print(" [{s}] [{s}]", .{ p.target, p.data }),
            .end_of_document => {},
        }
        try w.writeByte('\n');
        if (ev == .end_of_document) break;
    }
    return out.toOwnedSlice();
}

fn printName(w: *Io.Writer, n: xml.Name) !void {
    try w.print(" [{s}|{s}|{s}|{s}]", .{ n.qualified, n.prefix, n.local, n.uri });
}

/// Something of everything, with the things that straddle buffers: multi-byte and supplementary
/// characters, CR LF, references, and every kind of markup. No XML declaration, so that it can be
/// re-encoded.
const everything =
    "<!DOCTYPE r [ <!-- > --> <!ENTITY e \"]>\"> ]>\r\n<!--before--><?pi one?>\r\n" ++
    "<r xmlns='urn:d' xmlns:p='urn:p' a='1 &amp;\t&#x1F600;\r\n2'><p:b p:c='\u{e9}'>text\r\n\u{65e5}\u{672c} \u{1F600} &lt;&#65;]] ></p:b>\r" ++
    "<![CDATA[]]<>\r\n]]><!----><?q?><empty/></r>\r\n<!--after-->";

/// `src` read through a source that hands out `chunk` bytes at a time into a buffer of each size
/// must give exactly the events it gives when it is all in memory.
fn expectSameHoweverRead(src: []const u8, want: []const u8) !void {
    for ([_]usize{ 0, 1, 2, 3, 5, 16 }) |size| {
        for ([_]usize{ 1, 2, 3, 7, 64 }) |chunk| {
            errdefer std.debug.print("buffer {d}, chunk {d}\n", .{ size, chunk });
            var buf: [16]u8 = undefined;
            var t = Trickle.init(buf[0..size], src, chunk, null);
            const got = try transcript(testing.allocator, &t.interface);
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(want, got);
        }
    }
}

fn transcriptOf(src: []const u8) ![]u8 {
    var r: Io.Reader = .fixed(src);
    return transcript(testing.allocator, &r);
}

test "the result does not depend on how the input arrives" {
    for ([_][]const u8{ sample, everything }) |src| {
        const want = try transcriptOf(src);
        defer testing.allocator.free(want);
        try expectSameHoweverRead(src, want);
    }
}

test "the transcript the comparisons rest on records what was read" {
    const got = try transcriptOf("<p:a xmlns:p='u' k='v'>t</p:a>");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        \\start_element depth=1 empty=false [p:a|p|a|u] [xmlns:p|xmlns|p|http://www.w3.org/2000/xmlns/]=[u] [k||k|]=[v]
        \\text depth=1 [t]
        \\end_element depth=0 [p:a|p|a|u]
        \\end_of_document depth=0
        \\
    , got);
}

test "a read that fails part-way is reported, never a partial success" {
    var cut: usize = 1;
    while (cut < sample.len) : (cut += 5) {
        var buf: [8]u8 = undefined;
        var t = Trickle.init(&buf, sample, 3, cut);
        try testing.expectError(error.ReadFailed, drainReader(&t.interface, .{}));
    }
}

test "an unbuffered source works" {
    for ([_][]const u8{ sample, "\xFF\xFE<\x00a\x00/\x00>\x00", "<\x00a\x00/\x00>\x00", "\x00<\x00a\x00/\x00>" }) |src| {
        var t = Trickle.init(&.{}, src, 1, null);
        try drainReader(&t.interface, .{});
    }
    var failing = Trickle.init(&.{}, sample, 1, 10);
    try testing.expectError(error.ReadFailed, drainReader(&failing.interface, .{}));
    var none: Io.Reader = .{ .vtable = Io.Reader.failing.vtable, .buffer = &.{}, .seek = 0, .end = 0 };
    try testing.expectError(error.ReadFailed, drainReader(&none, .{}));
}

test "writer output reads back as the same tree" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var w = xml.Writer.init(testing.allocator, &aw.writer, .{});
    defer w.deinit();
    try w.declaration();
    try w.start("doc");
    try w.attribute("title", "a \"quoted\" <title> & more\ttab");
    try w.start("item");
    try w.text("5 < 6 && 7 > 3 \u{1F600}");
    try w.end();
    try w.start("empty");
    try w.end();
    try w.finish();

    var doc = try xml.Document.parse(testing.allocator, aw.written(), .{}, null);
    defer doc.deinit();
    try testing.expectEqualStrings("a \"quoted\" <title> & more\ttab", doc.root.attr("title").?);
    const text = try doc.root.child("item").?.textContent(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("5 < 6 && 7 > 3 \u{1F600}", text);
    try testing.expect(doc.root.child("empty") != null);
}

/// `text` as UTF-16, allocated from `a`.
fn utf16(a: std.mem.Allocator, text: []const u8, big: bool, bom: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (bom) try out.appendSlice(a, if (big) "\xFE\xFF" else "\xFF\xFE");
    var view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        var units: [2]u16 = undefined;
        var n: usize = 1;
        if (cp >= 0x10000) {
            units[0] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
            units[1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
            n = 2;
        } else units[0] = @intCast(cp);
        for (units[0..n]) |u| {
            const hi: u8 = @intCast(u >> 8);
            const lo: u8 = @intCast(u & 0xFF);
            try out.appendSlice(a, if (big) &[2]u8{ hi, lo } else &[2]u8{ lo, hi });
        }
    }
    return out.items;
}

fn firstText(src: []const u8, options: xml.Options) ![]u8 {
    var r: Io.Reader = .fixed(src);
    var rd = xml.Reader.init(testing.allocator, &r, options, null);
    defer rd.deinit();
    while (true) switch (try rd.next()) {
        .text => |t| return testing.allocator.dupe(u8, t),
        .end_of_document => return testing.allocator.dupe(u8, ""),
        else => {},
    };
}

test "UTF-16 documents are read, with or without a byte order mark" {
    const doc = "<?xml version='1.0' encoding='UTF-16'?><a>h\u{e9}llo \u{65e5}\u{672c} \u{1F600}</a>";
    const plain = "<a>h\u{e9}llo \u{65e5}\u{672c} \u{1F600}</a>";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ try utf16(a, doc, true, true), try utf16(a, doc, false, true), try utf16(a, plain, true, false), try utf16(a, plain, false, false) }) |src| {
        const t = try firstText(src, .{});
        defer testing.allocator.free(t);
        try testing.expectEqualStrings("h\u{e9}llo \u{65e5}\u{672c} \u{1F600}", t);
    }
    // A declaration that says UTF-8 on a UTF-16 document is a conflict.
    try testing.expectError(error.UnsupportedEncoding, drain(try utf16(a, "<?xml version='1.0' encoding='UTF-8'?><a/>", true, true), .{}));
    // The declared byte order must be the real one.
    for ([_]bool{ true, false }) |big| {
        const same = try utf16(a, if (big) "<?xml version='1.0' encoding='UTF-16BE'?><a/>" else "<?xml version='1.0' encoding='utf-16le'?><a/>", big, true);
        try drain(same, .{});
        const other = try utf16(a, if (big) "<?xml version='1.0' encoding='UTF-16LE'?><a/>" else "<?xml version='1.0' encoding='utf-16be'?><a/>", big, true);
        try testing.expectError(error.UnsupportedEncoding, drain(other, .{}));
    }
    // A lone surrogate is not a character.
    try testing.expectError(error.InvalidCharacter, drain("\xFE\xFF\x00<\x00a\x00>\xDC\x00\x00<\x00/\x00a\x00>", .{}));
    try testing.expectError(error.InvalidCharacter, drain("\xFE\xFF\x00<\x00a\x00>\xD8\x00\x00A\x00<\x00/\x00a\x00>", .{}));
}

test "ISO-8859-1 documents are converted to UTF-8" {
    const t = try firstText("<?xml version='1.0' encoding='ISO-8859-1'?><a>caf\xE9 \xA3 \xFF</a>", .{});
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("caf\u{e9} \u{a3} \u{ff}", t);
    // Names too, and the declaration's own spelling is not case sensitive.
    try drain("<?xml version='1.0' encoding='latin1'?><caf\xE9/>", .{});
}

test "windows-1252 documents are converted to UTF-8" {
    const t = try firstText("<?xml version='1.0' encoding='windows-1252'?><a>caf\xE9 \x80 \x93q\x94 \x85 \x81 \xA0</a>", .{});
    defer testing.allocator.free(t);
    // 0x81 is unassigned in Microsoft's table; like browsers, it becomes the C1 control U+0081.
    try testing.expectEqualStrings("caf\u{e9} \u{20ac} \u{201c}q\u{201d} \u{2026} \u{81} \u{a0}", t);
    // Spelled other ways, and in names, which must still be name characters afterwards.
    for ([_][]const u8{ "CP1252", "x-cp1252", "Windows-1252" }) |label| {
        var buf: [128]u8 = undefined;
        const doc = try std.fmt.bufPrint(&buf, "<?xml version='1.0' encoding='{s}'?><caf\xE9>\x92</caf\xE9>", .{label});
        const text = try firstText(doc, .{});
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("\u{2019}", text);
    }
    // A UTF-8 byte order mark or UTF-16 contradicts the declaration, as for ISO-8859-1.
    try testing.expectError(error.UnsupportedEncoding, drain("\xEF\xBB\xBF<?xml version='1.0' encoding='windows-1252'?><a/>", .{}));
    // Every byte converts and the result is the same however the input is read.
    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = if (i == '<' or i == '&' or i == '\r' or i < 0x20 or i == 0x7f) 'x' else @intCast(i);
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    try doc.appendSlice(testing.allocator, "<?xml version='1.0' encoding='windows-1252'?><a>");
    try doc.appendSlice(testing.allocator, &all);
    try doc.appendSlice(testing.allocator, "</a>");
    const want = try transcriptOf(doc.items);
    defer testing.allocator.free(want);
    try expectSameHoweverRead(doc.items, want);
}

test "XHTML entities are supplied on request only" {
    try testing.expectError(error.UndefinedEntity, drain("<a>&nbsp;</a>", .{}));
    const t = try firstText("<a>caf&eacute;&nbsp;&mdash;&alpha;&amp;&lt;</a>", .{ .entities = &xml.entities.xhtml });
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("caf\u{e9}\u{a0}\u{2014}\u{3b1}&<", t);
    try testing.expectError(error.UndefinedEntity, drain("<a>&bogus;</a>", .{ .entities = &xml.entities.xhtml }));
}

test "every encoding gives the same events, however the bytes arrive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try transcriptOf(everything);
    defer testing.allocator.free(want);
    for ([_]bool{ true, false }) |big| {
        for ([_]bool{ true, false }) |bom| {
            // Without a mark, UTF-16 is recognised by its first character, which must be `<`.
            const src = try utf16(a, everything, big, bom);
            errdefer std.debug.print("UTF-16 big={} bom={}\n", .{ big, bom });
            try expectSameHoweverRead(src, want);
        }
    }
    try expectSameHoweverRead("\xEF\xBB\xBF" ++ everything, want);

    const latin1 = "<?xml version='1.0' encoding='latin1'?><caf\xE9 \xFF='\xA3\r\n'>\xE9t\xE9</caf\xE9>";
    const same_in_utf8 = try transcriptOf("<?xml version='1.0' encoding='latin1'?><caf\xE9 \xFF='\xA3\r\n'>\xE9t\xE9</caf\xE9>");
    defer testing.allocator.free(same_in_utf8);
    try testing.expect(std.mem.indexOf(u8, same_in_utf8, "[caf\u{e9}||caf\u{e9}|] [\u{ff}||\u{ff}|]=[\u{a3} ]\ntext depth=1 [\u{e9}t\u{e9}]") != null);
    try expectSameHoweverRead(latin1, same_in_utf8);
}

test "caller-supplied entities" {
    const entities = [_]xml.Entity{ .{ .name = "nbsp", .value = "\u{a0}" }, .{ .name = "co", .value = "ACME <&> Corp" } };
    const t = try firstText("<a>x&nbsp;y &co;</a>", .{ .entities = &entities });
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("x\u{a0}y ACME <&> Corp", t);
    // In attribute values too; and unknown names are still errors.
    var r: Io.Reader = .fixed("<a v='&co;'/>");
    var rd = xml.Reader.init(testing.allocator, &r, .{ .entities = &entities }, null);
    defer rd.deinit();
    try testing.expectEqualStrings("ACME <&> Corp", (try rd.next()).start_element.attributes[0].value);
    try testing.expectError(error.UndefinedEntity, drain("<a>&other;</a>", .{ .entities = &entities }));
    try testing.expectError(error.UndefinedEntity, drain("<a>&nbsp;</a>", .{}));
    // Any XML name, up to max_name_bytes.
    const long: []const u8 = &@as([100]u8, @splat('n'));
    const named = [_]xml.Entity{ .{ .name = "\u{e9}t\u{e9}", .value = "1" }, .{ .name = long, .value = "2" }, .{ .name = "1x", .value = "3" } };
    var src_buf: [128]u8 = undefined;
    const got = try firstText(try std.fmt.bufPrint(&src_buf, "<a>&\u{e9}t\u{e9};&{s};</a>", .{long}), .{ .entities = &named });
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("12", got);
    try testing.expectError(error.LimitExceeded, drain("<a>&abcdefgh;</a>", .{ .max_name_bytes = 4 }));
    for ([_][]const u8{ "<a>&1x;</a>", "<a>& x;</a>", "<a>&;</a>", "<a>&a<b;</a>" }) |src|
        try testing.expectError(error.UndefinedEntity, drain(src, .{ .entities = &named }));
    try testing.expectError(error.InvalidCharacter, drain("<a>&\xFF;</a>", .{})); // not UTF-8 at all
    // The five predefined entities cannot be redefined.
    const redefined = [_]xml.Entity{ .{ .name = "lt", .value = "L" }, .{ .name = "gt", .value = "G" }, .{ .name = "amp", .value = "A" }, .{ .name = "quot", .value = "Q" }, .{ .name = "apos", .value = "P" } };
    const same = try firstText("<a>&lt;&gt;&amp;&quot;&apos;</a>", .{ .entities = &redefined });
    defer testing.allocator.free(same);
    try testing.expectEqualStrings("<>&\"'", same);
    // A value is text, never markup: it is checked like any other text.
    const bad = [_]xml.Entity{.{ .name = "ctl", .value = "\x01" }};
    try testing.expectError(error.InvalidCharacter, drain("<a>&ctl;</a>", .{ .entities = &bad }));
}
