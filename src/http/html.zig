//! Server-rendered HTML for the public search page.
//!
//! No JavaScript. Every dynamic string goes through `writeEscaped`, and a
//! result URL becomes a link only if its scheme is http or https.

const std = @import("std");
const Writer = std.Io.Writer;
const dk = @import("dksearch");
const brand = @import("brand.zig");
const highlight = @import("highlight.zig");
const query = @import("query.zig");

const citations = @import("citations.zig");
pub const style_css = @embedFile("assets/style.css");

/// A short fingerprint of an embedded asset, put in its address (`style.css?v=…`) so a browser
/// that cached an older copy fetches the new one as soon as the content changes.
pub fn assetVersion(comptime content: []const u8) []const u8 {
    @setEvalBranchQuota(content.len * 20 + 1000);
    const h = std.hash.Fnv1a_64.hash(content);
    return std.fmt.comptimePrint("{x}", .{@as(u32, @truncate(h ^ (h >> 32)))});
}

pub const style_version = assetVersion(style_css);
pub const search_js = @embedFile("assets/search.js");
pub const notes_js = @embedFile("assets/notes.js");
pub const notes_js_version = assetVersion(notes_js);
pub const pdfread_js = @embedFile("assets/pdfread.js");
pub const pdfread_js_version = assetVersion(pdfread_js);
pub const search_js_version = assetVersion(search_js);

/// The script that makes the search box multi-line; loaded at the end of the pages that have the box.
const search_script = "<script src=\"/assets/search.js?v=" ++ search_js_version ++ "\" defer></script>\n";

pub fn writeEscaped(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |b| switch (b) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&#39;"),
        else => try w.writeByte(b),
    };
}

/// True only for absolute http(s) URLs. Blocks `javascript:`, `data:` and
/// everything else from becoming a link.
pub fn isLinkable(url: []const u8) bool {
    return startsWithIgnoreCase(url, "http://") or startsWithIgnoreCase(url, "https://");
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Writes a snippet: HTML-escaped, with the engine's match markers turned
/// into <mark>. Markers are only honoured in a balanced way, and other
/// control bytes are dropped, so untrusted text cannot unbalance the markup.
pub fn writeSnippet(w: *Writer, snippet: []const u8) Writer.Error!void {
    var open = false;
    for (snippet) |b| {
        if (std.mem.eql(u8, &.{b}, dk.search.match_start)) {
            if (!open) {
                try w.writeAll("<mark>");
                open = true;
            }
        } else if (std.mem.eql(u8, &.{b}, dk.search.match_end)) {
            if (open) {
                try w.writeAll("</mark>");
                open = false;
            }
        } else if (b < 0x20 and b != '\t' and b != '\n') {
            continue;
        } else {
            try writeEscaped(w, &.{b});
        }
    }
    if (open) try w.writeAll("</mark>");
}

/// A source offered in the Source drop-down.
pub const SourceChoice = struct { name: []const u8, kind: []const u8, docs: ?u64 = null };

/// A collection offered next to the sources.
pub const CollectionChoice = struct { name: []const u8, description: []const u8 = "" };

fn kindLabel(kind: []const u8) []const u8 {
    const labels = [_][2][]const u8{
        .{ "files", "Local files" },
        .{ "gutenberg", "Project Gutenberg" },
        .{ "wikipedia", "Wikipedia" },
        .{ "zim", "ZIM files" },
        .{ "dump", "Archives and dumps" },
        .{ "peer", "Copies of a peer's source" },
        .{ "feeds", "Feeds" },
        .{ "crawl", "Web crawls" },
        .{ "archive", "Internet Archive" },
    };
    for (labels) |l| if (std.mem.eql(u8, l[0], kind)) return l[1];
    return kind;
}

/// What a search is for: everything, or one sort of thing (the bar of little icons under the search box). The mode
/// stays on while the words are changed, because the Search button and the Enter key both send it.
pub const Mode = enum {
    all,
    images,
    video,
    docs,
    sheets,
    slides,

    pub const list = [_]Mode{ .all, .images, .video, .docs, .sheets, .slides };

    pub fn value(self: Mode) []const u8 {
        return @tagName(self);
    }
    pub fn icon(self: Mode) []const u8 {
        return switch (self) {
            .all => "\u{1F50E}",
            .images => "\u{1F5BC}\u{FE0F}",
            .video => "\u{1F3AC}",
            .docs => "\u{1F4C4}",
            .sheets => "\u{1F4CA}",
            .slides => "\u{1F4FD}\u{FE0F}",
        };
    }
    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .all => "All",
            .images => "Images",
            .video => "Video",
            .docs => "Docs",
            .sheets => "Sheets",
            .slides => "Slides",
        };
    }
    pub fn parse(text: []const u8) ?Mode {
        for (list) |m| if (std.mem.eql(u8, text, m.value())) return m;
        return null;
    }
};

pub const CitedItem = struct { href: []const u8, title: []const u8, source: []const u8, page: usize = 0, page_href: ?[]const u8 = null };
/// What a search that is a citation leads to; no items when no document here is the one cited.
/// `unanswered` are the peers that were asked and did not answer.
pub const CitedBox = struct { label: []const u8, items: []const CitedItem, unanswered: []const []const u8 = &.{} };

fn writeCitedBox(w: *Writer, box: CitedBox) Writer.Error!void {
    if (box.items.len == 0) {
        try w.writeAll("<p class=\"notice\">No document here could be identified as <strong>");
        try writeEscaped(w, box.label);
        try w.writeAll("</strong>. Anything listed below only mentions it or shares its words.");
        for (box.unanswered) |peer| {
            try w.writeAll(" The peer ");
            try writeEscaped(w, peer);
            try w.writeAll(" did not answer, and may hold it.");
        }
        try w.writeAll("</p>\n");
        return;
    }
    try w.writeAll("<div class=\"notice\"><strong>");
    try writeEscaped(w, box.label);
    try w.writeAll("</strong><ul>");
    for (box.items) |item| {
        try w.writeAll("<li><a href=\"");
        try writeEscaped(w, item.href);
        try w.writeAll("\">");
        try writeEscaped(w, item.title);
        try w.writeAll("</a> <span class=\"muted\">");
        try writeEscaped(w, item.source);
        try w.writeAll("</span>");
        if (item.page_href) |href| {
            try w.writeAll(" &middot; <a href=\"");
            try writeEscaped(w, href);
            try w.print("\">original, page {d}</a>", .{item.page});
        }
        try w.writeAll("</li>");
    }
    try w.writeAll("</ul></div>\n");
}

pub const Form = struct {
    cited: ?CitedBox = null,
    q: []const u8 = "",
    dictionary_offered: bool = false,
    /// A translation service's address with `{url}` in it: web results get a Translate link.
    translate_url: ?[]const u8 = null,
    /// The owner is signed in and feedback is kept: the results carry good and bad buttons (added by search.js).
    feedback: bool = false,
    /// Words that recur in the titles of the results (`related.zig`): offered under the results as searches with the word added.
    related: []const []const u8 = &.{},
    /// Show the gallery through the thumbnail cache (`/thumb`) instead of the originals.
    gallery_thumbs: bool = false,
    /// Per result, whether a small picture of it can be shown beside it.
    hit_thumbs: []const bool = &.{},
    login: LoginNote = .none,
    language: []const u8 = "",
    /// The sources ticked in the Source list: names, or `kind:NAME` for every source of a kind. Empty means
    /// all sources.
    picked: []const []const u8 = &.{},
    /// Regular-expression filter; the field is only shown when `regex_enabled`.
    regex: []const u8 = "",
    regex_ignore_case: bool = false,
    regex_enabled: bool = false,
    /// A message about the regex filter (bad pattern, too busy, ...).
    regex_notice: ?[]const u8 = null,
    /// The dictionaries' answer to `define word`, shown above the results.
    definition: ?DictionaryPage = null,
    /// The searcher asked for exact spelling (`fuzzy=0`); kept when paging.
    exact_only: bool = false,
    /// The sources this server has, for the Source drop-down (grouped by kind).
    sources: []const SourceChoice = &.{},
    /// Collections (named groups of sources) the caller may search.
    collections: []const CollectionChoice = &.{},
    /// The chosen order (`newest`, ...); empty for best match first.
    sort: []const u8 = "",
    /// Peers (other nodes) this server can ask: names, for the "Also ask peers" box. Empty: no box.
    peer_names: []const []const u8 = &.{},
    /// The box was ticked.
    peers_on: bool = false,
    /// What each peer did for this search, shown above the results.
    peer_notes: []const PeerNote = &.{},
    /// The default collection that this search was limited to (the visitor picked nothing), with the link back to everything.
    default_note: ?[]const u8 = null,
    /// The visitor asked for every source although a default collection is set (`sources=all`); kept when paging.
    all_sources: bool = false,
    /// Other search engines the visitor can open with these words (opt-in fallback; nothing is sent by this server).
    fallback_links: []const FallbackLink = &.{},
    /// Web results this server asked for from the providers, and who answered; shown below the local results.
    external: []const dk.fallback.External = &.{},
    external_notes: []const []const u8 = &.{},
    /// A spelling of the query that does find something, offered when it found nothing.
    did_you_mean: ?[]const u8 = null,
    /// Excerpts shown per result (1 to 5); kept by the page links.
    snippets: u8 = 1,
    /// The Images button was used: only pictures, as a gallery. `gallery_ok` says per result whether the picture itself can
    /// be shown (its original is served); `page_size` is the number of results a page holds.
    images: bool = false,
    /// The search type chosen with the icons under the search box.
    mode: Mode = .all,
    gallery_ok: []const bool = &.{},
    page_size: u32 = 10,
    /// What to say about safe search (nothing when it is not in use on this server).
    safe_note: SafeNote = .none,
    /// The search the safe-search buttons return to (a `/search?...` address of this server; empty: the home page).
    back: []const u8 = "",
    /// Search by meaning: offered when the server has an embedding model; ticked when this search used it; and what to
    /// tell the visitor about how the results were ordered.
    semantic_offered: bool = false,
    semantic_checked: bool = false,
    semantic_text: ?[]const u8 = null,
    answers_offered: bool = false,
    answer_checked: bool = false,
    /// Where to go to ask the providers (`web=1`) when that is not done by itself; null: not offered.
    web_href: ?[]const u8 = null,
    web_names: []const u8 = "",
};

pub const FallbackLink = struct { label: []const u8, href: []const u8 };

pub const AnswerSource = dk.answer.Cited;

/// The conversation screen (`/chat`): every exchange with its own sources, and the box for the next question.
pub const Past = struct { id: []const u8, title: []const u8, updated: i64 };

/// A file attached to the chat.
pub const Attached = struct { ref: []const u8, name: []const u8 };

pub const ProjectChoice = struct { id: []const u8, title: []const u8 };

pub const Chat = struct {
    /// This visitor's research projects, and the one being asked in.
    projects: []const ProjectChoice = &.{},
    project: []const u8 = "",
    may_upload: bool = false,
    /// May speak a question instead of typing it.
    may_dictate: bool = false,
    /// May mark answers and their sources good or bad.
    may_mark: bool = false,
    /// Keeps research projects: each source offers to be saved to one.
    may_save: bool = false,
    /// Which answer modes may be chosen, in the order of `dk.answer.Depth`, and the one chosen.
    modes: [6]bool = .{ true, true, true, false, false, false },
    mode: dk.answer.Depth = .strict,
    /// Whose way of reasoning is chosen (`dk.thinkers`); empty for none.
    thinker: []const u8 = "",
    /// There is a settings page for this visitor.
    has_settings: bool = false,
    /// May copy an attached file into the library.
    may_keep: bool = false,
    files: []const Attached = &.{},
    /// The owner's saved conversations, when they are saved.
    past: []const Past = &.{},
    saving: bool = false,
    /// The name of the account signed in.
    user: []const u8 = "",
    turns: []const dk.answer.Turn = &.{},
    /// A question that got no answer, and why.
    asked: ?[]const u8 = null,
    note: ?[]const u8 = null,
    /// The conversation the next question continues.
    talk: ?[]const u8 = null,
    login: LoginNote = .none,
    /// The source list under the question box: `sources`, `collections` and `picked` are used.
    picker: Form = .{},
};

pub fn writeChat(w: *Writer, c: Chat) Writer.Error!void {
    try writeHead(w, brand.current.name);
    try w.writeAll("<body class=\"chat\">");
    // Someone with a settings page logs out there.
    if (!(c.has_settings and c.saving and c.login == .signed_in)) try writeLoginButton(w, c.login);
    if (c.saving) try writeChatSide(w, c);
    try w.writeAll("<main><header class=\"chat-head\">");
    try writeBrandHeading(w);
    // The side panel has its own.
    if (!c.saving) try w.writeAll("<a href=\"/chat\">New chat</a>");
    try w.writeAll("</header>\n");
    if (c.turns.len == 0 and c.asked == null) try w.writeAll("<p class=\"muted\">Ask a question about your documents. Every answer comes with its sources, to check.</p>\n");
    for (c.turns, 1..) |t, i| {
        const last = i == c.turns.len;
        try w.writeAll(if (last and c.asked == null) "<section class=\"turn\" id=\"latest\">" else "<section class=\"turn\">");
        const asked = if (t.asked.len > 0) t.asked else t.question;
        try w.writeAll("<p class=\"you\">");
        try writeEscaped(w, asked);
        try w.writeAll("</p>");
        if (!std.mem.eql(u8, asked, t.question)) {
            try w.writeAll("<p class=\"understood muted small\">Understood as: ");
            try writeEscaped(w, t.question);
            try w.writeAll("</p>");
        }
        if (dk.thinkers.find(t.thinker)) |who| try w.print("<p class=\"understood muted small\">Reasoned as {s} would</p>", .{who.name});
        const deep = t.full or t.balanced or t.general or t.against;
        try w.writeAll(if (deep) "<div class=\"bot full\"><div class=\"full-text\">" else "<div class=\"bot\">");
        if (t.dictionary) try writeEntries(w, t, i) else try writeAnswer(w, t, i, deep);
        if (deep) try w.writeAll("</div>");
        // The script puts the two buttons here.
        if (c.may_mark and t.answer.len > 0) {
            try w.writeAll("<p class=\"marks\" data-q=\"");
            try writeEscaped(w, t.question);
            try w.print("\" data-mode=\"{s}\" data-sources=\"", .{if (t.full) "full" else if (t.balanced) "balanced" else if (t.general) "general" else if (t.against) "against" else if (t.dictionary) "dictionary" else "strict"});
            for (t.sources, 0..) |s, n| {
                if (n > 0) try w.writeByte(' ');
                try writeEscaped(w, markedAs(s));
            }
            try w.writeAll("\" data-answer=\"");
            var cut: usize = @min(t.answer.len, 500);
            while (cut < t.answer.len and cut > 0 and t.answer[cut] & 0xc0 == 0x80) cut -= 1;
            try writeEscaped(w, t.answer[0..cut]);
            try w.writeAll("\">This answer: </p>");
        }
        if (t.sources.len > 0) try w.print("<p class=\"check-sources small\"><a href=\"#facts-{d}\">&#128214; Check the sources ({d})</a></p>", .{ i, t.sources.len });
        if (c.may_save and c.projects.len > 0) try writeKeepAnswer(w, c, t);
        try w.writeAll("</div>");
        try writeFacts(w, t, i, last, c.may_mark, c.may_save);
        try w.writeAll("</section>\n");
    }
    if (c.asked) |q| {
        try w.writeAll("<section class=\"turn\" id=\"latest\"><p class=\"you\">");
        try writeEscaped(w, q);
        try w.writeAll("</p></section>\n");
    }
    if (c.note) |n| {
        try w.writeAll("<p class=\"notice\">");
        try writeEscaped(w, n);
        try w.writeAll("</p>\n");
    }
    if (c.may_upload) try writeAttached(w, c);
    try w.writeAll("<form class=\"ask\" action=\"/chat#latest\" method=\"get\">");
    if (c.may_upload) {
        try w.writeAll("<input type=\"hidden\" name=\"files\" value=\"");
        try writeFileList(w, c.files, null);
        try w.writeAll("\">");
    }
    if (c.talk) |talk| {
        try w.writeAll("<input type=\"hidden\" name=\"talk\" value=\"");
        try writeEscaped(w, talk);
        try w.writeAll("\">");
    }
    // The question bar: a file to attach, the question, how to answer it, and send.
    try w.writeAll("<div class=\"askbar\">");
    // The file box belongs to the upload form above, not to the question.
    if (c.may_upload) try w.writeAll("<label class=\"attach-pick\" title=\"Attach a text, Markdown, SVG, PNG or JPEG file\"><span aria-hidden=\"true\">+</span><input type=\"file\" name=\"file\" form=\"attach\" accept=\".txt,.md,.svg,.png,.jpg,.jpeg\" aria-label=\"Attach a file\"></label>");
    try w.writeAll("<textarea name=\"q\" rows=\"1\" required minlength=\"3\" maxlength=\"1000\" placeholder=\"Ask a question\" title=\"Enter sends, Shift+Enter starts a new line\" aria-label=\"Ask a question\" enterkeyhint=\"send\"></textarea>");
    try w.writeAll("<select name=\"mode\" aria-label=\"How to answer\">");
    for ([_][3][]const u8{ .{ "strict", "Strict", "What the passages say" }, .{ "balanced", "Balanced", "Compared and connected, sources only" }, .{ "full", "Fuller", "Sources, then the model's own knowledge" }, .{ "general", "General chat", "Helped by your sources when they apply" }, .{ "against", "Devil's advocate", "The strongest case against your position" } }, 0..) |m, n| {
        if (c.modes[n]) try w.print("<option value=\"{s}\"{s} title=\"{s}\">{s}</option>", .{ m[0], if (@backingInt(c.mode) == n) " selected" else "", m[2], m[1] });
    }
    try w.writeAll("</select>");
    // Hidden until the script finds that this browser can record.
    if (c.may_dictate) try w.writeAll("<button type=\"button\" class=\"mic\" hidden aria-pressed=\"false\" aria-label=\"Speak your question\" title=\"Speak your question (30 seconds at most)\"><svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><rect x=\"9\" y=\"3\" width=\"6\" height=\"12\" rx=\"3\"/><path d=\"M5 11a7 7 0 0 0 14 0M12 18v3\"/></svg></button>");
    try w.writeAll("<button type=\"submit\" class=\"send\" aria-label=\"Send\" title=\"Send\">&#8593;</button></div>");
    // Without the script, choosing a file does not send it by itself.
    if (c.may_upload) try w.writeAll("<noscript><button type=\"submit\" form=\"attach\">Attach the chosen file</button></noscript>");
    if (c.projects.len > 0) {
        try w.writeAll("<label class=\"full-choice\">Project <select name=\"project\"><option value=\"\">none</option>");
        try writeProjectOptions(w, c.projects, c.project);
        try w.writeAll("</select> <span class=\"muted small\">its sources and files are read first</span></label>");
    }
    try w.writeAll("<label class=\"full-choice\">Reason as <select name=\"thinker\"><option value=\"\">nobody in particular</option>");
    for (dk.thinkers.all) |t| try w.print("<option value=\"{s}\"{s}>{s}</option>", .{ t.key, if (std.mem.eql(u8, c.thinker, t.key)) " selected" else "", t.name });
    try w.writeAll("</select></label>");
    const draw = c.turns.len > 0 and c.turns[c.turns.len - 1].draw;
    if (c.modes[2] and !c.has_settings) try w.print("<label class=\"full-choice\"><input type=\"checkbox\" name=\"draw\" value=\"1\"{s}> With diagrams (fuller answers)</label>", .{if (draw) " checked" else ""});
    // Which sources to answer from: inside the form, so that the choice goes with each follow-up.
    if (c.picker.sources.len > 1 or c.picker.collections.len > 0 or c.picker.picked.len > 0) {
        if (c.picker.picked.len == 0) try w.writeAll("<details class=\"answer-sources\"><summary>Answer from: all sources</summary>") else try w.print("<details class=\"answer-sources\"><summary>Answer from: {d} chosen</summary>", .{c.picker.picked.len});
        try writeSourcePicker(w, c.picker);
        try w.writeAll("</details>");
    }
    try w.writeAll("</form>\n");
    if (c.turns.len > 0) try w.writeAll("<p class=\"muted small\">Written by a language model on this machine. It can be wrong: check the sources.</p>\n");
    if (c.turns.len > 0 and !c.saving) try w.writeAll("<p class=\"muted small\">This chat is not saved: it is gone if the server restarts. Log in to keep your chats.</p>\n");
    try writeFooter(w);
    try w.writeAll("</main>" ++ search_script ++ "</body></html>\n");
}

/// The refs of `files`, comma-separated, leaving `without` out.
fn writeFileList(w: *Writer, files: []const Attached, without: ?usize) Writer.Error!void {
    var first = true;
    for (files, 0..) |f, i| {
        if (without == i) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try writeEscaped(w, f.ref);
    }
}

/// The files attached to this chat, and the form the file box of the question bar belongs to.
fn writeAttached(w: *Writer, c: Chat) Writer.Error!void {
    const talk = c.talk orelse "";
    try w.writeAll("<form id=\"attach\" action=\"/chat/attach\" method=\"post\" enctype=\"multipart/form-data\"><input type=\"hidden\" name=\"talk\" value=\"");
    try writeEscaped(w, talk);
    try w.writeAll("\"><input type=\"hidden\" name=\"files\" value=\"");
    try writeFileList(w, c.files, null);
    try w.writeAll("\"></form>");
    if (c.files.len == 0) return;
    try w.writeAll("<ul class=\"attached\" aria-label=\"Attached files\">");
    for (c.files, 0..) |f, i| {
        try w.writeAll("<li><a href=\"/chat/file?id=");
        try writeEscaped(w, f.ref);
        try w.writeAll("\">");
        try writeEscaped(w, f.name);
        try w.writeAll("</a> <a href=\"/chat?talk=");
        try writeEscaped(w, talk);
        try w.writeAll("&amp;files=");
        try writeFileList(w, c.files, i);
        try w.writeAll("\">remove</a>");
        if (c.may_keep) {
            try w.writeAll("<form action=\"/chat/keep\" method=\"post\"><input type=\"hidden\" name=\"id\" value=\"");
            try writeEscaped(w, f.ref);
            try w.writeAll("\"><input type=\"hidden\" name=\"talk\" value=\"");
            try writeEscaped(w, talk);
            try w.writeAll("\"><input type=\"hidden\" name=\"files\" value=\"");
            try writeFileList(w, c.files, null);
            try w.writeAll("\"><button type=\"submit\">Add to my library</button></form>");
        }
        try w.writeAll("</li>");
    }
    try w.writeAll("</ul>\n");
}

pub const Settings = struct {
    user: []const u8 = "",
    may_chat: bool = true,
    modes: [6]bool = .{ true, true, true, false, false, false },
    profile: dk.profile.Profile = .{},
    note: ?[]const u8 = null,
};

pub fn writeSettings(w: *Writer, s: Settings) Writer.Error!void {
    try writeHead(w, "Settings");
    try w.writeAll("<body class=\"chat\"><main><header class=\"chat-head\">");
    try writeBrandHeading(w);
    try w.writeAll("<a href=\"/chat\">Back to the chat</a></header><h2>Settings</h2>");
    if (s.user.len > 0) {
        try w.writeAll("<p class=\"muted small\">Logged in as ");
        try writeEscaped(w, s.user);
        try w.writeAll("</p>");
    }
    if (s.note) |n| {
        try w.writeAll("<p class=\"notice\" role=\"status\">");
        try writeEscaped(w, n);
        try w.writeAll("</p>");
    }
    try w.writeAll("<form class=\"settings\" action=\"/settings\" method=\"post\"><fieldset><legend>Chat</legend><label>A new chat starts in <select name=\"mode\"><option value=\"\">The usual for my account</option>");
    for ([_][2][]const u8{ .{ "strict", "Strict" }, .{ "balanced", "Balanced" }, .{ "full", "Fuller" }, .{ "general", "General chat" }, .{ "against", "Devil's advocate" } }, 0..) |m, n| {
        if (s.modes[n]) try w.print("<option value=\"{s}\"{s}>{s}</option>", .{ m[0], if (std.mem.eql(u8, s.profile.mode, m[0])) " selected" else "", m[1] });
    }
    try w.print("</select></label><label><input type=\"checkbox\" name=\"diagrams\" value=\"1\"{s}> Draw diagrams in fuller answers</label></fieldset>", .{if (s.profile.diagrams) " checked" else ""});
    try w.print("<fieldset><legend>Your profile</legend><p class=\"muted small\">What the assistant should keep in mind about you: what you study, how you like things explained. One thing a line. It shapes how answers are put and is never used as a source.</p><label><input type=\"checkbox\" name=\"enabled\" value=\"1\"{s}> Use my profile when answering</label><textarea name=\"notes\" rows=\"10\" aria-label=\"Profile, one thing a line\">", .{if (s.profile.enabled) " checked" else ""});
    for (s.profile.notes) |n| {
        try writeEscaped(w, n);
        try w.writeByte('\n');
    }
    try w.writeAll("</textarea><p><a href=\"/settings?toml=1\">See the saved file (TOML)</a></p></fieldset><p><button type=\"submit\" name=\"action\" value=\"save\">Save</button> ");
    if (s.may_chat) try w.writeAll("<button type=\"submit\" name=\"action\" value=\"suggest\">Suggest from my recent chats</button>");
    try w.writeAll("</p></form>");
    if (s.user.len > 0) try w.writeAll("<form action=\"/logout\" method=\"post\"><button type=\"submit\">Log out</button></form>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

/// The panel on the left: the saved conversations, latest first. Each opens, and can be renamed or deleted.
fn writeChatSide(w: *Writer, c: Chat) Writer.Error!void {
    const past = c.past;
    try w.writeAll("<nav class=\"chat-side\" aria-label=\"Your chats\"><a class=\"new-chat\" href=\"/chat\">+ New chat</a><a href=\"/projects\">Projects</a>");
    if (c.user.len > 0) {
        try w.writeAll("<p class=\"muted small\">Logged in as ");
        try writeEscaped(w, c.user);
        try w.writeAll("</p>");
    }
    try w.print("<details class=\"past-chats\" open><summary>Chats ({d})</summary><ul>", .{past.len});
    for (past) |p| {
        const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(p.updated, 0)) };
        const day = seconds.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const current = if (c.talk) |talk| std.mem.eql(u8, talk, p.id) else false;
        try w.writeAll(if (current) "<li class=\"current\"><a class=\"chat-title\" aria-current=\"page\" href=\"/chat?talk=" else "<li><a class=\"chat-title\" href=\"/chat?talk=");
        try writeEscaped(w, p.id);
        try w.writeAll("#latest\">");
        try writeEscaped(w, p.title);
        try w.print("</a> <span class=\"muted small\">{d}-{d:0>2}-{d:0>2}</span><details class=\"chat-menu\"><summary aria-label=\"Rename or delete this chat\" title=\"Rename or delete\">&#8943;</summary>", .{ day.year, month.month.numeric(), month.day_index + 1 });
        try w.writeAll("<form action=\"/chats\" method=\"post\"><input type=\"hidden\" name=\"id\" value=\"");
        try writeEscaped(w, p.id);
        try w.writeAll("\"><input type=\"text\" name=\"title\" maxlength=\"80\" aria-label=\"New name\" value=\"");
        try writeEscaped(w, p.title);
        try w.writeAll("\"><button type=\"submit\" name=\"action\" value=\"rename\">Rename</button><button type=\"submit\" name=\"action\" value=\"delete\" class=\"delete\">Delete chat</button></form></details></li>");
    }
    try w.writeAll("</ul></details>");
    if (c.has_settings) try w.writeAll("<a class=\"settings-link\" href=\"/settings\"><span aria-hidden=\"true\">&#9881;</span> Settings</a>");
    try w.writeAll("</nav>\n");
}

/// The answer's text, escaped, with each `[2]` (or `[1, 3]`) that names a source turned into a link to it.
fn writeCited(w: *Writer, text: []const u8, sources: usize, turn: usize) Writer.Error!void {
    try writeMarked(w, text, 0, text.len, sources, turn);
}

/// The little Markdown a model writes even when asked not to: `**bold**`, `` `code` `` and `#` headings.
/// Each is on one line.
const Mark = struct { open: usize, close: usize, open_len: usize, close_len: usize, code: bool };

/// The first mark of `text` that starts at or after `from`.
fn nextMark(text: []const u8, from: usize) ?Mark {
    var i = from;
    while (i < text.len) : (i += 1) {
        const line_end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        if (text[i] == '#' and (i == 0 or text[i - 1] == '\n')) {
            var n: usize = 1;
            while (i + n < text.len and text[i + n] == '#') n += 1;
            if (n <= 6 and i + n < line_end and text[i + n] == ' ')
                return .{ .open = i, .close = line_end, .open_len = n + 1, .close_len = 0, .code = false };
        }
        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text[0..line_end], i + 1, '`')) |close| if (close > i + 1)
                return .{ .open = i, .close = close, .open_len = 1, .close_len = 1, .code = true };
        }
        // "2**8" and a lone "**" are left as written.
        if (std.mem.startsWith(u8, text[i..], "**") and i + 2 < line_end and !std.ascii.isWhitespace(text[i + 2])) {
            var at = i + 3;
            while (std.mem.indexOfPos(u8, text[0..line_end], at, "**")) |close| : (at = close + 1) {
                if (!std.ascii.isWhitespace(text[close - 1]))
                    return .{ .open = i, .close = close, .open_len = 2, .close_len = 2, .code = false };
            }
        }
    }
    return null;
}

/// `whole[from..to]`, marked as `whole` says: a mark may begin in one sentence and end in the next, and
/// each sentence's tags are closed within it.
fn writeMarked(w: *Writer, whole: []const u8, from: usize, to: usize, sources: usize, turn: usize) Writer.Error!void {
    var at = from;
    var seek: usize = 0;
    while (at < to) {
        const m = nextMark(whole, seek) orelse break;
        seek = m.close + m.close_len;
        if (m.close + m.close_len <= at) continue;
        if (m.open >= to) break;
        if (m.open > at) try writeLinked(w, whole[at..m.open], sources, turn);
        const start = @max(at, m.open + m.open_len);
        const end = @min(to, m.close);
        if (start < end) {
            try w.writeAll(if (m.code) "<code>" else "<strong>");
            // Inside code nothing is a link or a mark.
            if (m.code) try writeEscaped(w, whole[start..end]) else try writeInside(w, whole[start..end], sources, turn);
            try w.writeAll(if (m.code) "</code>" else "</strong>");
        }
        at = @max(at, @min(to, m.close + m.close_len));
    }
    if (at < to) try writeLinked(w, whole[at..to], sources, turn);
}

/// What is inside bold: code within it is still code.
fn writeInside(w: *Writer, text: []const u8, sources: usize, turn: usize) Writer.Error!void {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, text, open + 1, '`') orelse break;
        try writeLinked(w, text[at..open], sources, turn);
        try w.writeAll("<code>");
        try writeEscaped(w, text[open + 1 .. close]);
        try w.writeAll("</code>");
        at = close + 1;
    }
    try writeLinked(w, text[at..], sources, turn);
}

fn writeLinked(w: *Writer, text: []const u8, sources: usize, turn: usize) Writer.Error!void {
    var i: usize = 0;
    var plain: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            try writeEscaped(w, text[plain..i]);
            try w.writeAll("<br>");
            plain = i + 1;
            continue;
        }
        if (text[i] != '[') continue;
        const end = std.mem.indexOfScalarPos(u8, text, i + 1, ']') orelse continue;
        const inner = text[i + 1 .. end];
        var numbers = std.mem.splitScalar(u8, inner, ',');
        const all_known = while (numbers.next()) |raw| {
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, raw, " "), 10) catch break false;
            if (n == 0 or n > sources) break false;
        } else true;
        if (!all_known) continue;
        try writeEscaped(w, text[plain..i]);
        numbers.reset();
        var first = true;
        while (numbers.next()) |raw| {
            const n = std.mem.trim(u8, raw, " ");
            if (!first) try w.writeAll(" ");
            first = false;
            try w.print("<a class=\"cite\" href=\"#src-{d}-{s}\">[{s}]</a>", .{ turn, n, n });
        }
        i = end;
        plain = end + 1;
    }
    try writeEscaped(w, text[plain..]);
}

const max_answer_sources = 50;

/// The answer sentence by sentence, each tinted by the source it names.
/// Where a fuller answer's sentences are: in what comes from the documents, or in what the model adds of its own.
const Part = enum { documents, model };

/// Whether `sentence` is the line that opens one of the two parts of a fuller answer.
fn partHeading(sentence: []const u8) ?Part {
    const s = std.mem.trim(u8, sentence, " \t\r\n#*_");
    if (std.ascii.startsWithIgnoreCase(s, "From your documents")) return .documents;
    if (std.ascii.startsWithIgnoreCase(s, "From the model's general knowledge")) return .model;
    return null;
}

/// Where a sentence's source came from, and whether its words are there.
fn writeBadge(w: *Writer, cited: ?dk.answer.Cited, supported: ?bool) Writer.Error!void {
    const origin = if (cited) |s| s.origin else "";
    const label = dk.answer.originLabel(origin);
    try w.writeAll("<span class=\"badge");
    if (supported) |ok| try w.writeAll(if (ok) " ok" else " check");
    if (label != null) try w.print(" from-{s}", .{origin});
    try w.writeAll("\" title=\"");
    if (cited) |s| {
        try writeEscaped(w, s.source);
        try w.writeAll(". ");
    }
    if (supported) |ok| try w.writeAll(if (ok) "Its words are in the passage it cites. Read it to be sure." else "The passage it cites does not clearly say this.");
    try w.writeAll("\">");
    if (supported) |ok| try w.writeAll(if (ok) "&#10003; " else "? ");
    try w.writeAll(label orelse if (supported orelse true) "In source" else "Check source");
    if (supported == false and label != null) try w.writeAll(": check");
    try w.writeAll("</span>");
}

/// `badges` marks each sentence of a fuller answer with what stands behind it.
fn writeClaims(w: *Writer, a: dk.answer.Turn, turn: usize, badges: ?*Part) Writer.Error!void {
    // Its own memory, sized by the answer: a fixed buffer ran out on long answers and the marks were dropped.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var texts: [max_answer_sources][]const u8 = undefined;
    var headings: [max_answer_sources][]const u8 = undefined;
    const n = @min(a.sources.len, texts.len);
    for (a.sources[0..n], texts[0..n], headings[0..n]) |s, *t, *h| {
        t.* = s.text;
        h.* = s.heading;
    }
    // An answer too large to take apart is shown without the tints.
    const list = dk.answer.claims(scratch.allocator(), a.answer, texts[0..n], headings[0..n]) catch return writeCited(w, a.answer, a.sources.len, turn);
    var at: usize = 0;
    for (list) |c| {
        try writeMarked(w, a.answer, at, c.start, a.sources.len, turn);
        if (badges) |part| if (partHeading(a.answer[c.start..c.end])) |now| {
            part.* = now;
            try w.writeAll(if (now == .documents) "<strong class=\"part\">From the sources</strong>" else "<strong class=\"part\">From the model's general knowledge</strong> <span class=\"badge model\">Model knowledge: not from any source</span>");
            at = c.end;
            continue;
        };
        try w.writeAll("<span class=\"claim");
        if (c.cites.len > 0) try w.print(" c{d}", .{(c.cites[0] - 1) % 6});
        if (!c.supported) try w.writeAll(if (c.cites.len > 0) " weak\" title=\"The passage it cites does not clearly say this: check it" else " weak\" title=\"No source is named for this");
        try w.writeAll("\">");
        try writeMarked(w, a.answer, c.start, c.end, a.sources.len, turn);
        try w.writeAll("</span>");
        // Not for the model's own part, which the badge at its head speaks for, unless it cites something there.
        if (badges) |part| if (part.* == .documents or c.cites.len > 0) {
            const cited: ?dk.answer.Cited = if (c.cites.len > 0 and c.cites[0] >= 1 and c.cites[0] <= a.sources.len) a.sources[c.cites[0] - 1] else null;
            if (c.cites.len == 0) {
                try w.writeAll(if (a.general or a.against) " <span class=\"badge model\">Model: not from any source</span>" else " <span class=\"badge none\">No source</span>");
            } else {
                try w.writeByte(' ');
                try writeBadge(w, cited, c.supported);
            }
        };
        if (c.caution) |why| {
            try w.writeAll(" <strong class=\"caution\">&#9888; ");
            try writeEscaped(w, why);
            try w.writeAll("</strong>");
        }
        at = c.end;
    }
    try writeMarked(w, a.answer, at, a.answer.len, a.sources.len, turn);
}

/// The largest diagram drawn as a picture; a larger one is shown as its text.
const max_svg = 64 * 1024;

/// A fuller answer: its words as `writeClaims` shows them, and what is between lines of three backticks as a diagram.
pub const DictionaryPage = struct {
    asked: []const u8,
    note: []const u8 = "",
    /// The dictionaries that have the word, and the one shown.
    names: []const []const u8 = &.{},
    chosen: usize = 0,
    /// Its entry as safe HTML, from a StarDict dictionary.
    entry: []const u8 = "",
    /// Or the entries found in the library.
    library: ?dk.answer.Turn = null,
};

/// The box, the choice of dictionary and the entry: the dictionary page without its head, as the panel on the
/// project pages takes it.
pub fn writeDictionaryBody(w: *Writer, page: DictionaryPage) Writer.Error!void {
    try w.writeAll("<form action=\"/dictionary\" method=\"get\" role=\"search\"><div class=\"row\"><input type=\"search\" name=\"q\" maxlength=\"200\" aria-label=\"Word to look up\" required value=\"");
    try writeEscaped(w, page.asked);
    try w.writeAll("\">");
    if (page.names.len > 1) try writeDictionaryChoice(w, page);
    try w.writeAll(" <button type=\"submit\" class=\"btn\">Look up</button></div></form>");
    try writeDictionaryEntry(w, page);
}

/// What the chosen dictionary says, under its name. The dictionary page and the card on a search page share it.
fn writeDictionaryEntry(w: *Writer, page: DictionaryPage) Writer.Error!void {
    try w.writeAll("<div class=\"dictentry\">");
    if (page.note.len > 0) {
        try w.writeAll("<p class=\"muted\">");
        try writeEscaped(w, page.note);
        try w.writeAll("</p>");
    }
    if (page.names.len > 0) {
        try w.writeAll("<h3>");
        try writeEscaped(w, page.names[page.chosen]);
        try w.writeAll("</h3>");
    }
    if (page.entry.len > 0) {
        try w.writeAll("<div class=\"definition\">");
        try w.writeAll(page.entry);
        try w.writeAll("</div>");
    }
    if (page.library) |t| {
        try writeEntries(w, t, 0);
        try w.writeAll("<h3>From</h3><ul>");
        for (t.sources) |s| {
            try w.print("<li id=\"t0-s{d}\">[{d}] ", .{ s.n, s.n });
            const linked = dk.projects.safeHref(s.href);
            if (linked) {
                try w.writeAll("<a href=\"");
                try writeEscaped(w, s.href);
                try w.writeAll("\" rel=\"noopener noreferrer\">");
            }
            try writeEscaped(w, s.title);
            if (linked) try w.writeAll("</a>");
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul>");
    }
    try w.writeAll("</div>");
}

/// The definition above the results of a search for `define word`: marked as a dictionary's words, with every
/// dictionary that has the word in a list. Without a script the list is sent to the dictionary page.
fn writeDefinitionCard(w: *Writer, page: DictionaryPage) Writer.Error!void {
    try w.writeAll("<section class=\"defcard\" aria-label=\"Definition\"><p class=\"dictmark\">&#128214; Dictionary</p><h2>");
    try writeEscaped(w, page.asked);
    try w.writeAll("</h2>");
    if (page.names.len > 1) {
        try w.writeAll("<form action=\"/dictionary\" method=\"get\"><input type=\"hidden\" name=\"q\" value=\"");
        try writeEscaped(w, page.asked);
        try w.writeAll("\">");
        try writeDictionaryChoice(w, page);
        try w.writeAll(" <button type=\"submit\" class=\"btn\">Show</button></form>");
    }
    try writeDictionaryEntry(w, page);
    try w.writeAll("</section>\n");
}

fn writeDictionaryChoice(w: *Writer, page: DictionaryPage) Writer.Error!void {
    try w.writeAll(" <select name=\"d\" aria-label=\"Dictionary\">");
    for (page.names, 0..) |name, n| {
        try w.writeAll("<option value=\"");
        try writeEscaped(w, name);
        try w.writeAll(if (n == page.chosen) "\" selected>" else "\">");
        try writeEscaped(w, name);
        try w.writeAll("</option>");
    }
    try w.writeAll("</select>");
}

/// The dictionary page: the box, the dictionaries that have the word, and the chosen one's entry.
pub fn writeDictionary(w: *Writer, page: DictionaryPage) Writer.Error!void {
    try writeHead(w, "Dictionary");
    try w.writeAll("<body>");
    try writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage\"><h2 class=\"doctitle\">Dictionary</h2>");
    try writeDictionaryBody(w, page);
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

/// Dictionary entries (`Turn.dictionary`): each under the name of its dictionary, as quoted.
fn writeEntries(w: *Writer, a: dk.answer.Turn, turn: usize) Writer.Error!void {
    // Said first when no entry is headed by the word.
    if (std.mem.startsWith(u8, a.answer, "No entry headed")) {
        try w.writeAll("<p>");
        try writeEscaped(w, a.answer[0 .. std.mem.findScalar(u8, a.answer, '\n') orelse a.answer.len]);
        try w.writeAll("</p>");
    }
    for (a.sources) |s| {
        try w.writeAll("<p class=\"entry-head\">");
        try writeEscaped(w, s.title);
        if (s.year) |year| try w.print(" ({d})", .{year});
        var mark: [16]u8 = undefined;
        try w.writeByte(' ');
        try writeCited(w, std.fmt.bufPrint(&mark, "[{d}]", .{s.n}) catch "", a.sources.len, turn);
        try w.writeAll("</p><blockquote class=\"entry\">");
        try writeEscaped(w, s.text);
        try w.writeAll("</blockquote>");
    }
}

/// The next line at or after `from` that is a fence: three backticks, perhaps indented.
fn fenceAt(text: []const u8, from: usize) ?usize {
    var at = from;
    while (std.mem.indexOfPos(u8, text, at, "```")) |open| : (at = open + 3) {
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..open], '\n')) |n| n + 1 else 0;
        if (std.mem.trim(u8, text[start..open], " \t").len == 0) return open;
    }
    return null;
}

/// An answer: its words as `writeClaims` shows them, and what is between lines of three backticks in a box,
/// exactly as written (or, in a fuller answer, as a diagram).
fn writeAnswer(w: *Writer, a: dk.answer.Turn, turn: usize, badges: bool) Writer.Error!void {
    var rest = a.answer;
    var part: Part = .documents;
    const marked: ?*Part = if (badges) &part else null;
    while (fenceAt(rest, 0)) |open| {
        var words = a;
        words.answer = std.mem.trimEnd(u8, rest[0..open], " \t");
        try writeClaims(w, words, turn, marked);
        const after = rest[open + 3 ..];
        const line = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
        const lang = std.mem.trim(u8, after[0..line], " \t\r`");
        const body = after[@min(line + 1, after.len)..];
        const close = fenceAt(body, 0) orelse body.len;
        const block = std.mem.trimEnd(u8, body[0..close], " \t\r\n");
        const picture = a.full and (lang.len == 0 or std.ascii.eqlIgnoreCase(lang, "svg") or std.mem.startsWith(u8, std.mem.trimStart(u8, block, " \r\n"), "<svg"));
        if (picture) {
            // A picture nobody asked for is left out.
            if (a.draw or std.mem.indexOf(u8, block, "<svg") == null) try writeDiagram(w, block);
        } else try writeCodeBox(w, block, lang);
        rest = body[@min(close + 3, body.len)..];
        if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
    }
    var words = a;
    words.answer = rest;
    try writeClaims(w, words, turn, marked);
}

fn writeCodeBox(w: *Writer, code: []const u8, lang: []const u8) Writer.Error!void {
    try w.writeAll("<div class=\"codebox\"><div class=\"codehead\"><span>");
    // A language's name is short and plain; anything else after the backticks is not shown.
    const named = lang.len <= 20 and for (lang) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '#' and c != '-') break false;
    } else true;
    if (named) try writeEscaped(w, lang);
    try w.writeAll("</span><button type=\"button\" class=\"copy\" hidden>Copy</button></div><pre><code>");
    try highlight.write(w, code, lang);
    try w.writeAll("</code></pre></div>");
}

/// SVG is shown only as a picture, where it can neither run script nor load anything; other text in a fixed-width font.
fn writeDiagram(w: *Writer, text: []const u8) Writer.Error!void {
    const svg = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, svg, "<svg") and std.mem.endsWith(u8, svg, "</svg>") and svg.len <= max_svg) {
        var fixed: [max_svg + 64]u8 = undefined;
        // A picture that is not part of a page needs its namespace named.
        const named = if (std.mem.indexOf(u8, svg, "xmlns=") != null)
            svg
        else
            std.fmt.bufPrint(&fixed, "<svg xmlns=\"http://www.w3.org/2000/svg\"{s}", .{svg["<svg".len..]}) catch svg;
        try w.writeAll("<img class=\"diagram\" alt=\"Diagram drawn by the model\" src=\"data:image/svg+xml;base64,");
        var at: usize = 0;
        while (at < named.len) : (at += 3 * 256) {
            var out: [4 * 256]u8 = undefined;
            try w.writeAll(std.base64.standard.Encoder.encode(&out, named[at..@min(at + 3 * 256, named.len)]));
        }
        try w.writeAll("\">");
        return;
    }
    try w.writeAll("<pre class=\"diagram\">");
    try writeEscaped(w, text);
    try w.writeAll("</pre>");
}

test "a fuller answer says what stands behind each sentence" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeAnswer(&aw.writer, .{ .question = "q", .full = true, .sources = &.{.{ .n = 1, .title = "t", .href = "h", .source = "s", .heading = "", .text = "The ravens of the god are named Huginn and Muninn." }}, .answer = "From your documents.\nThe ravens are named Huginn and Muninn [1]. Nobody can say why.\nFrom the model's general knowledge (not from your documents).\nRavens are clever birds." }, 1, true);
    const out = aw.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "badge ok"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "badge none"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "badge model"));
}

test "a diagram in a fuller answer: SVG as a picture, other text as written, nothing as markup" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeAnswer(&aw.writer, .{ .question = "q", .full = true, .draw = true, .answer = "Before.\n```svg\n<svg viewBox=\"0 0 1 1\"><script>x()</script></svg>\n```\n```\n<b> --> c\n```\nAfter." }, 1, true);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "src=\"data:image/svg+xml;base64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<script") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<pre class=\"diagram\">&lt;b&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "After.") != null);
}

/// A source's passage with the sentences the answer drew from highlighted.
fn writePassage(w: *Writer, answer: []const u8, s: AnswerSource) Writer.Error!void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const marks = drawn(scratch.allocator(), answer, s) catch return writeEscaped(w, s.text);
    var at: usize = 0;
    for (marks) |r| {
        try writeEscaped(w, s.text[at..r.start]);
        try w.print("<mark class=\"c{d}\">", .{(s.n -| 1) % 6});
        try writeEscaped(w, s.text[r.start..r.end]);
        try w.writeAll("</mark>");
        at = r.end;
    }
    try writeEscaped(w, s.text[at..]);
}

fn drawn(a: std.mem.Allocator, answer: []const u8, s: AnswerSource) std.mem.Allocator.Error![]const dk.answer.Range {
    var statements: std.ArrayList([]const u8) = .empty;
    for (try dk.answer.sentences(a, answer)) |r| {
        const sentence = answer[r.start..r.end];
        var at: usize = 0;
        const names = while (std.mem.indexOfScalarPos(u8, sentence, at, '[')) |open| {
            const close = std.mem.indexOfScalarPos(u8, sentence, open, ']') orelse break false;
            var numbers = std.mem.splitScalar(u8, sentence[open + 1 .. close], ',');
            while (numbers.next()) |raw| {
                if ((std.fmt.parseInt(u32, std.mem.trim(u8, raw, " "), 10) catch 0) == s.n) break;
            } else {
                at = close + 1;
                continue;
            }
            break true;
        } else false;
        if (names) try statements.append(a, sentence);
    }
    return dk.answer.drawnFrom(a, s.text, statements.items);
}

/// Under a source: how to cite it, if it is law that says so in its title, and the way to the generator.
fn writeCiteAs(w: *Writer, title: []const u8, year: ?u16) Writer.Error!void {
    var buf: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    if (citations.ofLaw(fixed.allocator(), title) catch null) |cited| {
        try w.writeAll("<p class=\"small\">Cite as: ");
        try writeEscaped(w, cited);
        return w.writeAll(" <span class=\"muted\">(check it)</span></p>");
    }
    try w.writeAll("<p class=\"small\"><a target=\"_blank\" rel=\"noopener\" href=\"/citations?title=");
    for (title[0..@min(title.len, 250)]) |c| {
        if (std.ascii.isAlphanumeric(c)) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
    if (year) |y| try w.print("&amp;year={d}", .{y});
    try w.writeAll("#make\">Make a citation</a></p>");
}

/// The side panel: every source with its passage and page. The stylesheet shows it when a link into it is followed,
/// without any script; its page pictures are only fetched then.
/// What a mark on a source is kept against: what `dksearch eval` knows it by (its address, or the document's id).
fn markedAs(s: dk.answer.Cited) []const u8 {
    if (s.url.len > 0) return s.url;
    return if (std.mem.startsWith(u8, s.href, "/doc/") and s.href.len >= 37) s.href[5..37] else s.href;
}

fn writeProjectOptions(w: *Writer, projects: []const ProjectChoice, chosen: []const u8) Writer.Error!void {
    for (projects) |project| {
        try w.print("<option value=\"{s}\"{s}>", .{ project.id, if (std.mem.eql(u8, project.id, chosen)) " selected" else "" });
        try writeEscaped(w, project.title);
        try w.writeAll("</option>");
    }
}

/// The form that keeps an answer, with the sources it cites, in a project.
fn writeKeepAnswer(w: *Writer, c: Chat, t: dk.answer.Turn) Writer.Error!void {
    try w.writeAll("<form class=\"small\" action=\"/projects\" method=\"post\" target=\"_blank\"><input type=\"hidden\" name=\"action\" value=\"add-passage\"><input type=\"hidden\" name=\"title\" value=\"");
    try writeEscaped(w, t.question[0..utf8Cut(t.question, 300)]);
    try w.writeAll("\"><input type=\"hidden\" name=\"passage\" value=\"");
    try writeEscaped(w, t.answer[0..utf8Cut(t.answer, dk.projects.max_text_bytes)]);
    try w.writeAll("\"><input type=\"hidden\" name=\"note\" value=\"An answer from chat, written by a language model: check it against its sources.");
    var used: usize = 0;
    for (t.sources) |s| {
        if (used > 4000) break;
        try w.print("&#10;[{d}] ", .{s.n});
        try writeEscaped(w, s.title);
        used += s.title.len + 8;
    }
    try w.writeAll("\"><label>Keep this answer in <select name=\"id\">");
    try writeProjectOptions(w, c.projects, t.project);
    try w.writeAll("</select></label> <button type=\"submit\" class=\"btn small\">Save answer</button></form>");
}

fn utf8Cut(text: []const u8, max: usize) usize {
    var end = @min(text.len, max);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

fn writeFacts(w: *Writer, t: dk.answer.Turn, turn: usize, button: bool, may_mark: bool, may_save: bool) Writer.Error!void {
    if (t.sources.len == 0) return;
    // The button on the right, like the menu button on the left.
    if (button) try w.print("<a class=\"facts-open\" href=\"#facts-{d}\" title=\"Check your sources\" aria-label=\"Check your sources\">&#128214;</a>", .{turn});
    try w.print("<aside class=\"facts\" id=\"facts-{d}\" aria-label=\"Sources of the answer\"><div class=\"facts-head\"><h2>Sources</h2><a class=\"facts-close\" href=\"#closed\">Close</a></div>\n", .{turn});
    try w.writeAll("<p class=\"small\"><a href=\"/citations\" target=\"_blank\" rel=\"noopener\">Citation guide and generator</a></p>\n");
    for (t.sources) |s| {
        try w.print("<article id=\"src-{d}-{d}\"><h3>[{d}] ", .{ turn, s.n, s.n });
        try writeEscaped(w, s.title);
        try w.writeAll("</h3><p class=\"muted small\">");
        if (dk.answer.originLabel(s.origin) != null) {
            try writeBadge(w, s, null);
            try w.writeByte(' ');
        }
        if (s.year) |y| try w.print("Published {d}. ", .{y});
        if (s.page) |p| try w.print("Page {d}. ", .{p});
        try writeEscaped(w, s.heading);
        try w.writeAll("</p><blockquote>");
        try writePassage(w, t.answer, s);
        try w.writeAll("</blockquote>");
        if (s.page_image) |u| {
            try w.writeAll("<img loading=\"lazy\" alt=\"The page in the PDF\" src=\"");
            try writeEscaped(w, u);
            try w.writeAll("\">");
        }
        try w.writeAll("<p class=\"small\">");
        if (s.pdf) |u| {
            try w.writeAll("<a href=\"");
            try writeEscaped(w, u);
            try w.writeAll("\" target=\"_blank\" rel=\"noopener\">Open the PDF here</a> &middot; ");
        }
        try w.writeAll("<a href=\"");
        try writeEscaped(w, s.href);
        try w.writeAll("\">The whole text</a></p>");
        // Only a document of this server can be saved with its passage.
        if (may_save and std.mem.startsWith(u8, s.href, "/doc/") and s.href.len >= 37) {
            try w.writeAll("<form action=\"/projects\" method=\"post\" target=\"_blank\"><input type=\"hidden\" name=\"action\" value=\"draft\"><input type=\"hidden\" name=\"doc\" value=\"");
            try writeEscaped(w, s.href[5..37]);
            try w.writeAll("\"><input type=\"hidden\" name=\"passage\" value=\"");
            try writeEscaped(w, s.text[0..utf8Cut(s.text, dk.projects.max_text_bytes / 2)]);
            try w.writeAll("\"><button type=\"submit\" class=\"btn small\">Save to a project</button></form>");
        }
        if (may_mark) {
            try w.writeAll("<p class=\"marks small\" data-q=\"");
            try writeEscaped(w, t.question);
            try w.writeAll("\" data-url=\"");
            try writeEscaped(w, markedAs(s));
            try w.writeAll("\">For this question: </p>");
        }
        try writeCiteAs(w, s.title, s.year);
        try w.writeAll("</article>\n");
    }
    try w.writeAll("</aside>\n");
}

test "citations in an answer lead into the side panel; other brackets stay text" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeCited(&aw.writer, "Juries may acquit [1, 2]. <b> [9] [sic]", 2, 3);
    try std.testing.expectEqualStrings("Juries may acquit <a class=\"cite\" href=\"#src-3-1\">[1]</a> <a class=\"cite\" href=\"#src-3-2\">[2]</a>. &lt;b&gt; [9] [sic]", aw.written());
}

/// `12345` as `12,345`.
pub fn writeCount(w: *Writer, n: u64) Writer.Error!void {
    var buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return;
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try w.writeByte(',');
        try w.writeByte(c);
    }
}

pub const SourceRow = struct { name: []const u8, kind: []const u8, docs: ?u64, last_added: ?i64, collections: []const []const u8 };

/// The page that lists the sources the visitor may search, with what each holds. No script.
pub fn writeSourcesPage(w: *Writer, rows: []const SourceRow, now: i64) Writer.Error!void {
    try writeHead(w, "Sources");
    try w.writeAll("<body>");
    try writeSidePanel(w, false, .none);
    try w.writeAll("<main class=\"results-page\"><div class=\"head\">");
    try writeBrandHeading(w);
    try w.writeAll("</div><h2>Sources</h2>");
    if (rows.len == 0) {
        try w.writeAll("<p class=\"notice\">No sources are available here.</p>");
    } else {
        try w.writeAll("<div class=\"tablewrap\"><table class=\"data\"><thead><tr><th>Source</th><th>Kind</th><th>Documents</th><th>Last added</th><th>In collections</th><th></th></tr></thead><tbody>");
        for (rows) |r| {
            try w.writeAll("<tr><td><strong>");
            try writeEscaped(w, r.name);
            try w.writeAll("</strong></td><td>");
            try writeEscaped(w, kindLabel(r.kind));
            try w.writeAll("</td><td>");
            if (r.docs) |n| try writeCount(w, n) else try w.writeAll("<span class=\"muted\">?</span>");
            try w.writeAll("</td><td>");
            if (r.last_added) |t| {
                try writeDate(w, t);
                if (now > t) {
                    try w.writeAll(" <small class=\"muted\">(");
                    const days = @divFloor(now - t, 86400);
                    if (days == 0) try w.writeAll("today") else try w.print("{d} d ago", .{days});
                    try w.writeAll(")</small>");
                }
            } else try w.writeAll("<span class=\"muted\">&ndash;</span>");
            try w.writeAll("</td><td>");
            for (r.collections, 0..) |c, i| {
                if (i > 0) try w.writeAll(", ");
                try writeEscaped(w, c);
            }
            try w.writeAll("</td><td><a href=\"/search?q=source%3A");
            try query.writeEncoded(w, r.name);
            try w.writeAll("\">Search it</a></td></tr>");
        }
        try w.writeAll("</tbody></table></div>");
    }
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

pub const PeerNote = struct { name: []const u8, text: []const u8, ok: bool };

pub fn writeHead(w: *Writer, title: []const u8) Writer.Error!void {
    try w.writeAll("<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">" ++
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
        "<title>");
    try writeEscaped(w, title);
    try w.writeAll("</title><link rel=\"stylesheet\" href=\"/assets/style.css?v=" ++ style_version ++ "\">");
    const b = brand.current;
    if (b.css.len > 0) try w.print("<link rel=\"stylesheet\" href=\"/assets/brand.css?v={x}\">", .{std.hash.Wyhash.hash(0, b.css)});
    if (b.favicon != null) try w.writeAll("<link rel=\"icon\" href=\"/assets/favicon\">");
    try w.writeAll("</head>\n");
}

/// The server's name, or its logo, linking home.
pub fn writeBrandName(w: *Writer) Writer.Error!void {
    if (brand.current.logo == null) return writeEscaped(w, brand.current.name);
    try w.writeAll("<img class=\"brandlogo\" src=\"/assets/logo\" alt=\"");
    try writeEscaped(w, brand.current.name);
    try w.writeAll("\">");
}

pub fn writeBrandHeading(w: *Writer) Writer.Error!void {
    try w.writeAll("<h1 class=\"brand\"><a href=\"/\">");
    try writeBrandName(w);
    try w.writeAll("</a></h1>");
}

pub fn writeFooter(w: *Writer) Writer.Error!void {
    if (brand.current.footer.len == 0) return;
    try w.writeAll("<footer class=\"brandfoot muted small\">");
    try writeEscaped(w, brand.current.footer);
    try w.writeAll("</footer>");
}

fn isPicked(picked: []const []const u8, value: []const u8) bool {
    for (picked) |p| if (std.mem.eql(u8, p, value)) return true;
    return false;
}

/// The sources as tick boxes grouped by kind (works without JavaScript). Ticking a kind's "All" box means
/// every source of that kind, now and later. Nothing ticked searches everything.
fn writeSourcePicker(w: *Writer, f: Form) Writer.Error!void {
    if (f.sources.len == 0 and f.picked.len == 0 and f.collections.len == 0) return;
    try w.writeAll("<fieldset class=\"sources\"><legend>Sources <small>(none ticked: all)</small></legend>");
    if (f.collections.len > 0) {
        try w.writeAll("<div class=\"srcgroup\"><strong>Collections</strong>");
        for (f.collections) |col| {
            var buf: [80]u8 = undefined;
            const value = std.fmt.bufPrint(&buf, "collection:{s}", .{col.name}) catch continue;
            try w.writeAll("<label class=\"check\"");
            if (col.description.len > 0) {
                try w.writeAll(" title=\"");
                try writeEscaped(w, col.description);
                try w.writeAll("\"");
            }
            try w.writeAll("><input type=\"checkbox\" name=\"source\" value=\"");
            try writeEscaped(w, value);
            try w.writeAll(if (isPicked(f.picked, value)) "\" checked> " else "\"> ");
            try writeEscaped(w, col.name);
            try w.writeAll("</label>");
        }
        try w.writeAll("</div>");
    }
    var i: usize = 0;
    while (i < f.sources.len) {
        const kind = f.sources[i].kind;
        var end = i;
        while (end < f.sources.len and std.mem.eql(u8, f.sources[end].kind, kind)) end += 1;
        var kind_value_buf: [80]u8 = undefined;
        const kind_value = std.fmt.bufPrint(&kind_value_buf, "kind:{s}", .{kind}) catch "kind:";
        const whole_kind = isPicked(f.picked, kind_value);
        try w.writeAll("<div class=\"srcgroup\"><strong>");
        try writeEscaped(w, kindLabel(kind));
        try w.writeAll("</strong>");
        if (end - i > 1) {
            try w.writeAll("<label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"");
            try writeEscaped(w, kind_value);
            try w.writeAll(if (whole_kind) "\" checked> all of these</label>" else "\"> all of these</label>");
        }
        for (f.sources[i..end]) |src| {
            try w.writeAll("<label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"");
            try writeEscaped(w, src.name);
            try w.writeAll(if (whole_kind or isPicked(f.picked, src.name)) "\" checked> " else "\"> ");
            try writeEscaped(w, src.name);
            if (src.docs) |n| {
                try w.writeAll(" <small class=\"muted\">(");
                try writeCount(w, n);
                try w.writeAll(")</small>");
            }
            try w.writeAll("</label>");
        }
        try w.writeAll("</div>");
        i = end;
    }
    // A choice that is not in the list (a source since removed, or typed into the address) stays ticked, so it
    // is visible and can be unticked.
    for (f.picked) |p| {
        var known = false;
        if (std.mem.startsWith(u8, p, "collection:")) {
            for (f.collections) |col| if (std.mem.eql(u8, col.name, p["collection:".len..])) {
                known = true;
            };
            if (known) continue;
        }
        const is_kind = std.mem.startsWith(u8, p, "kind:");
        for (f.sources) |src| {
            if (if (is_kind) std.mem.eql(u8, src.kind, p["kind:".len..]) else std.mem.eql(u8, src.name, p)) known = true;
        }
        if (known) continue;
        try w.writeAll("<div class=\"srcgroup\"><strong>Not configured</strong><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"");
        try writeEscaped(w, p);
        try w.writeAll("\" checked> ");
        try writeEscaped(w, p);
        try w.writeAll("</label></div>");
    }
    try w.writeAll("</fieldset>");
}

fn writeSourceParams(w: *Writer, picked: []const []const u8) Writer.Error!void {
    for (picked) |p| {
        try w.writeAll("&amp;source=");
        try query.writeEncoded(w, p);
    }
}

fn writeForm(w: *Writer, f: Form) Writer.Error!void {
    try w.writeAll("<form class=\"search\" action=\"/search\" method=\"get\" role=\"search\">" ++
        "<input type=\"search\" name=\"q\" maxlength=\"1024\" aria-label=\"Search\" autofocus value=\"");
    try writeEscaped(w, f.q);
    // The Search button is the first button, so it is what the Enter key presses: it carries the mode, and a search
    // started with Enter stays in it.
    try w.writeAll("\">");
    if (f.mode == .all) try w.writeAll("<button type=\"submit\">Search</button>") else try w.print("<button type=\"submit\" name=\"type\" value=\"{s}\">Search</button>", .{f.mode.value()});
    try w.writeAll("<nav class=\"modes\" aria-label=\"Search type\">");
    for (Mode.list) |m| {
        try w.print("<button type=\"submit\" name=\"type\" value=\"{s}\" class=\"mode{s}\" aria-pressed=\"{s}\" title=\"Search {s}\"><span class=\"ico\" aria-hidden=\"true\">{s}</span><span class=\"lbl\">{s}</span></button>", .{ m.value(), if (m == f.mode) " on" else "", if (m == f.mode) "true" else "false", m.label(), m.icon(), m.label() });
    }
    // Chat is not a sort of result: it takes what is typed to the conversation screen.
    if (f.answers_offered) try w.writeAll("<button type=\"submit\" name=\"answer\" value=\"1\" class=\"mode\" title=\"Chat with your documents\"><span class=\"ico\" aria-hidden=\"true\">&#128172;</span><span class=\"lbl\">Chat</span></button>");
    if (f.dictionary_offered) try w.writeAll("<button type=\"submit\" name=\"dictionary\" value=\"1\" class=\"mode\" title=\"Look a word up in your dictionaries\"><span class=\"ico\" aria-hidden=\"true\">&#128214;</span><span class=\"lbl\">Dictionary</span></button>");
    try w.writeAll("</nav>");
    const open = if (f.language.len > 0 or f.picked.len > 0 or f.sort.len > 0 or f.peers_on) " open" else "";
    try w.writeAll("<div class=\"filterrow\">");
    try w.print("<details{s}><summary><span>Filters</span></summary><label>Language <input name=\"language\" maxlength=\"64\" value=\"", .{open});
    try writeEscaped(w, f.language);
    try w.writeAll("\"></label>");
    try writeSourcePicker(w, f);
    if (f.peer_names.len > 0) {
        try w.print("<label class=\"check\"><input type=\"checkbox\" name=\"peers\" value=\"1\"{s}> Also ask peers (", .{if (f.peers_on) " checked" else ""});
        for (f.peer_names, 0..) |n, i| {
            if (i > 0) try w.writeAll(", ");
            try writeEscaped(w, n);
        }
        try w.writeAll(")</label>");
    }
    if (f.semantic_offered) try w.print("<label class=\"check\"><input type=\"checkbox\" name=\"semantic\" value=\"1\"{s}> Also search by meaning (AI)</label>", .{if (f.semantic_checked) " checked" else ""});
    if (f.answers_offered) try w.print("<label class=\"check\"><input type=\"checkbox\" name=\"answer\" value=\"1\"{s}> Also write an answer with the local AI model (slower)</label>", .{if (f.answer_checked) " checked" else ""});
    try w.writeAll("<label>Excerpts <select name=\"snippets\">");
    for ([_]u8{ 1, 2, 3, 5 }) |n| try w.print("<option value=\"{d}\"{s}>{d}</option>", .{ n, if (n == f.snippets) " selected" else "", n });
    try w.writeAll("</select></label>");
    try w.writeAll("</details>");
    // Beside the Filters switch, not inside it, so the order can be changed without opening the filters.
    try w.writeAll("<select class=\"order\" name=\"sort\" aria-label=\"Order of results\" title=\"Order of results\">");
    const orders = [_][2][]const u8{ .{ "", "Best match" }, .{ "newest", "Newest" }, .{ "oldest", "Oldest" }, .{ "largest", "Largest" }, .{ "smallest", "Smallest" }, .{ "title", "Title" } };
    for (orders) |o| {
        try w.print("<option value=\"{s}\"{s}>{s}</option>", .{ o[0], if (std.mem.eql(u8, o[0], f.sort)) " selected" else "", o[1] });
    }
    try w.writeAll("</select>");
    try writeSafeNote(w, f.safe_note);
    try w.writeAll("</div></form>\n");
    try writeSafeForms(w, f.safe_note, f.back);
    if (f.regex_notice) |n| {
        try w.writeAll("<p class=\"error\" role=\"alert\">");
        try writeEscaped(w, n);
        try w.writeAll("</p>\n");
    }
}

/// The left panel: the search syntax at a glance, with links to the full guides.
fn writeSidePanel(w: *Writer, regex_enabled: bool, login: LoginNote) Writer.Error!void {
    try w.writeAll("<input type=\"checkbox\" id=\"sidetoggle\" class=\"sidetoggle\" aria-label=\"Show search tips\"><label for=\"sidetoggle\" class=\"burger\" title=\"Search tips\">&#9776;</label><label for=\"sidetoggle\" class=\"scrim\"></label>");
    try w.writeAll("<aside class=\"side\" aria-label=\"Search tips\"><h2>Search tips</h2>");
    try w.writeAll("<h3>Words</h3><dl><dt><code>\"exact phrase\"</code></dt><dd>words together, in order</dd>" ++
        "<dt><code>a OR b</code></dt><dd>either word</dd>" ++
        "<dt><code>a -b</code></dt><dd>a, but not b</dd>" ++
        "<dt><code>comp*</code></dt><dd>words starting with comp</dd>" ++
        "<dt><code>word~</code></dt><dd>allow typos (up to two for longer words)</dd>" ++
        "<dt><code>title:word</code></dt><dd>only in the title</dd></dl>");
    try w.writeAll("<h3>Filters</h3><dl><dt><code>ext:pdf</code></dt><dd>file extension</dd>" ++
        "<dt><code>type:image</code></dt><dd>page, text, pdf, document, image, video, audio&hellip;</dd>" ++
        "<dt><code>site:example.org</code></dt><dd>one website</dd>" ++
        "<dt><code>size:&gt;1mb</code></dt><dd>bigger or smaller</dd>" ++
        "<dt><code>modified:7d</code></dt><dd>changed in the last 7 days</dd>" ++
        "<dt><code>modified:&gt;2026-01-01</code></dt><dd>changed after a date</dd>" ++
        "<dt><code>lang:en</code></dt><dd>language</dd>" ++
        "<dt><code>source:name</code></dt><dd>one source</dd>" ++
        "<dt><code>-ext:pdf</code></dt><dd>a minus leaves them out</dd></dl>");
    if (regex_enabled) try w.writeAll("<h3>Regular expressions</h3><dl><dt><code>re:/\\d{3}-\\d{4}/</code></dt><dd>keep results whose text matches the pattern</dd>" ++
        "<dt><code>re:/colou?r/i</code></dt><dd>the <code>i</code> ignores case</dd>" ++
        "<dt><code>-re:/draft/</code></dt><dd>leave out those that match</dd></dl><p class=\"small\">Use it together with at least one word.</p>");
    try w.writeAll("<p class=\"small\"><a href=\"/sources\">Sources</a> &middot; <a href=\"/help/search\">Full guide</a>");
    if (regex_enabled) try w.writeAll(" &middot; <a href=\"/help/regex\">Regex guide</a>");
    try w.writeAll(" &middot; <a href=\"/citations\">Citations</a> &middot; <a href=\"/projects\">Projects</a>");
    try w.writeAll("</p>");
    _ = login; // the Login button is in the page header
    try w.writeAll("</aside>\n");
}

pub fn writeHome(w: *Writer, notice: ?[]const u8) Writer.Error!void {
    return writeHomeWith(w, notice, false);
}

/// The home page; `regex_enabled` adds the regex filter to the form.
pub fn writeHomeWith(w: *Writer, notice: ?[]const u8, regex_enabled: bool) Writer.Error!void {
    return writeHomeForm(w, notice, .{ .regex_enabled = regex_enabled });
}

/// The home page with a prepared form (the source list and so on).
/// Safe search as the visitor meets it: on (with a way to unlock when the server has a PIN), or off in this browser.
pub const SafeNote = enum { none, on_unlockable, on, unlocked };

/// What the side panel offers about signing in with an API key.
pub const LoginNote = enum { none, offered, signed_in };

/// The Login button at the top right of the search pages, or Logout when signed in.
fn writeLoginButton(w: *Writer, login: LoginNote) Writer.Error!void {
    switch (login) {
        .none => {},
        .offered => try w.writeAll("<div class=\"loginbtn\"><a href=\"/login\">Login</a></div>\n"),
        .signed_in => try w.writeAll("<form class=\"loginbtn\" action=\"/logout\" method=\"post\"><button type=\"submit\">Logout</button></form>\n"),
    }
}

/// The safe-search state, on the line of the Filters switch at the right (inside the search form, so its fields name the
/// separate forms below with `form=`: a form cannot hold another form).
fn writeSafeNote(w: *Writer, note: SafeNote) Writer.Error!void {
    switch (note) {
        .none => {},
        .on => try w.writeAll("<div class=\"safenote muted small\">Safe search is on.</div>"),
        .on_unlockable => try w.writeAll("<div class=\"safenote muted small\"><span>Safe search is on.</span> <label>PIN <input form=\"unlockform\" type=\"password\" name=\"pin\" inputmode=\"numeric\" autocomplete=\"off\" size=\"6\" aria-label=\"PIN to unlock safe search\"></label> <button form=\"unlockform\" type=\"submit\" class=\"secondary\">Unlock</button></div>"),
        .unlocked => try w.writeAll("<div class=\"safenote muted small\"><span>Safe search is off in this browser.</span> <button form=\"lockform\" type=\"submit\" class=\"secondary\">Turn it back on</button></div>"),
    }
}

/// The forms the safe-search controls belong to (empty: their fields are inside the search form).
fn writeSafeForms(w: *Writer, note: SafeNote, back: []const u8) Writer.Error!void {
    const id: []const u8, const action: []const u8 = switch (note) {
        .on_unlockable => .{ "unlockform", "/unlock" },
        .unlocked => .{ "lockform", "/lock" },
        else => return,
    };
    try w.print("<form id=\"{s}\" action=\"{s}\" method=\"post\">", .{ id, action });
    if (back.len > 0) {
        try w.writeAll("<input type=\"hidden\" name=\"back\" value=\"");
        try writeEscaped(w, back);
        try w.writeAll("\">");
    }
    try w.writeAll("</form>\n");
}

pub fn writeHomeForm(w: *Writer, notice: ?[]const u8, form: Form) Writer.Error!void {
    const regex_enabled = form.regex_enabled;
    try writeHead(w, brand.current.name);
    try w.writeAll("<body class=\"home\">");
    try writeLoginButton(w, form.login);
    try writeSidePanel(w, regex_enabled, form.login);
    try w.writeAll("<main>");
    try writeBrandHeading(w);
    try w.writeAll("\n");
    try writeForm(w, form);
    if (notice) |n| {
        try w.writeAll("<p class=\"error\" role=\"alert\">");
        try writeEscaped(w, n);
        try w.writeAll("</p>");
    }
    try w.writeAll(search_script);
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

pub fn writeResults(w: *Writer, f: Form, page: dk.search.Page, offset: u32, page_size: u32) Writer.Error!void {
    try writeHead(w, if (f.q.len > 0) f.q else brand.current.name);
    try w.writeAll("<body>");
    try writeLoginButton(w, f.login);
    try writeSidePanel(w, f.regex_enabled, f.login);
    // The gallery uses the width of the window (the text results keep a reading width).
    try w.writeAll(if (f.images) "<main class=\"results-page gallery-page\">" else "<main class=\"results-page\">");
    try w.writeAll("<div class=\"head\">");
    try writeBrandHeading(w);
    try writeForm(w, f);
    try w.writeAll("</div>\n");
    if (f.definition) |d| try writeDefinitionCard(w, d);
    if (f.semantic_text) |t| {
        try w.writeAll("<p class=\"muted small\">");
        try writeEscaped(w, t);
        try w.writeAll("</p>\n");
    }
    try writeInterpretation(w, f, page, offset);
    if (f.cited) |box| try writeCitedBox(w, box);
    if (f.default_note) |name| {
        try w.writeAll("<p class=\"muted small\">Searching only <strong>");
        try writeEscaped(w, name);
        try w.writeAll("</strong> (the default). <a href=\"/search?q=");
        try query.writeEncoded(w, f.q);
        try w.writeAll("&amp;sources=all\">Search all sources</a></p>\n");
    }
    if (f.peer_notes.len > 0) {
        try w.writeAll("<p class=\"muted small\">Peers: ");
        for (f.peer_notes, 0..) |n, i| {
            if (i > 0) try w.writeAll("; ");
            try w.writeAll("<strong>");
            try writeEscaped(w, n.name);
            try w.writeAll("</strong> ");
            try writeEscaped(w, n.text);
        }
        try w.writeAll("</p>\n");
    }

    if (page.hits.len == 0) {
        try w.writeAll("<p class=\"notice\">No results for &ldquo;");
        try writeEscaped(w, f.q);
        try w.writeAll("&rdquo;.</p>");
        if (f.did_you_mean) |d| {
            try w.writeAll("<p class=\"notice\">Did you mean <a href=\"/search?q=");
            try query.writeEncoded(w, d);
            try w.writeAll("\"><strong>");
            try writeEscaped(w, d);
            try w.writeAll("</strong></a>?</p>");
        }
    } else if (f.images) {
        try writeGallery(w, f, page.hits);
    } else {
        try w.writeAll("<ol class=\"results\" start=\"");
        try w.print("{d}", .{offset + 1});
        try w.writeAll("\"");
        if (f.feedback) {
            try w.writeAll(" data-feedback=\"1\" data-q=\"");
            try writeEscaped(w, f.q);
            try w.writeAll("\"");
        }
        try w.writeAll(">\n");
        for (page.hits, 0..) |h, i| try writeHit(w, h, f.translate_url, i < f.hit_thumbs.len and f.hit_thumbs[i]);
        try w.writeAll("</ol>\n");
    }

    try writeFallback(w, f);
    if (!f.images and page.hits.len >= 3) {
        var buf: [max_narrow_tags]NarrowTag = undefined;
        const common = commonTags(page.hits, &buf);
        if (common.len > 0) {
            try w.writeAll("<p class=\"related narrow\">Narrow by tag: ");
            for (common) |c| {
                if (std.mem.indexOfScalar(u8, c.tag, '"') != null) continue;
                var tb: [96]u8 = undefined;
                const clause = if (std.mem.indexOfScalar(u8, c.tag, ' ') != null)
                    std.fmt.bufPrint(&tb, "tag:\"{s}\"", .{c.tag}) catch continue
                else
                    std.fmt.bufPrint(&tb, "tag:{s}", .{c.tag}) catch continue;
                var lb: [400]u8 = undefined;
                var lw: Writer = .fixed(&lb);
                lw.writeAll("#") catch continue;
                writeEscaped(&lw, c.tag) catch continue;
                try writeSearchLink(w, f, 0, clause, lb[0..lw.end]);
                try w.writeAll(" ");
            }
            try w.writeAll("</p>\n");
        }
    }
    if (f.related.len > 0 and !f.images) {
        try w.writeAll("<p class=\"related\">Related searches: ");
        for (f.related, 0..) |word, i| {
            if (i > 0) try w.writeAll(" &middot; ");
            try writeSearchLink(w, f, 0, word, word); // the words are letters and digits only (see related.zig)
        }
        try w.writeAll("</p>\n");
    }
    if (f.feedback and f.q.len > 0 and !f.images) {
        try w.writeAll("<details class=\"suggest\"><summary>A site missing from these results?</summary><form class=\"suggest\" data-q=\"");
        try writeEscaped(w, f.q);
        try w.writeAll("\"><textarea name=\"url\" rows=\"2\" placeholder=\"https://example.org/ (one address a line)\" required maxlength=\"8000\" spellcheck=\"false\" aria-label=\"Addresses of the sites\"></textarea> <button type=\"submit\">Suggest</button> <span class=\"msg\" role=\"status\"></span></form><p class=\"hint\">Each address is added to the sites to crawl and kept as a good answer for this search. Ctrl+Enter sends.</p></details>\n");
    }
    if (offset > 0 or page.has_more) {
        try w.writeAll("<nav class=\"pager\" aria-label=\"Pages\"><span>");
        if (offset > 0) try writePagerLink(w, f, offset -| page_size, "&larr; Previous");
        try w.writeAll("</span><span class=\"pages\">");
        try writePageNumbers(w, f, offset, page_size);
        try w.writeAll("</span><span>");
        if (page.has_more) try writePagerLink(w, f, offset + page_size, "Next &rarr;");
        try w.writeAll("</span></nav>\n");
    }
    try w.writeAll(search_script);
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

/// The opt-in fallback: a way to ask the providers, their results (labelled external), and links to other engines.
fn writeFallback(w: *Writer, f: Form) Writer.Error!void {
    if (f.web_href) |href| {
        try w.writeAll("<p class=\"muted small\"><a href=\"");
        try writeEscaped(w, href);
        try w.writeAll("\">Also search the web through ");
        try writeEscaped(w, f.web_names);
        try w.writeAll("</a> (your words are sent to that service)</p>\n");
    }
    if (f.external.len > 0) {
        try w.writeAll("<h2 class=\"external-heading\">From the web</h2><p class=\"muted small\">Results from other services, asked for by this server with your words; they are not part of this index and not ranked with it.</p><ol class=\"results external\">\n");
        for (f.external) |e| {
            try w.writeAll("<li><a class=\"title\" href=\"");
            try writeEscaped(w, e.url);
            try w.writeAll("\" rel=\"noopener noreferrer nofollow\">");
            try writeEscaped(w, e.title);
            try w.writeAll("</a><div class=\"url\">");
            try writeEscaped(w, e.url);
            try w.writeAll("</div>");
            if (e.snippet) |s| {
                try w.writeAll("<p class=\"snippet\">");
                try writeEscaped(w, s);
                try w.writeAll("</p>");
            }
            try w.writeAll("<div class=\"source\">via ");
            try writeEscaped(w, e.provider);
            try w.writeAll(" &middot; external</div></li>\n");
        }
        try w.writeAll("</ol>\n");
    }
    for (f.external_notes) |n| {
        try w.writeAll("<p class=\"muted small\">");
        try writeEscaped(w, n);
        try w.writeAll("</p>\n");
    }
    if (f.fallback_links.len > 0) {
        try w.writeAll("<p class=\"muted small\">Search elsewhere: ");
        for (f.fallback_links, 0..) |l, i| {
            if (i > 0) try w.writeAll(" &middot; ");
            try w.writeAll("<a href=\"");
            try writeEscaped(w, l.href);
            try w.writeAll("\" rel=\"noopener noreferrer nofollow\">");
            try writeEscaped(w, l.label);
            try w.writeAll("</a>");
        }
        try w.writeAll("</p>\n");
    }
}

/// How the query was read, and whether similar spellings were included.
fn writeInterpretation(w: *Writer, f: Form, page: dk.search.Page, offset: u32) Writer.Error!void {
    if (page.fuzzy) {
        try w.writeAll("<p class=\"notice\">Showing results that include similar spellings of your words. ");
        // Offer the strict search back, keeping the rest of the query.
        try w.writeAll("<a href=\"/search?q=");
        try query.writeEncoded(w, f.q);
        if (f.sort.len > 0) {
            try w.writeAll("&amp;sort=");
            try query.writeEncoded(w, f.sort);
        }
        if (f.language.len > 0) {
            try w.writeAll("&amp;language=");
            try query.writeEncoded(w, f.language);
        }
        try writeSourceParams(w, f.picked);
        if (f.regex.len > 0) {
            try w.writeAll("&amp;regex=");
            try query.writeEncoded(w, f.regex);
        }
        try w.writeAll("&amp;fuzzy=0\">Search exactly as typed</a></p>\n");
    }
    if (page.ignored.len > 0) {
        try w.writeAll("<p class=\"muted small\">Left out as too common to help: ");
        for (page.ignored, 0..) |word, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll("<code>");
            try writeEscaped(w, word);
            try w.writeAll("</code>");
        }
        try w.writeAll(" (they appear in a large share of all documents). Put words in quotes to require them.</p>\n");
    }
    if (page.interpreted) |text| {
        try w.writeAll("<p class=\"muted small\">Searching for: <code>");
        try writeEscaped(w, text);
        try w.writeAll("</code> <a href=\"/help/search\">how this works</a></p>\n");
    }
    _ = offset;
}

fn writeHit(w: *Writer, h: dk.search.Hit, translate: ?[]const u8, thumb: bool) Writer.Error!void {
    try w.writeAll("<li>");
    if (thumb) {
        try w.writeAll("<a class=\"hit-thumb\" tabindex=\"-1\" aria-hidden=\"true\" href=\"");
        try writeViewHref(w, h);
        try w.writeAll("\"><img loading=\"lazy\" decoding=\"async\" alt=\"\" src=\"");
        try writeViewHref(w, h);
        try w.writeAll("/thumb\"></a>");
    }
    const label = h.title orelse h.url orelse "(untitled)";
    if (h.url) |u| if (h.remote_view == null and std.mem.startsWith(u8, u, "zim://")) {
        // An article of a ZIM file: it opens from the file (see handler.zimPage).
        try w.writeAll("<a class=\"title\" href=\"/zim/");
        try writeEscaped(w, u["zim://".len..]);
        try w.writeAll("\">");
        try writeEscaped(w, label);
        try w.writeAll("</a><div class=\"url\">");
        try writeEscaped(w, u);
        try w.writeAll("</div>");
        return finishHit(w, h);
    };
    if (h.url) |u| if (isLinkable(u)) {
        try w.writeAll("<a class=\"title\" href=\"");
        try writeEscaped(w, u);
        try w.writeAll("\" rel=\"noopener noreferrer\">");
        try writeEscaped(w, label);
        try w.writeAll("</a>");
        try w.writeAll("<div class=\"url\">");
        try writeEscaped(w, u);
        try w.writeAll("</div>");
        if (translate) |service| if (isPublicWeb(u)) try writeTranslateLink(w, service, u);
        return finishHit(w, h);
    };
    // An address a browser cannot open (a file on the server, for instance): the title opens the viewer.
    try w.writeAll("<a class=\"title\" href=\"");
    try writeViewHref(w, h);
    try w.writeAll("\">");
    try writeEscaped(w, label);
    try w.writeAll("</a>");
    if (h.url) |u| {
        try w.writeAll("<div class=\"url\">");
        try writeEscaped(w, u);
        try w.writeAll("</div>");
    }
    try finishHit(w, h);
}

/// Whether an address is one an outside service could fetch. Hidden services, this machine and private networks are
/// not, and naming them to such a service would tell it they exist.
fn isPublicWeb(url: []const u8) bool {
    const rest = if (std.ascii.startsWithIgnoreCase(url, "https://")) url[8..] else if (std.ascii.startsWithIgnoreCase(url, "http://")) url[7..] else return false;
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (authority.len == 0 or std.mem.indexOfAny(u8, authority, "@[") != null) return false;
    const host = std.mem.trimEnd(u8, authority[0 .. std.mem.indexOfScalar(u8, authority, ':') orelse authority.len], ".");
    const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return false;
    // A name ends in letters; an address in digits.
    if (dot + 1 >= host.len or std.ascii.isDigit(host[dot + 1])) return false;
    for ([_][]const u8{ ".onion", ".i2p", ".local", ".localhost", ".lan", ".internal", ".home", ".arpa" }) |private| {
        if (std.ascii.endsWithIgnoreCase(host, private)) return false;
    }
    return true;
}

/// The configured translation service, with the page's address where `{url}` stands.
fn writeTranslateLink(w: *Writer, service: []const u8, url: []const u8) Writer.Error!void {
    const at = std.mem.indexOf(u8, service, "{url}") orelse return;
    try w.writeAll("<a class=\"translate small\" href=\"");
    try writeEscaped(w, service[0..at]);
    try query.writeEncoded(w, url);
    try writeEscaped(w, service[at + "{url}".len ..]);
    try w.writeAll("\" rel=\"noopener noreferrer\">Translate this page</a>");
}

/// Pictures as a grid: the picture itself from this server when its original is served (the browser scales it; nothing is
/// stored or resized here), otherwise the file name; each links to the document page.
fn writeGallery(w: *Writer, f: Form, hits: []const dk.search.Hit) Writer.Error!void {
    try w.writeAll("<ul class=\"gallery\">\n");
    for (hits, 0..) |h, i| {
        const label = h.title orelse h.url orelse "(untitled)";
        try w.writeAll("<li><a href=\"");
        try writeViewHref(w, h);
        try w.writeAll("\" title=\"");
        try writeEscaped(w, label);
        try w.writeAll("\">");
        if (i < f.gallery_ok.len and f.gallery_ok[i]) {
            try w.writeAll("<img loading=\"lazy\" decoding=\"async\" alt=\"");
            try writeEscaped(w, label);
            try w.writeAll("\" src=\"");
            try writeViewHref(w, h);
            // A small copy from the thumbnail cache when there is one; else a picture of a file is shown from the file,
            // one of the web through the relay.
            if (f.gallery_thumbs) {
                try w.writeAll("/thumb\">");
            } else try w.writeAll(if (h.url) |u| (if (std.mem.startsWith(u8, u, "file://")) "/file\">" else "/image\">") else "/file\">");
        } else try w.writeAll("<span class=\"nopic\">no preview</span>");
        try w.writeAll("<span class=\"cap\">");
        try writeEscaped(w, label);
        try w.writeAll("</span></a></li>\n");
    }
    try w.writeAll("</ul>\n");
}

/// A tag as a link that lists every page with it (`tag:nature`, quoted when it has a space). A tag with a quote is not offered.
fn writeTagChip(w: *Writer, tag: []const u8) Writer.Error!void {
    if (tag.len == 0 or std.mem.indexOfScalar(u8, tag, '"') != null) return;
    try w.writeAll("<a class=\"tag\" href=\"/search?q=tag%3A");
    if (std.mem.indexOfScalar(u8, tag, ' ') != null) {
        try w.writeAll("%22");
        try query.writeEncoded(w, tag);
        try w.writeAll("%22");
    } else try query.writeEncoded(w, tag);
    try w.writeAll("\" title=\"Every page tagged ");
    try writeEscaped(w, tag);
    try w.writeAll("\">#");
    try writeEscaped(w, tag);
    try w.writeAll("</a> ");
}

/// The tags that occur on at least two of the results, commonest first (at most `max_narrow_tags`): ways to narrow the search.
const max_narrow_tags = 8;
const NarrowTag = struct { tag: []const u8, count: u32 };

fn commonTags(hits: []const dk.search.Hit, out: *[max_narrow_tags]NarrowTag) []const NarrowTag {
    var seen: [96]NarrowTag = undefined;
    var n: usize = 0;
    for (hits) |h| for (h.tags) |t| {
        var found = false;
        for (seen[0..n]) |*s| if (std.mem.eql(u8, s.tag, t)) {
            s.count += 1;
            found = true;
            break;
        };
        if (!found and n < seen.len) {
            seen[n] = .{ .tag = t, .count = 1 };
            n += 1;
        }
    };
    var k: usize = 0;
    while (k < max_narrow_tags) : (k += 1) {
        var best: ?usize = null;
        for (seen[0..n], 0..) |s, i| {
            if (s.count < 2) continue;
            if (best == null or s.count > seen[best.?].count) best = i;
        }
        const b = best orelse break;
        out[k] = seen[b];
        seen[b].count = 0;
    }
    return out[0..k];
}

fn finishHit(w: *Writer, h: dk.search.Hit) Writer.Error!void {
    if (h.snippet) |s| if (s.len > 0) {
        try w.writeAll("<p class=\"snippet\">");
        try writeSnippet(w, s);
        try w.writeAll("</p>");
    };
    for (h.more_snippets) |m| {
        try w.writeAll("<p class=\"snippet more\">");
        try writeSnippet(w, m);
        try w.writeAll("</p>");
    }
    if (h.tags.len > 0) {
        try w.writeAll("<p class=\"tags\">");
        for (h.tags) |t| try writeTagChip(w, t);
        try w.writeAll("</p>");
    }
    try w.writeAll("<div class=\"source\">");
    if (dk.domainlist.hiddenNetworkOf(h.url)) |net| {
        try w.writeAll(if (std.mem.eql(u8, net, "onion")) "<span class=\"badge\" title=\"A Tor onion address: it opens only in Tor Browser or another Tor-enabled browser\">Tor</span> " else "<span class=\"badge\" title=\"An I2P address: it opens only through an I2P router\">I2P</span> ");
    }
    if (h.node) |n| {
        try w.writeAll("<strong>");
        try writeEscaped(w, n);
        try w.writeAll("</strong> &middot; ");
    }
    try writeEscaped(w, h.connector);
    if (h.kind) |k| {
        try w.writeAll(" &middot; ");
        try writeEscaped(w, k);
    }
    if (h.size) |n| {
        try w.writeAll(" &middot; ");
        try writeSize(w, n);
    }
    if (h.author) |au| if (au.len > 0) {
        try w.writeAll(" &middot; by ");
        try writeEscaped(w, au);
    };
    if (h.modified_at) |t| {
        try w.writeAll(" &middot; ");
        try writeDate(w, t);
    }
    try w.writeAll(" &middot; <a href=\"");
    try writeViewHref(w, h);
    try w.writeAll("\">Stored text</a>");
    if (h.same_in.len > 0) {
        try w.writeAll(" &middot; same text in ");
        for (h.same_in, 0..) |n, i| {
            if (i > 0) try w.writeAll(", ");
            try writeEscaped(w, n);
        }
    }
    if (h.also_on.len > 0) {
        try w.writeAll(" &middot; also on ");
        for (h.also_on, 0..) |n, i| {
            if (i > 0) try w.writeAll(", ");
            try writeEscaped(w, n);
        }
    }
    try w.writeAll("</div>");
    if (h.explain) |e| try writeWhy(w, e, h.score);
    try w.writeAll("</li>\n");
}

/// For the owner: how the score of a result came about. The text score (title and body weighted as configured) is multiplied
/// by the source's boost, the recency factor and the other factors (a demoted domain, a page in another language than the
/// reader's, a file name as a title); the text score alone for the title and for the body are shown for comparison.
fn writeWhy(w: *Writer, e: dk.search.Explain, score: f64) Writer.Error!void {
    try w.print("<details class=\"why\"><summary>why</summary><p>score {d:.2} = text {d:.2} (title alone {d:.2}, body alone {d:.2}) &times; source {d:.2} &times; recency {d:.2} &times; other {d:.2}</p></details>", .{ score, e.text, e.title, e.body, e.source, e.recency, e.adjust });
}

/// The page of the stored document: here, or on the peer that has it.
fn writeViewHref(w: *Writer, h: dk.search.Hit) Writer.Error!void {
    if (h.remote_view) |v| return writeEscaped(w, v);
    try w.writeAll("/doc/");
    try writeIdHex(w, h.id);
}

fn writeIdHex(w: *Writer, id: dk.document.Id) Writer.Error!void {
    const hex = std.fmt.bytesToHex(id, .lower);
    try w.writeAll(&hex);
}

/// `1.5 MB`, `300 B`: sizes people read.
pub fn writeSize(w: *Writer, n: u64) Writer.Error!void {
    if (n < 1024) return w.print("{d} B", .{n});
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var v: f64 = @floatFromInt(n);
    var i: usize = 0;
    v /= 1024;
    while (v >= 1024 and i + 1 < units.len) : (i += 1) v /= 1024;
    try w.print("{d:.1} {s}", .{ v, units[i] });
}

/// A Unix time as `2026-11-16` (UTC).
pub fn writeDate(w: *Writer, secs: i64) Writer.Error!void {
    const days = @divFloor(secs, 86400);
    // Civil-from-days (Howard Hinnant's algorithm).
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(@max(y, 0))), @as(u64, @intCast(m)), @as(u64, @intCast(d)) }); // unsigned, so no "+" is printed
}

/// The viewer page for one document: what is known about it and its stored text.
pub const OpenLink = struct { href: []const u8, label: []const u8 };

/// One line at the top of the viewer pages: the name and a search box.
pub fn writeTopBar(w: *Writer, mode: Mode) Writer.Error!void {
    try w.writeAll("<header class=\"topbar\"><a class=\"brand\" href=\"/\">");
    try writeBrandName(w);
    try w.writeAll("</a>" ++
        "<form class=\"search\" action=\"/search\" method=\"get\" role=\"search\">" ++
        "<input type=\"search\" name=\"q\" maxlength=\"1024\" aria-label=\"Search\" placeholder=\"Search\">" ++
        "<button type=\"submit\"");
    // A picture's page keeps searching pictures: Enter in the box sends the type like the results page does.
    if (mode != .all) try w.print(" name=\"type\" value=\"{s}\"", .{mode.value()});
    try w.writeAll(">Search</button></form></header>\n");
}

/// A page from a ZIM file. `body` was made safe by the sanitizer.
pub fn writeArticle(w: *Writer, title: []const u8, source: []const u8, body: []const u8) Writer.Error!void {
    try writeHead(w, title);
    try w.writeAll("<body>");
    try writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage\"><h2 class=\"doctitle\">");
    try writeEscaped(w, title);
    try w.writeAll("</h2>\n<p class=\"muted small\">From the ZIM source <a href=\"/search?q=*&amp;connector=");
    try query.writeEncoded(w, source);
    try w.writeAll("\">");
    try writeEscaped(w, source);
    try w.writeAll("</a></p>\n<div class=\"doctext rendered article\">");
    try w.writeAll(body);
    try w.writeAll("</div>\n<p><a href=\"/\">&larr; New search</a></p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

pub fn writeDocument(w: *Writer, h: dk.search.Hit, text: ?[]const u8, cut: bool, open_links: []const OpenLink, rendered: ?[]const u8, is_markdown: bool, similar: []const dk.search.Hit) Writer.Error!void {
    try writeHead(w, h.title orelse h.url orelse "Document");
    try w.writeAll("<body>");
    try writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage\"><h2 class=\"doctitle\">");
    try writeEscaped(w, h.title orelse h.url orelse "(untitled)");
    try w.writeAll("</h2>\n<dl class=\"meta\">");
    try metaRow(w, "Source", h.connector);
    if (h.url) |u| {
        try w.writeAll("<dt>Address</dt><dd>");
        if (isLinkable(u)) {
            try w.writeAll("<a href=\"");
            try writeEscaped(w, u);
            try w.writeAll("\" rel=\"noopener noreferrer\">");
            try writeEscaped(w, u);
            try w.writeAll("</a>");
        } else try writeEscaped(w, u);
        try w.writeAll("</dd>");
    }
    if (h.kind) |k| try metaRow(w, "Kind", k);
    if (h.content_type) |ct| try metaRow(w, "Type", ct);
    if (h.language) |l| try metaRow(w, "Language", l);
    if (h.author) |a| try metaRow(w, "Author", a);
    if (h.size) |n| {
        try w.writeAll("<dt>Size</dt><dd>");
        try writeSize(w, n);
        try w.writeAll("</dd>");
    }
    inline for (.{ .{ "Modified", h.modified_at }, .{ "Published", h.published_at }, .{ "Added", h.indexed_at } }) |row| {
        if (row[1]) |t| {
            try w.print("<dt>{s}</dt><dd>", .{row[0]});
            try writeDate(w, t);
            try w.writeAll("</dd>");
        }
    }
    try w.writeAll("</dl>\n");
    // Sound and video whose file is served are played here.
    if (h.content_type) |ct| for ([_][]const u8{ "video", "audio" }) |tag| {
        if (!std.mem.startsWith(u8, ct, tag)) continue;
        for (open_links) |l| if (std.mem.endsWith(u8, l.href, "/file")) {
            try w.print("<{s} class=\"player\" controls preload=\"metadata\" src=\"", .{tag});
            try writeEscaped(w, l.href);
            try w.print("\">This browser cannot play it; open the original file instead.</{s}>\n", .{tag});
        };
    };
    if (open_links.len > 0) {
        try w.writeAll("<p>");
        for (open_links, 0..) |l, i| {
            if (i > 0) try w.writeAll(" ");
            try w.writeAll("<a class=\"button\" href=\"");
            try writeEscaped(w, l.href);
            try w.writeAll("\">");
            try writeEscaped(w, l.label);
            try w.writeAll("</a>");
        }
        try w.writeAll("</p>\n");
    }
    if (rendered) |html_body| {
        // `html_body` was made safe by the sanitizer.
        try w.writeAll("<h3>Document</h3>\n<div class=\"doctext rendered\">");
        try w.writeAll(html_body);
        try w.writeAll("</div>\n<p class=\"muted small\"><a href=\"/doc/");
        try writeIdHex(w, h.id);
        try w.writeAll("?view=text\">Show the plain text</a></p>\n");
        if (cut) try w.writeAll("<p class=\"muted small\">Only the beginning is shown.</p>\n");
    } else if (text) |t| {
        try w.writeAll("<h3>Stored text</h3>\n<pre class=\"doctext\">");
        try writeEscaped(w, t);
        try w.writeAll("</pre>\n");
        if (is_markdown) {
            try w.writeAll("<p class=\"muted small\"><a href=\"/doc/");
            try writeIdHex(w, h.id);
            try w.writeAll("\">Show it formatted</a></p>\n");
        }
        if (cut) try w.writeAll("<p class=\"muted small\">Only the beginning is shown.</p>\n");
    } else {
        try w.writeAll("<p class=\"notice\">The text of this document is not stored on this server (the source may be set to keep only what it needs for searching), so only what is known about it is shown.</p>\n");
    }
    if (similar.len > 0) {
        try w.writeAll("<section class=\"similar\"><h3>Similar documents</h3><ul>");
        for (similar) |s| {
            try w.writeAll("<li><a href=\"");
            try writeViewHref(w, s);
            try w.writeAll("\">");
            try writeEscaped(w, s.title orelse s.url orelse "(untitled)");
            try w.writeAll("</a> <span class=\"muted\">");
            try writeEscaped(w, s.connector);
            try w.writeAll("</span></li>");
        }
        try w.writeAll("</ul></section>");
    }
    try w.writeAll("<p><a href=\"/\">&larr; New search</a></p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

/// The page of a picture: the picture itself first (from the original this server serves, or through the relay), with
/// what is known about it laid out underneath: its direct link, the page it came from, its tags and words.
pub fn writeImageDocument(w: *Writer, h: dk.search.Hit, text: ?[]const u8, src: ?[]const u8, similar: []const dk.search.Hit) Writer.Error!void {
    const label = h.title orelse h.url orelse "Picture";
    try writeHead(w, label);
    try w.writeAll("<body>");
    try writeTopBar(w, .images);
    try w.writeAll("<main class=\"docpage imgpage\"><h2 class=\"doctitle\">");
    try writeEscaped(w, label);
    try w.writeAll("</h2>\n");

    // What the stored text says: "Image: ADDRESS", "Page: ADDRESS", "From the page: TITLE", "Tags: a, b", and the
    // words of the picture (alt text, title) on the other lines.
    var image_url: ?[]const u8 = null;
    var page_url: ?[]const u8 = h.url;
    var from_page: ?[]const u8 = null;
    var tags: ?[]const u8 = null;
    var words: [8][]const u8 = undefined;
    var n_words: usize = 0;
    if (text) |t| {
        var lines = std.mem.splitScalar(u8, t, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0) continue;
            if (image_url == null and std.mem.startsWith(u8, line, "Image: ")) {
                image_url = std.mem.trim(u8, line["Image: ".len..], " ");
            } else if (std.mem.startsWith(u8, line, "Page: ")) {
                page_url = std.mem.trim(u8, line["Page: ".len..], " ");
            } else if (std.mem.startsWith(u8, line, "From the page: ")) {
                from_page = line["From the page: ".len..];
            } else if (std.mem.startsWith(u8, line, "Tags: ")) {
                tags = line["Tags: ".len..];
            } else if (n_words < words.len and line.len <= 400) {
                words[n_words] = line;
                n_words += 1;
            }
        }
    }

    if (src) |s| {
        try w.writeAll("<figure class=\"photo\"><a href=\"");
        try writeEscaped(w, s);
        try w.writeAll("\" title=\"Open the picture on its own\"><img alt=\"");
        try writeEscaped(w, label);
        try w.writeAll("\" src=\"");
        try writeEscaped(w, s);
        try w.writeAll("\"></a></figure>\n");
    } else {
        try w.writeAll("<p class=\"notice\">The picture itself cannot be shown from this server (its original is not served here, and the relay for pictures of the web is off). Its links are below.</p>\n");
    }

    try w.writeAll("<dl class=\"meta photometa\">");
    if (image_url) |u| {
        try w.writeAll("<dt>Picture file</dt><dd>");
        if (isLinkable(u)) {
            try w.writeAll("<a href=\"");
            try writeEscaped(w, u);
            try w.writeAll("\" rel=\"noopener noreferrer\">");
            try writeEscaped(w, u);
            try w.writeAll("</a>");
        } else try writeEscaped(w, u);
        try w.writeAll("</dd>");
    }
    if (page_url) |u| {
        // A picture taken out of a book points back to the book's own page here.
        const in_book = std.mem.startsWith(u8, u, "/doc/");
        try w.writeAll(if (in_book) "<dt>In the book</dt><dd>" else "<dt>Found on</dt><dd>");
        if (in_book or isLinkable(u)) {
            try w.writeAll("<a href=\"");
            try writeEscaped(w, u);
            try w.writeAll("\" rel=\"noopener noreferrer\">");
            try writeEscaped(w, from_page orelse u);
            try w.writeAll("</a>");
        } else try writeEscaped(w, u);
        try w.writeAll("</dd>");
    }
    if (page_url) |u| if (hostOf(u)) |host| {
        try w.writeAll("<dt>Site</dt><dd><a href=\"/search?q=site%3A");
        try query.writeEncoded(w, host);
        try w.writeAll("&amp;type=images\">");
        try writeEscaped(w, host);
        try w.writeAll("</a> <span class=\"muted small\">more pictures from this site</span></dd>");
    };
    if (h.content_type) |ct| try metaRow(w, "Format", ct);
    if (h.size) |sz| {
        try w.writeAll("<dt>File size</dt><dd>");
        try writeSize(w, sz);
        try w.writeAll("</dd>");
    }
    if (h.author) |a| try metaRow(w, "By", a);
    if (h.language) |l| try metaRow(w, "Language", l);
    try metaRow(w, "Source", h.connector);
    inline for (.{ .{ "Taken or published", h.published_at }, .{ "Modified", h.modified_at }, .{ "Added here", h.indexed_at } }) |row| {
        if (row[1]) |t| {
            try w.print("<dt>{s}</dt><dd>", .{row[0]});
            try writeDate(w, t);
            try w.writeAll("</dd>");
        }
    }
    try w.writeAll("</dl>\n");

    if (tags) |tl| {
        try w.writeAll("<p class=\"tags\">");
        var it = std.mem.splitSequence(u8, tl, ", ");
        while (it.next()) |tag| try writeTagChip(w, std.mem.trim(u8, tag, " "));
        try w.writeAll("</p>\n");
    }
    if (n_words > 0) {
        try w.writeAll("<h3>About the picture</h3>\n");
        for (words[0..n_words]) |line| {
            try w.writeAll("<p>");
            try writeEscaped(w, line);
            try w.writeAll("</p>");
        }
    }
    if (similar.len > 0) {
        try w.writeAll("<section class=\"similar\"><h3>Similar</h3><ul>");
        for (similar) |sm| {
            try w.writeAll("<li><a href=\"");
            try writeViewHref(w, sm);
            try w.writeAll("\">");
            try writeEscaped(w, sm.title orelse sm.url orelse "(untitled)");
            try w.writeAll("</a> <span class=\"muted\">");
            try writeEscaped(w, sm.connector);
            try w.writeAll("</span></li>");
        }
        try w.writeAll("</ul></section>");
    }
    try w.writeAll("<p><a href=\"/\">&larr; New search</a></p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

fn hostOf(url: []const u8) ?[]const u8 {
    const rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else return null;
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const host = rest[0..end];
    if (host.len == 0 or std.mem.indexOfAny(u8, host, " \"<>@") != null) return null;
    return host;
}

fn metaRow(w: *Writer, name: []const u8, value: []const u8) Writer.Error!void {
    try w.print("<dt>{s}</dt><dd>", .{name});
    try writeEscaped(w, value);
    try w.writeAll("</dd>");
}

/// "Page 4" with the pages before it as links (the first, then the last eight before this one), so a reader can see how
/// far they have gone and step back to any of them. The pages after this one are not known: only "Next".
fn writePageNumbers(w: *Writer, f: Form, offset: u32, page_size: u32) Writer.Error!void {
    if (page_size == 0) return;
    const current: u32 = offset / page_size + 1;
    try w.writeAll("Page ");
    const first_shown: u32 = if (current > 9) current - 8 else 1;
    if (first_shown > 1) {
        try writePagerLink(w, f, 0, "1");
        try w.writeAll(" &hellip; ");
    }
    var p: u32 = first_shown;
    while (p < current) : (p += 1) {
        var label: [12]u8 = undefined;
        try writePagerLink(w, f, (p - 1) * page_size, std.fmt.bufPrint(&label, "{d}", .{p}) catch "");
        try w.writeAll(" ");
    }
    try w.print("<strong aria-current=\"page\">{d}</strong>", .{current});
}

fn writePagerLink(w: *Writer, f: Form, offset: u32, label_html: []const u8) Writer.Error!void {
    return writeSearchLink(w, f, offset, null, label_html);
}

/// A link to this search (with its choices) at `offset`, with `extra` added to the words when given.
fn writeSearchLink(w: *Writer, f: Form, offset: u32, extra: ?[]const u8, label_html: []const u8) Writer.Error!void {
    try w.writeAll("<a href=\"/search?q=");
    try query.writeEncoded(w, f.q);
    if (extra) |x| {
        try w.writeAll("%20");
        try query.writeEncoded(w, x);
    }
    if (f.sort.len > 0) {
        try w.writeAll("&amp;sort=");
        try query.writeEncoded(w, f.sort);
    }
    if (f.language.len > 0) {
        try w.writeAll("&amp;language=");
        try query.writeEncoded(w, f.language);
    }
    try writeSourceParams(w, f.picked);
    if (f.all_sources) try w.writeAll("&amp;sources=all");
    if (f.regex.len > 0) {
        try w.writeAll("&amp;regex=");
        try query.writeEncoded(w, f.regex);
        if (f.regex_ignore_case) try w.writeAll("&amp;regex_flags=i");
    }
    if (f.exact_only) try w.writeAll("&amp;fuzzy=0");
    if (f.snippets > 1) try w.print("&amp;snippets={d}", .{f.snippets});
    if (f.semantic_checked) try w.writeAll("&amp;semantic=1");
    if (f.mode != .all) try w.print("&amp;type={s}", .{f.mode.value()});
    if (offset > 0) try w.print("&amp;offset={d}", .{offset});
    try w.writeAll("\">");
    try w.writeAll(label_html);
    try w.writeAll("</a>");
}

/// The search tips page: the query language, typo tolerance, examples.
pub fn writeHelpSearch(w: *Writer, regex_enabled: bool) Writer.Error!void {
    try writeHead(w, "Search tips - dksearch");
    try w.writeAll("<body><main>");
    try writeBrandHeading(w);
    try w.writeAll("<h2>Search tips</h2>\n");
    try w.writeAll("<p>Just type words: results contain all of them, best matches first, and a title match counts more than a match in the text. Capitalised <code>AND</code>, <code>OR</code> and <code>NOT</code> and a few symbols let you say more.</p>\n");
    try w.writeAll("<div class=\"tablewrap\"><table class=\"data\"><thead><tr><th>You type</th><th>It means</th></tr></thead><tbody>");
    const rows = [_][2][]const u8{
        .{ "\"kernel module\"", "the exact phrase" },
        .{ "linux wayland", "both words (AND is the default)" },
        .{ "linux AND wayland", "both words, spelled out" },
        .{ "linux OR bsd", "either word" },
        .{ "linux NOT android", "linux, but not android" },
        .{ "linux -android", "the same, with a minus in front of the word to leave out" },
        .{ "+linux", "linux must be there (already the default; allowed for habit)" },
        .{ "(linux OR bsd) AND kernel", "grouping with parentheses" },
        .{ "comp*", "words that start with comp: compositor, compiler, computer&hellip;" },
        .{ "compositor~", "the word, or a word of the index a typo or two away from it" },
        .{ "\"window manager\"~5", "the two words within five words of each other, in any order" },
    };
    for (rows) |r| try w.print("<tr><td><code>{s}</code></td><td>{s}</td></tr>", .{ r[0], r[1] });
    try w.writeAll("</tbody></table></div>\n");
    try w.writeAll("<h3>Filters: narrow by what kind of document it is</h3><p>Write them in the search box next to your words. Put a minus in front to leave matching documents out. A search made only of filters (<code>ext:pdf</code>) lists the matches, newest first.</p>\n");
    try w.writeAll("<div class=\"tablewrap\"><table class=\"data\"><thead><tr><th>You type</th><th>It means</th></tr></thead><tbody>");
    const filter_rows = [_][2][]const u8{
        .{ "ext:pdf", "files with that extension (also <code>-ext:pdf</code> to leave them out)" },
        .{ "type:image", "a kind of document: page, text, markdown, pdf, document, image, video, audio, data, other" },
        .{ "mime:text/*", "a media type, exactly (<code>mime:application/pdf</code>) or a whole family (<code>mime:image/*</code>)" },
        .{ "source:notes", "documents from the source with that name" },
        .{ "lang:en", "documents in that language (<code>en</code> also finds <code>en-US</code>)" },
        .{ "site:example.org", "from that website, including its subdomains (<code>domain:</code> and <code>host:</code> work too)" },
        .{ "path:/docs/", "whose address starts with that path" },
        .{ "author:\"Jo Smith\"", "the author contains that text (quote values that have spaces)" },
        .{ "tag:linux", "documents carrying that tag; <code>meta.camera:acme</code> tests any other field a source provides" },
        .{ "size:&gt;1mb", "bigger than one megabyte; also <code>&lt;10k</code>, <code>&gt;=1gb</code> or <code>10k..2mb</code> (units b, k, m, g)" },
        .{ "modified:&gt;2026-01-01", "changed after that day; also <code>2026</code>, <code>2026-03</code>, <code>2026-03-15</code> or a range <code>2025-06..2025-12</code>" },
        .{ "modified:7d", "changed in the last 7 days (<code>d</code> days, <code>w</code> weeks, <code>m</code> months, <code>y</code> years)" },
        .{ "created:2025", "published in that year (what the source says); <code>indexed:</code> is when it was added here" },
        .{ "title:kernel", "the word must be in the title; <code>body:kernel</code> in the text; <code>title:(linux OR bsd)</code> works for a group" },
    };
    for (filter_rows) |r| try w.print("<tr><td><code>{s}</code></td><td>{s}</td></tr>", .{ r[0], r[1] });
    try w.writeAll("</tbody></table></div>\n<p>Several filters must all hold, except that the same filter written twice means either (<code>ext:pdf ext:md</code> finds PDFs and Markdown). A filter that does not make sense (<code>size:big</code>) is searched as ordinary text. Documents indexed before filters existed have no type, size or dates until they are imported again or the index is rebuilt.</p>\n");
    try w.writeAll("<h3>You do not have to spell everything right</h3><p>If a search finds fewer than three results, dksearch automatically tries again with words of the index that are a typo away (a letter missing, extra, wrong or swapped; two typos for words of six letters or more) and tells you it did, with a link to search exactly as typed. Short words (three letters or fewer) are never guessed at. To force it for one word, write <code>word~</code>, or <code>word~1</code> or <code>word~2</code> to say how many typos to allow.</p>\n");
    try w.writeAll("<h3>Good to know</h3><ul><li><code>AND</code>, <code>OR</code> and <code>NOT</code> only count as operators in capital letters; <code>and</code> or <code>or</code> in lower case are ordinary words. To search for the word itself, put it in quotes: <code>\"OR\"</code>.</li><li>A search with only excluded words (<code>-android</code>) has nothing to look for: add a word you do want.</li><li>When your query used these features, the results page shows how it was read (&ldquo;Searching for: &hellip;&rdquo;).</li>");
    if (regex_enabled) try w.writeAll("<li>For patterns that words cannot express (codes, dates, phone numbers), see <a href=\"/help/regex\">regular expressions</a>.</li>");
    try w.writeAll("</ul><p><a href=\"/\">&larr; Back to search</a></p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

/// How the regex filter works, with the limits this server applies.
pub fn writeHelpRegex(w: *Writer, limits: ?dk.regexsearch.Limits) Writer.Error!void {
    try writeHead(w, "Regular expressions - dksearch");
    try w.writeAll("<body><main>");
    try writeBrandHeading(w);
    try w.writeAll("<h2>Regular expressions</h2>\n");
    try w.writeAll("<p>A regular expression (&ldquo;regex&rdquo;) describes a pattern of text, such as &ldquo;three digits, a dash, four digits&rdquo;. Use one when words cannot say what you are looking for: part numbers, dates, phone numbers, spellings like <code>colou?r</code>.</p>\n");
    try w.writeAll("<h3>How to write one</h3><p>Type it in the search box between slashes after <code>re:</code>, together with your words and any filters: <code>invoice ext:pdf re:/INV-\\d{6}/</code>. Put <code>i</code> after the closing slash to ignore case (<code>re:/colou?r/i</code>). A minus in front, <code>-re:/draft/</code>, keeps only the documents that do <em>not</em> match. To match a slash, write <code>\\/</code>. One pattern per search.</p>\n");
    try w.writeAll("<h3>How a regex search works</h3><ol><li><strong>Your words choose the documents.</strong> Type at least one word in the search box. dksearch finds the documents that contain your words, best matches first, using its index. This is what keeps it fast.</li><li><strong>Then the regex checks their text.</strong> Each of those documents is read and tested against your pattern. Only the ones that contain a match are kept, and the match is highlighted in the result.</li><li><strong>It stops at a limit.</strong> To keep the server responsive it checks a limited number of documents; if it stopped early, the results may be incomplete, so make the words more specific.</li></ol>\n");
    if (limits) |l| try w.print("<p class=\"muted\">On this server: patterns up to {d} characters, up to {d} documents checked, about {d} ms in total, and at most {d} regex searches at once.</p>\n", .{ l.max_pattern_bytes, l.max_candidates, l.budget_ms, l.concurrency });
    try w.writeAll("<h3>The pattern language</h3><div class=\"tablewrap\"><table class=\"data\"><thead><tr><th>Write</th><th>Matches</th></tr></thead><tbody>");
    const rows = [_][2][]const u8{
        .{ "abc", "exactly abc" },
        .{ ".", "any one character (but not a line break)" },
        .{ "\\d &nbsp; \\w &nbsp; \\s", "a digit; a letter, digit or underscore; a space or tab" },
        .{ "[a-z] &nbsp; [^0-9]", "one letter from a to z; one character that is not a digit" },
        .{ "x* &nbsp; x+ &nbsp; x?", "zero or more; one or more; zero or one x" },
        .{ "x{3} &nbsp; x{2,4}", "exactly three; two to four x" },
        .{ "cat|dog", "cat or dog" },
        .{ "(ab)+", "ab, abab, ababab&hellip; (parentheses group)" },
        .{ "^ &nbsp; $", "the start; the end of a line" },
        .{ "\\b", "a word boundary, so <code>\\bcat\\b</code> finds cat but not concatenate" },
        .{ "(?i)", "at the start: ignore upper and lower case (or tick &ldquo;ignore case&rdquo;)" },
        .{ ".*?", "as little as possible (the &ldquo;lazy&rdquo; form of .*)" },
        .{ "\\. &nbsp; \\( &nbsp; \\\\", "a literal dot, parenthesis or backslash: put \\ in front of a symbol to mean the symbol itself" },
    };
    for (rows) |r| try w.print("<tr><td><code>{s}</code></td><td>{s}</td></tr>", .{ r[0], r[1] });
    try w.writeAll("</tbody></table></div>\n<h3>Examples</h3><div class=\"tablewrap\"><table class=\"data\"><thead><tr><th>Pattern</th><th>Finds</th></tr></thead><tbody>");
    const ex = [_][2][]const u8{
        .{ "\\d{3}-\\d{4}", "a phone-style number such as 555-0142" },
        .{ "\\b(18|19|20)\\d\\d\\b", "a year from 1800 to 2099" },
        .{ "colou?r", "color or colour" },
        .{ "\\w+@\\w+\\.\\w+", "something shaped like an email address" },
        .{ "v\\d+\\.\\d+(\\.\\d+)?", "a version number such as v2.4 or v2.4.1" },
        .{ "\\b[A-Z]{2,}\\b", "an ALL-CAPS word of two or more letters" },
    };
    for (ex) |r| try w.print("<tr><td><code>{s}</code></td><td>{s}</td></tr>", .{ r[0], r[1] });
    try w.writeAll("</tbody></table></div>\n<h3>Limits to know about</h3><ul><li>The pattern is matched on characters: <code>.</code> is one letter such as &eacute;, <code>[&agrave;-&yuml;]</code> is a range of letters and <code>\\w</code> includes letters outside ASCII. Unicode properties such as <code>\\p{L}</code> are not available, and case-insensitive matching only folds ASCII letters.</li><li>A pattern that takes too long on the documents it is tried on is refused with an explanation: make it simpler, for example avoid nesting <code>(a+)+</code>.</li><li>The pattern is part of the query, so the words and filters next to it can still use quotes, OR, NOT and so on (see <a href=\"/help/search\">search tips</a>).</li></ul><p><a href=\"/\">&larr; Back to search</a></p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

pub fn writeError(w: *Writer, status_text: []const u8, message: []const u8) Writer.Error!void {
    try writeHead(w, status_text);
    try w.writeAll("<body><main>");
    try writeBrandHeading(w);
    try w.writeAll("<p class=\"error\">");
    try writeEscaped(w, message);
    try w.writeAll("</p><p><a href=\"/\">Back to search</a></p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

pub const CitingCase = struct {
    href: []const u8,
    title: []const u8,
    year: []const u8,
    mentions: []const dk.goodlaw.Mention,

    fn warned(self: CitingCase) bool {
        return self.mentions.len > 0 and self.mentions[0].warning != null;
    }

    /// Those with a warning first, then the newest.
    pub fn before(_: void, a: CitingCase, b: CitingCase) bool {
        if (a.warned() != b.warned()) return a.warned();
        return std.mem.order(u8, a.year, b.year) == .gt;
    }
};

pub fn writeTranslation(w: *Writer, back: []const u8, title: []const u8, language: []const u8, text: []const u8, part: usize, of: usize) Writer.Error!void {
    try writeHead(w, "Translation");
    try w.writeAll("<body>");
    try writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage\"><h2 class=\"doctitle\">Translation of <a href=\"");
    try writeEscaped(w, back);
    try w.writeAll("\">");
    try writeEscaped(w, title);
    try w.writeAll("</a> into ");
    try writeEscaped(w, language);
    try w.print("</h2>\n<p><strong>Made by a machine and may be wrong</strong>, legal and religious terms especially. Check anything that matters against the original. Part {d} of {d}.</p>\n<div style=\"white-space: pre-wrap\">", .{ part, of });
    try writeEscaped(w, text);
    try w.writeAll("</div>\n<p>");
    for ([_]struct { bool, usize, []const u8 }{ .{ part > 1, part -| 1, "Previous part" }, .{ part < of, part + 1, "Next part" } }) |link| {
        if (!link[0]) continue;
        try w.writeAll("<a rel=\"nofollow\" href=\"");
        try writeEscaped(w, back);
        try w.print("/translate?part={d}\">{s}</a> ", .{ link[1], link[2] });
    }
    try w.writeAll("</p>");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

pub fn writeCitedBy(w: *Writer, back: []const u8, title: []const u8, cases: []const CitingCase, more: bool) Writer.Error!void {
    try writeHead(w, "Later cases that cite this");
    try w.writeAll("<body>");
    try writeTopBar(w, .all);
    try w.writeAll("<main class=\"docpage\"><h2 class=\"doctitle\">Later cases that cite <a href=\"");
    try writeEscaped(w, back);
    try w.writeAll("\">");
    try writeEscaped(w, title);
    try w.writeAll("</a></h2>\n<p><strong>This does not say whether the case is still good law.</strong> It lists the cases on this server that cite it, " ++
        "and marks those with a word such as \"overruled\" near the citation. The word may be about something else, and a case can be " ++
        "overturned without being cited this way. Read the cases before you rely on this one.</p>\n");
    var warned: usize = 0;
    for (cases) |c| {
        if (c.warned()) warned += 1;
    }
    if (cases.len == 0) {
        try w.writeAll("<p>No later case on this server cites it. That may only mean that this server does not hold them.</p>\n");
    } else try w.print("<p>{d} case(s){s}, {d} to read first.</p>\n<ol>", .{ cases.len, if (more) " (more exist than are shown)" else "", warned });
    for (cases) |c| {
        try w.writeAll("<li><a href=\"");
        try writeEscaped(w, c.href);
        try w.writeAll("\">");
        try writeEscaped(w, c.title);
        try w.writeAll("</a>");
        for (c.mentions) |m| {
            try w.writeAll("<p class=\"muted\">");
            if (m.warning) |word| {
                try w.writeAll("<strong class=\"error\">");
                try writeEscaped(w, word);
                try w.writeAll("?</strong> ");
            }
            try w.writeAll("&hellip;");
            try writeEscaped(w, m.excerpt);
            try w.writeAll("&hellip;</p>");
        }
        try w.writeAll("</li>\n");
    }
    if (cases.len > 0) try w.writeAll("</ol>\n");
    try writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn render(comptime f: anytype, args: anytype) ![]u8 {
    var aw: Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try @call(.auto, f, .{&aw.writer} ++ args);
    return aw.toOwnedSlice();
}

test "escaping covers the five HTML-significant characters" {
    const out = try render(writeEscaped, .{"<a href=\"x\" onclick='y'>&</a>"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("&lt;a href=&quot;x&quot; onclick=&#39;y&#39;&gt;&amp;&lt;/a&gt;", out);
}

test "only http and https URLs are linkable" {
    try testing.expect(isLinkable("http://example.org/"));
    try testing.expect(isLinkable("HTTPS://example.org/"));
    try testing.expect(!isLinkable("javascript:alert(1)"));
    try testing.expect(!isLinkable("data:text/html,<script>"));
    try testing.expect(!isLinkable("//example.org/"));
    try testing.expect(!isLinkable(" https://example.org/"));
    try testing.expect(!isLinkable("ftp://example.org/"));
    try testing.expect(!isLinkable(""));
}

test "snippet: markers become mark tags, everything else is escaped" {
    const out = try render(writeSnippet, .{"a <b>\x02hit\x03</b> & more"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a &lt;b&gt;<mark>hit</mark>&lt;/b&gt; &amp; more", out);
}

test "snippet: stray, nested and unclosed markers stay balanced; controls dropped" {
    const out = try render(writeSnippet, .{"\x03x\x02a\x02b\x03\x03y\x02z\x01w"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("x<mark>ab</mark>y<mark>zw</mark>", out);
}

test "results page: escapes titles, only links safe URLs, shows pager" {
    const hits = [_]dk.search.Hit{
        .{ .id = undefined, .connector = "wiki<script>", .url = "https://e.org/?a=1&b=2", .title = "T <i>1</i>", .snippet = "x \x02y\x03", .score = 1 },
        .{ .id = undefined, .connector = "c", .url = "javascript:alert(1)", .title = "Bad", .snippet = null, .score = 0.5 },
    };
    const page: dk.search.Page = .{ .hits = &hits, .has_more = true };
    const out = try render(writeResults, .{ Form{ .q = "a \"b\" <c>", .language = "en" }, page, @as(u32, 10), @as(u32, 10) });
    defer testing.allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "T &lt;i&gt;1&lt;/i&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "wiki&lt;script&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "href=\"https://e.org/?a=1&amp;b=2\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "href=\"javascript:") == null);
    // The one script on the page is our own search.js; nothing from a title or snippet becomes a tag.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "<script"));
    try testing.expect(std.mem.indexOf(u8, out, "<script src=\"/assets/search.js?v=") != null);
    try testing.expect(std.mem.indexOf(u8, out, "value=\"a &quot;b&quot; &lt;c&gt;\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<mark>y</mark>") != null);
    // Pager: previous goes to offset 0 (no offset param), next to offset 20.
    try testing.expect(std.mem.indexOf(u8, out, "href=\"/search?q=a%20%22b%22%20%3Cc%3E&amp;language=en\">&larr; Previous") != null);
    try testing.expect(std.mem.indexOf(u8, out, "&amp;offset=20\">Next") != null);
    // "Page 2" with page 1 as a link, and the current page not a link.
    try testing.expect(std.mem.indexOf(u8, out, "Page <a href=\"/search?q=a%20%22b%22%20%3Cc%3E&amp;language=en\">1</a> <strong aria-current=\"page\">2</strong>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<ol class=\"results\" start=\"11\">") != null);
}

test "empty results page and home page" {
    const none: dk.search.Page = .{ .hits = &.{}, .has_more = false };
    const out = try render(writeResults, .{ Form{ .q = "zzz" }, none, @as(u32, 0), @as(u32, 10) });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "No results for &ldquo;zzz&rdquo;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "class=\"pager\"") == null);

    const home = try render(writeHome, .{@as(?[]const u8, "Bad <query>")});
    defer testing.allocator.free(home);
    try testing.expect(std.mem.indexOf(u8, home, "Bad &lt;query&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, home, "action=\"/search\"") != null);
}

test "a result with an explanation shows how its score came about; one without shows nothing" {
    var hits = [_]dk.search.Hit{
        .{ .id = @splat(1), .connector = "web", .url = "https://e.org/a", .title = "A", .snippet = null, .score = 12.3, .explain = .{ .text = 12.3, .title = 7.7, .body = 11.5, .source = 1.0, .recency = 1.0, .adjust = 0.3 } },
        .{ .id = @splat(2), .connector = "web", .url = "https://e.org/b", .title = "B", .snippet = null, .score = 4 },
    };
    const out = try render(writeResults, .{ Form{ .q = "a" }, dk.search.Page{ .hits = &hits, .has_more = false }, @as(u32, 0), @as(u32, 10) });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "<details class=\"why\"><summary>why</summary><p>score 12.30 = text 12.30 (title alone 7.70, body alone 11.50) &times; source 1.00 &times; recency 1.00 &times; other 0.30</p></details>") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "class=\"why\""));
}

test "related searches are links with the word added to the query, and nothing is shown without any" {
    var hits = [_]dk.search.Hit{.{ .id = @splat(1), .connector = "web", .url = "https://e.org/a", .title = "A", .snippet = null, .score = 1 }};
    const page: dk.search.Page = .{ .hits = &hits, .has_more = false };
    const some = try render(writeResults, .{ Form{ .q = "linux", .language = "en", .related = &.{ "kernel", "distribution" } }, page, @as(u32, 0), @as(u32, 10) });
    defer testing.allocator.free(some);
    try testing.expect(std.mem.indexOf(u8, some, "<p class=\"related\">Related searches: <a href=\"/search?q=linux%20kernel&amp;language=en\">kernel</a> &middot; <a href=\"/search?q=linux%20distribution&amp;language=en\">distribution</a></p>") != null);
    const none = try render(writeResults, .{ Form{ .q = "linux" }, page, @as(u32, 0), @as(u32, 10) });
    defer testing.allocator.free(none);
    try testing.expect(std.mem.indexOf(u8, none, "Related searches") == null);
}

test "a result shows its tags as links, and tags shared by several results are offered to narrow the search" {
    const t1 = [_][]const u8{ "nature", "long exposure", "a&b" };
    const t2 = [_][]const u8{ "nature", "night" };
    const t3 = [_][]const u8{ "nature", "long exposure", "say \"hi\"" };
    var hits = [_]dk.search.Hit{
        .{ .id = @splat(1), .connector = "web", .url = "https://e.org/a", .title = "A", .snippet = null, .score = 3, .tags = &t1 },
        .{ .id = @splat(2), .connector = "web", .url = "https://e.org/b", .title = "B", .snippet = null, .score = 2, .tags = &t2 },
        .{ .id = @splat(3), .connector = "web", .url = "https://e.org/c", .title = "C", .snippet = null, .score = 1, .tags = &t3 },
    };
    const out = try render(writeResults, .{ Form{ .q = "sky" }, dk.search.Page{ .hits = &hits, .has_more = false }, @as(u32, 0), @as(u32, 10) });
    defer testing.allocator.free(out);
    // Chips: a space is quoted, markup is escaped, a tag with a quote is not offered.
    try testing.expect(std.mem.indexOf(u8, out, "<a class=\"tag\" href=\"/search?q=tag%3Anature\" title=\"Every page tagged nature\">#nature</a>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "href=\"/search?q=tag%3A%22long%20exposure%22\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, ">#a&amp;b</a>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "say") == null);
    // Narrowing: only tags on two or more results, commonest first, added to the query.
    try testing.expect(std.mem.indexOf(u8, out, "Narrow by tag: <a href=\"/search?q=sky%20tag%3Anature\">#nature</a> <a href=\"/search?q=sky%20tag%3A%22long%20exposure%22\">#long exposure</a>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "#night</a> <") == null or std.mem.indexOf(u8, out, "Narrow by tag: <a href=\"/search?q=sky%20tag%3Anight") == null);
    // Without tags nothing is shown.
    var bare = [_]dk.search.Hit{ hits[0], hits[1], hits[2] };
    for (&bare) |*h| h.tags = &.{};
    const none = try render(writeResults, .{ Form{ .q = "sky" }, dk.search.Page{ .hits = &bare, .has_more = false }, @as(u32, 0), @as(u32, 10) });
    defer testing.allocator.free(none);
    try testing.expect(std.mem.indexOf(u8, none, "Narrow by tag") == null and std.mem.indexOf(u8, none, "class=\"tags\"") == null);
}

test "a translate link is offered only for addresses an outside service could reach" {
    for ([_][]const u8{ "https://example.org/a?b=1", "http://de.wikipedia.org:80/wiki/Recht" }) |u| try std.testing.expect(isPublicWeb(u));
    for ([_][]const u8{ "file:///a.pdf", "http://localhost/x", "http://192.168.1.4/x", "http://abc.onion/x", "http://wiki.lan/", "http://intranet/", "https://user:pw@example.org/", "http://[::1]/", "http://printer.local./" }) |u|
        try std.testing.expect(!isPublicWeb(u));
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeTranslateLink(&w, "https://t.example/tr?tl=en&u={url}", "https://example.org/a b");
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "href=\"https://t.example/tr?tl=en&amp;u=https%3A%2F%2Fexample.org%2Fa") != null);
}

test "bold, code and fenced blocks are shown as such; what is in a box stays as written" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeAnswer(&aw.writer, .{ .question = "q", .answer = "## Head\n**Term. More** and `a[1] **x**` but 2**8 and <b>.\n```python\nif x: # **not bold** [1]\n```\nDone." }, 1, false);
    const out = aw.written();
    for ([_][]const u8{ "<strong>Head</strong>", "<code>a[1] **x**</code>", "2**8", "&lt;b&gt;", "<span class=\"hl-k\">if</span>", "<span class=\"hl-c\"># **not bold** [1]</span>", "class=\"copy\" hidden", "Done." }) |want| try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
    // The bold that runs over two sentences opens and closes in each.
    try std.testing.expectEqual(std.mem.count(u8, out, "<strong>"), std.mem.count(u8, out, "</strong>"));
    try std.testing.expect(std.mem.indexOf(u8, out, "**Term") == null and std.mem.indexOf(u8, out, "More**") == null);
}
