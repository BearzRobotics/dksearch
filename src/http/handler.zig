//! Transport-independent request handling: route a method and request target
//! to a `Response`. No sockets here, so every behaviour is unit-testable.
//!
//! This is an adapter over the core `Searcher`; it holds no search logic.

const std = @import("std");
const Allocator = std.mem.Allocator;
const http = std.http;
const dk = @import("dksearch");
const brand = @import("brand.zig");
const query = @import("query.zig");
const multipart = @import("multipart.zig");
const html = @import("html.zig");
const projectspage = @import("projectspage.zig");
const toapage = @import("toapage.zig");
const quotepage = @import("quotepage.zig");
const citations = @import("citations.zig");
const reader = @import("reader.zig");

pub const Header = http.Header;

pub const Response = struct {
    status: http.Status,
    content_type: []const u8,
    body: []const u8,
    headers: []const Header = &.{},
    /// Sent in place of `body`, from the open file; whoever sends the response closes it.
    file: ?FileBody = null,
    /// Sent in place of `body`, in pieces as it is made. What it points to lives as long as the response.
    live: ?Live = null,
};

/// The connection a live response writes to. `Gone` once the reader is no longer there.
pub const LiveOut = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, bytes: []const u8) error{Gone}!void,
};

pub const Live = struct { ctx: *anyopaque, run: *const fn (ctx: *anyopaque, out: LiveOut) void };

pub const FileBody = struct { io: std.Io, file: std.Io.File, size: u64 };

/// Longest filter value (language, connector) we accept.
const max_filter_bytes = 64;
/// Results per page on the HTML page.
pub const html_page_size: u32 = 10;
/// Pictures per page of the image gallery.
pub const gallery_page_size: u32 = 40;

const csp = "default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; img-src 'self' data:; media-src 'self'; form-action 'self'; " ++
    "base-uri 'none'; frame-ancestors 'none'";

/// Sent with every response.
pub const common_headers = [_]Header{
    .{ .name = "x-content-type-options", .value = "nosniff" },
    // Nothing is told to other sites; our own pages are named, which is how old browsers are told apart.
    .{ .name = "referrer-policy", .value = "same-origin" },
    .{ .name = "content-security-policy", .value = csp },
    .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
};
pub const no_store = Header{ .name = "cache-control", .value = "no-store" };
const asset_cache = Header{ .name = "cache-control", .value = "public, max-age=3600" };

pub const html_ct = "text/html; charset=utf-8";
const json_ct = "application/json";
const css_ct = "text/css; charset=utf-8";

pub fn headersWith(arena: Allocator, extra: []const Header) []const Header {
    const out = arena.alloc(Header, common_headers.len + extra.len) catch return &common_headers;
    @memcpy(out[0..common_headers.len], &common_headers);
    @memcpy(out[common_headers.len..], extra);
    return out;
}

/// Set by "Turn it back on": safe search stays on in this browser, owner and adult keys included (ended by the PIN).
const safe_cookie = "dks_safe";

const Route = enum { help_search, help_regex, citations_page, home, search_page, chat_page, chat_live, chats_action, chat_attach, chat_keep, chat_file, chat_dictate, settings_page, cite, sources_page, api_search, api_retrieve, api_cite, quote_page, dictionary_page, projects_page, project_file, project_chart, project_template, templates_page, authorities_page, api_answer, api_suggest, api_spelling, api_similar, unlock_page, lock_action, login_page, register_page, logout_action, feedback_action, suggest_action, search_script, notes_script, pdfread_script, api_export, api_peers, api_health, style, brand_style, brand_logo, brand_favicon, document, zim, wopi, wopi_draft, draft, draft_library, other };

fn route(path: []const u8) Route {
    if (std.mem.eql(u8, path, "/")) return .home;
    if (std.mem.eql(u8, path, "/search")) return .search_page;
    if (std.mem.eql(u8, path, "/chat")) return .chat_page;
    if (std.mem.eql(u8, path, "/chat/live")) return .chat_live;
    if (std.mem.eql(u8, path, "/chats")) return .chats_action;
    if (std.mem.eql(u8, path, "/projects")) return .projects_page;
    if (std.mem.eql(u8, path, "/projects/template")) return .project_template;
    if (std.mem.eql(u8, path, "/projects/chart")) return .project_chart;
    if (std.mem.eql(u8, path, "/quote")) return .quote_page;
    if (std.mem.eql(u8, path, "/dictionary")) return .dictionary_page;
    if (std.mem.eql(u8, path, "/projects/file")) return .project_file;
    if (std.mem.eql(u8, path, "/templates")) return .templates_page;
    if (std.mem.eql(u8, path, "/draft-server")) return .draft;
    if (std.mem.startsWith(u8, path, "/wopi/drafts/")) return .wopi_draft;
    if (std.mem.startsWith(u8, path, "/draft-library/")) return .draft_library;
    if (std.mem.eql(u8, path, "/authorities")) return .authorities_page;
    if (std.mem.eql(u8, path, "/chat/attach")) return .chat_attach;
    if (std.mem.eql(u8, path, "/chat/keep")) return .chat_keep;
    if (std.mem.eql(u8, path, "/chat/file")) return .chat_file;
    if (std.mem.eql(u8, path, "/chat/dictate")) return .chat_dictate;
    if (std.mem.eql(u8, path, "/settings")) return .settings_page;
    if (std.mem.eql(u8, path, "/cite")) return .cite;
    if (std.mem.eql(u8, path, "/citations")) return .citations_page;
    if (std.mem.eql(u8, path, "/sources")) return .sources_page;
    if (std.mem.eql(u8, path, "/help") or std.mem.eql(u8, path, "/help/search")) return .help_search;
    if (std.mem.eql(u8, path, "/help/regex")) return .help_regex;
    if (std.mem.eql(u8, path, "/api/v1/search")) return .api_search;
    if (std.mem.eql(u8, path, "/api/v1/retrieve")) return .api_retrieve;
    if (std.mem.eql(u8, path, "/api/v1/cite")) return .api_cite;
    if (std.mem.eql(u8, path, "/api/v1/answer")) return .api_answer;
    if (std.mem.eql(u8, path, "/unlock")) return .unlock_page;
    if (std.mem.eql(u8, path, "/lock")) return .lock_action;
    if (std.mem.eql(u8, path, "/login")) return .login_page;
    if (std.mem.eql(u8, path, "/register")) return .register_page;
    if (std.mem.eql(u8, path, "/logout")) return .logout_action;
    if (std.mem.eql(u8, path, "/feedback")) return .feedback_action;
    if (std.mem.eql(u8, path, "/suggest")) return .suggest_action;
    if (std.mem.eql(u8, path, "/api/v1/suggest")) return .api_suggest;
    if (std.mem.eql(u8, path, "/api/v1/spelling")) return .api_spelling;
    if (std.mem.eql(u8, path, "/api/v1/similar")) return .api_similar;
    if (std.mem.eql(u8, path, "/api/v1/export")) return .api_export;
    if (std.mem.eql(u8, path, "/api/v1/peers")) return .api_peers;
    if (std.mem.eql(u8, path, "/api/v1/health")) return .api_health;
    if (std.mem.eql(u8, path, "/assets/style.css")) return .style;
    if (std.mem.eql(u8, path, "/assets/brand.css")) return .brand_style;
    if (std.mem.eql(u8, path, "/assets/logo")) return .brand_logo;
    if (std.mem.eql(u8, path, "/assets/favicon")) return .brand_favicon;
    if (std.mem.eql(u8, path, "/assets/search.js")) return .search_script;
    if (std.mem.eql(u8, path, "/assets/notes.js")) return .notes_script;
    if (std.mem.eql(u8, path, "/assets/pdfread.js")) return .pdfread_script;
    if (std.mem.startsWith(u8, path, "/doc/")) return .document;
    if (std.mem.startsWith(u8, path, "/zim/")) return .zim;
    if (std.mem.startsWith(u8, path, "/wopi/files/")) return .wopi;
    return .other;
}

/// Handles one request. Never fails: problems become error responses.
/// `HEAD` is routed like `GET`; the transport layer omits the body.
pub fn handle(arena: Allocator, searcher: dk.search.Searcher, method: http.Method, target: []const u8) Response {
    return handleWith(arena, searcher, null, method, target);
}

/// Like `handle`, with the regex filter available when `regex` is set.
pub fn handleWith(arena: Allocator, searcher: dk.search.Searcher, regex: ?*dk.regexsearch.Service, method: http.Method, target: []const u8) Response {
    return handleServices(arena, searcher, .{ .regex = regex }, method, target);
}

/// What the public pages can use besides the index.
pub const Services = struct {
    /// The regular-expression filter, if the server offers it.
    regex: ?*dk.regexsearch.Service = null,
    /// Stored document texts, for the document viewer.
    content: ?dk.storage.ContentStore = null,
    /// Where an administrator keeps attached files (`[answers] library_folder`).
    library_folder: []const u8 = "",
    /// The files of the chat being answered, as passages (set for one question).
    attached: []const dk.answer.Passage = &.{},
    /// General chat, and the person's notes (set for one question).
    general: bool = false,
    against: bool = false,
    notes: []const []const u8 = &.{},
    /// Whose way of reasoning the question asks for.
    thinker: []const u8 = "",
    /// Original files of the sources that allow them to be opened (`serve_originals`).
    originals: ?*const dk.originals.Service = null,
    /// ZIM files whose articles can be shown from the file itself.
    zims: ?*const dk.zimserve.Service = null,
    /// The embedding server and the vectors, when `[embeddings]` is set (semantic=1 on search).
    embed: ?*const dk.embed.Service = null,
    /// Documents per source, counted now and then, for the source list and the page that lists the sources.
    source_stats: ?*dk.sourcestats.Cache = null,
    /// Domains never shown (the blocklist, and safe search's ban lists when on); null for none. The index applies it
    /// to searches; the handler to documents opened by id, peers' results and the like.
    lists: ?*const dk.domainlist.Lists = null,
    /// Safe search (ADR 0049): on for visitors by default; `unlock` holds the PIN and the unlocked browsers. `safe` is
    /// set for each request: whether safe search applies to the one being answered.
    /// Fetches the pictures of the web for the gallery (`[images] remote`); null: the gallery shows only local pictures.
    relay: ?*dk.imagerelay.Relay = null,
    /// The request being served (path and query): the safe-search buttons send the browser back to this search.
    request_target: []const u8 = "",
    safe_default: bool = false,
    unlock: ?*dk.safesearch.Unlock = null,
    /// The thumbnail cache of the gallery (`[images] thumbnails`); null: the gallery shows the originals.
    thumbs: ?*dk.thumbcache.Cache = null,
    /// The owner's password sign-in (`dksearch owner-password`, or the Access page of the administration interface).
    owner: ?*dk.owner.OwnerLogin = null,
    /// Add `Secure` to the sign-in cookie (set it when a proxy serves the site over HTTPS).
    cookie_secure: bool = false,
    /// What the request's `Accept-Language` said (set per request, never configured).
    accept_language: ?[]const u8 = null,
    /// Where the owner's marks on results are kept (`feedback.jsonl`); null: no feedback buttons. And whether the request
    /// being answered is from the owner signed in (set per request).
    feedback: ?*dk.feedback.Store = null,
    is_owner: bool = false,
    /// The drawing editor, when one is set up: its address and the folder shared with it.
    editor: ?Editing = null,
    /// Where the Bibles are looked for (`data_dir/bibles`).
    data_dir: ?[]const u8 = null,
    safe: bool = false,
    /// Results of highly boosted sources first (`[search] trusted_first`, from `trusted_min_boost` percent); a request's
    /// own `trusted=1` or `trusted=0` overrides it.
    trusted_first: bool = false,
    trusted_min_boost: u32 = 150,
    /// The most results one domain may have in a search (`[search] per_domain`; 0: no limit); a request's own
    /// `per_domain` overrides it.
    per_domain: u32 = 0,
    /// The collection the search page searches when nothing is picked (`search.default_collection`).
    default_collection: ?[]const u8 = null,
    /// The sources a visitor ticked for an answer (`source=` as written) and the names they stand for. Set for each
    /// request by `choosingSources`; none ticked: every source the caller may see.
    answer_sources: []const []const u8 = &.{},
    answer_only: ?[]const []const u8 = null,
    /// `search.translate_url`: the translation service linked from web results.
    translate_url: ?[]const u8 = null,
    /// The word list spelling suggestions come from (`search.spelling_file`).
    spelling: ?*const dk.spelling.Dictionary = null,
    /// `[search] dictionaries`; empty: no Dictionary mode.
    dictionaries: []const u8 = "",
    /// To read files as a request asks (StarDict dictionaries).
    io: ?std.Io = null,
    /// `[search] stardict` and `default_dictionary`.
    stardict: []const u8 = "",
    default_dictionary: []const u8 = "",
    /// This question is a word to look up.
    /// A document server that office files can be opened in (`[docserver]`).
    docserver: ?*const dk.docserver.Service = null,
    /// How a saved draft is fetched from the document server; tests put their own here.
    /// Makes a PDF of a Word file with the document server (replaced in tests).
    draft_pdf: *const fn (Allocator, std.Io, *dk.docserver.Service, []const u8) error{OutOfMemory}!?[]const u8 = dk.docservertest.toPdf,
    draft_fetch: *const fn (Allocator, std.Io, []const u8) error{OutOfMemory}!?[]const u8 = dk.docservertest.fetchSaved,
    /// The optional AI answer over retrieved passages (`[answers]`; null when off).
    answers: ?*dk.answer.Service = null,
    /// There is a chat, and it is turned off.
    chat_off: bool = false,
    /// Other search engines as a fallback (opt-in; null when `[fallback]` is off).
    fallback: ?*const dk.fallback.Settings = null,
    /// This node's identity (signs answers to callers that sent a nonce) and the nonces already seen (so a signed
    /// request cannot be used twice). Both null when the node has no identity.
    identity: ?*const dk.identity.Identity = null,
    replay: ?*dk.identity.Replay = null,
    /// Other nodes this one can ask (`peers=1`), if any are configured.
    peers: ?*dk.peers.Service = null,
    /// What retrieval derives from stored texts (chunks, PDF page indexes), kept between requests.
    retrieve_cache: ?*dk.retrievecache.Cache = null,
    /// The configured sources, for the Source drop-down (follows edits made in the admin panel).
    sources: ?*dk.sourcestore.Store = null,
    /// Named groups of sources, for the `collection:` filter and the Collections choice.
    collections: []const dk.config.Collection = &.{},
    /// The collections anyone may search without an API key; null means every source.
    anonymous: ?[]const []const u8 = null,
    /// API keys, if the server has any; null means none can be used.
    keys: ?*dk.access.KeyStore = null,
    /// What the caller of the request being handled may see. Set for each request by `handleAuthorized`, never
    /// by the request itself.
    scope: dk.access.Scope = .{},
    /// True if the caller presented a valid API key (as opposed to being anonymous).
    keyed: bool = false,
    /// Another site sent the browser here: nothing is asked or saved on its say-so.
    cross_site: bool = false,
    /// Limits how often visitors without a key can set off work beyond the search itself.
    throttle: ?*Throttle = null,
    /// Set for a request over that limit: it is searched, without meaning, other nodes or the web.
    throttled: bool = false,
    /// The tag chat narrowed this question to, chosen by the model from the index's tags.
    answer_tag: ?[]const u8 = null,
    /// The owner's saved conversations (`[answers] save_chats`); null: conversations are held in memory alone.
    chats: ?*dk.chats.Store = null,
    /// The owner's research projects; an account has its own folder.
    projects: ?*dk.projects.Store = null,
    /// Accounts made by the administrator, and the one signed in for this request.
    accounts: ?*dk.accounts.Store = null,
    user: ?dk.accounts.User = null,
    /// Where the answer's words go as they are written, for a live response.
    live: ?LiveOut = null,
    /// A fuller answer was asked for (`full=1`).
    full: bool = false,
    draw: bool = false,
    balanced: bool = false,
};

/// A count for each minute, shared by all anonymous callers (behind a proxy their addresses are not to be had).
pub const Throttle = struct {
    per_minute: u32,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    window: i64 = 0,
    used: u32 = 0,

    pub fn allow(self: *Throttle) bool {
        const window = @divFloor(std.Io.Clock.real.now(self.io).toSeconds(), 60);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (window != self.window) {
            self.window = window;
            self.used = 0;
        }
        if (self.used >= self.per_minute) return false;
        self.used += 1;
        return true;
    }
};

/// Whether this request would ask a model server, another node or a web provider.
fn wantsCostly(services: Services, r: Route, params: query.Params) bool {
    // Retrieval compares passages with a model, and an answer asks one several times.
    if (r == .api_retrieve and services.embed != null and params.get("q") != null) return true;
    if ((r == .chat_page or r == .chat_live or r == .api_answer) and services.answers != null and params.get("q") != null) return true;
    if (params.get("answer") != null and services.answers != null and params.get("q") != null) return true;
    if (wantsSemantic(params) and services.embed != null) return true;
    if (wantsPeers(params) and services.peers != null) return true;
    const fb = services.fallback orelse return false;
    if (fb.service == null or params.get("q") == null) return false;
    if (params.get("fallback")) |v| if (std.mem.eql(u8, v, "1")) return true;
    return fb.auto or if (params.get("web")) |v| std.mem.eql(u8, v, "1") else false;
}

/// Limits `q` to what the caller may see and tells it what the `collection:` names mean.
fn limitQuery(arena: Allocator, q: *dk.search.Query, services: Services) error{OutOfMemory}!void {
    q.scope = services.scope.sources;
    q.safe_search = services.safe;
    if (q.trusted_first == null and services.trusted_first) q.trusted_first = true;
    q.trusted_min_percent = services.trusted_min_boost;
    if (q.per_domain == 0) q.per_domain = services.per_domain;
    if (q.prefer_languages.len == 0) q.prefer_languages = try dk.langprefer.parseAcceptLanguage(arena, services.accept_language);
    const defs = try arena.alloc(dk.search.CollectionDef, services.collections.len);
    for (services.collections, defs) |c, *d| d.* = .{ .name = c.name, .sources = c.sources };
    q.collections = defs;
}

/// How much each source counts in the ranking (only those that differ from 100).
fn sourceBoosts(arena: Allocator, services: Services) error{OutOfMemory}![]const dk.search.SourceBoost {
    const store = services.sources orelse return &.{};
    var out: std.ArrayList(dk.search.SourceBoost) = .empty;
    for (store.snapshot()) |src| if (src.enabled and src.boost != 100) try out.append(arena, .{ .source = try arena.dupe(u8, src.name), .percent = src.boost });
    return out.items;
}

/// The collections the caller may search: those with at least one source it may see.
fn collectionChoices(arena: Allocator, services: Services) error{OutOfMemory}![]const html.CollectionChoice {
    var out: std.ArrayList(html.CollectionChoice) = .empty;
    for (services.collections) |c| {
        var any = false;
        for (c.sources) |s| if (services.scope.allows(s)) {
            any = true;
        };
        if (any) try out.append(arena, .{ .name = c.name, .description = c.description });
    }
    return out.items;
}

/// The enabled sources, sorted by kind and then name, for the Source drop-down.
/// `sourceChoices` with the number of documents of each (for the pages that show the list).
fn sourceChoicesFor(arena: Allocator, services: Services, searcher: dk.search.Searcher) error{OutOfMemory}![]const html.SourceChoice {
    const choices = try sourceChoices(arena, services);
    const cache = services.source_stats orelse return choices;
    const stats = try cache.get(arena, searcher);
    const out = try arena.alloc(html.SourceChoice, choices.len);
    for (choices, out) |c, *o| {
        o.* = c;
        for (stats) |s| if (std.mem.eql(u8, s.name, c.name)) {
            o.docs = s.docs;
        };
    }
    return out;
}

/// `/sources`: the sources the caller may search, with what each holds and which collections it is in.
fn sourcesPage(arena: Allocator, searcher: dk.search.Searcher, services: Services) error{OutOfMemory}!Response {
    const choices = try sourceChoicesFor(arena, services, searcher);
    const stats: []const dk.search.SourceStat = if (services.source_stats) |c| try c.get(arena, searcher) else &.{};
    const rows = try arena.alloc(html.SourceRow, choices.len);
    for (choices, rows) |c, *r| {
        var last: ?i64 = null;
        for (stats) |s| if (std.mem.eql(u8, s.name, c.name)) {
            last = s.last_added;
        };
        var colls: std.ArrayList([]const u8) = .empty;
        for (services.collections) |col| {
            if (services.scope.sources != null and !collectionVisible(services, col)) continue;
            for (col.sources) |m| if (std.mem.eql(u8, m, c.name)) {
                try colls.append(arena, col.name);
                break;
            };
        }
        r.* = .{ .name = c.name, .kind = c.kind, .docs = c.docs, .last_added = last, .collections = colls.items };
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeSourcesPage(&aw.writer, rows, 0) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// True if the caller's scope covers every source of `col` (so naming it reveals nothing).
fn collectionVisible(services: Services, col: dk.config.Collection) bool {
    for (col.sources) |m| if (!services.scope.allows(m)) return false;
    return true;
}

/// Results that hold the same text or are the same page, folded into the first (the best), which lists where else
/// they are in `same_in`. Results without an identity are never folded.
/// The gallery shows a picture once. The picture's own address (the first line of its stored text, `Image: ADDRESS`) says
/// which file it is, so two records of one file (two sources stored it, or a page lists it twice) are one picture. When the
/// text cannot be read, the page, the words and the stored size stand in for it.
fn foldRepeatedPictures(arena: Allocator, services: Services, hits: []const dk.search.Hit) error{OutOfMemory}![]const dk.search.Hit {
    var out: std.ArrayList(dk.search.Hit) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (hits) |h| {
        if (try pictureKey(arena, services, h)) |key| {
            if ((try seen.getOrPut(arena, key)).found_existing) continue;
        }
        try out.append(arena, h);
    }
    return out.items;
}

fn pictureKey(arena: Allocator, services: Services, h: dk.search.Hit) error{OutOfMemory}!?[]const u8 {
    if (h.node == null) {
        if (services.content) |store| {
            const text = store.get(arena, h.id) catch null;
            if (text) |t| {
                const line = t[0..(std.mem.indexOfScalar(u8, t, '\n') orelse t.len)];
                if (std.mem.startsWith(u8, line, "Image: ") and line.len > 7) return try std.fmt.allocPrint(arena, "i\x00{s}", .{line[7..]});
            }
        }
    }
    const url = h.url orelse return null;
    const title = h.title orelse return null;
    return try std.fmt.allocPrint(arena, "p\x00{s}\x00{s}\x00{d}", .{ url, title, h.size orelse 0 });
}

fn groupDuplicates(arena: Allocator, hits: []const dk.search.Hit) error{OutOfMemory}![]const dk.search.Hit {
    var out: std.ArrayList(dk.search.Hit) = .empty;
    var first_of: std.StringHashMapUnmanaged(usize) = .empty;
    for (hits) |h| {
        if (h.ident) |ident| {
            if (first_of.get(ident)) |at| {
                var names: std.ArrayList([]const u8) = .empty;
                try names.appendSlice(arena, out.items[at].same_in);
                if (!std.mem.eql(u8, out.items[at].connector, h.connector)) {
                    var have = false;
                    for (names.items) |n| if (std.mem.eql(u8, n, h.connector)) {
                        have = true;
                    };
                    if (!have) try names.append(arena, h.connector);
                }
                out.items[at].same_in = names.items;
                continue;
            }
            try first_of.put(arena, ident, out.items.len);
        }
        try out.append(arena, h);
    }
    return out.items;
}

fn sourceChoices(arena: Allocator, services: Services) error{OutOfMemory}![]const html.SourceChoice {
    const store = services.sources orelse return &.{};
    var out: std.ArrayList(html.SourceChoice) = .empty;
    for (store.snapshot()) |src| if (src.enabled and services.scope.allows(src.name)) try out.append(arena, .{ .name = try arena.dupe(u8, src.name), .kind = try arena.dupe(u8, src.kind) });
    std.mem.sort(html.SourceChoice, out.items, {}, struct {
        fn lt(_: void, a: html.SourceChoice, b: html.SourceChoice) bool {
            const k = std.mem.order(u8, a.kind, b.kind);
            if (k != .eq) return k == .lt;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return out.items;
}

pub fn handleServices(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, target: []const u8) Response {
    return handleAuthorized(arena, searcher, services, method, target, null);
}

/// Like `handleServices`, for a caller that may present an API key (`Authorization: Bearer dkk_...`): what it may
/// see is the scope of its key, or, with no key, the anonymous scope of the server.
pub fn handleAuthorized(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, target: []const u8, authorization: ?[]const u8) Response {
    return handleSigned(arena, searcher, services, method, target, authorization, .{});
}

/// What a request says about who sent it beyond the API key: the address it was sent to and a peer's signature
/// (see identity.zig).
pub const Caller = struct {
    /// The request's Cookie header and body (the safe-search unlock form is the one thing here that is posted).
    cookie: ?[]const u8 = null,
    body: []const u8 = "",
    host: ?[]const u8 = null,
    /// The request's Accept-Language header: pages in other languages rank lower.
    accept_language: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    signed: ?dk.identity.Signed = null,
    /// The browser says another site sent it here (`Sec-Fetch-Site: cross-site`).
    cross_site: bool = false,
    client: u64 = 0,
    /// A `dk-nonce` without a signature: the caller only wants the answer signed.
    nonce_only: ?[]const u8 = null,
};

/// Like `handleAuthorized`, for a caller that may also have signed its request. A key bound to a node needs that
/// node's signature, and when this node has an identity it signs the answers to callers that sent a nonce.
pub fn handleSigned(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, target: []const u8, authorization: ?[]const u8, caller: Caller) Response {
    var resp = handleInner(arena, searcher, services, method, target, authorization, caller) catch |e| switch (e) {
        error.OutOfMemory => plain(.service_unavailable, "temporarily out of memory\n"),
    };
    if (services.identity) |id| {
        const nonce: ?[]const u8 = if (caller.signed) |s| s.nonce else caller.nonce_only;
        if (nonce) |n| if (n.len == 22) {
            const sig = dk.identity.signResponse(arena, id, n, @backingInt(resp.status), resp.body) catch return resp;
            var id_buf: [dk.identity.id_len]u8 = undefined;
            const node = arena.dupe(u8, id.idText(&id_buf)) catch return resp;
            const headers = arena.alloc(Header, resp.headers.len + 2) catch return resp;
            @memcpy(headers[0..resp.headers.len], resp.headers);
            headers[resp.headers.len] = .{ .name = "dk-node", .value = node };
            headers[resp.headers.len + 1] = .{ .name = "dk-sig", .value = sig };
            resp.headers = headers;
        };
    }
    return resp;
}

/// The cookie that holds the key of a browser that signed in at /login.
pub const login_cookie = "dks_key";

/// The value of cookie `name` in a Cookie header.
fn cookieValue(cookie: ?[]const u8, name: []const u8) ?[]const u8 {
    const header = cookie orelse return null;
    var it = std.mem.splitScalar(u8, header, ';');
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " \t");
        if (p.len > name.len + 1 and std.mem.startsWith(u8, p, name) and p[name.len] == '=') return p[name.len + 1 ..];
    }
    return null;
}

/// The collections a bearer token's key may see, or an error message (a token that is not a valid key).
fn scopeFor(arena: Allocator, services: Services, authorization: ?[]const u8, caller: Caller, method: http.Method, target: []const u8) error{OutOfMemory}!union(enum) { ok: struct { scope: dk.access.Scope, keyed: bool, limited: ?u32 = null, adult: bool = false, owner: bool = false, user: ?dk.accounts.User = null }, refused: []const u8 } {
    if (authorization) |h| {
        const prefix = "Bearer ";
        if (std.ascii.startsWithIgnoreCase(h, prefix)) {
            const token = std.mem.trim(u8, h[prefix.len..], " \t");
            const store = services.keys orelse return .{ .refused = "this server has no API keys" };
            const found = (try store.lookup(arena, token)) orelse return .{ .refused = "the API key is not valid" };
            // A key bound to a node works only with that node's signature on this very request.
            if (found.node) |bound| {
                const replay = services.replay orelse return .{ .refused = "this key is bound to a node, and this server has no node identity to check signatures with" };
                const signed = caller.signed orelse return .{ .refused = "this key needs a signed request from its node (dk-node, dk-time, dk-nonce, dk-sig)" };
                var pk: [32]u8 = undefined;
                const host = try std.ascii.allocLowerString(arena, caller.host orelse "");
                const now = std.Io.Clock.real.now(replay.io).toSeconds();
                const verdict = dk.identity.verifyRequest(arena, signed, @tagName(method), target, host, now, replay, &pk);
                if (verdict != .ok) return .{ .refused = switch (verdict) {
                    .bad_time => "the request's signature is too old or from the future (check both clocks)",
                    .replayed => "the request's signature was already used",
                    else => "the request's signature is not valid",
                } };
                const want = dk.identity.parseId(bound) orelse return .{ .refused = "this key's node id is not valid" };
                if (!std.mem.eql(u8, &want, &pk)) return .{ .refused = "the request is signed by another node than the one this key is bound to" };
            }
            // A key with a limit: counted here; the seconds to wait if it is over.
            const wait: ?u32 = store.allow(found.id, found.rate);
            return .{ .ok = .{ .scope = try dk.access.resolve(arena, services.collections, found.collections), .keyed = true, .limited = wait, .adult = found.adult } };
        }
    }
    // A browser that signed in as the owner (the password at /login) sees everything, safe search lifted.
    if (authorization == null) if (services.owner) |o| if (o.valid(caller.cookie)) {
        return .{ .ok = .{ .scope = .{}, .keyed = true, .limited = null, .adult = true, .owner = true } };
    };
    // A browser that signed in with a key (the cookie of /login) is that key. A key that is no longer valid, or that is
    // bound to a node (which needs signatures), is not an error here: the browser is simply anonymous again.
    if (cookieValue(caller.cookie, login_cookie)) |token| if (services.keys) |store| {
        if (try store.lookup(arena, token)) |found| if (found.node == null) {
            const wait: ?u32 = store.allow(found.id, found.rate);
            return .{ .ok = .{ .scope = try dk.access.resolve(arena, services.collections, found.collections), .keyed = true, .limited = wait, .adult = found.adult } };
        };
    };
    // A browser signed in to an account sees that account's sources.
    var require_login = false;
    if (services.accounts) |accounts| {
        if (authorization == null) if (cookieValue(caller.cookie, dk.accounts.cookie_name)) |value| {
            if (try accounts.userOf(arena, value)) |u| {
                return .{ .ok = .{ .scope = .{ .sources = if (u.allSources()) null else u.sources }, .keyed = true, .adult = u.adult, .user = u } };
            }
        };
        require_login = (try accounts.load(arena)).require_login;
    }
    if (require_login) return .{ .ok = .{ .scope = .{ .sources = &.{} }, .keyed = false } };
    // Anonymous: every source unless the server limits it to some collections.
    const names = services.anonymous orelse return .{ .ok = .{ .scope = .{}, .keyed = false } };
    return .{ .ok = .{ .scope = try dk.access.resolve(arena, services.collections, names), .keyed = false } };
}

fn handleInner(arena: Allocator, searcher: dk.search.Searcher, services_in: Services, method: http.Method, target: []const u8, authorization: ?[]const u8, caller: Caller) error{OutOfMemory}!Response {
    var services = services_in;
    services.request_target = target;
    services.accept_language = caller.accept_language;
    // Turned off by an administrator: nothing here offers or asks the model.
    if (services.answers) |svc| if (svc.off.load(.acquire)) {
        services.answers = null;
        services.chat_off = true;
    };
    const regex = services.regex;
    const t = query.parseTarget(arena, target) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // Cannot tell whether the client wants JSON or HTML; use plain text.
        error.BadEncoding, error.TooManyParams => return plain(.bad_request, "bad request target\n"),
    };
    const r = route(t.path);
    const is_api = std.mem.startsWith(u8, t.path, "/api/");

    if (r == .other) {
        if (is_api) return apiError(arena, .not_found, "not_found", "no such endpoint");
        return htmlError(arena, .not_found, "Not found", "That page does not exist.");
    }
    if (method != .GET and method != .HEAD and !((r == .unlock_page or r == .lock_action or r == .login_page or r == .register_page or r == .logout_action or r == .feedback_action or r == .suggest_action or r == .chats_action or r == .projects_page or r == .project_file or r == .project_chart or r == .templates_page or r == .authorities_page or r == .chat_attach or r == .chat_keep or r == .chat_dictate or r == .settings_page or r == .draft or r == .wopi_draft) and method == .POST)) {
        var resp = if (is_api)
            try apiError(arena, .method_not_allowed, "method_not_allowed", "use GET")
        else
            try htmlError(arena, .method_not_allowed, "Method not allowed", "Use GET.");
        resp.headers = headersWith(arena, &.{ .{ .name = "allow", .value = "GET, HEAD" }, no_store });
        return resp;
    }

    // A document server's requests carry their own token (in the address, and Collabora also in an Authorization
    // header, which is not an API key): that token alone decides.
    if (r == .wopi) return wopiPage(arena, searcher, services, t.path, t.params);
    if (r == .wopi_draft) return wopiDraft(arena, services, method, t.path, caller, t.params);
    // So is a document server saving a draft: its token and its signature are the authorization.
    if (r == .draft) return draftServer(arena, services, method, authorization, caller, t.params);
    // And the library panel beside a draft, whose address holds a token of its own.
    if (r == .draft_library) return draftLibrary(arena, searcher, services, t.path, t.params);

    // Who is asking, and what they may see. Pages that show no documents need no key.
    switch (try scopeFor(arena, services_in, authorization, caller, method, target)) {
        .ok => |c| {
            services.scope = c.scope;
            services.keyed = c.keyed;
            services.cross_site = caller.cross_site;
            services.is_owner = c.owner;
            services.user = c.user;
            // Safe search applies unless this caller is adult (a key marked so) or has unlocked this browser.
            // "Turn it back on" sets a cookie that keeps safe search on in this browser even for the owner or an adult key.
            const forced = if (cookieValue(caller.cookie, safe_cookie)) |v| std.mem.eql(u8, v, "on") else false;
            services.safe = services.safe_default and (forced or (!c.adult and !(if (services.unlock) |u| u.unlocked(caller.cookie) else false)));
            if (c.limited) |wait| {
                const secs = try std.fmt.allocPrint(arena, "{d}", .{wait});
                var resp = if (is_api) try apiError(arena, .too_many_requests, "rate_limited", "this API key has made too many requests this minute") else try htmlError(arena, .too_many_requests, "Too many requests", "This key has made too many requests this minute. Try again shortly.");
                resp.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = secs }, no_store });
                return resp;
            }
            const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
            // An account anyone may make for themselves is no more trusted with the model than a visitor.
            const open_account = c.user != null and services.accounts != null and (try services.accounts.?.load(arena)).settings.registration == .open;
            if (!c.keyed or open_account) if (services.throttle) |t2| if ((wantsCostly(services, r, t.params) or std.mem.endsWith(u8, path, "/translate")) and !t2.allow()) {
                services.throttled = true;
            };
        },
        .refused => |why| {
            var resp = if (is_api) try apiError(arena, .unauthorized, "invalid_key", why) else try htmlError(arena, .unauthorized, "Not allowed", why);
            resp.headers = headersWith(arena, &.{ .{ .name = "www-authenticate", .value = "Bearer" }, no_store });
            return resp;
        },
    }
    // Copying documents needs a key, however open the server is to anonymous searches.
    if ((r == .api_export or r == .api_peers) and (!services.keyed or services.user != null)) {
        var resp = try apiError(arena, .unauthorized, "key_required", "exporting documents needs an API key (Authorization: Bearer ...)");
        resp.headers = headersWith(arena, &.{ .{ .name = "www-authenticate", .value = "Bearer" }, no_store });
        return resp;
    }
    if (is_api and r != .api_health and !services.keyed and services.scope.none()) {
        var resp = try apiError(arena, .unauthorized, "key_required", "this server needs an API key (Authorization: Bearer ...)");
        resp.headers = headersWith(arena, &.{ .{ .name = "www-authenticate", .value = "Bearer" }, no_store });
        return resp;
    }

    return switch (r) {
        .home => blk: {
            var aw: std.Io.Writer.Allocating = .init(arena);
            html.writeHomeForm(&aw.writer, null, .{ .semantic_offered = services.embed != null, .login = loginNote(services), .safe_note = safeNote(services), .back = backFor(services.request_target), .answers_offered = services.answers != null and !services.scope.none(), .dictionary_offered = hasDictionaries(services), .regex_enabled = regex != null, .sources = try sourceChoicesFor(arena, services, searcher), .collections = try collectionChoices(arena, services), .peer_names = try peerNames(arena, services) }) catch return error.OutOfMemory;
            break :blk htmlResponse(arena, .ok, aw.written());
        },
        .style => .{ .status = .ok, .content_type = css_ct, .body = html.style_css, .headers = headersWith(arena, &.{asset_cache}) },
        .brand_style => .{ .status = .ok, .content_type = css_ct, .body = brand.current.css, .headers = headersWith(arena, &.{asset_cache}) },
        .brand_logo => try brandAsset(arena, brand.current.logo),
        .brand_favicon => try brandAsset(arena, brand.current.favicon),
        .search_script => .{ .status = .ok, .content_type = "text/javascript; charset=utf-8", .body = html.search_js, .headers = headersWith(arena, &.{asset_cache}) },
        .notes_script => .{ .status = .ok, .content_type = "text/javascript; charset=utf-8", .body = html.notes_js, .headers = headersWith(arena, &.{asset_cache}) },
        .pdfread_script => .{ .status = .ok, .content_type = "text/javascript; charset=utf-8", .body = html.pdfread_js, .headers = headersWith(arena, &.{asset_cache}) },
        .api_health => try jsonResponse(arena, .ok, .{ .status = "ok" }),
        .citations_page => blk: {
            var work: citations.Work = .{};
            if (t.params.get("style")) |v| work.style = std.meta.stringToEnum(citations.Style, v) orelse .indigo;
            if (t.params.get("kind")) |v| work.kind = std.meta.stringToEnum(citations.Kind, v) orelse .book;
            inline for (.{ "author", "title", "container", "publisher", "year", "volume", "issue", "pages", "pin", "url", "court", "reporter" }) |name| {
                if (t.params.get(name)) |v| if (v.len <= 300 and std.unicode.utf8ValidateSlice(v)) {
                    @field(work, name) = std.mem.trim(u8, v, " \t\r\n");
                };
            }
            var aw: std.Io.Writer.Allocating = .init(arena);
            citations.writePage(arena, &aw.writer, work) catch return error.OutOfMemory;
            break :blk htmlResponse(arena, .ok, aw.written());
        },
        .help_search => blk: {
            var aw: std.Io.Writer.Allocating = .init(arena);
            html.writeHelpSearch(&aw.writer, regex != null) catch return error.OutOfMemory;
            break :blk htmlResponse(arena, .ok, aw.written());
        },
        .help_regex => blk: {
            var aw: std.Io.Writer.Allocating = .init(arena);
            html.writeHelpRegex(&aw.writer, if (regex) |svc| svc.limits else null) catch return error.OutOfMemory;
            break :blk htmlResponse(arena, .ok, aw.written());
        },
        .api_search => try apiSearch(arena, searcher, regex, services, try sourceChoices(arena, services), try sourceBoosts(arena, services), t.params),
        .api_retrieve => try apiRetrieve(arena, searcher, services, t.params),
        .api_cite => try apiCite(arena, searcher, services, t.params),
        .api_answer => try apiAnswer(arena, searcher, services, t.params),
        .api_suggest => try apiSuggest(arena, searcher, services, t.params),
        .api_spelling => try apiSpelling(arena, services, t.params),
        .unlock_page => try unlockPage(arena, services, method, caller),
        .login_page => try loginPage(arena, services, method, caller),
        .register_page => registerPage(arena, services, method, caller),
        .logout_action => try logoutAction(arena, services),
        .feedback_action => try feedbackAction(arena, services, method, caller),
        .suggest_action => try suggestAction(arena, services, method, caller),
        .lock_action => try lockAction(arena, services, caller),
        .api_similar => try apiSimilar(arena, searcher, services, t.params),
        .api_export => try apiExport(arena, searcher, services, t.params),
        .api_peers => try apiPeers(arena, services),
        .search_page => try pageSearch(arena, searcher, regex, services, try sourceChoicesFor(arena, services, searcher), try sourceBoosts(arena, services), t.params),
        .chat_page => try chatPage(arena, searcher, services, t.params),
        .chat_live => try chatLive(arena, searcher, services, t.params),
        .chats_action => try chatsAction(arena, services, method, caller),
        .projects_page => try projectsPage(arena, searcher, services, method, caller, t.params),
        .quote_page => try quotePage(arena, searcher, services, t.params),
        .dictionary_page => try dictionaryPage(arena, searcher, services, t.params),
        .project_chart => try projectChart(arena, searcher, services, method, caller, t.params),
        .project_template => try projectTemplate(arena, services, t.params),
        .project_file => try projectFile(arena, searcher, services, method, caller, t.params),
        .templates_page => try templatesPage(arena, services, method, caller, t.params),
        .authorities_page => try authoritiesPage(arena, searcher, services, method, caller, t.params),
        .chat_attach => try chatAttach(arena, services, method, caller),
        .chat_keep => try chatKeep(arena, services, method, caller),
        .chat_file => try chatFile(arena, services, t.params),
        .chat_dictate => try chatDictate(arena, services, method, caller),
        .settings_page => try settingsPage(arena, services, method, t.params, caller),
        .cite => try followCitation(arena, searcher, services, t.params),
        .sources_page => try sourcesPage(arena, searcher, services),
        .document => try documentPage(arena, searcher, services, t.path, t.params),
        .zim => try zimPage(arena, services, t.path),
        .wopi, .wopi_draft, .draft, .draft_library => unreachable, // answered above
        .other => unreachable,
    };
}

// ------------------------------------------------------------ parameters

pub const ParamError = struct { name: []const u8, message: []const u8 };

const Parsed = union(enum) {
    ok: struct { q: dk.search.Query, re: ?dk.regexsearch.Request, typed: []const u8 },
    bad: ParamError,
};

fn parseQuery(arena: Allocator, params: query.Params, html_mode: bool) error{OutOfMemory}!Parsed {
    var q: dk.search.Query = .{ .text = params.get("q") orelse "" };
    inline for (.{ "language", "content_type", "connector" }) |name| {
        if (params.get(name)) |v| if (v.len > 0) {
            if (!validFilter(v)) return .{ .bad = .{ .name = name, .message = "invalid filter value" } };
            @field(q, name) = v;
        };
    }
    if (params.get("offset")) |v| if (v.len > 0) {
        q.offset = std.fmt.parseInt(u32, v, 10) catch return .{ .bad = .{ .name = "offset", .message = "must be a non-negative integer" } };
    };
    if (params.get("fuzzy")) |v| if (v.len > 0) {
        if (std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "true")) {
            q.fuzzy = .on;
        } else if (std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "exact")) {
            q.fuzzy = .off;
        } else return .{ .bad = .{ .name = "fuzzy", .message = "must be 1 (always allow typos), 0 (exact words only), or left out (the server's default)" } };
    };
    if (params.get("trusted")) |v| if (v.len > 0) {
        if (std.mem.eql(u8, v, "1")) {
            q.trusted_first = true;
        } else if (std.mem.eql(u8, v, "0")) {
            q.trusted_first = false;
        } else return .{ .bad = .{ .name = "trusted", .message = "must be 1 (sources you trust first) or 0" } };
    };
    if (params.get("per_domain")) |v| if (v.len > 0) {
        const n = std.fmt.parseInt(u32, v, 10) catch return .{ .bad = .{ .name = "per_domain", .message = "must be a number from 0 to 50" } };
        if (n > 50) return .{ .bad = .{ .name = "per_domain", .message = "must be a number from 0 to 50" } };
        q.per_domain = n;
    };
    if (params.get("after")) |v| if (v.len > 0) {
        q.after = dk.search.Cursor.parse(v) orelse return .{ .bad = .{ .name = "after", .message = "must be a next_cursor value from a previous page" } };
    };
    if (params.get("sort")) |v| if (v.len > 0) {
        q.sort = std.meta.stringToEnum(dk.search.Sort, v) orelse
            return .{ .bad = .{ .name = "sort", .message = "must be relevance, newest, oldest, largest, smallest or title" } };
    };
    q.filter_strings = params.all(arena, "filter") catch return error.OutOfMemory;
    if (q.filter_strings.len > 16) return .{ .bad = .{ .name = "filter", .message = "at most 16 filters" } };
    for (q.filter_strings) |f| if (f.len > 200) return .{ .bad = .{ .name = "filter", .message = "a filter is at most 200 characters" } };
    if (html_mode) {
        q.limit = html_page_size; // the page size is not user-controlled
    } else if (params.get("limit")) |v| if (v.len > 0) {
        q.limit = std.fmt.parseInt(u32, v, 10) catch return .{ .bad = .{ .name = "limit", .message = "must be a non-negative integer" } };
    };
    const re: ?dk.regexsearch.Request = switch (parseRegexParams(params)) {
        .none => null,
        .ok => |r| r,
        .bad => |b| return .{ .bad = b },
    };
    // A pattern written in the search box: re:/…/i
    const tok = dk.regexsearch.extractToken(arena, q.text) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnterminatedPattern => .{ .bad = .{ .name = "q", .message = "a pattern written re:/… needs a closing slash, like re:/colou?r/" } },
        error.BadFlag => .{ .bad = .{ .name = "q", .message = "after the closing slash only the flag i (ignore case) is allowed" } },
        error.TooManyPatterns => .{ .bad = .{ .name = "q", .message = "only one re:/…/ pattern per search" } },
    };
    if (tok.request) |r| {
        if (re != null) return .{ .bad = .{ .name = "regex", .message = "use either the regex parameter or re:/…/ in the query, not both" } };
        q.text = tok.text;
        return .{ .ok = .{ .q = q, .re = r, .typed = params.get("q") orelse "" } };
    }
    return .{ .ok = .{ .q = q, .re = re, .typed = q.text } };
}

pub const RegexParams = union(enum) { none, ok: dk.regexsearch.Request, bad: ParamError };

/// Applies a `re:/…/` written in the query text: the text loses the token and
/// the regex request is taken from it. Used where the query and the regex
/// parameters are parsed separately.
pub fn applyToken(arena: Allocator, q: dk.search.Query, rx: RegexParams) error{OutOfMemory}!struct { q: dk.search.Query, rx: RegexParams } {
    const tok = dk.regexsearch.extractToken(arena, q.text) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnterminatedPattern => .{ .q = q, .rx = .{ .bad = .{ .name = "q", .message = "a pattern written re:/… needs a closing slash, like re:/colou?r/" } } },
        error.BadFlag => .{ .q = q, .rx = .{ .bad = .{ .name = "q", .message = "after the closing slash only the flag i (ignore case) is allowed" } } },
        error.TooManyPatterns => .{ .q = q, .rx = .{ .bad = .{ .name = "q", .message = "only one re:/…/ pattern per search" } } },
    };
    const r = tok.request orelse return .{ .q = q, .rx = rx };
    if (rx != .none) return .{ .q = q, .rx = .{ .bad = .{ .name = "regex", .message = "use either the regex parameter or re:/…/ in the query, not both" } } };
    var out = q;
    out.text = tok.text;
    return .{ .q = out, .rx = .{ .ok = r } };
}

/// Regular-expression filter parameters: `regex` is the pattern, `regex_flags`
/// may contain `i` (ignore case), `regex_dialect` is `perl` (default) or `ere`.
pub fn parseRegexParams(params: query.Params) RegexParams {
    const p = params.get("regex") orelse return .none;
    if (p.len == 0) return .none;
    var req: dk.regexsearch.Request = .{ .pattern = p };
    if (params.get("regex_flags")) |fl| {
        for (fl) |ch| switch (ch) {
            'i' => req.ignore_case = true,
            else => return .{ .bad = .{ .name = "regex_flags", .message = "only the flag i (ignore case) is supported" } },
        };
    }
    if (params.get("regex_dialect")) |d| if (d.len > 0) {
        req.dialect = std.meta.stringToEnum(dk.regexsearch.Dialect, d) orelse
            return .{ .bad = .{ .name = "regex_dialect", .message = "must be perl or ere" } };
    };
    return .{ .ok = req };
}

fn validFilter(v: []const u8) bool {
    if (v.len > max_filter_bytes) return false;
    for (v) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

// ------------------------------------------------------------ JSON API

const ApiHit = struct {
    id: []const u8,
    connector: []const u8,
    url: ?[]const u8,
    title: ?[]const u8,
    snippet: ?[]const u8,
    /// Further excerpts, when `snippets=N` asked for them (empty otherwise).
    more_snippets: []const []const u8,
    /// "onion" or "i2p" for a result on a hidden network (a normal browser cannot open it), else null.
    network: ?[]const u8,
    score: f64,
    /// A page on this server for the document: its details, stored text and original (`/doc/<id>`).
    view_url: []const u8,
    language: ?[]const u8,
    content_type: ?[]const u8,
    /// page, text, markdown, pdf, document, image, video, audio, data or other.
    kind: ?[]const u8,
    domain: ?[]const u8,
    author: ?[]const u8,
    /// Size in bytes (of the original file when the source knows it, otherwise of the text).
    size: ?u64,
    /// Unix time in seconds, when the source gave one.
    modified_at: ?i64,
    /// With `explain=1`: the parts of the score (text match in the title and in the body, the source's
    /// boost, the recency factor).
    explain: ?dk.search.Explain = null,
    /// The peer node the result came from; null for this node.
    node: ?[]const u8 = null,
    /// Other nodes that have the same page.
    also_on: []const []const u8 = &.{},
    /// The document's identity that does not depend on the node (the same page or the same text on another node
    /// has the same one); null when there is neither an address nor stored text to make it from.
    ident: ?[]const u8 = null,
    /// With `group=1`: other sources that hold the same text, folded into this result.
    same_in: []const []const u8 = &.{},
};
/// What `semantic=1` did: whether the order was changed by meaning, and why not when it was not.
const SemanticNote = struct { used: bool, model: ?[]const u8 = null, compared: u32 = 0, reason: ?[]const u8 = null, index: bool = false, from_vectors: u32 = 0, made_now: u32 = 0 };

const PeerNote = struct { peer: []const u8, status: []const u8, ms: u32, results: u32, http_status: ?u16 = null, cached: bool = false };
const ApiPage = struct { hits: []const ApiHit, has_more: bool, interpreted: ?[]const u8 = null, fuzzy: bool = false, ignored_words: []const []const u8 = &.{}, peers: ?[]const PeerNote = null, semantic: ?SemanticNote = null, external: ?[]const dk.fallback.External = null, external_status: ?[]const ExternalStatus = null, next_cursor: ?[]const u8 = null };
const ExternalStatus = struct { provider: []const u8, status: []const u8 };

const Federated = struct { hits: []const dk.search.Hit, notes: []const PeerNote };

/// The enabled peers' names for the "Also ask peers" box; none when the caller's view is limited.
fn peerNames(arena: Allocator, services: Services) error{OutOfMemory}![]const []const u8 {
    const svc = services.peers orelse return &.{};
    if (svc.enabledCount() == 0 or services.scope.sources != null) return &.{};
    const names = try arena.alloc([]const u8, svc.peers.len);
    var n: usize = 0;
    for (svc.peers) |p| if (p.cfg.enabled) {
        names[n] = p.cfg.name;
        n += 1;
    };
    return names[0..n];
}

/// Whether `q` asks for words and nothing else. A condition (a filter, `site:`, `-word`, a phrase) is applied by the
/// word search only, so documents found by meaning could break it.
fn unconditional(q: dk.search.Query) bool {
    if (q.filters.len > 0 or q.filter_strings.len > 0 or q.connector != null or q.language != null or q.content_type != null) return false;
    if (std.mem.indexOfAny(u8, q.text, ":\"") != null) return false;
    return !std.mem.startsWith(u8, q.text, "-") and std.mem.indexOf(u8, q.text, " -") == null;
}

const SemanticResult = struct { page: dk.search.Page, note: SemanticNote };

fn wantsSemantic(params: query.Params) bool {
    const v = params.get("semantic") orelse return false;
    return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
}

/// With `semantic=1`: the lexical results (a wider pool than asked for) re-ordered by meaning. Falls back to the
/// plain lexical page, with the reason, when there is no embedding server, no vectors yet, the query cannot be
/// embedded, or the request pages past the first page.
fn semanticSearch(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params, q: dk.search.Query) error{ OutOfMemory, Search }!SemanticResult {
    const lexical = struct {
        fn run(a: Allocator, s: dk.search.Searcher, query_: dk.search.Query, why: []const u8) error{ OutOfMemory, Search }!SemanticResult {
            const page = s.search(a, query_) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Search;
            return .{ .page = page, .note = .{ .used = false, .reason = why } };
        }
    }.run;
    const svc = services.embed orelse return lexical(arena, searcher, q, "this server has no embedding model configured");
    if (services.throttled) return lexical(arena, searcher, q, "too many such searches this minute; try again shortly, or sign in");
    const text = params.get("q") orelse "";
    if (text.len == 0 or q.offset != 0) return lexical(arena, searcher, q, "semantic ordering applies to the first page of a search with words");
    // Lazy mode makes the vectors a search lacks, so it needs the store to write to (and creates it) and the texts to embed.
    const lazy = svc.client.settings.lazy and services.content != null;
    var store = (if (lazy) (dk.embed.Store.open(svc.vectors_path) catch null) else dk.embed.Store.openReadOnly(svc.vectors_path)) orelse
        return lexical(arena, searcher, q, if (lazy) "the vector store could not be opened" else "no vectors yet (run `dksearch embed`)");
    defer store.close();
    const model = svc.client.settings.model;
    const key = svc.client.settings.vectorKey();
    const vecs = svc.client.embed(arena, &.{try svc.client.settings.queryText(arena, text)}) catch return lexical(arena, searcher, q, "the embedding server could not be reached or refused the query");
    var wide = q;
    const want: u32 = if (q.limit == 0) 10 else q.limit;
    wide.limit = @min(@max(want * 3, 30), 100);
    const page = searcher.search(arena, wide) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Search;
    const made_now: u32 = if (lazy) @intCast(dk.embed.fillMissing(arena, svc.client, &store, services.content.?, page.hits, svc.client.settings.lazy_max, svc.client.settings.lazy_timeout_ms)) else 0;
    // With the vector index and no filters: the nearest documents of the whole index join the lexical candidates, so
    // a document the words missed can be found. (A filter or a language needs the lexical side to apply it.)
    if (svc.holder) |holder| if (unconditional(q)) {
        if (holder.acquire()) |idx| {
            defer holder.release(idx);
            const near = try idx.search(arena, vecs[0], wide.limit);
            var vector_hits: std.ArrayList(dk.search.Hit) = .empty;
            for (near) |n| {
                var found: ?dk.search.Hit = null;
                for (page.hits) |h| if (std.mem.eql(u8, &h.id, &n.id)) {
                    found = h;
                };
                if (found == null) {
                    const info = searcher.info(arena, n.id) catch null;
                    if (info) |h| if (services.scope.allows(h.connector) and !hitBlocked(services, h) and (searcher.visible(arena, n.id, q.safe_search) catch false)) {
                        found = h;
                    };
                }
                if (found) |h| try vector_hits.append(arena, h);
            }
            const merged = try dk.embed.fuseTwo(arena, page.hits, vector_hits.items);
            var out = page;
            out.hits = merged.hits[0..@min(merged.hits.len, want)];
            out.has_more = page.has_more or merged.hits.len > want;
            return .{ .page = out, .note = .{ .used = true, .model = model, .compared = @intCast(near.len), .index = true, .from_vectors = @intCast(merged.only_second), .made_now = made_now } };
        }
    };
    const fused = try dk.embed.fuse(arena, &store, key, vecs[0], page.hits);
    var out = page;
    out.hits = fused.hits[0..@min(fused.hits.len, want)];
    out.has_more = page.has_more or fused.hits.len > want;
    return .{ .page = out, .note = .{ .used = fused.compared > 0, .model = model, .compared = @intCast(fused.compared), .made_now = made_now, .reason = if (fused.compared == 0) "none of these documents has a vector yet" else null } };
}

fn wantsPeers(params: query.Params) bool {
    const v = params.get("peers") orelse return false;
    return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "on");
}

fn statusText(s: dk.peers.Status) []const u8 {
    return switch (s) {
        .ok => "answered",
        .timeout => "was too slow",
        .down => "could not be reached",
        .refused => "refused the request (check the key)",
        .bad_answer => "sent an answer that could not be used",
        .untrusted => "answered, but not signed by the node it is pinned to (check its node id)",
        .backoff => "was skipped for a moment after failing",
        .unavailable => "cannot be asked (this build has no network support)",
    };
}

/// With `peers=1`: asks the peers the same question and merges their results with `local`. Null when the caller did
/// not ask, there are no peers, or the caller's view is limited (a restricted caller is never given other nodes'
/// results, and a restricted node's answers are not for sale to peers with a wider key), or this is not the first page.
fn federate(arena: Allocator, services: Services, params: query.Params, q: dk.search.Query, local: []const dk.search.Hit) error{OutOfMemory}!?Federated {
    if (!wantsPeers(params) or services.throttled) return null;
    const svc = services.peers orelse return null;
    if (svc.enabledCount() == 0 or services.scope.sources != null or q.offset != 0) return null;
    const text = params.get("q") orelse return null;
    if (text.len == 0) return null;
    const limit: u32 = @min(if (q.limit == 0) 10 else q.limit, dk.peers.max_hits_per_peer);
    const extra = try std.fmt.allocPrint(arena, "&limit={d}", .{limit});
    const replies = try svc.ask(arena, .search, text, extra);
    const notes = try arena.alloc(PeerNote, replies.len);
    for (replies, notes) |r, *n| n.* = .{ .peer = r.peer, .status = @tagName(r.status), .ms = r.ms, .results = @intCast(r.hits.len), .http_status = if (r.http_status != 0) r.http_status else null, .cached = r.cached };
    return .{ .hits = try withoutBlocked(arena, services, try dk.peers.fuse(arena, local, replies, limit)), .notes = notes };
}

pub const RegexNote = struct { status: http.Status, code: []const u8, message: []const u8 };

/// The words-and-regex search: the page and how much was checked, or why not.
pub fn regexSearch(arena: Allocator, searcher: dk.search.Searcher, service: ?*dk.regexsearch.Service, q: dk.search.Query, req: dk.regexsearch.Request) error{OutOfMemory}!union(enum) { ok: dk.regexsearch.Result, failed: RegexNote } {
    const svc = service orelse return .{ .failed = .{ .status = .bad_request, .code = "regex_disabled", .message = "regular-expression search is not enabled on this server" } };
    var diag: dk.regexsearch.PatternDiag = .{};
    const r = svc.run(arena, searcher, q, req, &diag) catch |e| return .{ .failed = switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EmptyQuery => .{ .status = .bad_request, .code = "empty_query", .message = "a regular-expression search also needs at least one word, which chooses the documents to check" },
        error.InvalidQuery => .{ .status = .bad_request, .code = "invalid_query", .message = "the query or paging parameters are out of range" },
        error.InvalidPattern => .{ .status = .bad_request, .code = "invalid_pattern", .message = try std.fmt.allocPrint(arena, "invalid pattern: {s}", .{diag.message}) },
        error.TooComplex => .{ .status = .unprocessable_entity, .code = "pattern_too_complex", .message = "the pattern is too complex to run on these documents; simplify it" },
        error.Timeout => .{ .status = .service_unavailable, .code = "search_timeout", .message = "the search took too long; try more specific words (very common words match too much of the index)" },
        error.Busy => .{ .status = .too_many_requests, .code = "busy", .message = "too many regular-expression searches are running; try again in a moment" },
        error.Io => .{ .status = .internal_server_error, .code = "internal_error", .message = "the search failed" },
    } };
    return .{ .ok = r };
}

const max_export_documents = 200;
const max_export_text_bytes = 4 * 1024 * 1024;
const max_export_page_bytes = 16 * 1024 * 1024;

const ExportDoc = struct {
    id: []const u8,
    ident: ?[]const u8,
    source: []const u8,
    url: ?[]const u8,
    title: ?[]const u8,
    text: []const u8,
    language: ?[]const u8,
    content_type: ?[]const u8,
    modified_at: ?i64,
    published_at: ?i64,
    author: ?[]const u8,
    /// What the source's owner says may be done with the text: unknown, allowed or restricted.
    redistribution: []const u8,
};

/// `GET /api/v1/export?source=NAME[&after=CURSOR][&limit=N]`: the documents of a source whose owner set `share = true`,
/// with their full text, for a peer that replicates them. Needs a key whose scope includes the source.
fn apiExport(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const name = params.get("source") orelse return apiError(arena, .bad_request, "invalid_parameter", "source: is required");
    const store = services.content orelse return apiError(arena, .service_unavailable, "no_content", "document texts are not available here");
    const sources = services.sources orelse return apiError(arena, .not_found, "not_shared", "no such source, or it is not shared");
    var found: ?dk.config.Source = null;
    for (sources.snapshot()) |s| if (std.mem.eql(u8, s.name, name)) {
        found = s;
    };
    // A source that does not exist, is off, is not shared or is outside the key's scope looks the same.
    const src = found orelse return apiError(arena, .not_found, "not_shared", "no such source, or it is not shared");
    if (!src.enabled or !src.share or !services.scope.allows(src.name)) return apiError(arena, .not_found, "not_shared", "no such source, or it is not shared");
    if (src.rights != null and src.rights.? == .forbidden) return apiError(arena, .not_found, "not_shared", "no such source, or it is not shared");
    const after = std.fmt.parseInt(i64, params.get("after") orelse "0", 10) catch return apiError(arena, .bad_request, "invalid_parameter", "after: must be a cursor from an earlier answer");
    if (after < 0) return apiError(arena, .bad_request, "invalid_parameter", "after: must be a cursor from an earlier answer");
    const limit = std.fmt.parseInt(u32, params.get("limit") orelse "50", 10) catch return apiError(arena, .bad_request, "invalid_parameter", "limit: must be 1 to 200");
    if (limit < 1 or limit > max_export_documents) return apiError(arena, .bad_request, "invalid_parameter", "limit: must be 1 to 200");

    const rows = searcher.exportPage(arena, src.name, after, limit) catch |e| return searchFailure(arena, e, true);
    const redistribution: []const u8 = if (src.rights) |r| @tagName(r) else "unknown";
    var out: std.ArrayList(ExportDoc) = .empty;
    var bytes: usize = 0;
    var last: ?i64 = null;
    var cut = false;
    for (rows) |row| {
        // The cursor moves past documents without retained text or too large: they cannot be sent.
        const text = store.get(arena, row.id) catch {
            last = row.cursor;
            continue;
        };
        if (text.len > max_export_text_bytes) {
            last = row.cursor;
            continue;
        }
        if (bytes + text.len > max_export_page_bytes and out.items.len > 0) {
            cut = true; // this one starts the next page
            break;
        }
        bytes += text.len;
        const stamp = store.stamp(row.id);
        try out.append(arena, .{
            .id = try arena.dupe(u8, &std.fmt.bytesToHex(row.id, .lower)),
            .ident = try dk.peers.identHex(arena, row.url, stamp),
            .source = src.name,
            .url = row.url,
            .title = row.title,
            .text = text,
            .language = row.language,
            .content_type = row.content_type,
            .modified_at = row.modified_at,
            .published_at = row.published_at,
            .author = row.author,
            .redistribution = redistribution,
        });
        last = row.cursor;
    }
    // Another page may follow when this one was full or was cut for size.
    const more = rows.len >= limit or cut;
    var resp = try jsonResponse(arena, .ok, .{ .source = src.name, .documents = out.items, .next = if (more and last != null) try std.fmt.allocPrint(arena, "{d}", .{last.?}) else null });
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

const AnswerOutcome = union(enum) {
    /// `partial`: searching the long documents ran out of time, so the passages are from the others only.
    ok: struct { text: []const u8, model: []const u8, passages: []const dk.answer.Passage, partial: bool = false },
    off,
    no_passages,
    timed_out,
    busy,
    unavailable,
    bad_question,
};

/// The owner's logo or favicon; a picture opened by itself runs nothing (an SVG can carry script).
pub fn brandAsset(arena: Allocator, asset: ?brand.Asset) error{OutOfMemory}!Response {
    const a = asset orelse return try htmlError(arena, .not_found, "Not found", "That page does not exist.");
    var headers = headersWith(arena, &.{asset_cache});
    const own = try arena.dupe(Header, headers);
    for (own) |*h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        h.value = "default-src 'none'; style-src 'unsafe-inline'; sandbox";
    };
    headers = own;
    return .{ .status = .ok, .content_type = a.content_type, .body = a.bytes, .headers = headers };
}

/// The passages `/api/v1/retrieve` gives for these words; none if it gives an error.
fn retrieveChunks(arena: Allocator, searcher: dk.search.Searcher, services: Services, k: u32, words: []const u8, about: ?[]const u8, court: ?[]const u8, timed_out: *bool) error{OutOfMemory}![]const std.json.Value {
    var target: std.Io.Writer.Allocating = .init(arena);
    const w = &target.writer;
    w.print("/api/v1/retrieve?k={d}&q=", .{k}) catch return error.OutOfMemory;
    query.writeEncoded(w, words) catch return error.OutOfMemory;
    if (about) |a| {
        w.writeAll("&about=") catch return error.OutOfMemory;
        query.writeEncoded(w, a) catch return error.OutOfMemory;
    }
    if (court) |c| w.print("&court={s}", .{c}) catch return error.OutOfMemory;
    var from = services.answer_sources;
    // With nothing picked, every source but those the administrator left out.
    if (from.len == 0) if (services.answers) |svc| if (svc.leave_out.len > 0) {
        var kept: std.ArrayList([]const u8) = .empty;
        for (try sourceChoices(arena, services)) |c| if (!svc.leftOut(c.name)) try kept.append(arena, c.name);
        from = kept.items;
    };
    const untagged = target.written().len;
    if (services.answer_tag) |tag| {
        w.writeAll("&tag=") catch return error.OutOfMemory;
        query.writeEncoded(w, tag) catch return error.OutOfMemory;
    }
    const tagged = target.written().len;
    for (from) |s| {
        w.writeAll("&source=") catch return error.OutOfMemory;
        query.writeEncoded(w, s) catch return error.OutOfMemory;
    }
    const narrowed = try chunksOf(arena, searcher, services, target.written(), timed_out);
    if (tagged == untagged) return narrowed;
    // A tag the model picked may be wrong: what carries it and what would have been found without it take turns.
    const all = try std.mem.concat(arena, u8, &.{ target.written()[0..untagged], target.written()[tagged..] });
    const wide = try chunksOf(arena, searcher, services, all, timed_out);
    var out: std.ArrayList(std.json.Value) = .empty;
    var i: usize = 0;
    while (out.items.len < k and (i < narrowed.len or i < wide.len)) : (i += 1) {
        for ([_][]const std.json.Value{ narrowed, wide }) |list| {
            if (i >= list.len or out.items.len >= k) continue;
            const had = for (out.items) |o| {
                if (samePiece(o, list[i])) break true;
            } else false;
            if (!had) try out.append(arena, list[i]);
        }
    }
    return out.items;
}

fn samePiece(a: std.json.Value, b: std.json.Value) bool {
    if (a != .object or b != .object) return false;
    const da = a.object.get("doc_id") orelse return false;
    const db = b.object.get("doc_id") orelse return false;
    const ta = a.object.get("text") orelse return false;
    const tb = b.object.get("text") orelse return false;
    return da == .string and db == .string and ta == .string and tb == .string and
        std.mem.eql(u8, da.string, db.string) and std.mem.eql(u8, ta.string, tb.string);
}

fn chunksOf(arena: Allocator, searcher: dk.search.Searcher, services: Services, target: []const u8, timed_out: *bool) error{OutOfMemory}![]const std.json.Value {
    const t = query.parseTarget(arena, target) catch return error.OutOfMemory;
    const resp = try apiRetrieve(arena, searcher, services, t.params);
    if (resp.status != .ok) return &.{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch return &.{};
    if (parsed != .object) return &.{};
    if (parsed.object.get("passages_timed_out")) |v| if (v == .bool and v.bool) {
        timed_out.* = true;
    };
    const found = parsed.object.get("chunks") orelse return &.{};
    return if (found == .array) found.array.items else &.{};
}

/// For a question that cites a provision: half the places go to how the first document found begins, in its own order
/// (a rule's grounds and definitions stand there, in words the question does not use), the rest to the passages ranked
/// for the question.
fn openingFirst(arena: Allocator, wide: []const std.json.Value, ranked: []const std.json.Value, limit: u32) error{OutOfMemory}![]const std.json.Value {
    if (wide.len == 0 or ranked.len == 0) return ranked;
    const Place = struct {
        fn doc(v: std.json.Value) []const u8 {
            if (v != .object) return "";
            const d = v.object.get("doc_id") orelse return "";
            return if (d == .string) d.string else "";
        }
        fn index(v: std.json.Value) i64 {
            if (v != .object) return 0;
            const i = v.object.get("index") orelse return 0;
            return if (i == .integer) i.integer else 0;
        }
        fn before(_: void, a: std.json.Value, b: std.json.Value) bool {
            return index(a) < index(b);
        }
    };
    var first: std.ArrayList(std.json.Value) = .empty;
    for (wide) |c| if (std.mem.eql(u8, Place.doc(c), Place.doc(ranked[0]))) try first.append(arena, c);
    std.mem.sort(std.json.Value, first.items, {}, Place.before);
    var out: std.ArrayList(std.json.Value) = .empty;
    try out.appendSlice(arena, first.items[0..@min(first.items.len, (limit + 1) / 2)]);
    for (ranked) |c| {
        if (out.items.len >= limit) break;
        const had = for (out.items) |o| {
            if (Place.index(o) == Place.index(c) and std.mem.eql(u8, Place.doc(o), Place.doc(c))) break true;
        } else false;
        if (!had) try out.append(arena, c);
    }
    return out.items;
}

/// Up to `limit` passages taken from each of `lists` in turn, each passage once.
fn inTurn(arena: Allocator, lists: []const []const std.json.Value, limit: u32) error{OutOfMemory}![]const std.json.Value {
    var out: std.ArrayList(std.json.Value) = .empty;
    // Each list keeps one document to a third of its places; taken together they must too. A second round fills what
    // is left when there are too few documents.
    const share = @max(1, (limit + 2) / 3);
    for ([_]bool{ true, false }) |capped| {
        var i: usize = 0;
        var more = true;
        while (out.items.len < limit and more) : (i += 1) {
            more = false;
            for (lists) |list| {
                if (i >= list.len) continue;
                more = true;
                if (out.items.len >= limit) continue;
                if (capped and ofSameDocument(out.items, list[i]) >= share) continue;
                for (out.items) |have| {
                    if (try samePassage(arena, have, list[i])) break;
                } else try out.append(arena, list[i]);
            }
        }
    }
    return out.items;
}

fn ofSameDocument(have: []const std.json.Value, c: std.json.Value) usize {
    const want = if (c == .object) c.object.get("doc_id") orelse return 0 else return 0;
    var n: usize = 0;
    for (have) |h| {
        const id = if (h == .object) h.object.get("doc_id") orelse continue else continue;
        if (id == .string and want == .string and std.mem.eql(u8, id.string, want.string)) n += 1;
    }
    return n;
}

/// The year of a passage's work: from its title, else from its file's name.
fn yearOfSource(arena: Allocator, title: ?[]const u8, url: ?std.json.Value) ?u16 {
    if (title) |t| if (dk.answer.yearOf(t)) |y| return y;
    const u = if (url) |v| (if (v == .string) v.string else return null) else return null;
    if (!std.mem.startsWith(u8, u, "file://")) return null;
    const name = arena.dupe(u8, u[if (std.mem.lastIndexOfScalar(u8, u, '/')) |i| i + 1 else 0..]) catch return null;
    const decoded = std.Uri.percentDecodeInPlace(name);
    return dk.answer.yearOf(decoded[0 .. std.mem.lastIndexOfScalar(u8, decoded, '.') orelse decoded.len]);
}

/// Up to two thirds of `limit` passages about `state` from `found`, then those of `general`, each once.
fn stateFirst(arena: Allocator, state: dk.jurisdiction.State, found: []const std.json.Value, general: []const std.json.Value, limit: u32) error{OutOfMemory}![]const std.json.Value {
    var there: std.ArrayList(std.json.Value) = .empty;
    for (found) |c| {
        if (there.items.len >= @max(1, limit * 2 / 3)) break;
        const o = switch (c) {
            .object => |x| x,
            else => continue,
        };
        const field = struct {
            fn get(map: std.json.ObjectMap, name: []const u8) []const u8 {
                return switch (map.get(name) orelse .null) {
                    .string => |s| s,
                    else => "",
                };
            }
        }.get;
        if (dk.jurisdiction.about(state, field(o, "title"), field(o, "url"), field(o, "source"), field(o, "text"))) try there.append(arena, c);
    }
    var out: std.ArrayList(std.json.Value) = .empty;
    try out.appendSlice(arena, there.items);
    for (general) |c| {
        if (out.items.len >= limit) break;
        for (out.items) |have| {
            if (try samePassage(arena, have, c)) break;
        } else try out.append(arena, c);
    }
    return out.items;
}

/// The most chunks of one long document that are compared with a question by meaning.
const meaning_chunks_per_document = 16;

/// The passages of the documents whose stored vectors are nearest the question, one a document: what words cannot
/// find, such as "boss" and "jury duty" for a law about an employer and a juror. Empty without `[embeddings]`, a
/// vector index (`dksearch embed`) or an answering model server.
fn meaningPassages(arena: Allocator, searcher: dk.search.Searcher, services: Services, question: []const u8, limit: u32) error{OutOfMemory}![]const std.json.Value {
    const svc = services.embed orelse return &.{};
    const holder = svc.holder orelse return &.{};
    const store = services.content orelse return &.{};
    const settings = svc.client.settings;
    const asked = svc.client.embed(arena, &.{try settings.queryText(arena, question)}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else &.{};
    if (asked.len != 1) return &.{};
    const idx = holder.acquire() orelse return &.{};
    defer holder.release(idx);
    // More than are wanted, as some may not be this caller's to see.
    const near = try idx.search(arena, asked[0], limit * 3);
    const terms = try dk.retrieve.queryTerms(arena, question);
    var out: std.ArrayList(std.json.Value) = .empty;
    for (near) |n| {
        if (out.items.len >= limit) break;
        const hit = (searcher.info(arena, n.id) catch null) orelse continue;
        if (!services.scope.allows(hit.connector) or hitBlocked(services, hit)) continue;
        if (!chosen(services, hit.connector)) continue;
        if (isEditors(hit.tags) or dk.retrieve.isFrontOrBackMatter(hit.title orelse "", "")) continue;
        if (!(searcher.visible(arena, n.id, services.safe) catch false)) continue;
        const text = store.get(arena, n.id) catch continue;
        const chunks = dk.retrieve.chunk(arena, limitedText(text), .{ .chunk_chars = 1200, .overlap = 150 }) catch return error.OutOfMemory;
        if (chunks.len == 0) continue;
        const best = chunks[try nearestChunk(arena, svc, asked[0], terms, chunks)];
        var heading: std.json.Array = .init(arena);
        for (best.heading) |h| try heading.append(.{ .string = h });
        var o: std.json.ObjectMap = .empty;
        // Counted against this document's share of the places.
        try o.put(arena, "doc_id", .{ .string = try arena.dupe(u8, &std.fmt.bytesToHex(n.id, .lower)) });
        try o.put(arena, "text", .{ .string = best.text });
        try o.put(arena, "source", .{ .string = hit.connector });
        if (hit.title) |t| try o.put(arena, "title", .{ .string = t });
        if (hit.url) |u| try o.put(arena, "url", .{ .string = u });
        try o.put(arena, "view_url", .{ .string = try std.fmt.allocPrint(arena, "/doc/{s}", .{std.fmt.bytesToHex(n.id, .lower)}) });
        if (best.page) |p| try o.put(arena, "page", .{ .integer = p });
        try o.put(arena, "heading", .{ .array = heading });
        try out.append(arena, .{ .object = o });
    }
    return out.items;
}

/// Which of a document's chunks is nearest in meaning to `asked`. Of a long document, only those that share most words
/// with the question are compared (its first ones if none does). The first chunk if the model cannot be asked.
fn nearestChunk(arena: Allocator, svc: *const dk.embed.Service, asked: []const f32, terms: []const []const u8, chunks: []const dk.retrieve.Chunk) error{OutOfMemory}!usize {
    if (chunks.len == 1) return 0;
    var pool: std.ArrayList(usize) = .empty;
    if (chunks.len > meaning_chunks_per_document) {
        const texts = try arena.alloc([]const u8, chunks.len);
        const heads = try arena.alloc([]const u8, chunks.len);
        for (chunks, texts, heads) |c, *t, *h| {
            t.* = c.text;
            h.* = try std.mem.join(arena, " / ", c.heading);
        }
        const ranked = try dk.retrieve.rank(arena, terms, texts, heads);
        for (ranked[0..@min(ranked.len, meaning_chunks_per_document)]) |r| try pool.append(arena, r.at);
    }
    if (pool.items.len == 0) for (0..@min(chunks.len, meaning_chunks_per_document)) |i| try pool.append(arena, i);
    const inputs = try arena.alloc([]const u8, pool.items.len);
    for (pool.items, inputs) |at, *in| in.* = try svc.client.settings.documentText(arena, null, chunks[at].text);
    const vectors = svc.client.embed(arena, inputs) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else pool.items[0];
    var best: usize = pool.items[0];
    var score: f32 = -std.math.inf(f32);
    for (vectors[0..@min(vectors.len, pool.items.len)], pool.items[0..@min(vectors.len, pool.items.len)]) |v, at| {
        if (v.len != asked.len) continue;
        var dot: f32 = 0;
        for (asked, v) |x, y| dot += x * y;
        if (dot > score) {
            score = dot;
            best = at;
        }
    }
    return best;
}

fn samePassage(arena: Allocator, a: std.json.Value, b: std.json.Value) error{OutOfMemory}!bool {
    if (a != .object or b != .object) return false;
    const x = a.object.get("text") orelse return false;
    const y = b.object.get("text") orelse return false;
    if (x != .string or y != .string) return false;
    return std.mem.eql(u8, x.string, y.string) or try dk.retrieve.sameWords(arena, x.string, y.string);
}

/// The statute sections a question cites: a search for those documents by their titles, and what to rank their
/// passages by. Null when it cites none.
fn citedStatutes(arena: Allocator, question: []const u8) error{OutOfMemory}!?struct { find: []const u8, about: []const u8 } {
    var find: std.ArrayList(u8) = .empty;
    var about: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var found_count: u32 = 0;
    while (i < question.len) {
        if (i == 0 or question[i - 1] == ' ') if (try dk.queryparse.statuteAt(arena, question[i..])) |found| {
            if (found_count < 3) {
                if (found_count > 0) try find.appendSlice(arena, " OR ");
                try find.print(arena, "title:{s}", .{found[0]});
                try about.print(arena, " {s} ", .{std.mem.trim(u8, found[0], "\"")});
                found_count += 1;
            }
            i += found[1];
            continue;
        };
        // A Michigan court rule has its own document too.
        if (i == 0 or question[i - 1] == ' ') if (try dk.queryparse.referenceAt(arena, question[i..])) |ref| if ((std.mem.startsWith(u8, ref.names, "\"mcr ") or std.mem.startsWith(u8, ref.names, "\"fed r ") or std.mem.startsWith(u8, ref.names, "\"mcl article ") or std.mem.startsWith(u8, ref.names, "\"can ") or std.mem.startsWith(u8, ref.names, "\"ccc "))) {
            const phrase = ref.names[0 .. std.mem.indexOfScalarPos(u8, ref.names, 1, '"').? + 1];
            if (found_count < 3) {
                if (found_count > 0) try find.appendSlice(arena, " OR ");
                try find.print(arena, "title:{s}", .{phrase});
                try about.print(arena, " {s} ", .{std.mem.trim(u8, phrase, "\"")});
                found_count += 1;
            }
            i += ref.len;
            continue;
        };
        try about.append(arena, question[i]);
        i += 1;
    }
    return if (found_count == 0) null else .{ .find = find.items, .about = about.items };
}

/// The question with, after it, the likely spelling of each word the index does not have. The words as typed stay, so
/// a rare word that is right is still looked for.
fn withSpellings(arena: Allocator, searcher: dk.search.Searcher, question: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, question);
    var it = std.mem.tokenizeAny(u8, question, " \t\r\n,.;:!?\"()");
    var looked: u32 = 0;
    while (it.next()) |w| {
        if (looked >= 8) break;
        if (w.len < 4 or !plainWord(w) or dk.queryparse.isFiller(w) or dk.retrieve.isQuestionStopWord(w)) continue;
        const lower = try std.ascii.allocLowerString(arena, w);
        const have = searcher.words(arena, lower, .known, 1) catch &.{};
        if (have.len > 0) continue;
        looked += 1;
        const near = searcher.words(arena, lower, .spelling, 1) catch &.{};
        if (near.len > 0) try out.print(arena, " {s}", .{near[0]});
    }
    return out.items;
}

/// `services` for an answer drawn only from the sources `params` ticks, as a search does (names, `kind:` and
/// `collection:`).
fn choosingSources(arena: Allocator, services: Services, params: query.Params) error{OutOfMemory}!Services {
    var q: dk.search.Query = .{ .text = "" };
    const picked = switch (try applySources(arena, &q, try sourceChoices(arena, services), services.collections, params, null)) {
        .ok => |p| p,
        .bad => return services,
    };
    if (picked.len == 0) return services;
    var out = services;
    out.answer_sources = picked;
    // The filters name each source that the ticks stand for.
    const names = try arena.alloc([]const u8, q.filters.len);
    for (q.filters, names) |f, *n| n.* = f.text;
    out.answer_only = names;
    return out;
}

/// Whether an answer may draw on this source.
fn chosen(services: Services, source: []const u8) bool {
    const only = services.answer_only orelse return if (services.answers) |svc| !svc.leftOut(source) else true;
    for (only) |name| if (std.mem.eql(u8, name, source)) return true;
    return false;
}

/// `chunks` with at most `each` from one document, so that one long book is not the whole of what is read.
fn spread(arena: Allocator, chunks: []const std.json.Value, each: u32) error{OutOfMemory}![]const std.json.Value {
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    var out: std.ArrayList(std.json.Value) = .empty;
    for (chunks) |c| {
        if (c == .object) if (c.object.get("view_url")) |u| if (u == .string) {
            const n = try seen.getOrPutValue(arena, u.string, 0);
            if (n.value_ptr.* == each) continue;
            n.value_ptr.* += 1;
        };
        try out.append(arena, c);
    }
    return out.items;
}

/// What the administration's chat test shows: the answer or why there is none, and what the model was given.
pub const Tried = struct { answer: ?[]const u8 = null, why: []const u8 = "", model: []const u8 = "", passages: []const dk.answer.Passage = &.{} };

/// `question` answered as the chat would answer it for someone who may see every source. Nothing is kept.
pub fn tryAnswer(arena: Allocator, searcher: dk.search.Searcher, public: Services, question: []const u8, full: bool) error{OutOfMemory}!Tried {
    var services = public;
    if (services.answers) |svc| if (svc.off.load(.acquire)) return .{ .why = "The chat is turned off (AI models page)." };
    services.scope = .{};
    services.safe = false;
    services.throttled = false;
    services.full = full;
    return switch (try answerFor(arena, searcher, services, question)) {
        .ok => |ok| .{ .answer = ok.text, .model = ok.model, .passages = ok.passages },
        .off => .{ .why = "Answers are not turned on ([answers] enabled = true)." },
        .bad_question => .{ .why = "A question of 3 to 1000 characters is needed." },
        .no_passages => .{ .why = "No passage matched well enough, so the model was not asked." },
        .timed_out => .{ .why = "Searching the long documents took too long." },
        .busy => .{ .why = "The limit of answers for this minute is reached." },
        .unavailable => .{ .why = "The model did not respond. Is Ollama running, and is the model installed?" },
    };
}

/// The AI answer to `question`: the best passages (the retrieval of `/api/v1/retrieve`) go to the model of
/// `[answers]` through Ollama. Nothing is asked of the model when no passage was found.
fn answerFor(arena: Allocator, searcher: dk.search.Searcher, services: Services, question: []const u8) error{OutOfMemory}!AnswerOutcome {
    const svc = services.answers orelse return .off;
    const q = std.mem.trim(u8, question, " \t\r\n");
    if (q.len < 3 or q.len > 1000) return .bad_question;
    // Before any model is asked anything: finding the passages already takes several calls.
    if (services.throttled or svc.spent()) return .busy;
    // A question that cites a case is answered from that case; one that names a court, from its cases. If that
    // finds nothing, the question is searched as written.
    var chunks: []const std.json.Value = &.{};
    var timed_out = false;
    // A fuller answer reads more passages, from more documents.
    const deep = services.full or services.balanced or services.general or services.against;
    const room: u32 = if (deep) @max(svc.passages, dk.answer.full_passages) else svc.passages;
    // More are fetched when the model is to weed them, so that enough remain.
    const wanted: u32 = if (svc.check) room + room / 2 else room;
    if (dk.answer.citationIn(q)) |cite| {
        const rest = try std.mem.replaceOwned(u8, arena, q, cite, "");
        const find = try std.fmt.allocPrint(arena, "title:\"{s}\"", .{cite});
        const about = try std.fmt.allocPrint(arena, "{s} held holding conclude affirmed reversed judgment", .{rest});
        chunks = try retrieveChunks(arena, searcher, services, wanted, find, about, null, &timed_out);
    }
    if (chunks.len == 0) if (dk.answer.courtIn(q)) |court| {
        chunks = try retrieveChunks(arena, searcher, services, wanted, q, null, court, &timed_out);
    };
    // A question that cites a statute is answered from that section.
    if (chunks.len == 0) if (try citedStatutes(arena, q)) |cited| {
        const ranked = try retrieveChunks(arena, searcher, services, wanted, cited.find, cited.about, null, &timed_out);
        const wide = try retrieveChunks(arena, searcher, services, 50, cited.find, cited.about, null, &timed_out);
        chunks = try openingFirst(arena, wide, ranked, wanted);
    };
    if (chunks.len == 0) {
        // A question with quotes is left as written. Otherwise passages are found three ways and taken in turn, so
        // that none can crowd out the others: by meaning (when there are vectors), by the question's own words, and by
        // the words the model expects the answer to be written in.
        if (std.mem.indexOfScalar(u8, q, '"') != null) {
            chunks = try retrieveChunks(arena, searcher, services, wanted, q, null, null, &timed_out);
        } else {
            // Punctuation that the query language would read is taken out, and likely spellings are added.
            const spoken = try arena.dupe(u8, q);
            for (spoken) |*ch| if (std.mem.indexOfScalar(u8, "():*~+", ch.*) != null) {
                ch.* = ' ';
            };
            const typed = try withSpellings(arena, searcher, spoken);
            const by_meaning = try meaningPassages(arena, searcher, services, q, wanted);
            const by_words = try retrieveChunks(arena, searcher, services, wanted, typed, null, null, &timed_out);
            // The model's words are searched on their own: mixed with the question's, everyday words such as "boss"
            // would pull in passages about the wrong thing.
            const suggested = try svc.searchWords(arena, typed);
            const by_suggestion: []const std.json.Value = if (suggested.words.len == 0) &.{} else try retrieveChunks(arena, searcher, services, wanted, suggested.words, null, null, &timed_out);
            // The provisions the model takes to govern the question, those of them that are here.
            const by_citation: []const std.json.Value = if (try citedStatutes(arena, suggested.cited)) |cited| try retrieveChunks(arena, searcher, services, wanted, cited.find, try std.fmt.allocPrint(arena, "{s} {s}", .{ cited.about, suggested.words }), null, &timed_out) else &.{};
            const formal = try dk.answer.statuteWording(arena, typed);
            const by_wording: []const std.json.Value = if (formal) |f| try retrieveChunks(arena, searcher, services, wanted, f, null, null, &timed_out) else &.{};
            chunks = try inTurn(arena, &.{ by_citation, by_wording, by_meaning, by_words, by_suggestion }, wanted);
            // A question that names a state: its sources come first, and a third of the places stay for the rest.
            if (dk.jurisdiction.named(q)) |state| {
                const words = try dk.retrieve.candidateQuery(arena, typed);
                const there = if (std.mem.indexOfAny(u8, words, "\"()") != null) words else try std.fmt.allocPrint(arena, "({s}) ({s})", .{ state.search, words });
                const by_state = try retrieveChunks(arena, searcher, services, wanted, there, typed, null, &timed_out);
                const everything = try inTurn(arena, &.{ by_citation, by_wording, by_state, by_meaning, by_words, by_suggestion }, 4 * wanted);
                chunks = try stateFirst(arena, state, everything, chunks, wanted);
            }
        }
    }
    // The devil's advocate reads what the other side would write before what matched the question.
    if (services.against) {
        const words = try svc.opposingWords(arena, q);
        if (words.len > 0) chunks = try inTurn(arena, &.{ try retrieveChunks(arena, searcher, services, wanted, words, null, null, &timed_out), chunks }, wanted);
    }
    var list: std.ArrayList(dk.answer.Passage) = .empty;
    if (deep) chunks = try spread(arena, chunks, dk.answer.full_per_document);
    for (chunks) |c| {
        const o = switch (c) {
            .object => |x| x,
            else => continue,
        };
        const text = switch (o.get("text") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const src: []const u8 = switch (o.get("source") orelse .null) {
            .string => |s| s,
            else => "",
        };
        const title: ?[]const u8 = switch (o.get("title") orelse .null) {
            .string => |s| s,
            else => null,
        };
        const view: []const u8 = switch (o.get("view_url") orelse .null) {
            .string => |s| s,
            else => "",
        };
        const page: ?u32 = switch (o.get("page") orelse .null) {
            .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
            else => null,
        };
        var heading: std.ArrayList(u8) = .empty;
        switch (o.get("heading") orelse .null) {
            .array => |hs| for (hs.items) |part| if (part == .string) {
                if (heading.items.len > 0) try heading.appendSlice(arena, " / ");
                try heading.appendSlice(arena, part.string);
            },
            else => {},
        }
        const has_pdf = if (services.originals) |orig| switch (o.get("url") orelse .null) {
            .string => |u| try orig.pdfPath(arena, src, u) != null,
            else => false,
        } else false;
        if (title) |t| if (dk.answer.isListPage(t)) continue;
        // Where the source says what kind of writing this is, the answer and the reader are told.
        const shown_source = if (dk.answer.isForum(src)) try std.fmt.allocPrint(arena, "{s}; forum posts", .{src}) else if (o.get("material")) |m| (if (m == .string) try std.fmt.allocPrint(arena, "{s}; {s}", .{ src, m.string }) else src) else src;
        try list.append(arena, .{ .title = title, .source = shown_source, .text = text, .view_url = view, .url = if (o.get("url")) |u| (if (u == .string) u.string else "") else "", .page = page, .heading = heading.items, .has_pdf = has_pdf, .origin = originOf(services, src), .year = yearOfSource(arena, title, o.get("url")) });
    }
    if (list.items.len > 0 and svc.check) {
        if (services.live) |out| {
            var words: LiveWords = .{ .arena = arena, .out = out };
            words.status(try std.fmt.allocPrint(arena, "Checking which of {d} passages fit…", .{list.items.len}));
        }
        var fit: std.ArrayList(dk.answer.Passage) = .empty;
        try fit.appendSlice(arena, try svc.relevant(arena, q, list.items));
        list = fit;
    }
    list.shrinkRetainingCapacity(@min(list.items.len, room));
    // A question of meaning is given the dictionaries' entries too, each under its dictionary's name.
    if (try dk.dictionary.asked(arena, q)) |word| try list.insertSlice(arena, 0, try definitions(arena, searcher, services, word));
    // The person's own files come first, and are never weeded out.
    try list.insertSlice(arena, 0, services.attached);
    if (list.items.len == 0 and !services.general and !services.against) return if (timed_out) .timed_out else .no_passages;
    var live: LiveWords = undefined;
    var sink: ?dk.ollama.Sink = null;
    if (services.live) |out| {
        live = .{ .arena = arena, .out = out };
        live.status(try std.fmt.allocPrint(arena, "Reading {d} passages and writing…", .{list.items.len}));
        sink = .{ .ctx = &live, .write = LiveWords.take };
    }
    const depth: dk.answer.Depth = if (services.against) .against else if (services.general) .general else if (services.full) .full else if (services.balanced) .balanced else .strict;
    try dk.answer.fit(arena, list.items, depth, svc.max_chars);
    const text = svc.answerTo(arena, q, list.items, sink, depth, services.draw, services.thinker, services.notes) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => .busy,
        error.ModelUnavailable => .unavailable,
    };
    return .{ .ok = .{ .text = text, .model = svc.model, .passages = list.items, .partial = timed_out } };
}

/// The most StarDict dictionaries and library entries a chat is given for one word, and the most of each entry.
const chat_dictionaries = 3;
const chat_library_entries = 2;
const chat_entry_bytes = 1500;

/// What the dictionaries say of `word`, as passages a model can cite: the default dictionary first, then law
/// dictionaries, then others, and after them entries headed by it in the library's dictionaries.
fn definitions(arena: Allocator, searcher: dk.search.Searcher, services: Services, word: []const u8) error{OutOfMemory}![]const dk.answer.Passage {
    var out: std.ArrayList(dk.answer.Passage) = .empty;
    if (services.scope.none()) return out.items;
    if (services.stardict.len > 0) if (services.io) |io| {
        const all = try dk.stardict.find(arena, io, services.stardict);
        for (0..3) |rank| for (all) |d| {
            if (out.items.len >= chat_dictionaries) break;
            const name = dk.stardict.title(d.name);
            const is: usize = if (services.default_dictionary.len > 0 and std.ascii.findIgnoreCase(name, services.default_dictionary) != null) 0 else if (std.ascii.findIgnoreCase(name, "law") != null) 1 else 2;
            if (is != rank) continue;
            // One part of a dictionary split in two is enough.
            for (out.items) |have| {
                if (std.mem.eql(u8, have.title.?, name)) break;
            } else {
                const raw = try dk.stardict.lookup(arena, io, d, word) orelse continue;
                const text = try dk.stardict.plain(arena, d.kind, raw, chat_entry_bytes);
                var view: std.Io.Writer.Allocating = .init(arena);
                view.writer.writeAll(dictionaryHref(arena, word) catch return error.OutOfMemory) catch return error.OutOfMemory;
                view.writer.writeAll("&d=") catch return error.OutOfMemory;
                query.writeEncoded(&view.writer, name) catch return error.OutOfMemory;
                try out.append(arena, .{ .title = name, .source = "dictionary", .text = try std.fmt.allocPrint(arena, "Dictionary entry from {s}: {s}", .{ name, text }), .view_url = view.written(), .origin = "mine" });
            }
        };
    };
    if (services.dictionaries.len > 0) switch (try dictionaryAnswer(arena, searcher, services, word)) {
        .ok => |ok| {
            // Passages that only mention the word are wanted only when no dictionary has an entry for it.
            const mentions = std.mem.startsWith(u8, ok.text, "No entry headed");
            if (!mentions or out.items.len == 0) for (ok.passages[0..@min(ok.passages.len, chat_library_entries)]) |p| {
                var entry = p;
                entry.text = try std.fmt.allocPrint(arena, "{s} {s}: {s}", .{ if (mentions) "A mention in" else "Dictionary entry from", p.title orelse p.source, p.text });
                try out.append(arena, entry);
            };
        },
        else => {},
    };
    return out.items;
}

/// The most entries shown, and the most from one dictionary.
const max_entries = 8;
const max_entries_per_dictionary = 2;

/// Entries for the word `question` asks about, from the dictionaries (`[search] dictionaries`), those of a headword
/// first and word for word. When no entry is headed by it, the passages that mention it are shown and said to be that.
fn dictionaryAnswer(arena: Allocator, searcher: dk.search.Searcher, services: Services, question: []const u8) error{OutOfMemory}!AnswerOutcome {
    if (services.dictionaries.len == 0) return .off;
    const word = try dk.dictionary.term(arena, question) orelse return .bad_question;
    var timed_out = false;
    const find = try std.fmt.allocPrint(arena, "{s} {s}", .{ services.dictionaries, word });
    const chunks = try retrieveChunks(arena, searcher, services, 50, find, word, null, &timed_out);
    var found: std.ArrayList(dk.answer.Passage) = .empty;
    var headed = true;
    // Headed entries first; only if there are none, mentions.
    while (true) : (headed = false) {
        for (chunks) |c| {
            if (found.items.len >= max_entries) break;
            const o = switch (c) {
                .object => |x| x,
                else => continue,
            };
            const field = struct {
                fn get(map: std.json.ObjectMap, name: []const u8) []const u8 {
                    return switch (map.get(name) orelse .null) {
                        .string => |s| s,
                        else => "",
                    };
                }
            }.get;
            const text = field(o, "text");
            const at = if (headed) dk.dictionary.headword(text, word) orelse continue else std.ascii.findIgnoreCase(text, word) orelse continue;
            const title = if (field(o, "title").len > 0) field(o, "title") else field(o, "source");
            var same: usize = 0;
            for (found.items) |have| same += @intFromBool(std.mem.eql(u8, have.title.?, title));
            if (same >= max_entries_per_dictionary) continue;
            // A mention is quoted from a little before the word, an entry from its head.
            var from = if (headed) at else at -| 200;
            while (from < at and (text[from] & 0xC0) == 0x80) from += 1;
            const page: ?u32 = switch (o.get("page") orelse .null) {
                .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
                else => null,
            };
            const source = field(o, "source");
            const has_pdf = if (services.originals) |orig| field(o, "url").len > 0 and try orig.pdfPath(arena, source, field(o, "url")) != null else false;
            try found.append(arena, .{ .title = title, .source = source, .text = dk.dictionary.entry(text, from), .view_url = field(o, "view_url"), .url = field(o, "url"), .page = page, .has_pdf = has_pdf, .origin = originOf(services, source), .year = yearOfSource(arena, title, o.get("url")) });
        }
        if (found.items.len > 0 or !headed) break;
    }
    if (found.items.len == 0) return if (timed_out) .timed_out else .no_passages;
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    if (!headed) w.print("No entry headed \"{s}\" was found. These passages mention it.\n\n", .{word}) catch return error.OutOfMemory;
    for (found.items, 1..) |p, n| w.print("{s} [{d}]\n{s}\n\n", .{ p.title.?, n, p.text }) catch return error.OutOfMemory;
    return .{ .ok = .{ .text = std.mem.trimEnd(u8, text.written(), "\n"), .model = "", .passages = found.items, .partial = timed_out } };
}

const PdfLinks = struct { image: ?[]const u8 = null, pdf: ?[]const u8 = null };

fn dictionaryHref(arena: Allocator, word: []const u8) std.Io.Writer.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll("/dictionary?q=");
    try query.writeEncoded(&aw.writer, word[0..@min(word.len, 200)]);
    return aw.written();
}

fn dictionarySources(arena: Allocator, passages: []const dk.answer.Passage) error{OutOfMemory}![]const dk.answer.Cited {
    const out = try arena.alloc(dk.answer.Cited, passages.len);
    for (passages, out, 1..) |p, *s, n| s.* = .{ .n = @intCast(n), .title = p.title orelse p.source, .href = p.view_url, .source = p.source, .year = p.year, .text = try dk.snippets.withoutMarkers(arena, p.text) };
    return out;
}

fn hasDictionaries(services: Services) bool {
    return services.dictionaries.len > 0 or services.stardict.len > 0;
}

/// The name the documents of `search.dictionaries` go by beside the StarDict dictionaries.
const library_dictionaries = "Dictionaries in your library";

/// The word of `define word` or `define: word`. Without the colon it is taken only for a few plain words, so that a
/// search such as "define a macro in c" stays a search.
fn definitionAsked(typed: []const u8) ?struct { word: []const u8, colon: bool } {
    if (std.ascii.startsWithIgnoreCase(typed, "define:")) {
        const word = std.mem.trim(u8, typed["define:".len..], " \t");
        return if (word.len > 0) .{ .word = word, .colon = true } else null;
    }
    if (!std.ascii.startsWithIgnoreCase(typed, "define ")) return null;
    const word = std.mem.trim(u8, typed["define ".len..], " \t");
    if (word.len == 0 or std.mem.indexOfAny(u8, word, ":\"()~*") != null) return null;
    if (std.mem.count(u8, word, " ") > 2) return null;
    return .{ .word = word, .colon = false };
}

/// `params` with the words searched for replaced.
fn withQuery(arena: Allocator, params: query.Params, words: []const u8) error{OutOfMemory}!query.Params {
    const pairs = try arena.dupe(std.meta.Child(@FieldType(query.Params, "pairs")), params.pairs);
    for (pairs) |*p| if (std.mem.eql(u8, p.name, "q")) {
        p.value = words;
    };
    return .{ .pairs = pairs };
}

/// The dictionaries that have `asked`, and the entry of the one wanted (`asked_for`, else the default).
fn dictionaryLookup(arena: Allocator, searcher: dk.search.Searcher, services: Services, asked: []const u8, asked_for: []const u8) error{OutOfMemory}!html.DictionaryPage {
    var page: html.DictionaryPage = .{ .asked = asked };
    const word: ?[]const u8 = if (page.asked.len > 0 and page.asked.len <= 200) try dk.dictionary.term(arena, page.asked) else null;
    if (page.asked.len > 0 and word == null) page.note = "Type a word or a short phrase.";
    if (word != null and !services.scope.none()) {
        var names: std.ArrayList([]const u8) = .empty;
        var entries: std.ArrayList([]const u8) = .empty;
        if (services.stardict.len > 0) if (services.io) |io| {
            for (try dk.stardict.find(arena, io, services.stardict)) |d| {
                const raw = try dk.stardict.lookup(arena, io, d, word.?) orelse continue;
                const shown = try dk.stardict.html(arena, d.kind, raw);
                const name = dk.stardict.title(d.name);
                // The parts of a dictionary split in two are one.
                for (names.items, entries.items) |have, *entry| {
                    if (std.mem.eql(u8, have, name)) {
                        entry.* = try std.mem.concat(arena, u8, &.{ entry.*, "<hr>", shown });
                        break;
                    }
                } else {
                    try names.append(arena, name);
                    try entries.append(arena, shown);
                }
            }
        };
        // Searching the library takes far longer than reading a headword, so it is done when chosen or when nothing else
        // has the word.
        const wants_library = std.mem.eql(u8, asked_for, library_dictionaries) or names.items.len == 0;
        if (services.dictionaries.len > 0 and !wants_library) {
            try names.append(arena, library_dictionaries);
            try entries.append(arena, "");
        } else if (services.dictionaries.len > 0) switch (try dictionaryAnswer(arena, searcher, services, page.asked)) {
            .ok => |ok| {
                page.library = .{ .question = page.asked, .asked = page.asked, .answer = ok.text, .model = "", .sources = try dictionarySources(arena, ok.passages), .dictionary = true };
                try names.append(arena, library_dictionaries);
                try entries.append(arena, "");
            },
            .timed_out => page.note = "The dictionaries in your library took too long to search.",
            else => {},
        };
        page.names = names.items;
        // The one asked for, or the default, or the first.
        for ([_][]const u8{ asked_for, services.default_dictionary }) |want| {
            if (want.len == 0) continue;
            for (names.items, 0..) |name, n| {
                if (std.ascii.findIgnoreCase(name, want) == null) continue;
                page.chosen = n;
                break;
            } else continue;
            break;
        }
        if (names.items.len == 0) {
            page.note = if (page.note.len > 0) page.note else "No dictionary has that word.";
        } else {
            page.entry = entries.items[page.chosen];
            if (!std.mem.eql(u8, names.items[page.chosen], library_dictionaries)) page.library = null;
        }
    }
    return page;
}

/// `/dictionary?q=&d=`: a word's entry from the dictionary chosen, word for word, and the others that have it. No
/// model is asked. StarDict dictionaries are read by headword; those in the library are searched.
fn dictionaryPage(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    if (!hasDictionaries(services)) return htmlError(arena, .not_found, "No dictionaries", "No dictionaries are set up here (search.dictionaries, search.stardict).");
    var asked = std.mem.trim(u8, params.get("q") orelse "", " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(asked, "define:")) asked = std.mem.trim(u8, asked["define:".len..], " \t");
    const page = try dictionaryLookup(arena, searcher, services, asked, params.get("d") orelse "");
    var aw: std.Io.Writer.Allocating = .init(arena);
    if (params.get("panel") != null) {
        html.writeDictionaryBody(&aw.writer, page) catch return error.OutOfMemory;
    } else html.writeDictionary(&aw.writer, page) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// Where the page a passage came from, and its whole PDF, are served.
fn pdfLinks(arena: Allocator, p: dk.answer.Passage) error{OutOfMemory}!PdfLinks {
    // A passage of another node has that node's address; its files are not here.
    if (!p.has_pdf or !std.mem.startsWith(u8, p.view_url, "/doc/")) return .{};
    const page = p.page orelse return .{ .pdf = try std.fmt.allocPrint(arena, "{s}/pdf", .{p.view_url}) };
    return .{
        .image = try std.fmt.allocPrint(arena, "{s}/page/{d}", .{ p.view_url, page }),
        .pdf = try std.fmt.allocPrint(arena, "{s}/pdf#page={d}", .{ p.view_url, page }),
    };
}

/// `/doc/ID/page/N`: one page of the PDF a document came from, as a picture; `/doc/ID/pdf`: the whole PDF.
fn documentPdf(arena: Allocator, svc: *const dk.originals.Service, hit: dk.search.Hit, page: ?u32) error{OutOfMemory}!Response {
    const gone = try htmlError(arena, .not_found, "Not found", "The PDF of this document, or that page of it, is not available here.");
    const url = hit.url orelse return gone;
    const path = try svc.pdfPath(arena, hit.connector, url) orelse return gone;
    var headers: std.ArrayList(Header) = .empty;
    try headers.appendSlice(arena, &.{
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
    });
    if (page) |n| {
        const png = svc.pdfPage(arena, path, n) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Busy => blk: {
                var r = try htmlError(arena, .service_unavailable, "Busy", "Too many pages are being drawn; try again in a moment.");
                r.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "2" }, no_store });
                break :blk r;
            },
            else => gone,
        };
        try headers.appendSlice(arena, &.{ .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" }, .{ .name = "cache-control", .value = "private, max-age=600" } });
        return .{ .status = .ok, .content_type = "image/png", .body = png, .headers = headers.items };
    }
    const served = svc.wholePdf(arena, path) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => htmlError(arena, .payload_too_large, "Too large", "That PDF is too large to be sent; its pages can still be shown one at a time."),
        else => gone,
    };
    try headers.appendSlice(arena, &.{
        .{ .name = "content-security-policy", .value = "frame-ancestors 'none'" },
        .{ .name = "content-disposition", .value = try dk.originals.dispositionFor(arena, true, served.filename) },
        .{ .name = "cache-control", .value = "no-store" },
    });
    return .{ .status = .ok, .content_type = served.content_type, .body = "", .file = .{ .io = svc.io, .file = served.file, .size = served.size }, .headers = headers.items };
}

/// `GET /api/v1/answer?q=QUESTION`: a short answer from the local model, made from the best passages, with them.
fn apiAnswer(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    var asking = try choosingSources(arena, services, params);
    if (services.user) |u| if (!u.chat) return apiError(arena, .forbidden, "forbidden", "your account may not use the chat");
    const mode = pickMode(services, &.{ paramMode(params), if (services.user) |u| u.default_mode else "" });
    asking.full = mode == .full;
    asking.balanced = mode == .balanced;
    asking.general = mode == .general;
    asking.against = mode == .against;
    asking.draw = params.get("draw") != null;
    asking.thinker = params.get("thinker") orelse "";
    const outcome = try answerFor(arena, searcher, asking, params.get("q") orelse "");
    switch (outcome) {
        .off => return apiError(arena, .not_found, "answers_off", "answers are not turned on on this server ([answers])"),
        .bad_question => return apiError(arena, .bad_request, "invalid_parameter", "q: a question of 3 to 1000 characters is required"),
        .no_passages => return jsonResponse(arena, .ok, .{ .answer = @as(?[]const u8, null), .reason = "no passage in the documents matched the question", .sources = &[_]u8{} }),
        .timed_out => return apiError(arena, .service_unavailable, "search_timeout", "searching the long documents took too long (see [search] query_timeout_ms)"),
        .busy => {
            var r = try apiError(arena, .too_many_requests, "busy", "this server has reached its limit of answers for this minute");
            r.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "10" }, no_store });
            return r;
        },
        .unavailable => return apiError(arena, .service_unavailable, "model_unavailable", "the model could not be reached or gave no answer (is Ollama running with the model of [answers]?)"),
        .ok => |ok| {
            const Src = struct { n: u32, title: ?[]const u8, source: []const u8, view_url: []const u8, page: ?u32, year: ?u16, heading: []const u8, text: []const u8, page_image_url: ?[]const u8, pdf_url: ?[]const u8 };
            const sources = try arena.alloc(Src, ok.passages.len);
            for (ok.passages, sources, 1..) |p, *s, n| {
                const links = try pdfLinks(arena, p);
                s.* = .{ .n = @intCast(n), .title = p.title, .source = p.source, .view_url = p.view_url, .page = p.page, .year = p.year, .heading = p.heading, .text = p.text, .page_image_url = links.image, .pdf_url = links.pdf };
            }
            var r = try jsonResponse(arena, .ok, .{ .answer = ok.text, .model = ok.model, .sources = sources, .notice = "Written by a language model from these passages; it can be wrong." });
            r.headers = headersWith(arena, &.{no_store});
            return r;
        },
    }
}

/// `GET /api/v1/peers`: the peers this node is willing to introduce (`introduce = true`), by name and address only.
/// For a caller with a key; they are suggestions the caller's operator may accept, nothing is added by asking.
/// What the Login button says: nothing when nobody can sign in here (no owner password, no keys).
fn loginNote(services: Services) html.LoginNote {
    const owner_set = if (services.owner) |o| o.hasPassword() else false;
    if (!owner_set and services.keys == null and services.accounts == null) return .none;
    return if (services.keyed) .signed_in else .offered;
}

/// Where the safe-search buttons send the browser back to: the search it was on (only a search of this server, never
/// another address), else the home page.
fn backFor(target: []const u8) []const u8 {
    return if (safeBack(target)) target else "";
}

fn safeBack(t: []const u8) bool {
    if (!std.mem.startsWith(u8, t, "/search?") or t.len > 2000) return false;
    for (t) |b| if (b < 0x20 or b == 0x7f or b == '\\') return false;
    return true;
}

/// The `back` of a posted safe-search form: a search of this server, else the home page.
fn backFromBody(arena: Allocator, body: []const u8) []const u8 {
    const form_target = std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, body, "\r\n")}) catch return "/";
    const t = query.parseTarget(arena, form_target) catch return "/";
    const back = t.params.get("back") orelse return "/";
    return if (safeBack(back)) back else "/";
}

/// What the pages say about safe search to this visitor.
fn safeNote(services: Services) html.SafeNote {
    if (!services.safe_default) return .none;
    if (!services.safe) return .unlocked;
    return if (services.unlock) |u| (if (u.hasPin()) .on_unlockable else .on) else .on;
}

/// The unlock page and the unlock itself (a PIN posted from the form): the cookie it sets marks this browser as
/// adult for `unlock_hours`.
fn unlockPage(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    const u = services.unlock orelse return htmlError(arena, .not_found, "Not found", "Safe search cannot be unlocked on this server.");
    if (!u.hasPin()) return htmlError(arena, .not_found, "Not found", "Safe search cannot be unlocked on this server (no PIN is set).");
    var message: ?[]const u8 = null;
    if (method == .POST) {
        const form_target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
        const t = query.parseTarget(arena, form_target) catch return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        switch (u.tryUnlock(t.params.get("pin") orelse "", caller.client)) {
            .ok => |token| {
                const cookie = try std.fmt.allocPrint(arena, "{s}={s}; HttpOnly; SameSite=Lax; Path=/; Max-Age={d}", .{ dk.safesearch.cookie_name, token, @as(u64, u.hours) * 3600 });
                const unforced = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0", .{safe_cookie});
                return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = backFromBody(arena, caller.body) }, .{ .name = "set-cookie", .value = cookie }, .{ .name = "set-cookie", .value = unforced }, no_store }) };
            },
            .wrong => message = "That PIN is not right.",
            .throttled => {
                var r = try htmlError(arena, .too_many_requests, "Too many tries", "Too many wrong PINs; wait a minute and try again.");
                r.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "60" }, no_store });
                return r;
            },
            .not_set => return htmlError(arena, .not_found, "Not found", "No PIN is set."),
        }
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    html.writeHead(w, "Unlock safe search - dksearch") catch return error.OutOfMemory;
    w.writeAll("<body class=\"home\"><main><h1 class=\"brand\"><a href=\"/\">") catch return error.OutOfMemory;
    html.writeBrandName(w) catch return error.OutOfMemory;
    w.writeAll("</a></h1><h2>Unlock safe search</h2><p class=\"muted\">Safe search hides some sites from this server's results. Enter the PIN to see everything in this browser for a while.</p><form class=\"search\" action=\"/unlock\" method=\"post\" autocomplete=\"off\"><input type=\"password\" name=\"pin\" maxlength=\"64\" aria-label=\"PIN\" placeholder=\"PIN\" autofocus required><button type=\"submit\">Unlock</button></form>") catch return error.OutOfMemory;
    if (message) |m| {
        w.writeAll("<p class=\"error\" role=\"alert\">") catch return error.OutOfMemory;
        html.writeEscaped(w, m) catch return error.OutOfMemory;
        w.writeAll("</p>") catch return error.OutOfMemory;
    }
    html.writeFooter(w) catch return error.OutOfMemory;
    w.writeAll("</main></body></html>\n") catch return error.OutOfMemory;
    var r = htmlResponse(arena, .ok, aw.written());
    r.headers = headersWith(arena, &.{no_store});
    return r;
}

/// The owner, and any account ticked for it, may mark results and answers.
fn mayMark(services: Services) bool {
    return services.is_owner or if (services.user) |u| u.feedback else false;
}

/// `/feedback`: the owner's mark on a result (POST `q`, `url`, `grade` of 1, -1 or 0), added to `feedback.jsonl`. Only the
/// owner signed in (the password at /login) may: anyone else is refused, and nothing is written.
fn feedbackAction(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (method != .POST) {
        var resp = plain(.method_not_allowed, "use POST\n");
        resp.headers = headersWith(arena, &.{ .{ .name = "allow", .value = "POST" }, no_store });
        return resp;
    }
    const store = services.feedback orelse return plain(.not_found, "no feedback on this server\n");
    if (!mayMark(services)) return plain(.forbidden, "your account may not mark results\n");
    const form_target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
    const t = query.parseTarget(arena, form_target) catch return plain(.bad_request, "the form could not be read\n");
    const grade = std.fmt.parseInt(i32, t.params.get("grade") orelse "", 10) catch return plain(.bad_request, "grade must be 1, -1 or 0\n");
    const now = std.Io.Clock.real.now(store.io).toSeconds();
    const q = t.params.get("q") orelse "";
    const marked = if (t.params.get("answer")) |said|
        store.recordAnswer(arena, q, t.params.get("mode") orelse "", said, t.params.get("sources") orelse "", grade, now)
    else
        store.record(arena, q, t.params.get("url") orelse "", grade, now);
    marked catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => plain(.bad_request, "the query, the address or the grade is not valid\n"),
        error.TooBig => plain(.insufficient_storage, "the feedback file is full\n"),
        error.Io => plain(.service_unavailable, "the feedback could not be saved\n"),
    };
    var resp = plain(.ok, "ok\n");
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// `/suggest`: the owner says sites should have been among the results of a search (POST `q`, `url`: one address or several,
/// whitespace between them). Each is added to
/// `suggested-sites.txt` (a crawl source reads it, so the site is indexed on the next run) and kept as a good answer for
/// that search (`feedback.jsonl`), which `dksearch eval` then reports as missing until it is found.
fn suggestAction(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (method != .POST) {
        var resp = plain(.method_not_allowed, "use POST\n");
        resp.headers = headersWith(arena, &.{ .{ .name = "allow", .value = "POST" }, no_store });
        return resp;
    }
    const store = services.feedback orelse return plain(.not_found, "no feedback on this server\n");
    if (!services.is_owner) return plain(.forbidden, "sign in as the owner to suggest sites\n");
    const form_target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
    const t = query.parseTarget(arena, form_target) catch return plain(.bad_request, "the form could not be read\n");
    // One address, or a list: any whitespace between them (a line each, as a text area sends them). At most 50 at a time.
    const q = t.params.get("q") orelse "";
    const now = std.Io.Clock.real.now(store.io).toSeconds();
    var added: u32 = 0;
    var known: u32 = 0;
    var seen: u32 = 0;
    var refused: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, t.params.get("url") orelse "", " \t\r\n");
    while (it.next()) |address| {
        seen += 1;
        if (seen > 50) return plain(.bad_request, "at most 50 addresses at a time\n");
        const was_new = store.addSuggested(arena, address) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                if (refused.items.len < 200) try refused.print(arena, "{s}{s}", .{ if (refused.items.len > 0) ", " else "", address[0..@min(address.len, 60)] });
                continue;
            },
            error.TooBig => return plain(.insufficient_storage, "the list of suggested sites is full\n"),
            error.Io => return plain(.service_unavailable, "the suggestion could not be saved\n"),
        };
        if (was_new) added += 1 else known += 1;
        if (q.len > 0) store.record(arena, q, address, 1, now) catch {};
    }
    if (added == 0 and known == 0) return plain(.bad_request, if (refused.items.len > 0)
        try std.fmt.allocPrint(arena, "not an address to crawl (it must start with http:// or https:// and have a domain name): {s}\n", .{refused.items})
    else
        "give an address\n");
    var msg: std.ArrayList(u8) = .empty;
    if (added > 0) try msg.print(arena, "added {d}", .{added});
    if (known > 0) try msg.print(arena, "{s}already there {d}", .{ if (msg.items.len > 0) "; " else "", known });
    if (refused.items.len > 0) try msg.print(arena, "; not an address: {s}", .{refused.items});
    if (added > 0) try msg.appendSlice(arena, " (they are crawled when the suggested-sites source next runs)");
    try msg.append(arena, '\n');
    var resp = plain(.ok, msg.items);
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// `/login`: the owner signs in with the password (`dksearch owner-password`), or a browser with an API key (made with
/// `dksearch api-key add`). Either is kept in a cookie, so that browser sees what it may see: everything for the owner
/// (safe search lifted), the key's collections for a key (and, for a key made with --adult, no safe search). A key
/// bound to a node cannot sign in: it needs signatures a browser cannot make.
fn loginPage(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (services.keys == null and services.owner == null and services.accounts == null) return htmlError(arena, .not_found, "Not found", "Signing in is not set up on this server.");
    var message: ?[]const u8 = null;
    if (method == .POST) {
        const form_target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
        const t = query.parseTarget(arena, form_target) catch return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const given = std.mem.trim(u8, t.params.get("credential") orelse (t.params.get("key") orelse ""), " \t");
        const secure: []const u8 = if (services.cookie_secure) "; Secure" else "";
        const name = std.ascii.allocLowerString(arena, std.mem.trim(u8, t.params.get("name") orelse "", " \t")) catch return error.OutOfMemory;
        if (name.len > 0) {
            if (services.accounts) |accounts| {
                switch (try accounts.tryLogin(std.heap.smp_allocator, arena, name, t.params.get("credential") orelse (t.params.get("password") orelse ""), caller.client)) {
                    .ok => |r| {
                        const cookie = try std.fmt.allocPrint(arena, "{s}={s}; HttpOnly; SameSite=Lax; Path=/; Max-Age={d}{s}", .{ dk.accounts.cookie_name, r.value, r.max_age, secure });
                        const no_owner = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0{s}", .{ dk.owner.cookie_name, secure });
                        const no_key = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0{s}", .{ login_cookie, secure });
                        return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = "/chat" }, .{ .name = "set-cookie", .value = cookie }, .{ .name = "set-cookie", .value = no_owner }, .{ .name = "set-cookie", .value = no_key }, no_store }) };
                    },
                    .wrong => message = "That name and password are not right.",
                    .throttled => {
                        var r = try htmlError(arena, .too_many_requests, "Too many tries", "Too many wrong passwords; wait a minute and try again.");
                        r.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "60" }, no_store });
                        return r;
                    },
                }
            } else message = "That name and password are not right.";
        } else if (std.mem.startsWith(u8, given, "dkk_")) {
            const found = if (services.keys) |store| (if (given.len <= 200) try store.lookup(arena, given) else null) else null;
            if (found) |f| {
                if (f.node == null) {
                    const cookie = try std.fmt.allocPrint(arena, "{s}={s}; HttpOnly; SameSite=Lax; Path=/; Max-Age=2592000{s}", .{ login_cookie, given, secure });
                    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = "/" }, .{ .name = "set-cookie", .value = cookie }, no_store }) };
                }
                message = "That key is bound to a node and cannot be used in a browser.";
            } else message = "That key is not valid.";
        } else if (services.owner) |o| {
            switch (o.tryLogin(given, caller.client)) {
                .ok => |r| {
                    const cookie = try std.fmt.allocPrint(arena, "{s}={s}; HttpOnly; SameSite=Lax; Path=/; Max-Age={d}{s}", .{ dk.owner.cookie_name, &r.value, r.max_age, secure });
                    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = "/" }, .{ .name = "set-cookie", .value = cookie }, no_store }) };
                },
                .wrong => message = "That password is not right.",
                .not_set => message = "There is no owner password on this server. Set one with dksearch owner-password, or on the Access page of the administration interface.",
                .throttled => {
                    var r = try htmlError(arena, .too_many_requests, "Too many tries", "Too many wrong passwords; wait a minute and try again.");
                    r.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "60" }, no_store });
                    return r;
                },
            }
        } else message = "That key is not valid.";
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    html.writeHead(w, "Login - dksearch") catch return error.OutOfMemory;
    w.writeAll("<body class=\"home\"><main><h1 class=\"brand\"><a href=\"/\">") catch return error.OutOfMemory;
    html.writeBrandName(w) catch return error.OutOfMemory;
    w.writeAll("</a></h1><h2>Login</h2>") catch return error.OutOfMemory;
    const owner_in = if (services.owner) |o| o.valid(caller.cookie) else false;
    if (owner_in or services.user != null or (cookieValue(caller.cookie, login_cookie) != null and services.keyed)) {
        w.writeAll("<p class=\"muted\">You are logged in. <form class=\"inline\" action=\"/logout\" method=\"post\"><button type=\"submit\">Logout</button></form></p>") catch return error.OutOfMemory;
    } else {
        w.writeAll("<p class=\"muted\">Log in with your name and password. The owner leaves the name empty.</p><form class=\"stack\" action=\"/login\" method=\"post\"><label>Name <input type=\"text\" name=\"name\" autocomplete=\"username\" autocapitalize=\"none\" spellcheck=\"false\" maxlength=\"32\"></label> <label>Password or API key <input type=\"password\" name=\"credential\" autocomplete=\"current-password\" spellcheck=\"false\" maxlength=\"200\" required autofocus></label> <button type=\"submit\">Login</button></form>") catch return error.OutOfMemory;
    }
    if (message) |m| {
        w.writeAll("<p class=\"error\" role=\"alert\">") catch return error.OutOfMemory;
        html.writeEscaped(w, m) catch return error.OutOfMemory;
        w.writeAll("</p>") catch return error.OutOfMemory;
    }
    if (services.user == null) if (services.accounts) |accounts| {
        if ((try accounts.load(arena)).settings.registration != .off) w.writeAll("<p><a href=\"/register\">Create an account</a></p>") catch return error.OutOfMemory;
    };
    html.writeFooter(w) catch return error.OutOfMemory;
    w.writeAll("</main></body></html>\n") catch return error.OutOfMemory;
    var r = htmlResponse(arena, .ok, aw.written());
    r.headers = headersWith(arena, &.{no_store});
    return r;
}

/// `/register`: a person makes an account, where the administrator lets them.
fn registerPage(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    const closed = "Making an account is not turned on for this server. Ask whoever runs it.";
    const accounts = services.accounts orelse return htmlError(arena, .not_found, "Not found", closed);
    const settings = (try accounts.load(arena)).settings;
    if (settings.registration == .off) return htmlError(arena, .not_found, "Not found", closed);
    var message: ?[]const u8 = null;
    var done = false;
    if (method == .POST) {
        const form_target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
        const t = query.parseTarget(arena, form_target) catch return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const name = try std.ascii.allocLowerString(arena, std.mem.trim(u8, t.params.get("name") orelse "", " \t"));
        const password = t.params.get("password") orelse "";
        if (!std.mem.eql(u8, password, t.params.get("password2") orelse "")) {
            message = "The two passwords are not the same.";
        } else if (accounts.register(std.heap.smp_allocator, arena, name, password)) |at_once| {
            done = true;
            // An account that works at once is logged in by the same form that made it.
            if (at_once) return loginPage(arena, services, method, caller);
            message = "Your account is made. You can log in once whoever runs this server has approved it.";
        } else |e| message = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadName => "A name is 1 to 32 lower-case letters, digits, - or _.",
            error.BadPassword => try std.fmt.allocPrint(arena, "A password is {d} to {d} characters.", .{ settings.min_password, dk.accounts.max_password }),
            error.Taken => "That name is taken.",
            error.TooMany => "This server has as many accounts as it may.",
            error.Throttled => "Too many accounts were just made; try again in a minute.",
            error.Closed => closed,
            error.Io, error.NoSuchUser => "The account could not be saved.",
        };
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    html.writeHead(w, "Create an account - dksearch") catch return error.OutOfMemory;
    w.writeAll("<body class=\"home\"><main><h1 class=\"brand\"><a href=\"/\">") catch return error.OutOfMemory;
    html.writeBrandName(w) catch return error.OutOfMemory;
    w.writeAll("</a></h1><h2>Create an account</h2>") catch return error.OutOfMemory;
    if (message) |m| {
        w.writeAll("<p class=\"notice\" role=\"alert\">") catch return error.OutOfMemory;
        html.writeEscaped(w, m) catch return error.OutOfMemory;
        w.writeAll("</p>") catch return error.OutOfMemory;
    }
    if (!done) w.print("<form class=\"stack\" action=\"/register\" method=\"post\"><label>Name <input type=\"text\" name=\"name\" autocomplete=\"username\" autocapitalize=\"none\" spellcheck=\"false\" maxlength=\"32\" required></label> <label>Password <input type=\"password\" name=\"password\" autocomplete=\"new-password\" minlength=\"{d}\" maxlength=\"{d}\" required></label> <label>Password again <input type=\"password\" name=\"password2\" autocomplete=\"new-password\" required></label> <button type=\"submit\">Create</button></form>", .{ settings.min_password, dk.accounts.max_password }) catch return error.OutOfMemory;
    w.writeAll("<p><a href=\"/login\">Log in</a></p>") catch return error.OutOfMemory;
    html.writeFooter(w) catch return error.OutOfMemory;
    w.writeAll("</main></body></html>\n") catch return error.OutOfMemory;
    var r = htmlResponse(arena, .ok, aw.written());
    r.headers = headersWith(arena, &.{no_store});
    return r;
}

/// Logs the browser out: both cookies are deleted.
fn logoutAction(arena: Allocator, services: Services) error{OutOfMemory}!Response {
    const secure: []const u8 = if (services.cookie_secure) "; Secure" else "";
    const user_gone = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0{s}", .{ dk.accounts.cookie_name, secure });
    const key_gone = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0{s}", .{ login_cookie, secure });
    const owner_gone = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0{s}", .{ dk.owner.cookie_name, secure });
    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = "/" }, .{ .name = "set-cookie", .value = key_gone }, .{ .name = "set-cookie", .value = owner_gone }, .{ .name = "set-cookie", .value = user_gone }, no_store }) };
}

/// Ends the unlock of this browser: safe search is on again.
fn lockAction(arena: Allocator, services: Services, caller: Caller) error{OutOfMemory}!Response {
    if (services.unlock) |u| u.lock(caller.cookie);
    const cleared = try std.fmt.allocPrint(arena, "{s}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0", .{dk.safesearch.cookie_name});
    const forced = try std.fmt.allocPrint(arena, "{s}=on; HttpOnly; SameSite=Lax; Path=/; Max-Age=31536000", .{safe_cookie});
    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = backFromBody(arena, caller.body) }, .{ .name = "set-cookie", .value = cleared }, .{ .name = "set-cookie", .value = forced }, no_store }) };
}

/// Documents like `id`: by vector when the server has a vector index with this document in it, otherwise by the words
/// that set the document apart (docs/decisions/0046). Never the document itself, and only what the caller may see.
fn similarTo(arena: Allocator, searcher: dk.search.Searcher, services: Services, id: dk.document.Id, limit: u32) error{OutOfMemory}![]const dk.search.Hit {
    var out: std.ArrayList(dk.search.Hit) = .empty;
    if (services.embed) |svc| if (svc.holder) |holder| {
        if (dk.embed.Store.openReadOnly(svc.vectors_path)) |opened| {
            var store = opened;
            defer store.close();
            if (store.get(arena, id, svc.client.settings.vectorKey())) |vec| if (holder.acquire()) |idx| {
                defer holder.release(idx);
                for (try idx.search(arena, vec, limit + 1)) |n| {
                    if (std.mem.eql(u8, &n.id, &id)) continue;
                    const h = (searcher.info(arena, n.id) catch null) orelse continue;
                    if (!services.scope.allows(h.connector) or hitBlocked(services, h)) continue;
                    if (!(searcher.visible(arena, n.id, services.safe) catch false)) continue;
                    try out.append(arena, h);
                    if (out.items.len >= limit) break;
                }
                if (out.items.len > 0) return out.items;
            };
        }
    };
    const store = services.content orelse return &.{};
    const text = store.get(arena, id) catch return &.{};
    const cands = try dk.similar.candidates(arena, text, 40, 256 * 1024);
    if (cands.len == 0) return &.{};
    const words = try arena.alloc([]const u8, cands.len);
    for (cands, words) |c, *w| w.* = c.word;
    const df = searcher.docFreq(arena, words) catch return &.{};
    if (df.len != cands.len) return &.{};
    // The numbers kept for the front page: counting a large index takes a minute.
    var docs: u64 = 0;
    const counted: []const dk.search.SourceStat = if (services.source_stats) |cache| try cache.get(arena, searcher) else searcher.sourceStats(arena) catch &.{};
    for (counted) |s| docs += s.docs;
    for (df) |n| docs = @max(docs, n); // not counted yet
    const picked = try dk.similar.pick(arena, cands, df, docs, 8);
    if (picked.len == 0) return &.{};
    var q: dk.search.Query = .{ .text = try std.mem.join(arena, " OR ", picked), .limit = limit + 1 };
    try limitQuery(arena, &q, services);
    const page = searcher.search(arena, q) catch return &.{};
    for (page.hits) |h| {
        if (std.mem.eql(u8, &h.id, &id)) continue;
        try out.append(arena, h);
        if (out.items.len >= limit) break;
    }
    return out.items;
}

/// `GET /api/v1/similar?id=HEX[&limit=N]`: documents like the one given.
fn apiSimilar(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const hex = params.get("id") orelse "";
    var id: dk.document.Id = undefined;
    if (hex.len != 2 * @sizeOf(dk.document.Id)) return apiError(arena, .bad_request, "invalid_parameter", "id must be the 32 hex digits of a document id");
    _ = std.fmt.hexToBytes(&id, hex) catch return apiError(arena, .bad_request, "invalid_parameter", "id must be the 32 hex digits of a document id");
    const limit: u32 = if (params.get("limit")) |v| (std.fmt.parseInt(u32, v, 10) catch return apiError(arena, .bad_request, "invalid_parameter", "limit must be a number")) else 10;
    if (limit == 0 or limit > 50) return apiError(arena, .bad_request, "invalid_parameter", "limit must be 1 to 50");
    const here = (searcher.info(arena, id) catch null) orelse return apiError(arena, .not_found, "not_found", "no such document");
    if (!services.scope.allows(here.connector) or hitBlocked(services, here)) return apiError(arena, .not_found, "not_found", "no such document");
    const found = try similarTo(arena, searcher, services, id, limit);
    const hits = try arena.alloc(ApiHit, found.len);
    for (found, hits) |h, *o| o.* = try apiHit(arena, h);
    return jsonResponse(arena, .ok, .{ .hits = hits });
}

/// Words that can only be in a plain query word: letters and digits (no operators, quotes or wildcards).
fn plainWord(w: []const u8) bool {
    if (w.len == 0 or w.len > 40) return false;
    for (w) |b| if (b < 0x80 and !std.ascii.isAlphanumeric(b)) return false;
    return true;
}

const suggest_budget_ns: i96 = 1500 * std.time.ns_per_ms;

/// `GET /api/v1/suggest?q=...`: the query with its last word completed, most common completions first (at most 8).
fn apiSuggest(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const q = std.mem.trim(u8, params.get("q") orelse "", " \t");
    var out: std.ArrayList([]const u8) = .empty;
    if (q.len > 0 and q.len <= 200 and q[q.len - 1] != ' ') {
        const cut = if (std.mem.lastIndexOfScalar(u8, q, ' ')) |i| i + 1 else 0;
        const last = q[cut..];
        if (plainWord(last)) {
            const lower = try std.ascii.allocLowerString(arena, last);
            // The vocabulary is of the whole index. A caller who may see only part of it is given only words that a
            // search of their own finds, so that a suggestion never tells them what a hidden document says.
            const restricted = services.scope.sources != null or services.safe or services.lists != null;
            const found = searcher.words(arena, lower, .prefix, if (restricted) 32 else 8) catch &.{};
            const started: ?i96 = if (services.io) |io| std.Io.Timestamp.now(io, .awake).nanoseconds else null;
            for (found) |w| {
                if (out.items.len >= 8) break;
                // Suggestions are a convenience: a slow index gives fewer of them rather than a long wait.
                if (restricted) if (started) |from| if (std.Io.Timestamp.now(services.io.?, .awake).nanoseconds - from > suggest_budget_ns) break;
                if (restricted and !try seenBySearch(arena, searcher, services, w)) continue;
                try out.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ q[0..cut], w }));
            }
        }
    }
    var resp = try jsonResponse(arena, .ok, .{ .query = q, .suggestions = out.items });
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// Spelling suggestions for the words of `q`, from the operator's word list: nothing of the index is in them.
fn apiSpelling(arena: Allocator, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const dictionary = services.spelling orelse return plain(.not_found, "no word list on this server\n");
    const q = params.get("q") orelse "";
    const words: []const dk.spelling.Wrong = if (q.len <= 4000 and std.unicode.utf8ValidateSlice(q)) try dk.spelling.check(arena, dictionary, q) else &.{};
    var resp = try jsonResponse(arena, .ok, .{ .words = words });
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// Whether a search by this caller finds anything with `word`.
fn seenBySearch(arena: Allocator, searcher: dk.search.Searcher, services: Services, word: []const u8) error{OutOfMemory}!bool {
    var q: dk.search.Query = .{ .text = try std.fmt.allocPrint(arena, "\"{s}\"", .{word}), .limit = 1 };
    try limitQuery(arena, &q, services);
    const page = searcher.search(arena, q) catch return false;
    return (try withoutBlocked(arena, services, page.hits)).len > 0;
}

/// A spelling of the query that finds something, when the query as typed found nothing: each plain word is replaced by
/// its closest word of the index. Null when no word has a neighbour or the corrected query finds nothing either.
fn didYouMean(arena: Allocator, searcher: dk.search.Searcher, q: dk.search.Query) error{OutOfMemory}!?[]const u8 {
    if (q.text.len == 0 or q.text.len > 200) return null;
    var fixed: std.ArrayList(u8) = .empty;
    var changed = false;
    var it = std.mem.tokenizeScalar(u8, q.text, ' ');
    while (it.next()) |w| {
        if (fixed.items.len > 0) try fixed.append(arena, ' ');
        var use = w;
        // Only a word the index does not have is respelled: a word it has ("linux", "written") is already right, and
        // question words are not worth correcting.
        if (plainWord(w) and w.len >= 3 and !dk.queryparse.isFiller(w)) {
            const lower = try std.ascii.allocLowerString(arena, w);
            const have = searcher.words(arena, lower, .known, 1) catch &.{};
            if (have.len == 0) {
                const near = searcher.words(arena, lower, .spelling, 1) catch &.{};
                if (near.len > 0) {
                    use = near[0];
                    changed = true;
                }
            }
        }
        try fixed.appendSlice(arena, use);
    }
    if (!changed) return null;
    var probe = q;
    probe.text = fixed.items;
    probe.limit = 1;
    probe.offset = 0;
    const page = searcher.search(arena, probe) catch return null;
    if (page.hits.len == 0) return null;
    return fixed.items;
}

fn apiPeers(arena: Allocator, services: Services) error{OutOfMemory}!Response {
    const Entry = struct { name: []const u8, url: []const u8 };
    var list: std.ArrayList(Entry) = .empty;
    var node: []const u8 = "";
    if (services.peers) |svc| {
        node = svc.node;
        for (svc.peers) |p| if (p.cfg.enabled and p.cfg.introduce) try list.append(arena, .{ .name = p.cfg.name, .url = p.cfg.url });
    }
    var resp = try jsonResponse(arena, .ok, .{ .node = node, .peers = list.items });
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

fn apiSearch(arena: Allocator, searcher: dk.search.Searcher, regex: ?*dk.regexsearch.Service, services: Services, sources: []const html.SourceChoice, boosts: []const dk.search.SourceBoost, params: query.Params) error{OutOfMemory}!Response {
    const parsed = switch (try parseQuery(arena, params, false)) {
        .ok => |p| p,
        .bad => |b| return apiError(arena, .bad_request, "invalid_parameter", try std.fmt.allocPrint(arena, "{s}: {s}", .{ b.name, b.message })),
    };
    var q = parsed.q;
    q.boosts = boosts;
    try limitQuery(arena, &q, services);
    switch (try applySources(arena, &q, sources, services.collections, params, null)) {
        .ok => {},
        .bad => |b| return apiError(arena, .bad_request, "invalid_parameter", try std.fmt.allocPrint(arena, "{s}: {s}", .{ b.name, b.message })),
    }
    if (params.get("explain")) |v| q.explain = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
    if (parsed.re) |req| {
        const r = switch (try regexSearch(arena, searcher, regex, q, req)) {
            .ok => |r| r,
            .failed => |n| {
                var resp = try apiError(arena, n.status, n.code, n.message);
                if (n.status == .too_many_requests) resp.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "2" }, no_store });
                return resp;
            },
        };
        const hits = try arena.alloc(ApiHit, r.page.hits.len);
        for (r.page.hits, hits) |h, *out| out.* = try apiHit(arena, try withIdent(arena, services, h));
        return jsonResponse(arena, .ok, .{ .hits = hits, .has_more = r.page.has_more, .interpreted = r.page.interpreted, .fuzzy = r.page.fuzzy, .regex = .{ .examined = r.examined, .truncated = r.truncated } });
    }
    // `fallback=1`: web results from the providers of `[fallback]` (this server sends the words to them).
    var ext_results: ?[]const dk.fallback.External = null;
    var ext_status: ?[]const ExternalStatus = null;
    if (if (params.get("fallback")) |v| std.mem.eql(u8, v, "1") else false) {
        if (services.fallback) |fb| if (fb.service) |svc| if (!services.throttled and !services.scope.none() and q.offset == 0 and q.text.len > 0) {
            const replies = try svc.ask(arena, params.get("q") orelse "");
            var all: std.ArrayList(dk.fallback.External) = .empty;
            const st = try arena.alloc(ExternalStatus, replies.len);
            for (replies, st) |r, *s| {
                s.* = .{ .provider = r.provider, .status = @tagName(r.status) };
                for (r.results) |ext| if (!(if (services.lists) |l| l.hidesUrl(ext.url, services.safe) else false)) try all.append(arena, ext);
            }
            ext_results = all.items;
            ext_status = st;
        };
    }
    var semantic: ?SemanticNote = null;
    const page = blk: {
        if (wantsSemantic(params)) {
            const r = semanticSearch(arena, searcher, services, params, q) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Search => return searchFailure(arena, error.Io, true),
            };
            semantic = r.note;
            break :blk r.page;
        }
        const found = searcher.search(arena, q) catch |e| return searchFailure(arena, e, true);
        break :blk try citedFirst(arena, searcher, services, q, found);
    };

    const local = try arena.alloc(dk.search.Hit, page.hits.len);
    for (page.hits, local) |h, *dst| dst.* = try withIdent(arena, services, h);
    const fed = try federate(arena, services, params, q, local);
    const grouped = if (fed == null and (if (params.get("group")) |g| std.mem.eql(u8, g, "1") else false)) try groupDuplicates(arena, local) else local;
    const shown = try withMoreSnippets(arena, services, try withFirstSnippets(arena, services, if (fed) |f| f.hits else grouped, parsed_typed_for_terms(params)), parsed_typed_for_terms(params), snippetCount(params));
    const hits = try arena.alloc(ApiHit, shown.len);
    for (shown, hits) |h, *out| out.* = try apiHit(arena, h);
    // The cursor of the next page: after the last result of this one, for a relevance-ordered search of words.
    var cursor_buf: [48]u8 = undefined;
    const next_cursor: ?[]const u8 = if (page.has_more and page.hits.len > 0 and q.sort == .relevance and q.text.len > 0 and !(q.trusted_first orelse false) and q.offset + page.hits.len < dk.search.max_cursor_window)
        try arena.dupe(u8, (dk.search.Cursor{ .score = page.hits[page.hits.len - 1].score, .id = page.hits[page.hits.len - 1].id }).format(&cursor_buf))
    else
        null;
    return jsonResponse(arena, .ok, ApiPage{ .next_cursor = next_cursor, .hits = hits, .has_more = page.has_more, .interpreted = page.interpreted, .ignored_words = page.ignored, .fuzzy = page.fuzzy, .peers = if (fed) |f| f.notes else null, .semantic = semantic, .external = ext_results, .external_status = ext_status });
}

/// Whether a result belongs to a domain that must not be shown (the blocklist; with safe search, its ban lists too).
fn hitBlocked(services: Services, h: dk.search.Hit) bool {
    const l = services.lists orelse return false;
    if (h.domain) |d| if (l.hides(d, services.safe)) return true;
    return l.hidesUrl(h.url, services.safe);
}

fn withoutBlocked(arena: Allocator, services: Services, hits: []const dk.search.Hit) error{OutOfMemory}![]const dk.search.Hit {
    const l = services.lists orelse return hits;
    if (l.blocked.isEmpty() and !(services.safe and !l.safe.isEmpty())) return hits;
    var out: std.ArrayList(dk.search.Hit) = .empty;
    for (hits) |h| if (!hitBlocked(services, h)) try out.append(arena, h);
    return out.items;
}

/// How many excerpts per result were asked for (`snippets=N`): 1 (the usual one) to 5.
fn snippetCount(params: query.Params) u8 {
    const v = params.get("snippets") orelse return 1;
    const n = std.fmt.parseInt(u8, v, 10) catch return 1;
    return @min(@max(n, 1), 5);
}

fn parsed_typed_for_terms(params: query.Params) []const u8 {
    return params.get("q") orelse "";
}

/// The hits of this node with up to `n - 1` further excerpts from their stored text (nothing when `n` is 1, there is
/// no content store, or the document is not stored).
/// The excerpt of a result that came without one: a search of only very common words does not ask SQLite for it (that
/// is slow for words that occur thousands of times in a document), so it is made here from the stored text.
fn withFirstSnippets(arena: Allocator, services: Services, hits: []const dk.search.Hit, typed: []const u8) error{OutOfMemory}![]const dk.search.Hit {
    var missing = false;
    for (hits) |h| if (h.snippet == null and h.node == null) {
        missing = true;
    };
    if (!missing) return hits;
    const store = services.content orelse return hits;
    const terms = try dk.snippets.queryTerms(arena, typed);
    if (terms.len == 0) return hits;
    const out = try arena.alloc(dk.search.Hit, hits.len);
    for (hits, out) |h, *dst| {
        dst.* = h;
        if (h.snippet != null or h.node != null) continue;
        var one = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer one.deinit();
        const text = store.get(one.allocator(), h.id) catch continue;
        const got = try dk.snippets.more(one.allocator(), text, terms, null, 1);
        if (got.len > 0) dst.snippet = try arena.dupe(u8, got[0]);
    }
    return out;
}

fn withMoreSnippets(arena: Allocator, services: Services, hits: []const dk.search.Hit, typed: []const u8, n: u8) error{OutOfMemory}![]const dk.search.Hit {
    if (n <= 1) return hits;
    const store = services.content orelse return hits;
    const terms = try dk.snippets.queryTerms(arena, typed);
    if (terms.len == 0) return hits;
    const out = try arena.alloc(dk.search.Hit, hits.len);
    for (hits, out) |h, *dst| {
        dst.* = h;
        if (h.node != null) continue;
        var one = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer one.deinit();
        const text = store.get(one.allocator(), h.id) catch continue;
        const got = try dk.snippets.more(one.allocator(), text, terms, h.snippet, n - 1);
        const kept = try arena.alloc([]const u8, got.len);
        for (got, kept) |g, *k| k.* = try arena.dupe(u8, g);
        dst.more_snippets = kept;
    }
    return out;
}

/// `h` with its node-independent identity filled in (from its address, or the hash of its stored text).
fn withIdent(arena: Allocator, services: Services, h_in: dk.search.Hit) error{OutOfMemory}!dk.search.Hit {
    var h = h_in;
    if (h.ident != null) return h;
    const stamp: ?[32]u8 = if (services.content) |store| store.stamp(h.id) else null;
    h.ident = try dk.peers.identHex(arena, h.url, stamp);
    return h;
}

fn apiHit(arena: Allocator, h: dk.search.Hit) error{OutOfMemory}!ApiHit {
    return .{
        .id = try arena.dupe(u8, &std.fmt.bytesToHex(h.id, .lower)),
        .connector = h.connector,
        .url = h.url,
        .title = h.title,
        .snippet = h.snippet,
        .more_snippets = h.more_snippets,
        .network = dk.domainlist.hiddenNetworkOf(h.url),
        .score = h.score,
        .view_url = h.remote_view orelse try std.fmt.allocPrint(arena, "/doc/{s}", .{std.fmt.bytesToHex(h.id, .lower)}),
        .node = h.node,
        .also_on = h.also_on,
        .ident = h.ident,
        .same_in = h.same_in,
        .language = h.language,
        .content_type = h.content_type,
        .kind = h.kind,
        .domain = h.domain,
        .author = h.author,
        .size = h.size,
        .modified_at = h.modified_at,
        .explain = h.explain,
    };
}

fn searchFailure(arena: Allocator, e: dk.search.Error, api: bool) error{OutOfMemory}!Response {
    const status: http.Status, const code: []const u8, const msg: []const u8 = switch (e) {
        error.EmptyQuery => .{ .bad_request, "empty_query", "the query has no searchable terms" },
        error.InvalidQuery => .{ .bad_request, "invalid_query", "the query or paging parameters are out of range" },
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => .{ .service_unavailable, "search_timeout", "the search took too long; try more specific words (very common words match too much of the index)" },
        // Details belong in logs, never in responses.
        error.Io => .{ .internal_server_error, "internal_error", "the search failed" },
    };
    var resp = if (api) try apiError(arena, status, code, msg) else try htmlError(arena, status, "Search problem", msg);
    if (e == error.Timeout) resp.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "5" }, no_store });
    return resp;
}

pub fn jsonResponse(arena: Allocator, status: http.Status, value: anytype) error{OutOfMemory}!Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(value, .{}, &aw.writer) catch return error.OutOfMemory;
    aw.writer.writeByte('\n') catch return error.OutOfMemory;
    return .{
        .status = status,
        .content_type = json_ct,
        .body = aw.written(),
        .headers = headersWith(arena, &.{no_store}),
    };
}

pub fn apiError(arena: Allocator, status: http.Status, code: []const u8, message: []const u8) error{OutOfMemory}!Response {
    return jsonResponse(arena, status, .{ .@"error" = .{ .code = code, .message = message } });
}

// ------------------------------------------------------------ ZIM articles

/// `zim://name/encoded/path` split into the source name and the (still encoded) path.
fn zimAddress(url: []const u8) ?struct { name: []const u8, path: []const u8 } {
    const prefix = "zim://";
    if (!std.mem.startsWith(u8, url, prefix)) return null;
    const rest = url[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or slash + 1 >= rest.len) return null;
    return .{ .name = rest[0..slash], .path = rest[slash + 1 ..] };
}

fn validSourceName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    return true;
}

/// An article, picture or page from a ZIM file: `/zim/<source>/<path>`.
fn zimPage(arena: Allocator, services: Services, path: []const u8) error{OutOfMemory}!Response {
    const svc = services.zims orelse return htmlError(arena, .not_found, "Not found", "Articles are not served here.");
    const rest = path["/zim/".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return htmlError(arena, .not_found, "Not found", "No such article.");
    const name = rest[0..slash];
    if (!validSourceName(name) or !services.scope.allows(name)) return htmlError(arena, .not_found, "Not found", "No such article.");
    const decoded = (try dk.zimserve.decodePath(arena, rest[slash + 1 ..])) orelse return htmlError(arena, .not_found, "Not found", "No such article.");
    const got = svc.fetch(arena, name, decoded) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotServed, error.NotFound, error.Unsupported => htmlError(arena, .not_found, "Not found", "No such article in that file."),
        error.TooLarge => htmlError(arena, .payload_too_large, "Too large", "That entry is too large to be shown here."),
        error.Io => htmlError(arena, .internal_server_error, "Error", "The ZIM file could not be read."),
    };

    if (dk.zimserve.isHtml(got.mime)) {
        const ctx: dk.zimserve.LinkContext = .{ .connector = name, .entry_path = got.path };
        const body = dk.htmlsafe.sanitizeAlloc(arena, got.bytes, .{ .rewrite = dk.zimserve.rewriteLink, .ctx = @constCast(&ctx), .max_output_bytes = 4 * 1024 * 1024 }) catch return error.OutOfMemory;
        var aw: std.Io.Writer.Allocating = .init(arena);
        html.writeArticle(&aw.writer, got.title, name, body) catch return error.OutOfMemory;
        return htmlResponse(arena, .ok, aw.written());
    }
    // Pictures and plain text are sent as they are, under a policy that lets them do nothing else.
    const is_svg = std.mem.startsWith(u8, got.mime, "image/svg");
    const headers = try arena.alloc(Header, 4);
    headers[0] = .{ .name = "x-content-type-options", .value = "nosniff" };
    headers[1] = .{ .name = "referrer-policy", .value = "no-referrer" };
    headers[2] = .{ .name = "content-security-policy", .value = if (is_svg) "default-src 'none'; style-src 'unsafe-inline'; sandbox" else "default-src 'none'; img-src 'self'" };
    headers[3] = asset_cache;
    const ct: []const u8 = if (std.mem.startsWith(u8, got.mime, "text/plain")) "text/plain; charset=utf-8" else got.mime;
    return .{ .status = .ok, .content_type = ct, .body = got.bytes, .headers = headers };
}

// ------------------------------------------------------------ document viewer

/// Longest stored text shown on the viewer page, in bytes.
const max_view_bytes = 512 * 1024;

/// The most citing cases looked at.
const max_citing = 100;

/// `/doc/ID/translate?part=N`: one part of a document's text, translated by the answer model on this server.
fn translation(arena: Allocator, services: Services, id: dk.document.Id, hit: dk.search.Hit, params: query.Params) error{OutOfMemory}!Response {
    const svc = services.answers orelse return htmlError(arena, .not_found, "Not found", "Translation is not turned on here.");
    const language = svc.translate_to orelse return htmlError(arena, .not_found, "Not found", "Translation is not turned on here.");
    const store = services.content orelse return htmlError(arena, .not_found, "Not found", "The text of this document is not kept.");
    const stored = store.get(arena, id) catch return htmlError(arena, .not_found, "Not found", "The text of this document is not kept.");
    const all = try dk.answer.textParts(arena, try dk.retrieve.withoutInlineImages(arena, stored), dk.answer.translate_part_bytes);
    if (all.len == 0) return htmlError(arena, .not_found, "Not found", "This document has no text.");
    const n = std.fmt.parseInt(usize, params.get("part") orelse "1", 10) catch 0;
    if (n == 0 or n > all.len) return htmlError(arena, .not_found, "Not found", "No such part of this document.");
    if (services.throttled) return htmlError(arena, .too_many_requests, "Too many requests", "Too many requests just now; try the translation again shortly.");
    const text = svc.translate(arena, all[n - 1]) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => htmlError(arena, .too_many_requests, "Busy", "The model has done all it may this minute. Try again shortly."),
        error.ModelUnavailable => htmlError(arena, .service_unavailable, "No translation", "The model did not answer (is Ollama running?)."),
    };
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeTranslation(&aw.writer, try std.fmt.allocPrint(arena, "/doc/{s}", .{std.fmt.bytesToHex(id, .lower)}), hit.title orelse "(untitled)", language, text, n, all.len) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// `/doc/ID/cited-by`: the later cases that cite a case, those with words such as "overruled" near the citation first.
fn citedBy(arena: Allocator, searcher: dk.search.Searcher, services: Services, id: dk.document.Id, hit: dk.search.Hit) error{OutOfMemory}!Response {
    const cite = dk.goodlaw.citationOf(hit.title orelse "") orelse return htmlError(arena, .not_found, "Not found", "This document is not a court case.");
    var q: dk.search.Query = .{ .text = try std.fmt.allocPrint(arena, "\"{s}\"", .{cite}), .limit = max_citing };
    try limitQuery(arena, &q, services);
    const page = searcher.search(arena, q) catch |e| return searchFailure(arena, e, false);
    // A much-cited case has more citing cases than are looked at: those that use a warning word are asked for
    // separately, so that the one that overrules it is not lost among them.
    var warned = q;
    warned.text = try std.fmt.allocPrint(arena, "\"{s}\" (overruled OR overrule OR overruling OR abrogated OR superseded OR disapproved)", .{cite});
    const flagged = searcher.search(arena, warned) catch |e| return searchFailure(arena, e, false);
    var candidates: std.ArrayList(dk.search.Hit) = .empty;
    try candidates.appendSlice(arena, flagged.hits);
    for (page.hits) |h| {
        for (flagged.hits) |f| {
            if (std.mem.eql(u8, &f.id, &h.id)) break;
        } else try candidates.append(arena, h);
    }
    const year = hit.title.?[hit.title.?.len - 5 .. hit.title.?.len - 1];
    var cases: std.ArrayList(html.CitingCase) = .empty;
    for (candidates.items) |h| {
        if (std.mem.eql(u8, &h.id, &id) or hitBlocked(services, h)) continue;
        const title = h.title orelse continue;
        // Only cases, and none decided in an earlier year.
        if (dk.goodlaw.citationOf(title) == null) continue;
        const decided = title[title.len - 5 .. title.len - 1];
        if (std.mem.order(u8, decided, year) == .lt) continue;
        const store = services.content orelse break;
        const text = store.get(arena, h.id) catch continue;
        const found = try dk.goodlaw.mentions(arena, text, cite);
        if (found.len == 0) continue;
        try cases.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}", .{std.fmt.bytesToHex(h.id, .lower)}), .title = title, .year = decided, .mentions = found });
    }
    std.mem.sort(html.CitingCase, cases.items, {}, html.CitingCase.before);
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeCitedBy(&aw.writer, try std.fmt.allocPrint(arena, "/doc/{s}", .{std.fmt.bytesToHex(id, .lower)}), hit.title.?, cases.items, page.has_more) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

fn documentPage(arena: Allocator, searcher: dk.search.Searcher, services: Services, path: []const u8, params: query.Params) error{OutOfMemory}!Response {
    var hex = path["/doc/".len..];
    var want_read = false;
    var want_file = false;
    var want_open = false;
    var want_relay = false;
    var want_thumb = false;
    var want_image: ?usize = null;
    var want_pdf = false;
    var want_page: ?u32 = null;
    var want_citing = false;
    var want_translation = false;
    var want_mark = false;
    if (std.mem.endsWith(u8, hex, "/translate")) {
        want_translation = true;
        hex = hex[0 .. hex.len - "/translate".len];
    }
    if (std.mem.endsWith(u8, hex, "/cited-by")) {
        want_citing = true;
        hex = hex[0 .. hex.len - "/cited-by".len];
    } else if (std.mem.endsWith(u8, hex, "/open")) {
        want_open = true;
        hex = hex[0 .. hex.len - "/open".len];
    } else if (std.mem.endsWith(u8, hex, "/mark")) {
        want_mark = true;
        hex = hex[0 .. hex.len - "/mark".len];
    } else if (std.mem.endsWith(u8, hex, "/read")) {
        want_read = true;
        hex = hex[0 .. hex.len - "/read".len];
    } else if (std.mem.endsWith(u8, hex, "/file")) {
        want_file = true;
        hex = hex[0 .. hex.len - "/file".len];
    } else if (std.mem.endsWith(u8, hex, "/thumb")) {
        want_thumb = true;
        hex = hex[0 .. hex.len - "/thumb".len];
    } else if (std.mem.endsWith(u8, hex, "/image")) {
        want_relay = true;
        hex = hex[0 .. hex.len - "/image".len];
    } else if (std.mem.endsWith(u8, hex, "/pdf")) {
        want_pdf = true;
        hex = hex[0 .. hex.len - "/pdf".len];
    } else if (std.mem.indexOf(u8, hex, "/page/")) |at| {
        want_page = std.fmt.parseInt(u32, hex[at + "/page/".len ..], 10) catch return htmlError(arena, .not_found, "Not found", "No such page.");
        want_pdf = true;
        hex = hex[0..at];
    } else if (std.mem.indexOf(u8, hex, "/image/")) |at| {
        want_image = std.fmt.parseInt(usize, hex[at + "/image/".len ..], 10) catch return htmlError(arena, .not_found, "Not found", "No such picture.");
        hex = hex[0..at];
    }
    var id: dk.document.Id = undefined;
    if (hex.len != 2 * @sizeOf(dk.document.Id)) return htmlError(arena, .not_found, "Not found", "No such document.");
    _ = std.fmt.hexToBytes(&id, hex) catch return htmlError(arena, .not_found, "Not found", "No such document.");
    const info = searcher.info(arena, id) catch |e| return searchFailure(arena, e, false);
    const hit = info orelse return htmlError(arena, .not_found, "Not found", "No such document.");
    // A document outside the caller's scope, or of a blocked domain, is as good as absent.
    if (!services.scope.allows(hit.connector) or hitBlocked(services, hit)) return htmlError(arena, .not_found, "Not found", "No such document.");
    if (services.safe and !(searcher.visible(arena, id, true) catch false)) return htmlError(arena, .not_found, "Not found", "No such document.");
    if (want_mark) {
        const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to keep highlights and notes.");
        if (!try hasPdf(arena, services, hit)) return htmlError(arena, .not_found, "Not found", "This document has no PDF here.");
        var aw: std.Io.Writer.Allocating = .init(arena);
        projectspage.writeMarkChoice(&aw.writer, hex, hit.title orelse "A document", std.fmt.parseInt(u32, params.get("page") orelse "0", 10) catch 0, try store.list(arena)) catch return error.OutOfMemory;
        var resp = htmlResponse(arena, .ok, aw.written());
        resp.headers = headersWith(arena, &.{no_store});
        return resp;
    }
    if (want_citing) return citedBy(arena, searcher, services, id, hit);
    if (want_translation) return translation(arena, services, id, hit, params);
    if (want_pdf) return if (services.originals) |orig| documentPdf(arena, orig, hit, want_page) else htmlError(arena, .not_found, "Not found", "PDFs are not served here.");
    if (want_relay) return relayedImage(arena, services, id, hit);
    if (want_thumb) return thumbnail(arena, services, id, hit);
    const can_open = if (services.originals) |o| (if (hit.url) |u| o.serves(hit.connector, u) else false) else false;
    if (want_file) return if (can_open) originalFile(arena, services.originals.?, hit) else htmlError(arena, .not_found, "Not found", "The original file of this document is not available here.");
    if (want_image) |n| return if (can_open) documentImage(arena, services.originals.?, hit, n) else htmlError(arena, .not_found, "Not found", "The pictures of this document are not available here.");
    const is_book = can_open and dk.ebooks.kindOf(hit.url.?) != null;
    if (want_read) return if (is_book) readBook(arena, services.originals.?, hit, hex, params) else htmlError(arena, .not_found, "Not found", "This document cannot be read here.");
    // The document server shows office files read-only; the caller was checked above.
    const doc_format: ?dk.docserver.Format = if (services.docserver != null and can_open) (if (hit.url) |u| dk.docserver.formatOf(u) else null) else null;
    if (want_open) return if (doc_format) |f| openInDocServer(arena, services.docserver.?, hex, hit, f) else htmlError(arena, .not_found, "Not found", "This document cannot be opened in a document server here.");
    // A ZIM article can be read from the file itself.
    var open_links: std.ArrayList(html.OpenLink) = .empty;
    if (dk.goodlaw.citationOf(hit.title orelse "") != null) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/cited-by", .{hex}), .label = "Later cases that cite this" });
    if (services.answers) |svc| if (svc.translate_to) |language| if (services.content != null) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/translate", .{hex}), .label = try std.fmt.allocPrint(arena, "Translate into {s}", .{language}) });
    if (services.originals) |orig| if (hit.url) |u| if (std.mem.endsWith(u8, u, ".md") and try orig.pdfPath(arena, hit.connector, u) != null) {
        try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/pdf", .{hex}), .label = "Open the PDF it was made from" });
    };
    if (try hasPdf(arena, services, hit)) if (try projectStore(arena, services) != null) {
        try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/mark", .{hex}), .label = "Read and mark up" });
    };
    if (can_open) {
        if (is_book) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/read", .{hex}), .label = "Read in the browser" });
        try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/file", .{hex}), .label = "Open the original file" });
        if (doc_format != null) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/open", .{hex}), .label = "Open in the document viewer" });
    } else if (services.zims) |z| if (hit.url) |u| if (zimAddress(u)) |za| if (z.has(za.name)) {
        try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/zim/{s}/{s}", .{ za.name, za.path }), .label = "Read the article" });
    };

    // `?at=N`: shown from a cited place, not from the beginning.
    var at = std.fmt.parseInt(usize, params.get("at") orelse "0", 10) catch 0;
    var text: ?[]const u8 = null;
    var cut = false;
    if (services.content) |store| {
        if (store.get(arena, id)) |whole| {
            if (at >= whole.len) at = 0;
            while (at > 0 and whole[at - 1] != '\n') at -= 1;
            if (at > 0) if (dk.cited.pageAt(whole, at)) |page| if (can_open and std.mem.indexOf(u8, hit.url.?, ".pdf") != null) {
                try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/file#page={d}", .{ hex, page }), .label = try std.fmt.allocPrint(arena, "Open the original at page {d}", .{page}) });
                if (try projectStore(arena, services) != null) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}/mark?page={d}", .{ hex, page }), .label = try std.fmt.allocPrint(arena, "Mark up page {d}", .{page}) });
            };
            if (at > 0) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/doc/{s}", .{hex}), .label = "Show from the beginning" });
            const bytes = whole[at..];
            if (bytes.len > max_view_bytes) {
                // Cut at a character boundary.
                var end: usize = max_view_bytes;
                while (end > 0 and (bytes[end] & 0xC0) == 0x80) end -= 1;
                text = bytes[0..end];
                cut = true;
            } else text = bytes;
        } else |_| {}
    }
    if (try projectStore(arena, services) != null) try open_links.append(arena, .{ .href = try std.fmt.allocPrint(arena, "/projects?doc={s}&at={d}", .{ hex, at }), .label = "Save to a project" });
    // Markdown is shown formatted (safely), with a link to the plain text.
    const is_markdown = if (hit.content_type) |ct| std.mem.startsWith(u8, ct, "text/markdown") else false;
    const plain_view = if (params.get("view")) |v| std.mem.eql(u8, v, "text") else false;
    var rendered: ?[]const u8 = null;
    if (is_markdown and !plain_view and at == 0) if (text) |t| {
        // Pictures that the converter embedded in the file are served from the original (`/doc/ID/image/N`).
        const image_base: ?[]const u8 = if (can_open) try std.fmt.allocPrint(arena, "/doc/{s}/image/", .{hex}) else null;
        rendered = dk.render.markdown(arena, t, image_base) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => null, // too big to format: the plain text is shown
        };
        if (rendered) |r| rendered = try dk.citelink.link(arena, r, .of(hit.title orelse ""));
        // A set's page references, and the place in its volume where this part of it begins.
        if (rendered) |r| if (services.data_dir) |data| if (services.io) |io| if (try dk.pagerefs.load(arena, io, data)) |map| if (map.covers(hit.connector)) {
            rendered = try dk.pagerefs.link(arena, r, map);
            for (map.starts) |start| if (std.mem.eql(u8, start.doc, hex)) if (map.volume(start.volume)) |v| try open_links.append(arena, .{
                .href = try std.fmt.allocPrint(arena, "/doc/{s}/pdf#page={d}", .{ v.doc, start.page }),
                .label = "Open the PDF at this chapter",
            });
        };
    };
    var aw: std.Io.Writer.Allocating = .init(arena);
    const similar = try similarTo(arena, searcher, services, id, 5);
    // A picture: shown itself, with its details under it.
    if (hit.kind) |k| if (std.mem.eql(u8, k, "image")) {
        const is_file = if (hit.url) |u| std.mem.startsWith(u8, u, "file://") else false;
        const src: ?[]const u8 = if (is_file)
            (if (can_open) try std.fmt.allocPrint(arena, "/doc/{s}/file", .{hex}) else null)
        else if (services.relay != null and hit.node == null and (if (hit.url) |u| std.mem.startsWith(u8, u, "http") else false))
            try std.fmt.allocPrint(arena, "/doc/{s}/image", .{hex})
        else
            null;
        html.writeImageDocument(&aw.writer, hit, text, src, similar) catch return error.OutOfMemory;
        return htmlResponse(arena, .ok, aw.written());
    };
    html.writeDocument(&aw.writer, hit, text, cut, open_links.items, rendered, is_markdown, similar) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// Sends the browser to the document server to view `hit`'s file: Collabora by redirect, OnlyOffice by a small page
/// that starts its viewer. The token lets the server fetch just this file for an hour.
fn openInDocServer(arena: Allocator, svc: *const dk.docserver.Service, hex: []const u8, hit: dk.search.Hit, format: dk.docserver.Format) error{OutOfMemory}!Response {
    var id: dk.document.Id = undefined;
    _ = std.fmt.hexToBytes(&id, hex) catch return htmlError(arena, .not_found, "Not found", "No such document.");
    var buf: [dk.docserver.token_len]u8 = undefined;
    const token = try arena.dupe(u8, dk.docserver.makeToken(&svc.secret, id, svc.now() + dk.docserver.token_ttl_seconds, &buf));
    switch (svc.settings.kind) {
        .collabora => {
            const to = try dk.docserver.collaboraUrl(arena, svc.settings, hex, token);
            return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = to }, no_store }) };
        },
        .onlyoffice => {
            const name = baseName(hit.url orelse "");
            const version = try std.fmt.allocPrint(arena, "{d}", .{hit.modified_at orelse 0});
            const cfg = try dk.docserver.onlyofficeConfig(arena, svc.settings, hex, token, name, format, version);
            const page = try dk.docserver.onlyofficePage(arena, svc.settings, cfg, if (hit.title) |t| t else name);
            var r = htmlResponse(arena, .ok, page.html);
            // Its own policy instead of the usual one (two policies would both apply, and the stricter wins).
            const headers = try arena.alloc(Header, 4);
            headers[0] = .{ .name = "content-security-policy", .value = page.csp };
            headers[1] = no_store;
            headers[2] = .{ .name = "referrer-policy", .value = "no-referrer" };
            headers[3] = .{ .name = "x-content-type-options", .value = "nosniff" };
            r.headers = headers;
            return r;
        },
    }
}

fn baseName(url: []const u8) []const u8 {
    const no_query = url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len];
    return no_query[(std.mem.lastIndexOfScalar(u8, no_query, '/') orelse return no_query) + 1 ..];
}

/// What a document server asks of dksearch (WOPI): `/wopi/files/ID` (the file's details) and
/// `/wopi/files/ID/contents` (the file). Only with a token made for that document and still valid; the token is
/// the whole authorization, since the server has no key.
fn wopiPage(arena: Allocator, searcher: dk.search.Searcher, services: Services, path: []const u8, params: query.Params) error{OutOfMemory}!Response {
    const svc = services.docserver orelse return htmlError(arena, .not_found, "Not found", "That page does not exist.");
    var hex = path["/wopi/files/".len..];
    var contents = false;
    if (std.mem.endsWith(u8, hex, "/contents")) {
        contents = true;
        hex = hex[0 .. hex.len - "/contents".len];
    }
    const refused = struct {
        fn at(a: Allocator) error{OutOfMemory}!Response {
            return apiError(a, .unauthorized, "invalid_token", "the access token is missing, expired or for another document");
        }
    }.at;
    const probing = std.mem.eql(u8, hex, dk.docservertest.probe_name);
    var id: dk.document.Id = dk.docservertest.probe_id;
    if (probing) {
        const token = params.get("access_token") orelse return refused(arena);
        const for_id = dk.docserver.checkToken(&svc.secret, token, svc.now()) orelse return refused(arena);
        if (!contents or !std.mem.eql(u8, &for_id, &id)) return refused(arena);
        _ = @constCast(&svc.probed).fetchAdd(1, .monotonic);
        return .{ .status = .ok, .content_type = "text/plain; charset=utf-8", .body = dk.docservertest.probe_text, .headers = headersWith(arena, &.{no_store}) };
    }
    if (hex.len != 2 * @sizeOf(dk.document.Id)) return refused(arena);
    _ = std.fmt.hexToBytes(&id, hex) catch return refused(arena);
    const token = params.get("access_token") orelse return refused(arena);
    const for_id = dk.docserver.checkToken(&svc.secret, token, svc.now()) orelse return refused(arena);
    if (!std.mem.eql(u8, &for_id, &id)) return refused(arena);
    // A file waiting to be converted, not a document of the library.
    if (contents) if (try @constCast(svc).heldCopy(arena, id)) |bytes| return .{ .status = .ok, .content_type = "application/octet-stream", .body = bytes, .headers = headersWith(arena, &.{no_store}) };
    const hit = (searcher.info(arena, id) catch |e| return searchFailure(arena, e, true)) orelse return apiError(arena, .not_found, "not_found", "no such document");
    const origin = services.originals orelse return apiError(arena, .not_found, "not_found", "the original file is not available");
    const url = hit.url orelse return apiError(arena, .not_found, "not_found", "the original file is not available");
    if (!origin.serves(hit.connector, url) or dk.docserver.formatOf(url) == null) return apiError(arena, .not_found, "not_found", "the original file is not available");
    const served = origin.read(arena, hit.connector, url) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotServed, error.NotFound, error.Forbidden => apiError(arena, .not_found, "not_found", "the original file is not available"),
        error.TooLarge => apiError(arena, .payload_too_large, "too_large", "the file is too large"),
        error.Io => apiError(arena, .internal_server_error, "internal_error", "the file could not be read"),
    };
    if (contents) {
        return .{ .status = .ok, .content_type = "application/octet-stream", .body = served.bytes, .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, .{ .name = "cache-control", .value = "private, no-store" }, .{ .name = "x-wopi-itemversion", .value = try std.fmt.allocPrint(arena, "{d}", .{hit.modified_at orelse 0}) } }) };
    }
    const info: dk.docserver.CheckFileInfo = .{ .BaseFileName = served.filename, .Size = served.bytes.len, .Version = try std.fmt.allocPrint(arena, "{d}", .{hit.modified_at orelse 0}) };
    var r = try jsonResponse(arena, .ok, info);
    r.headers = headersWith(arena, &.{no_store});
    return r;
}

fn hasPdf(arena: Allocator, services: Services, hit: dk.search.Hit) error{OutOfMemory}!bool {
    const o = services.originals orelse return false;
    return try o.pdfPath(arena, hit.connector, hit.url orelse return false) != null;
}

/// The PDF of a library document a project reads, if it is still there and this caller may see it.
fn libraryPdf(arena: Allocator, searcher: dk.search.Searcher, services: Services, doc: []const u8) error{OutOfMemory}!?[]const u8 {
    const o = services.originals orelse return null;
    const hit = visibleDocument(arena, searcher, services, doc) orelse return null;
    return o.pdfPath(arena, hit.connector, hit.url orelse return null);
}

/// The original file of a document, for the browser to show or download.
/// Whether `/doc/ID/thumb` has something to show for this result: a picture, or the cover of a book.
fn hasThumbnail(arena: Allocator, services: Services, h: dk.search.Hit) error{OutOfMemory}!bool {
    if (services.thumbs == null or h.node != null) return false;
    const o = services.originals orelse return false;
    const url = h.url orelse return false;
    if (!o.serves(h.connector, url)) return false;
    if (h.kind) |k| if (std.mem.eql(u8, k, "image")) return true;
    if (dk.ebooks.kindOf(url) != null) return true;
    return try o.pdfPath(arena, h.connector, url) != null;
}

/// The cover of a book as a small JPEG: an e-book's own cover picture, or the first page of a document's PDF.
var covers_busy: std.atomic.Value(u32) = .init(0);

fn coverThumbnail(arena: Allocator, services: Services, cache: *dk.thumbcache.Cache, id: dk.document.Id, hit: dk.search.Hit) error{OutOfMemory}!Response {
    const gone = try htmlError(arena, .not_found, "Not found", "No cover here.");
    const o = services.originals orelse return gone;
    const url = hit.url orelse return gone;
    if (!o.serves(hit.connector, url)) return gone;
    const changed = try o.changedAt(arena, hit.connector, url);
    if (cache.getSince(arena, id, changed)) |bytes| return if (bytes.len == 0) gone else thumbnailResponse(arena, bytes);
    // Opening a book takes memory and time, so only a few covers are made at once; the rest wait their turn.
    var turns: u32 = 0;
    while (covers_busy.fetchAdd(1, .acquire) >= dk.thumbcache.max_concurrent) : (turns += 1) {
        _ = covers_busy.fetchSub(1, .release);
        if (turns >= 80) return .{ .status = .service_unavailable, .content_type = "text/plain; charset=utf-8", .body = "busy", .headers = headersWith(arena, &.{no_store}) };
        std.Io.sleep(cache.io, .fromMilliseconds(100), .awake) catch return gone;
    }
    defer _ = covers_busy.fetchSub(1, .release);
    if (cache.getSince(arena, id, changed)) |bytes| return if (bytes.len == 0) gone else thumbnailResponse(arena, bytes);
    const original: []const u8 = if (dk.ebooks.kindOf(url) != null) blk: {
        const served = o.read(arena, hit.connector, url) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else gone;
        var book = dk.ebooks.lib.Publication.open(arena, served.bytes, .{}, null) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else gone;
        defer book.deinit();
        if (book.cover) |n| if (try reader.picture(arena, &book, n)) |cover| break :blk try arena.dupe(u8, cover.bytes);
        // Many scanned books name no cover: the first picture inside stands for it.
        var r: u32 = 0;
        while (r < @min(book.resources.len, 200)) : (r += 1) {
            if (try reader.picture(arena, &book, r)) |first| break :blk try arena.dupe(u8, first.bytes);
        }
        cache.put(arena, id, "");
        return gone;
    } else blk: {
        const path = try o.pdfPath(arena, hit.connector, url) orelse return gone;
        break :blk o.pdfPage(arena, path, 1) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else gone;
    };
    const small = cache.make(arena, original) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else gone;
    cache.put(arena, id, small);
    return thumbnailResponse(arena, small);
}

/// `/doc/ID/thumb`: a small JPEG of the picture, from the cache when it is there, else made now from the original (a
/// file this server may serve, or a web picture fetched through the relay) and kept. Anything that cannot be shrunk (a
/// picture format that is not read here, too large, too many at once) sends the browser to the original instead, so a
/// picture is never missing from the gallery. The thumbnail is cached by the browser too.
fn thumbnail(arena: Allocator, services: Services, id: dk.document.Id, hit: dk.search.Hit) error{OutOfMemory}!Response {
    const cache = services.thumbs orelse return htmlError(arena, .not_found, "Not found", "Thumbnails are not turned on here.");
    if (!(if (hit.kind) |k| std.mem.eql(u8, k, "image") else false)) return coverThumbnail(arena, services, cache, id, hit);
    const hex = std.fmt.bytesToHex(id, .lower);
    const is_file = if (hit.url) |u| std.mem.startsWith(u8, u, "file://") else false;
    const original_route = try std.fmt.allocPrint(arena, "/doc/{s}/{s}", .{ &hex, if (is_file) "file" else "image" });
    const changed: ?i96 = if (is_file and services.originals != null) try services.originals.?.changedAt(arena, hit.connector, hit.url.?) else null;
    if (cache.getSince(arena, id, changed)) |bytes| return thumbnailResponse(arena, bytes);
    // The original.
    const original: []const u8 = blk: {
        if (is_file) {
            const o = services.originals orelse return htmlError(arena, .not_found, "Not found", "No picture here.");
            if (!o.serves(hit.connector, hit.url.?)) return htmlError(arena, .not_found, "Not found", "No picture here.");
            const served = o.read(arena, hit.connector, hit.url.?) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => htmlError(arena, .not_found, "Not found", "The picture is not available."),
            };
            break :blk served.bytes;
        }
        const relay = services.relay orelse return htmlError(arena, .not_found, "Not found", "No picture here.");
        const store = services.content orelse return htmlError(arena, .not_found, "Not found", "No picture here.");
        const page_url = hit.url orelse return htmlError(arena, .not_found, "Not found", "No picture here.");
        if (!std.mem.startsWith(u8, page_url, "http")) return htmlError(arena, .not_found, "Not found", "No picture here.");
        const text = store.get(arena, id) catch return htmlError(arena, .not_found, "Not found", "No picture here.");
        const prefix = "Image: ";
        if (!std.mem.startsWith(u8, text, prefix)) return htmlError(arena, .not_found, "Not found", "No picture here.");
        const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
        const img = relay.fetchImage(arena, std.mem.trim(u8, text[prefix.len..line_end], " \r")) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return htmlError(arena, .not_found, "Not found", "The picture could not be fetched."),
        };
        break :blk img.bytes;
    };
    const small = cache.make(arena, original) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // Not shrinkable here (or too busy): let the browser take the original.
        error.NotAPicture, error.TooLarge, error.Unsupported, error.Busy => return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = original_route }, no_store }) },
    };
    cache.put(arena, id, small);
    return thumbnailResponse(arena, small);
}

fn thumbnailResponse(arena: Allocator, bytes: []const u8) error{OutOfMemory}!Response {
    const headers = try arena.alloc(Header, 4);
    headers[0] = .{ .name = "x-content-type-options", .value = "nosniff" };
    headers[1] = .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" };
    headers[2] = .{ .name = "cross-origin-resource-policy", .value = "same-origin" };
    headers[3] = .{ .name = "cache-control", .value = "private, max-age=86400" };
    return .{ .status = .ok, .content_type = "image/jpeg", .body = bytes, .headers = headers };
}

/// `/doc/ID/image`: the picture of a web picture record, fetched now from where it is and passed on, nothing kept. Only
/// for documents of kind image that the crawler recorded (the address comes from the stored text, never from the request).
fn relayedImage(arena: Allocator, services: Services, id: dk.document.Id, hit: dk.search.Hit) error{OutOfMemory}!Response {
    const gone = try htmlError(arena, .not_found, "Not found", "No picture here.");
    const relay = services.relay orelse return gone;
    const store = services.content orelse return gone;
    if (!(if (hit.kind) |k| std.mem.eql(u8, k, "image") else false)) return gone;
    const page_url = hit.url orelse return gone;
    if (!std.mem.startsWith(u8, page_url, "http")) return gone;
    const text = store.get(arena, id) catch return gone;
    const prefix = "Image: ";
    if (!std.mem.startsWith(u8, text, prefix)) return gone;
    const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const address = std.mem.trim(u8, text[prefix.len..line_end], " \r");
    const img = relay.fetchImage(arena, address) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => {
            var r = try htmlError(arena, .service_unavailable, "Busy", "Too many pictures are being fetched; try again in a moment.");
            r.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "2" }, no_store });
            return r;
        },
        else => return gone,
    };
    const headers = try arena.alloc(Header, 5);
    headers[0] = .{ .name = "x-content-type-options", .value = "nosniff" };
    headers[1] = .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" };
    headers[2] = .{ .name = "cross-origin-resource-policy", .value = "same-origin" };
    headers[3] = .{ .name = "referrer-policy", .value = "no-referrer" };
    // The browser may keep it for a while (this server keeps nothing).
    headers[4] = .{ .name = "cache-control", .value = "private, max-age=3600" };
    return .{ .status = .ok, .content_type = img.content_type, .body = img.bytes, .headers = headers };
}

/// A part of an e-book as a page (`?s=`), or one of its pictures (`?r=`).
fn readBook(arena: Allocator, svc: *const dk.originals.Service, hit: dk.search.Hit, hex: []const u8, params: query.Params) error{OutOfMemory}!Response {
    const got = svc.read(arena, hit.connector, hit.url.?) catch |e| return originalError(arena, e);
    var book = dk.ebooks.lib.Publication.open(arena, got.bytes, .{}, null) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => htmlError(arena, .not_found, "Not found", "This book cannot be read: it may be damaged or locked."),
    };
    defer book.deinit();
    if (params.get("r")) |text| {
        const r = std.fmt.parseInt(u32, text, 10) catch return htmlError(arena, .not_found, "Not found", "No such picture.");
        const picture = try reader.picture(arena, &book, r) orelse return htmlError(arena, .not_found, "Not found", "No such picture.");
        const headers = headersWith(arena, &.{.{ .name = "cache-control", .value = "private, max-age=600" }});
        return .{ .status = .ok, .content_type = picture.content_type, .body = picture.bytes, .headers = headers };
    }
    const section = std.fmt.parseInt(u32, params.get("s") orelse "0", 10) catch return htmlError(arena, .not_found, "Not found", "No such part.");
    var aw: std.Io.Writer.Allocating = .init(arena);
    const doc_href = try std.fmt.allocPrint(arena, "/doc/{s}", .{hex});
    const found = reader.writePage(arena, &aw.writer, &book, doc_href, hit.title orelse "Book", section) catch return error.OutOfMemory;
    return if (found) htmlResponse(arena, .ok, aw.written()) else htmlError(arena, .not_found, "Not found", "No such part.");
}

fn originalFile(arena: Allocator, svc: *const dk.originals.Service, hit: dk.search.Hit) error{OutOfMemory}!Response {
    const url = hit.url.?;
    var content_type: []const u8 = undefined;
    var inline_view: bool = undefined;
    var filename: []const u8 = undefined;
    var body: []const u8 = "";
    var file: ?FileBody = null;
    // A picture inside a book is cut out of it; a whole file is sent from the disk.
    if (std.mem.indexOf(u8, url, dk.originals.picture_mark) != null) {
        const got = svc.read(arena, hit.connector, url) catch |e| return originalError(arena, e);
        content_type = got.content_type;
        inline_view = got.inline_view;
        filename = got.filename;
        body = got.bytes;
    } else {
        const got = svc.stream(arena, hit.connector, url) catch |e| return originalError(arena, e);
        content_type = got.content_type;
        inline_view = got.inline_view;
        filename = got.filename;
        file = .{ .io = svc.io, .file = got.file, .size = got.size };
    }
    // No script policy beyond "nothing may frame this": the browser's own PDF viewer needs room, and
    // what is served inline (PDF, images, plain text) cannot run script on this origin.
    const headers = try arena.alloc(Header, 6);
    headers[0] = .{ .name = "x-content-type-options", .value = "nosniff" };
    headers[1] = .{ .name = "referrer-policy", .value = "no-referrer" };
    headers[2] = .{ .name = "content-security-policy", .value = "frame-ancestors 'none'" };
    headers[3] = .{ .name = "cross-origin-resource-policy", .value = "same-origin" };
    headers[4] = .{ .name = "content-disposition", .value = try dk.originals.dispositionFor(arena, inline_view, filename) };
    // A picture in a gallery is asked for again whenever the page is shown: let the browser keep it for a while.
    headers[5] = .{ .name = "cache-control", .value = if (std.mem.startsWith(u8, content_type, "image/")) "private, max-age=600" else "no-store" };
    return .{ .status = .ok, .content_type = content_type, .body = body, .file = file, .headers = headers };
}

fn originalError(arena: Allocator, e: dk.originals.Error) error{OutOfMemory}!Response {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotServed, error.NotFound, error.Forbidden => htmlError(arena, .not_found, "Not found", "The original file is not available (it may have been moved or removed)."),
        error.TooLarge => htmlError(arena, .payload_too_large, "Too large", "That file is too large to be served here."),
        error.Io => htmlError(arena, .internal_server_error, "Error", "The file could not be read."),
    };
}

/// One picture embedded in a Markdown original (`![](data:image/png;base64,...)`), numbered in order of appearance.
fn documentImage(arena: Allocator, svc: *const dk.originals.Service, hit: dk.search.Hit, n: usize) error{OutOfMemory}!Response {
    const found = svc.picture(arena, hit.connector, hit.url.?, n) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotServed, error.NotFound, error.Forbidden => htmlError(arena, .not_found, "Not found", "The original file is not available (it may have been moved or removed)."),
        error.TooLarge => htmlError(arena, .payload_too_large, "Too large", "That file is too large to be served here."),
        error.Io => htmlError(arena, .internal_server_error, "Error", "The file could not be read."),
    };
    const img = found orelse return htmlError(arena, .not_found, "Not found", "No such picture in this document.");
    const headers = try arena.alloc(Header, 4);
    headers[0] = .{ .name = "x-content-type-options", .value = "nosniff" };
    headers[1] = .{ .name = "content-security-policy", .value = "default-src 'none'; sandbox" };
    headers[2] = .{ .name = "cross-origin-resource-policy", .value = "same-origin" };
    headers[3] = .{ .name = "cache-control", .value = "private, max-age=600" };
    return .{ .status = .ok, .content_type = img.mime, .body = img.bytes, .headers = headers };
}

// ------------------------------------------------------------ HTML pages

/// Turns the ticked sources (`source`, repeatable) and the single `connector` into source conditions on `q`: each is
/// a source name or `kind:NAME` for every source of a kind, and they are alternatives. Returns what was picked.
fn applySources(arena: Allocator, q: *dk.search.Query, sources: []const html.SourceChoice, colls: []const dk.config.Collection, params: query.Params, default: ?[]const u8) error{OutOfMemory}!union(enum) { ok: []const []const u8, bad: ParamError } {
    var picked: std.ArrayList([]const u8) = .empty;
    for (try params.all(arena, "source")) |v| {
        if (!validFilter(v)) return .{ .bad = .{ .name = "source", .message = "invalid value" } };
        if (picked.items.len >= 64) return .{ .bad = .{ .name = "source", .message = "at most 64 sources" } };
        try picked.append(arena, v);
    }
    // Nothing picked: the server's default collection, when it has one.
    if (picked.items.len == 0 and q.connector == null) if (default) |name| try picked.append(arena, try std.fmt.allocPrint(arena, "collection:{s}", .{name}));
    // The single `connector` is an exact match unless it names a kind or is combined with ticked sources.
    const connector_is_kind = if (q.connector) |c| std.mem.startsWith(u8, c, "kind:") else false;
    const fold = picked.items.len > 0 or connector_is_kind;
    if (q.connector) |c| try picked.append(arena, c);
    if (fold) {
        var list: std.ArrayList(dk.search.Filter) = .empty;
        for (picked.items) |c| {
            if (std.mem.startsWith(u8, c, "kind:")) {
                for (sources) |src| if (std.mem.eql(u8, src.kind, c["kind:".len..])) try list.append(arena, .{ .field = .source, .text = src.name });
            } else if (std.mem.startsWith(u8, c, "collection:")) {
                for (colls) |col| if (std.mem.eql(u8, col.name, c["collection:".len..])) {
                    for (col.sources) |m| try list.append(arena, .{ .field = .source, .text = m });
                };
            } else try list.append(arena, .{ .field = .source, .text = c });
        }
        // Only kinds or collections with no sources: match nothing rather than everything.
        if (list.items.len == 0) try list.append(arena, .{ .field = .source, .text = "(no source of that kind)" });
        q.filters = list.items;
        q.connector = null;
    }
    return .{ .ok = picked.items };
}

// ------------------------------------------------------------ retrieval API

const max_retrieve_text_bytes = 8 * 1024 * 1024; // of one document read for chunking
const max_retrieve_total_bytes = 64 * 1024 * 1024; // of all candidates together
const max_chunk_candidates = 60; // passages taken from the chunk index

const RetrievedChunk = struct {
    doc_id: []const u8,
    view_url: []const u8,
    source: []const u8,
    /// What kind of writing the document is, if its source says (material.zig).
    material: ?[]const u8 = null,
    title: ?[]const u8,
    url: ?[]const u8,
    /// Headings above the chunk, outermost first.
    heading: []const []const u8,
    /// Position among the document's chunks, and how many there are.
    index: u32,
    of: u32,
    /// Byte span in the document's stored text.
    start: usize,
    end: usize,
    /// Page: from the text's own page breaks (`page_source` "text"), or, for text without them, placed by matching
    /// against the PDF of the same work (`page_source` "pdf"); null when neither is possible.
    page: ?u32,
    page_source: ?[]const u8,
    /// Entry names in the passage (bold terms that open paragraphs, as in encyclopedias converted to Markdown).
    entries: []const []const u8,
    score: f64,
    text: []const u8,
    before: []const []const u8,
    after: []const []const u8,
    /// Pictures that sit in this passage of the original file: `n` and, when the original can be served, the address.
    images: []const RetrievedImage,
    /// The peer node the passage came from; null for this node. Its `view_url` is then an address on that peer.
    node: ?[]const u8 = null,
    /// Other nodes that returned the same passage.
    also_on: []const []const u8 = &.{},
    /// The document's identity that does not depend on the node (see `ApiHit.ident`).
    ident: ?[]const u8 = null,
};

/// With `peers=1`: asks the peers for their best passages and merges them with `local` by reciprocal-rank fusion
/// (BM25 scores of different indexes are not comparable). The same passage of the same page on several nodes counts
/// once. Pictures of a peer's passages are not carried over (their addresses need that peer's key). Null when not
/// asked for or not allowed (see `federate`).
fn federateRetrieval(arena: Allocator, services: Services, params: query.Params, text: []const u8, k: u32, context: u32, local: []const RetrievedChunk) error{OutOfMemory}!?struct { chunks: []const RetrievedChunk, notes: []const PeerNote } {
    if (!wantsPeers(params) or services.throttled) return null;
    const svc = services.peers orelse return null;
    if (svc.enabledCount() == 0 or services.scope.sources != null) return null;
    var extra: std.Io.Writer.Allocating = .init(arena);
    extra.writer.print("&k={d}&context={d}", .{ k, context }) catch return error.OutOfMemory;
    for ([_][]const u8{ "chunk_chars", "overlap" }) |name| if (params.get(name)) |v| if (v.len > 0 and v.len < 8 and std.mem.indexOfNone(u8, v, "0123456789") == null) extra.writer.print("&{s}={s}", .{ name, v }) catch return error.OutOfMemory;
    const replies = try svc.ask(arena, .retrieve, text, extra.written());
    const notes = try arena.alloc(PeerNote, replies.len);
    for (replies, notes) |r, *n| n.* = .{ .peer = r.peer, .status = @tagName(r.status), .ms = r.ms, .results = @intCast(r.chunks.len), .http_status = if (r.http_status != 0) r.http_status else null, .cached = r.cached };

    const Entry = struct { chunk: RetrievedChunk, score: f64, order: usize, also: std.ArrayList([]const u8) = .empty };
    var entries: std.ArrayList(Entry) = .empty;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    for (local, 0..) |c, rank| {
        const key = try retrievalKey(arena, c.ident, c.url, c.start, null, c.doc_id, c.index);
        try seen.put(arena, key, entries.items.len);
        try entries.append(arena, .{ .chunk = c, .score = 1.0 / (dk.peers.rrf_k + @as(f64, @floatFromInt(rank + 1))), .order = entries.items.len });
    }
    for (replies) |r| {
        if (r.status != .ok) continue;
        for (r.chunks, 0..) |c, rank| {
            if (if (services.lists) |l| l.hidesUrl(c.url, services.safe) else false) continue;
            const contribution = 1.0 / (dk.peers.rrf_k + @as(f64, @floatFromInt(rank + 1)));
            const key = try retrievalKey(arena, c.ident, c.url, c.start, c.node, c.doc_id, c.index);
            if (seen.get(key)) |at| {
                entries.items[at].score += contribution;
                var have = false;
                if (entries.items[at].chunk.node) |n0| if (std.mem.eql(u8, n0, c.node)) {
                    have = true;
                };
                for (entries.items[at].also.items) |x| if (std.mem.eql(u8, x, c.node)) {
                    have = true;
                };
                if (!have) try entries.items[at].also.append(arena, c.node);
                continue;
            }
            try seen.put(arena, key, entries.items.len);
            try entries.append(arena, .{ .chunk = .{
                .doc_id = c.doc_id,
                .view_url = c.view_url,
                .source = c.source,
                .material = c.material,
                .title = c.title,
                .url = c.url,
                .heading = c.heading,
                .index = c.index,
                .of = c.of,
                .start = c.start,
                .end = c.end,
                .page = c.page,
                .page_source = c.page_source,
                .entries = c.entries,
                .score = c.score,
                .text = c.text,
                .before = c.before,
                .after = c.after,
                .images = &.{},
                .node = c.node,
                .ident = c.ident,
            }, .score = contribution, .order = entries.items.len });
        }
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            if (x.score != y.score) return x.score > y.score;
            return x.order < y.order;
        }
    }.less);
    const n = @min(k, entries.items.len);
    const out = try arena.alloc(RetrievedChunk, n);
    for (entries.items[0..n], out) |e, *o| {
        o.* = e.chunk;
        o.score = e.score;
        o.also_on = e.also.items;
    }
    return .{ .chunks = out, .notes = notes };
}

/// What makes two passages the same across nodes: the same web page and start in it; passages of documents without a
/// shared address (files) are only the same as themselves.
fn retrievalKey(arena: Allocator, ident: ?[]const u8, url: ?[]const u8, start: usize, node: ?[]const u8, doc_id: []const u8, index: u32) error{OutOfMemory}![]const u8 {
    if (ident) |i| return std.fmt.allocPrint(arena, "i:{s}#{d}", .{ i, start });
    if (try dk.peers.identity(arena, url)) |ident_url| return std.fmt.allocPrint(arena, "{s}#{d}", .{ ident_url, start });
    return std.fmt.allocPrint(arena, "{s}/{s}#{d}", .{ node orelse "", doc_id, index });
}

const RetrievedImage = struct { n: u32, url: ?[]const u8 };

/// `GET /api/v1/retrieve`: the best passages for a question, for a RAG client. The candidate documents are found
/// the way a search finds them (so every filter and source choice works), their stored text is split into
/// chunks and the chunks are ranked on the query's words. No model is involved.
/// How much of the best passage's score a passage of a source drawn from first needs, to go ahead of it.
const draw_first_share = 0.5;

/// Whether a document's tags call it an editor's matter.
fn isEditors(tags: []const []const u8) bool {
    for (tags) |t| if (std.mem.eql(u8, t, "role-secondary")) return true;
    return false;
}

/// The sources ticked as preferred.
fn preferredSources(arena: Allocator, services: Services) error{OutOfMemory}![]const []const u8 {
    const store = services.sources orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (store.snapshot()) |src| if (src.enabled and src.preferred) try out.append(arena, try arena.dupe(u8, src.name));
    return out.items;
}

/// Where a passage of `source` came from, for its badge: the owner's own files, a ZIM file, the web, or elsewhere.
fn originOf(services: Services, source: []const u8) []const u8 {
    const store = services.sources orelse return "other";
    for (store.snapshot()) |src| if (std.mem.eql(u8, src.name, source)) {
        if (std.mem.eql(u8, src.kind, "files")) return "mine";
        if (std.mem.eql(u8, src.kind, "zim")) return "zim";
        if (std.mem.eql(u8, src.kind, "crawl")) return "web";
        return "other";
    };
    return "other";
}

fn apiRetrieve(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const store = services.content orelse return apiError(arena, .service_unavailable, "no_content", "document texts are not available (nothing has been imported yet)");
    const parsed = switch (try parseQuery(arena, params, false)) {
        .ok => |p| p,
        .bad => |b| return apiError(arena, .bad_request, "invalid_parameter", try std.fmt.allocPrint(arena, "{s}: {s}", .{ b.name, b.message })),
    };
    var q = parsed.q;
    q.boosts = try sourceBoosts(arena, services);
    try limitQuery(arena, &q, services);
    switch (try applySources(arena, &q, try sourceChoices(arena, services), services.collections, params, null)) {
        .ok => {},
        .bad => |b| return apiError(arena, .bad_request, "invalid_parameter", try std.fmt.allocPrint(arena, "{s}: {s}", .{ b.name, b.message })),
    }
    const bounded = struct {
        fn get(ps: query.Params, name: []const u8, default: u32, min: u32, max: u32) error{Bad}!u32 {
            const v = ps.get(name) orelse return default;
            if (v.len == 0) return default;
            const n = std.fmt.parseInt(u32, v, 10) catch return error.Bad;
            if (n < min or n > max) return error.Bad;
            return n;
        }
    };
    const k = bounded.get(params, "k", 8, 1, 50) catch return apiError(arena, .bad_request, "invalid_parameter", "k: must be 1 to 50");
    const candidates = bounded.get(params, "candidates", 30, 1, 100) catch return apiError(arena, .bad_request, "invalid_parameter", "candidates: must be 1 to 100");
    const context = bounded.get(params, "context", 0, 0, 3) catch return apiError(arena, .bad_request, "invalid_parameter", "context: must be 0 to 3");
    const chunk_chars = bounded.get(params, "chunk_chars", 1200, dk.retrieve.min_chunk_chars, dk.retrieve.max_chunk_chars) catch return apiError(arena, .bad_request, "invalid_parameter", "chunk_chars: must be 200 to 8000");
    const overlap = bounded.get(params, "overlap", 150, 0, 2000) catch return apiError(arena, .bad_request, "invalid_parameter", "overlap: must be 0 to 2000");
    // `about`: what passages are ranked for, when that is not the words the documents are found by.
    const about = params.get("about");
    const all_terms = try dk.retrieve.queryTerms(arena, about orelse q.text);
    if (all_terms.len == 0) return apiError(arena, .bad_request, "empty_query", "retrieval needs at least one word to look for");
    // Words like "what" and "the" say nothing about which passage answers; leave them out unless that is everything.
    var meaningful: std.ArrayList([]const u8) = .empty;
    for (all_terms) |w| if (!dk.retrieve.isQuestionStopWord(w)) try meaningful.append(arena, w);
    const terms = if (meaningful.items.len > 0) meaningful.items else all_terms;
    const dedupe = if (params.get("dedupe")) |v| !(std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false")) else true;
    // The candidates: a plain-words question matches documents with any of its meaningful words.
    q.text = try dk.retrieve.candidateQuery(arena, q.text);
    if (params.get("court")) |court| {
        const more = try arena.alloc([]const u8, q.filter_strings.len + 1);
        @memcpy(more[0..q.filter_strings.len], q.filter_strings);
        more[q.filter_strings.len] = try std.fmt.allocPrint(arena, "tag:{s}", .{court});
        q.filter_strings = more;
    }

    if (params.get("tag")) |tag| if (tag.len > 0) {
        const more = try arena.alloc([]const u8, q.filter_strings.len + 1);
        @memcpy(more[0..q.filter_strings.len], q.filter_strings);
        more[q.filter_strings.len] = try std.fmt.allocPrint(arena, "tag:\"{s}\"", .{tag});
        q.filter_strings = more;
    };

    q.limit = candidates;
    q.offset = 0;
    q.sort = .relevance;
    // A page named for one of the words may rank too low on a question's other, commoner words ("tie" a bowline) to
    // be among the candidates at all, so the best few by title are added for each word.
    var by_name: std.ArrayList(dk.search.Hit) = .empty;
    var named: usize = 0;
    // Not for a question that says what it wants (a citation, or words ranked apart from the ones searched): pages
    // that merely have a common word in their title would get into an answer promised from the cited text.
    const by_title_wanted = about == null and std.mem.indexOf(u8, params.get("q") orelse "", "title:") == null;
    if (by_title_wanted and meaningful.items.len > 1) for (meaningful.items) |term| {
        if (named >= 4) break;
        if (term.len < 4) continue;
        var by_title = q;
        by_title.text = try std.fmt.allocPrint(arena, "title:{s}", .{term});
        by_title.limit = 5;
        const found = searcher.search(arena, by_title) catch continue;
        named += 1;
        try by_name.appendSlice(arena, found.hits);
    };
    const page = searcher.search(arena, q) catch |e| return searchFailure(arena, e, true);

    // Passages of very large documents (books) come from the chunk index, so a document whose relevant section is a
    // small part of it is found anyway; a document found only that way is added to the candidates.
    // One that runs out of time is said, so that it does not look like a question nothing matches.
    var passages_timed_out = false;
    var chunk_list: std.ArrayList(dk.search.ChunkHit) = .empty;
    if (searcher.searchChunks(arena, q, max_chunk_candidates)) |found| {
        try chunk_list.appendSlice(arena, found);
    } else |e| passages_timed_out = e == error.Timeout;
    // The sources drawn from first are also searched by themselves, so the rest cannot push them out of the
    // candidates. The sources picked and the caller's scope still apply.
    var first_hits: std.ArrayList(dk.search.Hit) = .empty;
    const preferred = try preferredSources(arena, services);
    for (preferred) |name| {
        // Filters on one field are alternatives, so adding the name to a choice that leaves it out would bring it back.
        var restricted = false;
        var picked = false;
        var others: std.ArrayList(dk.search.Filter) = .empty;
        for (q.filters) |f| {
            if (f.field == .source and !f.negate) {
                restricted = true;
                if (std.mem.eql(u8, f.text, name)) picked = true;
            } else try others.append(arena, f);
        }
        if (restricted and !picked) continue;
        const filters = try arena.alloc([]const u8, q.filter_strings.len + 1);
        @memcpy(filters[0..q.filter_strings.len], q.filter_strings);
        filters[q.filter_strings.len] = try std.fmt.allocPrint(arena, "source:{s}", .{name});
        var alone = q;
        alone.filter_strings = filters;
        alone.filters = others.items;
        alone.limit = 10;
        if (searcher.search(arena, alone)) |found| try first_hits.appendSlice(arena, found.hits) else |_| {}
        if (searcher.searchChunks(arena, alone, 10)) |found| try chunk_list.appendSlice(arena, found) else |_| {}
    }
    const chunk_hits: []const dk.search.ChunkHit = chunk_list.items;
    var combined: std.ArrayList(dk.search.Hit) = .empty;
    try combined.appendSlice(arena, page.hits);
    var extra: u32 = 0;
    for (chunk_hits) |ch| {
        var known = false;
        for (combined.items) |h| if (std.mem.eql(u8, &h.id, &ch.id)) {
            known = true;
            break;
        };
        if (known or (extra >= 20 and first_hits.items.len == 0)) continue;
        const info = searcher.info(arena, ch.id) catch null;
        if (info) |h| {
            try combined.append(arena, h);
            extra += 1;
        }
    }

    try by_name.appendSlice(arena, first_hits.items);
    for (by_name.items) |h| {
        const known = for (combined.items) |have| {
            if (std.mem.eql(u8, &have.id, &h.id)) break true;
        } else false;
        if (!known) try combined.append(arena, h);
    }

    // The same work in several formats (book.md, book.pdf, book.epub in one folder) is one candidate: the
    // format that keeps the most structure wins.
    var kept: std.ArrayList(dk.search.Hit) = .empty;
    var duplicates: u32 = 0;
    // The PDF copy of a work whose other copy was kept: its page breaks give the kept copy page numbers.
    var twins: std.ArrayList(dk.search.Hit) = .empty;
    for (combined.items) |h| {
        // A forum's index of questions answers nothing, and a wiki page's copy in another language only takes the
        // place of the English one.
        if (h.title) |name| if (dk.answer.isListPage(name) or dk.retrieve.isTranslation(name)) continue;
        if (dedupe) if (h.url) |u| {
            const stem = dk.retrieve.stemOf(u);
            var merged = false;
            for (kept.items) |*have| {
                const ku = have.url orelse continue;
                if (std.mem.eql(u8, have.connector, h.connector) and std.mem.eql(u8, dk.retrieve.stemOf(ku), stem)) {
                    const loser = if (dk.retrieve.formatRank(u) < dk.retrieve.formatRank(ku)) have.* else h;
                    if (dk.retrieve.formatRank(u) < dk.retrieve.formatRank(ku)) have.* = h;
                    if (std.ascii.endsWithIgnoreCase(loser.url orelse "", ".pdf")) try twins.append(arena, loser);
                    merged = true;
                    duplicates += 1;
                    break;
                }
            }
            if (merged) continue;
        };
        try kept.append(arena, h);
    }

    // Chunk the candidates' stored texts (cached between requests; entries are held until the response is made).
    var held: std.ArrayList(*dk.retrievecache.Entry) = .empty;
    defer if (services.retrieve_cache) |c| for (held.items) |e| c.release(e);
    const Doc = struct { hit: dk.search.Hit, chunks: []const dk.retrieve.Chunk, from_index: bool };
    var docs: std.ArrayList(Doc) = .empty;
    var all_text: std.ArrayList([]const u8) = .empty;
    var all_head: std.ArrayList([]const u8) = .empty;
    var owner: std.ArrayList(struct { doc: u32, chunk: u32 }) = .empty;
    var total: usize = 0;
    var skipped: u32 = 0;
    for (kept.items) |h| {
        if (total >= max_retrieve_total_bytes) {
            skipped += 1;
            continue;
        }
        // A document with passages in the chunk index is chunked as the index was (so the numbers agree) and only
        // those passages compete; any other is chunked as asked and all its passages compete.
        var wanted: std.ArrayList(u32) = .empty;
        for (chunk_hits) |ch| if (std.mem.eql(u8, &ch.id, &h.id)) try wanted.append(arena, ch.index);
        const from_index = wanted.items.len > 0;
        const opts: dk.retrieve.Options = if (from_index) dk.retrieve.index_chunk_options else .{ .chunk_chars = chunk_chars, .overlap = overlap };
        const got = (try cachedChunks(arena, services.retrieve_cache, store, h.id, opts, &held)) orelse {
            skipped += 1; // no stored text (the source does not keep it, or it is gone)
            continue;
        };
        total += got.text_bytes;
        const cs = got.chunks;
        const di: u32 = @intCast(docs.items.len);
        try docs.append(arena, .{ .hit = h, .chunks = cs, .from_index = from_index });
        for (cs) |c| {
            if (from_index and std.mem.indexOfScalar(u32, wanted.items, c.index) == null) continue;
            try all_text.append(arena, c.text);
            try all_head.append(arena, try std.mem.join(arena, " / ", c.heading));
            try owner.append(arena, .{ .doc = di, .chunk = c.index });
        }
    }
    var page_indexes: std.ArrayList(?dk.retrieve.PageIndex) = .empty;
    var page_built: std.ArrayList(bool) = .empty;
    try page_indexes.resize(arena, twins.items.len);
    try page_built.appendNTimes(arena, false, twins.items.len);
    @memset(page_indexes.items, null);
    const by_words = try dk.retrieve.rank(arena, terms, all_text.items, all_head.items);
    const boosted = try arena.dupe(dk.retrieve.Scored, by_words);
    for (boosted) |*s| if (docs.items[owner.items[s.at].doc].hit.title) |name| {
        s.score *= dk.retrieve.titleBoost(terms, name);
    };
    std.mem.sort(dk.retrieve.Scored, boosted, {}, struct {
        fn lt(_: void, a: dk.retrieve.Scored, b: dk.retrieve.Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.at < b.at;
        }
    }.lt);
    var ranked: []const dk.retrieve.Scored = boosted;
    const document = try arena.alloc(u32, owner.items.len);
    for (owner.items, document) |ow, *d| d.* = ow.doc;
    // With an embedding model, the best passages of each document are also compared with the question by meaning.
    if (services.embed) |svc| if (!services.throttled) {
        ranked = try rankByMeaning(arena, svc, about orelse params.get("q") orelse "", ranked, all_text.items, document);
    };
    // Passages of the sources drawn from first go ahead of the rest, but only those that match the question
    // nearly as well as anything does: a Bible does not belong in an answer about package managers.
    if (preferred.len > 0 and boosted.len > 0) {
        const drawn = try arena.alloc(bool, owner.items.len);
        @memset(drawn, false);
        for (boosted) |s| {
            const hit = docs.items[owner.items[s.at].doc].hit;
            const connector = hit.connector;
            // An editor's preface or notes are not the text that was preferred.
            if (isEditors(hit.tags)) continue;
            for (preferred) |name| {
                if (std.mem.eql(u8, name, connector) and s.score >= boosted[0].score * draw_first_share) drawn[s.at] = true;
            }
        }
        ranked = try dk.retrieve.putFirst(arena, ranked, drawn, (k + 1) / 2);
    }
    const editorial = try arena.alloc(bool, owner.items.len);
    for (owner.items, editorial, all_head.items) |ow, *e, head| {
        const hit = docs.items[ow.doc].hit;
        e.* = isEditors(hit.tags) or dk.retrieve.isFrontOrBackMatter(hit.title orelse "", head);
    }
    ranked = try dk.retrieve.arrangeWith(arena, ranked, all_text.items, all_head.items, document, editorial, @max(1, (k + 2) / 3), k);
    const n_out = ranked.len;
    const out = try arena.alloc(RetrievedChunk, n_out);
    for (ranked[0..n_out], out) |r, *o| {
        const ow = owner.items[r.at];
        const d = docs.items[ow.doc];
        const c = d.chunks[ow.chunk];
        const lo = ow.chunk -| context;
        const hi = @min(ow.chunk + context + 1, @as(u32, @intCast(d.chunks.len)));
        const before = try arena.alloc([]const u8, ow.chunk - lo);
        for (before, lo..) |*b, i| b.* = d.chunks[i].text;
        const after = try arena.alloc([]const u8, hi - (ow.chunk + 1));
        for (after, ow.chunk + 1..) |*b, i| b.* = d.chunks[i].text;
        const hex = std.fmt.bytesToHex(d.hit.id, .lower);
        var page_no: ?u32 = c.page;
        var page_source: ?[]const u8 = if (c.page != null) "text" else null;
        if (page_no == null) if (d.hit.url) |du| {
            // No page breaks here: look for the same work as a PDF among the duplicates set aside.
            for (twins.items, 0..) |tw, ti| {
                const tu = tw.url orelse continue;
                if (!std.mem.eql(u8, tw.connector, d.hit.connector) or !std.mem.eql(u8, dk.retrieve.stemOf(tu), dk.retrieve.stemOf(du))) continue;
                if (page_indexes.items.len <= ti) try page_indexes.resize(arena, twins.items.len);
                if (!page_built.items[ti]) {
                    page_built.items[ti] = true;
                    page_indexes.items[ti] = try cachedPages(arena, services.retrieve_cache, store, tw.id, &held);
                }
                if (page_indexes.items[ti]) |*pi| {
                    if (try pi.pageOf(arena, c.text)) |pg| {
                        page_no = pg;
                        page_source = "pdf";
                    }
                }
                break;
            }
        };
        const can_open = if (services.originals) |svc| (if (d.hit.url) |u| svc.serves(d.hit.connector, u) else false) else false;
        const images = try arena.alloc(RetrievedImage, c.images.len);
        for (c.images, images) |n, *im| im.* = .{ .n = n, .url = if (can_open) try std.fmt.allocPrint(arena, "/doc/{s}/image/{d}", .{ hex, n }) else null };
        o.* = .{
            .doc_id = try arena.dupe(u8, &hex),
            .view_url = try std.fmt.allocPrint(arena, "/doc/{s}", .{hex}),
            .source = d.hit.connector,
            .material = dk.material.fromTags(d.hit.tags),
            .title = d.hit.title,
            .url = d.hit.url,
            .heading = c.heading,
            .index = c.index,
            .of = @intCast(d.chunks.len),
            .start = c.start,
            .end = c.end,
            .page = page_no,
            .page_source = page_source,
            .entries = c.entries,
            .score = r.score,
            .text = c.text,
            .before = before,
            .after = after,
            .images = images,
            .ident = (try withIdent(arena, services, d.hit)).ident,
        };
    }
    const fed = try federateRetrieval(arena, services, params, params.get("q") orelse "", k, context, out);
    return jsonResponse(arena, .ok, .{ .chunks = if (fed) |f| f.chunks else out, .candidates = @as(u32, @intCast(kept.items.len)), .duplicates_merged = duplicates, .without_text = skipped, .peers = if (fed) |f| f.notes else null, .passages_timed_out = passages_timed_out });
}

const meaning_pool = 96;
const meaning_pool_per_document = 16;

/// `ranked` re-ordered by words and meaning together. If the model cannot be asked, the word ranking stands.
fn rankByMeaning(arena: Allocator, svc: *const dk.embed.Service, question: []const u8, ranked: []const dk.retrieve.Scored, texts: []const []const u8, document: []const u32) error{OutOfMemory}![]const dk.retrieve.Scored {
    const pool = try dk.retrieve.pool(arena, ranked, document, meaning_pool_per_document, meaning_pool);
    if (pool.len < 2) return ranked;
    const settings = svc.client.settings;
    const inputs = try arena.alloc([]const u8, pool.len + 1);
    inputs[0] = try settings.queryText(arena, question);
    for (pool, inputs[1..]) |s, *in| in.* = try settings.documentText(arena, null, texts[s.at]);
    var likeness = try arena.alloc(f32, pool.len);
    var want: ?[]const f32 = null;
    var done: usize = 0;
    var at: usize = 0;
    const batch = @max(1, settings.batch);
    while (at < inputs.len) : (at += batch) {
        const vectors = svc.client.embed(arena, inputs[at..@min(at + batch, inputs.len)]) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ranked,
        };
        for (vectors) |v| {
            if (want) |q| {
                if (v.len != q.len or done >= likeness.len) return ranked;
                var dot: f32 = 0;
                for (q, v) |x, y| dot += x * y;
                likeness[done] = dot;
                done += 1;
            } else want = v;
        }
    }
    if (done != likeness.len) return ranked;
    return dk.retrieve.fuseMeaning(arena, pool, likeness);
}

const CachedChunks = struct { chunks: []const dk.retrieve.Chunk, text_bytes: usize };

/// The text of `id` cut to the size retrieval works on (on a character boundary).
fn limitedText(text: []const u8) []const u8 {
    if (text.len <= max_retrieve_text_bytes) return text;
    var end: usize = max_retrieve_text_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// The chunks of a document's stored text, from the cache when it holds them for this version of the content, made
/// (and kept) otherwise. Null if there is no stored text. A held cache entry is added to `held`; the caller releases
/// them once it no longer uses the chunks. Without a cache or a version stamp the chunks live in `arena`.
fn cachedChunks(arena: Allocator, cache: ?*dk.retrievecache.Cache, store: dk.storage.ContentStore, id: dk.document.Id, opts: dk.retrieve.Options, held: *std.ArrayList(*dk.retrievecache.Entry)) error{OutOfMemory}!?CachedChunks {
    if (cache) |c| if (store.stamp(id)) |st| {
        const key = dk.retrievecache.Cache.keyOf(id, st, .chunks, @intCast(opts.chunk_chars), @intCast(opts.overlap));
        if (c.acquire(key)) |e| {
            try held.append(arena, e);
            return .{ .chunks = e.chunks, .text_bytes = e.text_bytes };
        }
        // The text is read into the entry's own memory: chunks (headings especially) may point into it.
        const e = try c.begin(key);
        const bytes = store.get(e.arena.allocator(), id) catch |err| {
            c.discard(e);
            return if (err == error.OutOfMemory) error.OutOfMemory else null;
        };
        const text = limitedText(bytes);
        e.chunks = dk.retrieve.chunk(e.arena.allocator(), text, opts) catch {
            c.discard(e);
            return error.OutOfMemory;
        };
        const kept = c.publish(e, text.len);
        try held.append(arena, kept);
        return .{ .chunks = kept.chunks, .text_bytes = kept.text_bytes };
    };
    const bytes = store.get(arena, id) catch return null;
    const text = limitedText(bytes);
    return .{ .chunks = dk.retrieve.chunk(arena, text, opts) catch return error.OutOfMemory, .text_bytes = text.len };
}

/// The page index of a PDF's text, cached like the chunks. Null if there is no text or no page breaks.
fn cachedPages(arena: Allocator, cache: ?*dk.retrievecache.Cache, store: dk.storage.ContentStore, id: dk.document.Id, held: *std.ArrayList(*dk.retrievecache.Entry)) error{OutOfMemory}!?dk.retrieve.PageIndex {
    if (cache) |c| if (store.stamp(id)) |st| {
        const key = dk.retrievecache.Cache.keyOf(id, st, .pages, 0, 0);
        if (c.acquire(key)) |e| {
            try held.append(arena, e);
            return e.pages;
        }
        const t = store.get(arena, id) catch return null;
        const e = try c.begin(key);
        e.pages = dk.retrieve.PageIndex.build(e.arena.allocator(), t) catch null;
        const kept = c.publish(e, t.len);
        try held.append(arena, kept);
        return kept.pages;
    };
    const t = store.get(arena, id) catch return null;
    return dk.retrieve.PageIndex.build(arena, t) catch null;
}

/// The condition a search type adds (null for All and Images, which have their own handling): a list of file extensions
/// for the office kinds, and the page type a site declares for video (`og:type` video.*, a VideoObject).
fn modeFilter(mode: html.Mode) ?[]const u8 {
    return switch (mode) {
        .all, .images => null,
        .video => "meta.type:video",
        .docs => "ext:pdf,doc,docx,odt,rtf,epub",
        .sheets => "ext:xls,xlsx,ods,csv,tsv",
        .slides => "ext:ppt,pptx,odp,key",
    };
}

/// Whether the search itself says what sort of file it wants (`kind:`, `mime:`, `ext:`), in a filter or in its words.
fn asksForMedia(q: dk.search.Query) bool {
    const keys = [_][]const u8{ "kind:", "mime:", "ext:" };
    for (keys) |k| {
        if (std.ascii.findIgnoreCase(q.text, k) != null) return true;
        for (q.filter_strings) |f| if (std.ascii.findIgnoreCase(f, k) != null) return true;
    }
    return false;
}

fn pageSearch(arena: Allocator, searcher: dk.search.Searcher, regex: ?*dk.regexsearch.Service, services: Services, sources: []const html.SourceChoice, boosts: []const dk.search.SourceBoost, params: query.Params) error{OutOfMemory}!Response {
    const typed_box = std.mem.trim(u8, params.get("q") orelse "", " \t");
    const asked = if (hasDictionaries(services)) definitionAsked(typed_box) else null;
    // The Dictionary button: looking a word up has its own page.
    if (hasDictionaries(services) and params.get("dictionary") != null)
        return seeOther(arena, dictionaryHref(arena, if (asked) |d| d.word else typed_box) catch return error.OutOfMemory);
    // `define word` in the search box: the dictionaries' entry above an ordinary search for the word. Without the
    // colon the words are only taken that way when a dictionary has them.
    var definition: ?html.DictionaryPage = null;
    if (asked) |d| {
        const found = try dictionaryLookup(arena, searcher, services, d.word, "");
        if (d.colon or found.names.len > 0) definition = found;
    }
    // Asking for an answer is a conversation, on its own screen.
    if (params.get("answer")) |v| if (std.mem.eql(u8, v, "1") and services.answers != null and !services.scope.none())
        return chatPage(arena, searcher, services, params);
    var searched = params;
    if (definition != null) searched = try withQuery(arena, params, asked.?.word);
    const parsed = switch (try parseQuery(arena, searched, true)) {
        .ok => |p| p,
        .bad => |b| return htmlError(arena, .bad_request, "Bad request", try std.fmt.allocPrint(arena, "{s}: {s}", .{ b.name, b.message })),
    };
    var q = parsed.q;
    q.boosts = boosts;
    // The search type chosen with the icons under the search box (`type=images`, `video`, `docs`, `sheets`, `slides`;
    // the older `images=1` is the same as `type=images`).
    var mode: html.Mode = if (params.get("type")) |v| (html.Mode.parse(v) orelse .all) else .all;
    if (mode == .all and (if (params.get("images")) |v| std.mem.eql(u8, v, "1") else false)) mode = .images;
    const gallery = mode == .images;
    if (modeFilter(mode)) |extra| {
        const more = try arena.alloc([]const u8, q.filter_strings.len + 1);
        @memcpy(more[0..q.filter_strings.len], q.filter_strings);
        more[q.filter_strings.len] = extra;
        q.filter_strings = more;
    }
    if (gallery) {
        const more = try arena.alloc([]const u8, q.filter_strings.len + 1);
        @memcpy(more[0..q.filter_strings.len], q.filter_strings);
        more[q.filter_strings.len] = "kind:image";
        q.filter_strings = more;
        q.limit = gallery_page_size;
    } else if (!asksForMedia(q)) {
        // Pictures are found with the Images button: an ordinary search is about pages. (A picture indexed from a page
        // carries the page's address and the page's words, and would crowd out the page itself.)
        const more = try arena.alloc([]const u8, q.filter_strings.len + 1);
        @memcpy(more[0..q.filter_strings.len], q.filter_strings);
        more[q.filter_strings.len] = "-kind:image";
        q.filter_strings = more;
    }
    try limitQuery(arena, &q, services);
    // A gallery, or a search type browsed with no words, is meant to fill the page: the few-per-site limit that keeps one
    // site from crowding a page of text results would leave a row or two. (A request's own `per_domain` still counts.)
    if ((gallery or (mode != .all and std.mem.trim(u8, q.text, " \t").len == 0)) and params.get("per_domain") == null) q.per_domain = 0;
    // The owner is shown how each score came about.
    if (services.is_owner and !gallery) q.explain = true;
    // The ticked sources (`source`, repeatable) and the older single `connector`: each is a source name or
    // `kind:NAME` for every source of a kind. They are alternatives (`kind:zim` is all its sources).
    // The default collection applies when nothing is picked, the visitor did not ask for everything, and the
    // caller can see all of it.
    const all_asked = if (params.get("sources")) |v| std.mem.eql(u8, v, "all") else false;
    var default: ?[]const u8 = null;
    if (services.default_collection) |name| if (!all_asked) for (services.collections) |col| if (std.mem.eql(u8, col.name, name) and collectionVisible(services, col)) {
        default = name;
    };
    const picked = switch (try applySources(arena, &q, sources, services.collections, params, default)) {
        .ok => |p| p,
        .bad => |b| return htmlError(arena, .bad_request, "Bad request", try std.fmt.allocPrint(arena, "{s}: {s}", .{ b.name, b.message })),
    };
    const defaulted = if (default) |d| (picked.len == 1 and std.mem.startsWith(u8, picked[0], "collection:") and std.mem.eql(u8, picked[0]["collection:".len..], d) and (try params.all(arena, "source")).len == 0) else false;
    var form: html.Form = .{ .translate_url = services.translate_url, .feedback = services.feedback != null and mayMark(services), .login = loginNote(services), .safe_note = safeNote(services), .back = backFor(services.request_target), .default_note = if (defaulted) default else null, .all_sources = all_asked, .q = parsed.typed, .language = q.language orelse "", .picked = picked, .regex_enabled = regex != null, .exact_only = q.fuzzy == .off, .sources = sources, .collections = try collectionChoices(arena, services), .sort = params.get("sort") orelse "" };
    if (parsed.re) |req| {
        // A pattern typed in the box is already part of `q` and travels with it; only one given
        // as a parameter has to be carried separately (the pager and the exact-spelling link).
        if (std.mem.eql(u8, parsed.typed, q.text)) {
            form.regex = req.pattern;
            form.regex_ignore_case = req.ignore_case;
        }
        const result = try regexSearch(arena, searcher, regex, q, req);
        var aw: std.Io.Writer.Allocating = .init(arena);
        switch (result) {
            .ok => |r| {
                html.writeResults(&aw.writer, form, r.page, q.offset, html_page_size) catch return error.OutOfMemory;
                return htmlResponse(arena, .ok, aw.written());
            },
            .failed => |n| {
                form.regex_notice = n.message;
                html.writeResults(&aw.writer, form, .{ .hits = &.{}, .has_more = false }, 0, html_page_size) catch return error.OutOfMemory;
                var resp = htmlResponse(arena, n.status, aw.written());
                if (n.status == .too_many_requests) resp.headers = headersWith(arena, &.{ .{ .name = "retry-after", .value = "2" }, no_store });
                return resp;
            },
        }
    }

    var semantic_note: ?SemanticNote = null;
    const page = (if (wantsSemantic(params) and services.embed != null and q.text.len > 0) blk: {
        const r = semanticSearch(arena, searcher, services, params, q) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Search => return searchFailure(arena, error.Io, false),
        };
        semantic_note = r.note;
        break :blk r.page;
    } else searcher.search(arena, q)) catch |e| switch (e) {
        // An empty box just shows the form again.
        error.EmptyQuery => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            html.writeHomeForm(&aw.writer, "Enter something to search for.", .{ .regex_enabled = regex != null, .sources = sources, .collections = try collectionChoices(arena, services), .peer_names = try peerNames(arena, services) }) catch return error.OutOfMemory;
            return htmlResponse(arena, .ok, aw.written());
        },
        else => return searchFailure(arena, e, false),
    };

    var shown = if (semantic_note == null) try citedFirst(arena, searcher, services, q, page) else page;
    // The same text in several sources is one result, naming the others (`group=0` shows them all).
    // (Not in the gallery: the pictures of one page carry the page's text, and would be folded into one.)
    if (!gallery and !(if (params.get("group")) |g| std.mem.eql(u8, g, "0") else false)) {
        const with_ident = try arena.alloc(dk.search.Hit, page.hits.len);
        for (page.hits, with_ident) |h, *dst| dst.* = try withIdent(arena, services, h);
        shown.hits = try groupDuplicates(arena, with_ident);
    }
    if (gallery and !(if (params.get("group")) |g| std.mem.eql(u8, g, "0") else false)) shown.hits = try foldRepeatedPictures(arena, services, page.hits);
    form.peer_names = try peerNames(arena, services);
    if (try federate(arena, services, params, q, page.hits)) |f| {
        shown.hits = f.hits;
        form.peers_on = true;
        const notes = try arena.alloc(html.PeerNote, f.notes.len);
        for (f.notes, notes) |src, *dst| {
            const status: dk.peers.Status = std.meta.stringToEnum(dk.peers.Status, src.status).?;
            dst.* = .{ .name = src.peer, .ok = status == .ok, .text = if (status == .ok) (if (src.cached) try std.fmt.allocPrint(arena, "{d} {s} (from a moment ago)", .{ src.results, if (src.results == 1) "result" else "results" }) else try std.fmt.allocPrint(arena, "{d} {s} in {d} ms", .{ src.results, if (src.results == 1) "result" else "results", src.ms })) else statusText(status) };
        }
        form.peer_notes = notes;
    } else if (wantsPeers(params)) form.peers_on = true;
    if (services.answers != null and !services.scope.none()) {
        form.answers_offered = true;
    }
    form.dictionary_offered = hasDictionaries(services);
    // The box and the pager keep what was typed; the card is for the first page of an ordinary search.
    if (definition != null) {
        form.q = typed_box;
        if (mode == .all and q.offset == 0) form.definition = definition;
    }
    form.snippets = snippetCount(params);
    form.mode = mode;
    if (gallery) {
        form.images = true;
        form.page_size = gallery_page_size;
        const ok = try arena.alloc(bool, shown.hits.len);
        for (shown.hits, ok) |h, *o| {
            const u = h.url orelse {
                o.* = false;
                continue;
            };
            o.* = if (std.mem.startsWith(u8, u, "file://"))
                (if (services.originals) |orig| h.node == null and orig.serves(h.connector, u) else false)
            else
                services.relay != null and h.node == null and std.mem.startsWith(u8, u, "http");
        }
        form.gallery_ok = ok;
        form.gallery_thumbs = services.thumbs != null;
    } else if (services.thumbs != null) {
        const has = try arena.alloc(bool, shown.hits.len);
        for (shown.hits, has) |h, *o| o.* = try hasThumbnail(arena, services, h);
        form.hit_thumbs = has;
    }
    form.semantic_offered = services.embed != null;
    form.semantic_checked = semantic_note != null;
    if (semantic_note) |n| form.semantic_text = if (n.used)
        try std.fmt.allocPrint(arena, "Ordered by meaning with {s}{s}{s}.", .{ n.model orelse "the embedding model", if (n.index) " (documents the words missed are included)" else "", if (n.made_now > 0) try std.fmt.allocPrint(arena, "; {d} documents were embedded just now and kept", .{n.made_now}) else "" })
    else
        try std.fmt.allocPrint(arena, "Not ordered by meaning: {s}.", .{n.reason orelse "no reason given"});
    if (!gallery and q.offset == 0) form.cited = try citedBox(arena, searcher, services, parsed.typed);
    shown.hits = try withMoreSnippets(arena, services, try withFirstSnippets(arena, services, shown.hits, parsed.typed), parsed.typed, form.snippets);
    // Related searches: words that recur in the titles of the results (for a plain search, first page, not the gallery).
    if (!gallery and q.offset == 0 and shown.hits.len >= 5 and std.mem.indexOfAny(u8, parsed.typed, ":\"()~*") == null) {
        var typed_words: std.ArrayList([]const u8) = .empty;
        var tokens = std.mem.tokenizeAny(u8, parsed.typed, " \t\r\n,.;!?'-");
        while (tokens.next()) |w| try typed_words.append(arena, try std.ascii.allocLowerString(arena, w));
        form.related = try dk.related.words(arena, typed_words.items, shown.hits);
    }
    try applyFallback(arena, services, params, &form, shown.hits.len, q.offset);
    if (shown.hits.len == 0 and q.offset == 0) form.did_you_mean = try didYouMean(arena, searcher, q);
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeResults(&aw.writer, form, shown, q.offset, if (gallery) gallery_page_size else html_page_size) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// The documents `c` names among those `base` may see, in the order to offer them.
fn citedTargets(arena: Allocator, searcher: dk.search.Searcher, services: Services, base: dk.search.Query, c: dk.cited.Cite) error{OutOfMemory}![]const dk.cited.Target {
    const found = try dk.cited.find(arena, .{ .searcher = searcher, .content = services.content, .base = base }, c);
    var out: std.ArrayList(dk.cited.Target) = .empty;
    for (found) |t| if (!hitBlocked(services, t.hit)) try out.append(arena, t);
    return out.items;
}

/// Where a cited document is opened: at the place, when the citation has one.
fn citedHref(arena: Allocator, t: dk.cited.Target) error{OutOfMemory}![]const u8 {
    const hex = std.fmt.bytesToHex(t.hit.id, .lower);
    return if (t.at) |at| std.fmt.allocPrint(arena, "/doc/{s}?at={d}", .{ &hex, at }) else std.fmt.allocPrint(arena, "/doc/{s}", .{&hex});
}

/// `GET /api/v1/cite?q=`: the documents of this node that a citation names, each with the place in it. Peers are not
/// asked in turn.
fn apiCite(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const asked = std.mem.trim(u8, params.get("q") orelse "", " \t\r\n");
    if (asked.len == 0 or asked.len > 200) return apiError(arena, .bad_request, "invalid_parameter", "q: a citation");
    const Entry = struct { id: []const u8, connector: []const u8, title: ?[]const u8, at: ?usize };
    var list: std.ArrayList(Entry) = .empty;
    if (!services.scope.none()) if (try dk.cited.parse(arena, asked)) |c| {
        var q: dk.search.Query = .{ .text = "" };
        try limitQuery(arena, &q, services);
        for (try citedTargets(arena, searcher, services, q, c)) |t| try list.append(arena, .{ .id = try arena.dupe(u8, &std.fmt.bytesToHex(t.hit.id, .lower)), .connector = t.hit.connector, .title = t.hit.title, .at = t.at });
    };
    var resp = try jsonResponse(arena, .ok, .{ .hits = list.items });
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

const Elsewhere = struct { items: []const html.CitedItem = &.{}, unanswered: []const []const u8 = &.{} };

/// What the peers marked `citations` hold under this citation. Only for a caller who may be offered peers at all.
fn citedAtPeers(arena: Allocator, services: Services, typed: []const u8) error{OutOfMemory}!Elsewhere {
    const svc = services.peers orelse return .{};
    if (services.scope.sources != null or services.throttled) return .{};
    var items: std.ArrayList(html.CitedItem) = .empty;
    var unanswered: std.ArrayList([]const u8) = .empty;
    for (try svc.ask(arena, .cite, std.mem.trim(u8, typed, " \t\r\n"), "")) |reply| {
        if (reply.status != .ok) try unanswered.append(arena, reply.peer);
        for (reply.hits) |h| try items.append(arena, .{ .href = h.remote_view orelse continue, .title = h.title orelse "(untitled)", .source = try std.fmt.allocPrint(arena, "{s}, at {s}", .{ h.connector, reply.peer }) });
    }
    return .{ .items = items.items, .unanswered = unanswered.items };
}

/// What the results page says about a search that is a citation: where to go, or that nothing here is it.
fn citedBox(arena: Allocator, searcher: dk.search.Searcher, services: Services, typed: []const u8) error{OutOfMemory}!?html.CitedBox {
    if (services.scope.none()) return null;
    const c = (try dk.cited.parse(arena, typed)) orelse return null;
    var base: dk.search.Query = .{ .text = "" };
    try limitQuery(arena, &base, services);
    var items: std.ArrayList(html.CitedItem) = .empty;
    for (try citedTargets(arena, searcher, services, base, c)) |t| {
        var item: html.CitedItem = .{ .href = try citedHref(arena, t), .title = t.hit.title orelse "(untitled)", .source = t.hit.connector };
        if (t.at) |at| if (services.content) |store| if (services.originals) |orig| if (t.hit.url) |u| if (orig.serves(t.hit.connector, u) and std.mem.indexOf(u8, u, ".pdf") != null) {
            if (store.get(arena, t.hit.id)) |text| if (dk.cited.pageAt(text, at)) |page| {
                item.page = page;
                item.page_href = try std.fmt.allocPrint(arena, "/doc/{s}/file#page={d}", .{ &std.fmt.bytesToHex(t.hit.id, .lower), page });
            } else {} else |_| {}
        };
        try items.append(arena, item);
    }
    const elsewhere: Elsewhere = if (items.items.len == 0) try citedAtPeers(arena, services, typed) else .{};
    try items.appendSlice(arena, elsewhere.items);
    return .{ .label = try dk.cited.label(arena, c, typed), .items = items.items, .unanswered = elsewhere.unanswered };
}

/// When the search is a citation, the document it names goes first, however long it is (an Act is ranked below the
/// short sections that mention it). Only on the first page of a search by relevance.
fn citedFirst(arena: Allocator, searcher: dk.search.Searcher, services: Services, q: dk.search.Query, page: anytype) error{OutOfMemory}!@TypeOf(page) {
    if (q.offset != 0 or q.after != null or q.sort != .relevance) return page;
    const typed = std.mem.trim(u8, q.text, " \t\r\n");
    if (typed.len > 200) return page;
    const c = (try dk.cited.parse(arena, typed)) orelse blk: {
        // A citation followed by what one ends with: a year, a court.
        const cited = (try dk.citelink.at(arena, typed)) orelse return page;
        const rest = typed[cited.len..];
        if (rest.len > 0 and !std.mem.startsWith(u8, rest, ",") and !std.mem.startsWith(u8, rest, " (")) return page;
        break :blk dk.cited.Cite{ .legal = cited };
    };
    const targets = try citedTargets(arena, searcher, services, q, c);
    if (targets.len == 0) return page;
    const found = targets[0].hit;
    var hits: std.ArrayList(dk.search.Hit) = .empty;
    try hits.append(arena, found);
    for (page.hits) |hit| {
        if (hits.items.len >= q.limit) break;
        if (!std.mem.eql(u8, &hit.id, &found.id)) try hits.append(arena, hit);
    }
    var out = page;
    out.hits = hits.items;
    return out;
}

/// `/cite?q=`: goes to the document a citation names, or to the search for it when none here is that document.
fn followCitation(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const asked = std.mem.trim(u8, params.get("q") orelse "", " \t\r\n");
    if (asked.len == 0 or asked.len > 200) return htmlError(arena, .bad_request, "Bad request", "q: a citation");
    var target: std.Io.Writer.Allocating = .init(arena);
    target.writer.writeAll("/search?q=") catch return error.OutOfMemory;
    query.writeEncoded(&target.writer, asked) catch return error.OutOfMemory;
    var to: []const u8 = target.written();
    const c = (try dk.cited.parse(arena, asked)) orelse if (try dk.citelink.at(arena, asked)) |l| dk.cited.Cite{ .legal = l } else null;
    if (!services.scope.none()) if (c) |named| {
        var q: dk.search.Query = .{ .text = "" };
        try limitQuery(arena, &q, services);
        const targets = try citedTargets(arena, searcher, services, q, named);
        if (targets.len > 0) {
            to = try citedHref(arena, targets[0]);
        } else {
            const elsewhere = try citedAtPeers(arena, services, asked);
            if (elsewhere.items.len > 0) to = elsewhere.items[0].href;
        }
    };
    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = to }, no_store }) };
}

/// Asks the question of `params` (if any, and not already answered) after those of its conversation, keeps the
/// exchange, and returns what the chat page shows. `svc` is `services.answers`.
fn chatAsk(arena: Allocator, searcher: dk.search.Searcher, services: Services, svc: *dk.answer.Service, params: query.Params) error{OutOfMemory}!html.Chat {
    const store = try chatStore(arena, services);
    var chat: html.Chat = .{ .login = loginNote(services) };
    chat.picker = .{ .sources = try sourceChoicesFor(arena, services, searcher), .collections = try collectionChoices(arena, services), .picked = (try choosingSources(arena, services, params)).answer_sources };
    var notes: []const u8 = "";
    if (params.get("talk")) |id| if (id.len > 0) {
        const held: ?[]const dk.answer.Turn = if (store) |st| (if (try st.load(arena, id)) |saved| saved.turns else null) else try svc.talks.get(arena, svc.io, id, viewerKey(services));
        if (held) |turns| {
            chat.talk = id;
            chat.turns = turns;
        } else notes = "The earlier conversation is no longer held, so this question was taken on its own. ";
    };
    const asked = std.mem.trim(u8, params.get("q") orelse "", " \t\r\n");
    // A reload, or going back, shows what was already answered without asking again.
    const from = try std.mem.join(arena, "\n", chat.picker.picked);
    const prefs = try loadProfile(arena, services);
    const last: []const u8 = if (chat.turns.len == 0) "" else modeOf(chat.turns[chat.turns.len - 1]);
    const mode = pickMode(services, &.{ paramMode(params), last, if (prefs) |p| p.mode else "", if (services.user) |u| u.default_mode else "" });
    for (&chat.modes, 0..) |*m, i| m.* = allowsMode(services, @fromBackingInt(@intCast(i)));
    chat.mode = mode;
    chat.has_settings = prefs != null;
    const full = mode == .full;
    const balanced = mode == .balanced;
    const general = mode == .general;
    const against = mode == .against;
    // Someone with a settings page chooses diagrams there; others, beside the question.
    const draw = full and if (prefs) |p| p.diagrams else params.get("draw") != null;
    const files_dir = try filesDir(arena, services);
    chat.may_upload = files_dir != null;
    chat.may_dictate = mayDictate(services);
    chat.may_mark = services.feedback != null and mayMark(services);
    chat.may_save = try projectStore(arena, services) != null;
    chat.may_keep = chat.may_upload and mayKeep(services);
    const project_store = try projectStore(arena, services);
    if (project_store) |ps| {
        const listed = try ps.list(arena);
        const choices = try arena.alloc(html.ProjectChoice, listed.len);
        for (listed, choices) |*l, *c| c.* = .{ .id = try arena.dupe(u8, &l.id), .title = l.title };
        chat.projects = choices;
        // Chosen with the question, or else what the chat was last asked in.
        chat.project = params.get("project") orelse if (chat.turns.len > 0) chat.turns[chat.turns.len - 1].project else "";
    }
    const files_list = params.get("files") orelse if (chat.turns.len > 0) chat.turns[chat.turns.len - 1].files else "";
    var names: std.ArrayList(html.Attached) = .empty;
    var attached: std.ArrayList(dk.answer.Passage) = .empty;
    var refs_kept: std.ArrayList([]const u8) = .empty;
    if (files_dir) |dir| for (try dk.attachments.refs(arena, files_list)) |ref| {
        const file = try dk.attachments.load(store.?.io, arena, dir, ref) orelse continue;
        try refs_kept.append(arena, ref);
        try names.append(arena, .{ .ref = ref, .name = file.name });
        var p: dk.answer.Passage = .{ .title = file.name, .source = "file attached to this chat", .origin = "mine", .view_url = try std.fmt.allocPrint(arena, "/chat/file?id={s}", .{ref}), .text = "" };
        if (dk.attachments.isPicture(file.kind)) {
            const b64 = std.base64.standard.Encoder;
            p.image = b64.encode(try arena.alloc(u8, b64.calcSize(file.data.len)), file.data);
            p.text = "(A picture the user attached; it is sent with this message. Say what you see in it.)";
        } else p.text = try dk.attachments.excerpt(arena, file.data, asked);
        try attached.append(arena, p);
    };
    chat.files = names.items;
    // Chosen with the question, or else what the chat was last asked with.
    chat.thinker = if (dk.thinkers.find(params.get("thinker") orelse if (chat.turns.len > 0) chat.turns[chat.turns.len - 1].thinker else "")) |t| t.key else "";
    const files = try std.mem.join(arena, ",", refs_kept.items);
    const again = chat.turns.len > 0 and chat.turns[chat.turns.len - 1].full == full and chat.turns[chat.turns.len - 1].draw == draw and chat.turns[chat.turns.len - 1].balanced == balanced and chat.turns[chat.turns.len - 1].general == general and chat.turns[chat.turns.len - 1].against == against and std.mem.eql(u8, chat.turns[chat.turns.len - 1].thinker, chat.thinker) and std.mem.eql(u8, chat.turns[chat.turns.len - 1].files, files) and std.mem.eql(u8, chat.turns[chat.turns.len - 1].project, chat.project) and std.mem.eql(u8, chat.turns[chat.turns.len - 1].asked, asked) and std.mem.eql(u8, chat.turns[chat.turns.len - 1].from, from);
    // An account's limits are checked before the model is asked anything.
    var full_up: ?[]const u8 = null;
    if (services.user) |u| if (store) |st| {
        if (asked.len > 0 and !again) {
            if (chat.talk != null and chat.turns.len >= u.max_turns) {
                full_up = try std.fmt.allocPrint(arena, "This chat is as long as it may be ({d} questions). Start a new chat.", .{u.max_turns});
            } else if (chat.talk == null and (try st.list(arena)).len >= u.max_chats) {
                full_up = try std.fmt.allocPrint(arena, "You have as many saved chats as you may ({d}). Delete one to start another.", .{u.max_chats});
            }
        }
    };
    if (full_up) |why| {
        chat.asked = asked;
        notes = try std.fmt.allocPrint(arena, "{s}{s}", .{ notes, why });
    } else if (asked.len > 0 and !again and !services.cross_site) {
        const question = if (asked.len <= 1000 and !services.throttled) try svc.standalone(arena, chat.turns[chat.turns.len -| dk.answer.max_turns..], asked) else asked;
        var asking = try choosingSources(arena, services, params);
        asking.full = full;
        asking.draw = draw;
        asking.balanced = balanced;
        asking.general = general;
        asking.against = against;
        asking.thinker = chat.thinker;
        if (prefs) |p| if (p.enabled) {
            asking.notes = p.notes;
        };
        if (project_store) |ps| if (try ps.load(arena, chat.project)) |project| {
            try attached.appendSlice(arena, try projectPassages(arena, searcher, services, ps, chat.project, project, question));
        };
        asking.attached = attached.items;
        // The model picks from the tags of what this caller may see, never from the rest.
        if (!services.throttled) if (searcher.tags(arena, 60, services.scope.sources, services.safe)) |tags| {
            asking.answer_tag = try svc.chooseTag(arena, question, tags);
        } else |_| {};
        if (asking.answer_tag) |tag| notes = try std.fmt.allocPrint(arena, "{s}Looked first under tag:{s}, then everywhere. ", .{ notes, tag });
        const why: ?[]const u8 = switch (try answerFor(arena, searcher, asking, question)) {
            .ok => |ok| blk: {
                const sources = try arena.alloc(dk.answer.Cited, ok.passages.len);
                for (ok.passages, sources, 1..) |p, *s, n| {
                    const links = try pdfLinks(arena, p);
                    s.* = .{ .n = @intCast(n), .title = p.title orelse p.source, .href = p.view_url, .source = p.source, .origin = p.origin, .page = p.page, .year = p.year, .heading = p.heading, .text = p.text, .page_image = links.image, .pdf = links.pdf };
                }
                if (ok.partial) notes = try std.fmt.allocPrint(arena, "{s}Searching the long documents took too long, so this answer may be missing their passages. ", .{notes});
                const turn: dk.answer.Turn = .{ .question = question, .asked = asked, .answer = ok.text, .model = ok.model, .sources = sources, .from = from, .full = full, .draw = draw, .balanced = balanced, .general = general, .against = against, .thinker = chat.thinker, .files = files, .project = chat.project };
                if (store) |st| {
                    var kept = turn;
                    const plain_sources = try arena.dupe(dk.answer.Cited, sources);
                    for (plain_sources) |*s| s.text = try dk.snippets.withoutMarkers(arena, s.text);
                    kept.sources = plain_sources;
                    if (st.add(arena, chat.talk, kept, std.Io.Clock.real.now(st.io).toSeconds())) |id| {
                        chat.talk = try arena.dupe(u8, &id);
                    } else |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Io => notes = try std.fmt.allocPrint(arena, "{s}This chat could not be saved. ", .{notes}),
                    }
                } else if (try svc.talks.add(svc.io, chat.talk, viewerKey(services), turn)) |id| chat.talk = try arena.dupe(u8, &id);
                const turns = try arena.alloc(dk.answer.Turn, chat.turns.len + 1);
                @memcpy(turns[0..chat.turns.len], chat.turns);
                turns[chat.turns.len] = turn;
                // A saved conversation is shown whole; one held in memory is as long as memory keeps it.
                chat.turns = if (store != null) turns else turns[turns.len -| dk.answer.max_held..];
                break :blk null;
            },
            .no_passages => "No passage in the documents matched well enough to write an answer.",
            .timed_out => "Searching the long documents took too long, so no answer was written. This does not mean nothing matches; try rarer words.",
            .busy => "This server has reached its limit of answers for this minute; try again shortly.",
            .unavailable => "The answer could not be written: the model did not respond.",
            .bad_question => "A question of 3 to 1000 characters is needed for an answer.",
            .off => "This server does not write answers.",
        };
        if (why) |w| {
            chat.asked = asked;
            notes = try std.fmt.allocPrint(arena, "{s}{s}", .{ notes, w });
        }
    }
    if (notes.len > 0) chat.note = notes;
    return chat;
}

/// The store that keeps this visitor's conversations: an account's own, or the owner's. Others are not saved.
fn chatStore(arena: Allocator, services: Services) error{OutOfMemory}!?*dk.chats.Store {
    if (services.user) |u| if (services.accounts) |a| return try a.chatStore(arena, u);
    return if (services.is_owner) services.chats else null;
}

fn wantsFull(params: query.Params) bool {
    return params.get("full") != null or std.mem.eql(u8, params.get("mode") orelse "", "full");
}

fn mayFuller(services: Services) bool {
    return if (services.user) |u| u.fuller else true;
}

/// An account has the modes its administrator ticked. Without one, general chat is the owner's alone: it would
/// otherwise make the server an open assistant for anyone.
fn allowsMode(services: Services, mode: dk.answer.Depth) bool {
    if (services.user) |u| return switch (mode) {
        .strict => u.strict,
        .balanced => u.balanced,
        .full => u.fuller,
        .general => u.general,
        .against => u.against,
        // No longer a mode: kept for chats saved in it.
        .dictionary => false,
    };
    if (mode == .dictionary) return false;
    return (mode != .general and mode != .against) or services.is_owner;
}

/// The first of `wanted` that is allowed, else the first allowed mode.
fn pickMode(services: Services, wanted: []const []const u8) dk.answer.Depth {
    for (wanted) |name| if (std.meta.stringToEnum(dk.answer.Depth, name)) |mode| if (allowsMode(services, mode)) return mode;
    for ([_]dk.answer.Depth{ .strict, .balanced, .full, .general, .against, .dictionary }) |mode| if (allowsMode(services, mode)) return mode;
    return .strict;
}

fn paramMode(params: query.Params) []const u8 {
    return if (params.get("full") != null) "full" else params.get("mode") orelse "";
}

fn modeOf(turn: dk.answer.Turn) []const u8 {
    return if (turn.dictionary) "dictionary" else if (turn.against) "against" else if (turn.general) "general" else if (turn.full) "full" else if (turn.balanced) "balanced" else "strict";
}

fn profilePath(arena: Allocator, store: *const dk.chats.Store) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.profile.toml", .{store.dir});
}

/// The signed-in person's preferences; null when there is nobody to keep them for.
fn loadProfile(arena: Allocator, services: Services) error{OutOfMemory}!?dk.profile.Profile {
    const store = try chatStore(arena, services) orelse return null;
    return try dk.profile.load(arena, store.io, arena, try profilePath(arena, store));
}

/// `/settings`: the person's preferences and profile. A POST saves them, or (`action=suggest`) proposes notes from
/// their recent questions, shown for them to save or not.
fn settingsPage(arena: Allocator, services: Services, method: http.Method, params: query.Params, caller: Caller) error{OutOfMemory}!Response {
    const store = try chatStore(arena, services) orelse return redirectTo(arena, "/login");
    const path = try profilePath(arena, store);
    var prefs = try dk.profile.load(arena, store.io, arena, path);
    if (params.get("toml") != null) return .{ .status = .ok, .content_type = "text/plain; charset=utf-8", .body = try dk.profile.format(arena, prefs), .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
    var view: html.Settings = .{ .user = if (services.user) |u| u.name else "", .may_chat = services.answers != null };
    if (method == .POST) {
        const t = query.parseTarget(arena, try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")})) catch return plain(.bad_request, "the form could not be read\n");
        prefs.enabled = t.params.get("enabled") != null;
        prefs.diagrams = t.params.get("diagrams") != null;
        const mode = t.params.get("mode") orelse "";
        prefs.mode = if (std.meta.stringToEnum(dk.answer.Depth, mode) != null) mode else "";
        prefs.notes = try dk.profile.notesFrom(arena, t.params.get("notes") orelse "");
        if (std.mem.eql(u8, t.params.get("action") orelse "", "suggest")) {
            var asked: std.ArrayList([]const u8) = .empty;
            for (try store.list(arena)) |listed| {
                if (asked.items.len >= 30) break;
                const saved = try store.load(arena, &listed.id) orelse continue;
                for (saved.turns) |turn| if (asked.items.len < 30) try asked.append(arena, if (turn.asked.len > 0) turn.asked else turn.question);
            }
            if (asked.items.len == 0 or services.answers == null) {
                view.note = "There are no saved questions to learn from yet.";
            } else if (services.answers.?.suggestNotes(arena, asked.items)) |lines| {
                prefs.notes = try dk.profile.notesFrom(arena, try std.fmt.allocPrint(arena, "{s}\n{s}", .{ t.params.get("notes") orelse "", lines }));
                view.note = "Suggested lines were added below. Nothing is kept until you press Save.";
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => view.note = "The model could not be asked just now.",
            }
        } else {
            dk.profile.save(store.io, arena, path, prefs) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Io => return plain(.service_unavailable, "the settings could not be saved\n"),
            };
            view.note = "Saved.";
        }
    }
    view.profile = prefs;
    for (&view.modes, 0..) |*m, i| m.* = allowsMode(services, @fromBackingInt(@intCast(i)));
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeSettings(&aw.writer, view) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// Where the files of this visitor's chats are kept; null for those who may not attach any.
fn filesDir(arena: Allocator, services: Services) error{OutOfMemory}!?[]const u8 {
    if (services.user) |u| if (!u.upload) return null;
    const store = try chatStore(arena, services) orelse return null;
    return try std.fmt.allocPrint(arena, "{s}.files", .{store.dir});
}

/// Only an administrator puts a file into the library, and only where a folder for that is set.
fn mayKeep(services: Services) bool {
    if (services.library_folder.len == 0) return false;
    return if (services.user) |u| u.admin else services.is_owner;
}

/// Speaking a question costs the model's time and more bytes than a question does: for those signed in only.
fn mayDictate(services: Services) bool {
    return services.user != null or services.is_owner;
}

/// Half a minute of 16 kHz, 16-bit mono sound and its header.
const max_recording_bytes = 30 * 16000 * 2 + 1024;

/// `/chat/dictate`: the words spoken in a WAV recording (POST, the file as the body). The recording is not kept.
fn chatDictate(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (method != .POST) return plain(.method_not_allowed, "use POST\n");
    if (try chatRefused(arena, services)) |r| return r;
    if (!mayDictate(services)) return plain(.forbidden, "log in to dictate\n");
    const wav = caller.body;
    if (wav.len < 44 or !std.mem.startsWith(u8, wav, "RIFF") or !std.mem.eql(u8, wav[8..12], "WAVE")) return plain(.bad_request, "not a WAV recording\n");
    if (wav.len > max_recording_bytes) return plain(.payload_too_large, "the recording is too long\n");
    const words = services.answers.?.transcribe(arena, wav) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => plain(.service_unavailable, "the model is busy; try again in a minute\n"),
        else => plain(.service_unavailable, "the model could not take down the recording\n"),
    };
    return .{ .status = .ok, .content_type = "text/plain; charset=utf-8", .body = words, .headers = headersWith(arena, &.{no_store}) };
}

/// Back to the chat `talk` with these files.
fn chatWithFiles(arena: Allocator, talk: []const u8, files: []const []const u8, extra: []const u8) error{OutOfMemory}!Response {
    const id = if (dk.chats.Store.validId(talk)) talk else "";
    return redirectTo(arena, try std.fmt.allocPrint(arena, "/chat?talk={s}&files={s}{s}", .{ id, try std.mem.join(arena, ",", files), extra }));
}

/// `/chat/attach`: keeps the uploaded file with this visitor's chats (POST, multipart `file`, `talk`, `files`).
fn chatAttach(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (method != .POST) return plain(.method_not_allowed, "use POST\n");
    if (try chatRefused(arena, services)) |r| return r;
    const dir = try filesDir(arena, services) orelse return htmlError(arena, .forbidden, "Forbidden", "Log in with an account that may attach files.");
    const store = (try chatStore(arena, services)).?;
    const boundary = multipart.boundaryOf(caller.content_type orelse "") orelse return plain(.bad_request, "the form could not be read\n");
    const parts = try multipart.parts(arena, caller.body, boundary) orelse return plain(.bad_request, "the form could not be read\n");
    var files: std.ArrayList([]const u8) = .empty;
    try files.appendSlice(arena, try dk.attachments.refs(arena, multipart.field(parts, "files") orelse ""));
    for (parts) |part| {
        if (!std.mem.eql(u8, part.name, "file")) continue;
        const name = part.filename orelse continue;
        if (name.len == 0) continue;
        if (files.items.len >= dk.attachments.max_per_chat) return htmlError(arena, .bad_request, "Too many files", "A chat takes five files at a time; remove one first.");
        const limits: dk.attachments.Limits = if (services.user) |u| .{ .files = u.max_files, .bytes = @as(u64, u.max_mb) * 1024 * 1024 } else .{};
        const ref = dk.attachments.add(store.io, arena, dir, name, part.data, limits) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unsupported => htmlError(arena, .bad_request, "Not attached", "Attach a text, Markdown, SVG, PNG or JPEG file."),
            error.TooLarge => htmlError(arena, .payload_too_large, "Not attached", "That file is larger than 10 MB."),
            error.TooMany => htmlError(arena, .bad_request, "Not attached", "You have as many attached files as you may; delete old chats to free some."),
            error.Full => htmlError(arena, .payload_too_large, "Not attached", "Your attached files would take more space than your account allows. Delete old chats to free some."),
            error.Io => htmlError(arena, .service_unavailable, "Not attached", "The file could not be saved."),
        };
        try files.append(arena, ref);
    }
    return chatWithFiles(arena, multipart.field(parts, "talk") orelse "", files.items, "");
}

/// `/chat/keep`: an administrator copies an attached file into the library folder (POST `id`, `talk`, `files`).
fn chatKeep(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (method != .POST) return plain(.method_not_allowed, "use POST\n");
    const dir = try filesDir(arena, services) orelse return plain(.forbidden, "log in first\n");
    if (!mayKeep(services)) return plain(.forbidden, "only an administrator adds files to the library\n");
    const store = (try chatStore(arena, services)).?;
    const t = query.parseTarget(arena, try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")})) catch return plain(.bad_request, "the form could not be read\n");
    const file = try dk.attachments.load(store.io, arena, dir, t.params.get("id") orelse "") orelse return htmlError(arena, .not_found, "Not found", "That file is no longer there.");
    _ = dk.attachments.keep(store.io, arena, services.library_folder, file) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => blk: {
            std.log.warn("cannot copy an attached file into {f}: {t}", .{ std.zig.fmtString(services.library_folder), e });
            break :blk htmlError(arena, .service_unavailable, "Not added", "The file could not be copied into the library folder.");
        },
    };
    return chatWithFiles(arena, t.params.get("talk") orelse "", try dk.attachments.refs(arena, t.params.get("files") orelse ""), "&kept=1");
}

/// `/chat/file?id=`: one of this visitor's own attached files. Text of any kind is sent as plain text, never as a page.
fn chatFile(arena: Allocator, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const dir = try filesDir(arena, services) orelse return htmlError(arena, .not_found, "Not found", "No such file.");
    const store = (try chatStore(arena, services)).?;
    const file = try dk.attachments.load(store.io, arena, dir, params.get("id") orelse "") orelse return htmlError(arena, .not_found, "Not found", "No such file.");
    const kind: []const u8 = switch (file.kind) {
        .png => "image/png",
        .jpg => "image/jpeg",
        .txt, .md, .svg => "text/plain; charset=utf-8",
    };
    return .{ .status = .ok, .content_type = kind, .body = file.data, .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
}

fn chatRefused(arena: Allocator, services: Services) error{OutOfMemory}!?Response {
    if (services.chat_off) return try htmlError(arena, .service_unavailable, "Chat is off", "The chat is turned off. An administrator can turn it on again on the AI models page. Search works as usual, and saved chats are kept.");
    if (services.answers == null) return try htmlError(arena, .not_found, "Not found", "This server does not write answers.");
    if (services.user) |u| if (!u.chat) return try htmlError(arena, .forbidden, "Forbidden", "Your account may search, but not use the chat.");
    if (services.scope.none()) {
        if (services.user == null and services.accounts != null) return try redirectTo(arena, "/login");
        return try htmlError(arena, .not_found, "Not found", "This server does not write answers for you.");
    }
    return null;
}

fn redirectTo(arena: Allocator, location: []const u8) error{OutOfMemory}!Response {
    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = location }, no_store }) };
}

/// `/chat`: a question and its answer, after those before it (`talk`). A plain form that needs no script.
/// What of a research project is read for a question, before the rest of the library: the sources that share its
/// words (the passage kept, or that part of the document, and the person's note), and two of its written files.
fn projectPassages(arena: Allocator, searcher: dk.search.Searcher, services: Services, store: *dk.projects.Store, id: []const u8, project: dk.projects.Project, question: []const u8) error{OutOfMemory}![]const dk.answer.Passage {
    var out: std.ArrayList(dk.answer.Passage) = .empty;
    const from = try std.fmt.allocPrint(arena, "saved in the research project {s}", .{project.title});
    for (try dk.projects.relevant(arena, project, question, 5)) |s| {
        var text: []const u8 = s.passage;
        // A document saved without a passage is read where the question's words are, if this caller may see it.
        if (text.len == 0 and std.mem.startsWith(u8, s.href, "/doc/") and s.href.len >= 37) {
            if (visibleDocument(arena, searcher, services, s.href[5..37])) |hit| text = try dk.attachments.excerpt(arena, documentText(arena, services, hit.id), question);
        }
        if (s.note.len > 0) text = try std.fmt.allocPrint(arena, "{s}\n\nThe user's note on this source: {s}", .{ text, s.note });
        if (text.len == 0) continue;
        try out.append(arena, .{ .title = if (s.cite.len > 0) s.cite else s.title, .source = from, .origin = "mine", .view_url = if (s.href.len > 0) s.href else try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}), .text = text });
    }
    const words = try dk.projects.questionWords(arena, question);
    var files: usize = 0;
    for (project.files) |f| {
        if (files == 2) break;
        const kind = dk.projects.fileKind(f.name) orelse continue;
        const said = try projectWords(arena, store, id, f.id, kind);
        if (said.len == 0) continue;
        if (dk.projects.matching(said, words) == 0 and dk.projects.matching(f.name, words) == 0) continue;
        files += 1;
        try out.append(arena, .{ .title = f.name, .source = from, .origin = "mine", .view_url = try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1", .{ id, f.id }), .text = try dk.attachments.excerpt(arena, said, question) });
    }
    return out.items;
}

/// The sources and written files of a project that hold every word of `find`.
fn findInProject(arena: Allocator, store: *dk.projects.Store, id: []const u8, project: dk.projects.Project, find: []const u8) error{OutOfMemory}![]const projectspage.Found {
    var out: std.ArrayList(projectspage.Found) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, find, " \t\r\n");
    while (it.next()) |w| {
        if (words.items.len < 8) try words.append(arena, w);
    }
    if (words.items.len == 0) return out.items;
    for (project.sources) |s| {
        const all = try std.mem.join(arena, " \n", &.{ s.title, s.cite, s.passage, s.note });
        if (dk.projects.matching(all, words.items) != words.items.len) continue;
        try out.append(arena, .{ .name = if (s.cite.len > 0) s.cite else s.title, .href = if (s.href.len > 0) s.href else try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}), .snippet = around(all, words.items[0]) });
    }
    for (project.notes) |n| {
        const all = try std.mem.join(arena, " \n", &.{ n.title, n.text });
        if (dk.projects.matching(all, words.items) != words.items.len) continue;
        try out.append(arena, .{ .name = n.title, .href = try std.fmt.allocPrint(arena, "/projects?id={s}&note={d}", .{ id, n.id }), .snippet = around(all, words.items[0]) });
    }
    for (project.files) |f| {
        const kind = dk.projects.fileKind(f.name) orelse continue;
        const said = try projectWords(arena, store, id, f.id, kind);
        if (said.len == 0) continue;
        if (dk.projects.matching(said, words.items) != words.items.len) continue;
        try out.append(arena, .{ .name = f.name, .href = try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1", .{ id, f.id }), .snippet = around(said, words.items[0]) });
    }
    return out.items;
}

/// The text near the first place `word` stands, cut between characters.
fn around(text: []const u8, word: []const u8) []const u8 {
    const at = std.ascii.findIgnoreCase(text, word) orelse return "";
    var from = at -| 80;
    var to = @min(text.len, at + 160);
    while (from > 0 and (text[from] & 0xC0) == 0x80) from -= 1;
    while (to < text.len and (text[to] & 0xC0) == 0x80) to += 1;
    return text[from..to];
}

fn chatPage(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    if (try chatRefused(arena, services)) |r| return r;
    var chat = try chatAsk(arena, searcher, services, services.answers.?, params);
    if (params.get("kept") != null) chat.note = "Added to your library folder. It can be searched after that folder's source is next imported.";
    if (try chatStore(arena, services)) |st| {
        const listed = try st.list(arena);
        const past = try arena.alloc(html.Past, listed.len);
        for (listed, past) |*l, *p| p.* = .{ .id = try arena.dupe(u8, &l.id), .title = l.title, .updated = l.updated };
        chat.past = past;
        chat.saving = true;
        if (services.user) |u| chat.user = u.name;
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeChat(&aw.writer, chat) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

/// The answer's words, sent on as lines of JSON: `{"s":status}`, `{"t":words}`, then `{"talk":id}` or `{"note":why}`.
const LiveWords = struct {
    arena: Allocator,
    out: LiveOut,

    fn line(self: *LiveWords, value: anytype) error{Gone}!void {
        const text = std.fmt.allocPrint(self.arena, "{f}\n", .{std.json.fmt(value, .{})}) catch return error.Gone;
        try self.out.send(self.out.ctx, text);
    }
    fn status(self: *LiveWords, what: []const u8) void {
        self.line(.{ .s = what }) catch {};
    }
    fn take(ctx: *anyopaque, piece: []const u8) error{Gone}!void {
        const self: *LiveWords = @ptrCast(@alignCast(ctx));
        try self.line(.{ .t = piece });
    }
};

const LiveChat = struct {
    arena: Allocator,
    searcher: dk.search.Searcher,
    services: Services,
    params: query.Params,

    fn run(ctx: *anyopaque, out: LiveOut) void {
        const self: *LiveChat = @ptrCast(@alignCast(ctx));
        var words: LiveWords = .{ .arena = self.arena, .out = out };
        words.status("Searching your documents…");
        var services = self.services;
        services.live = out;
        const chat = chatAsk(self.arena, self.searcher, services, services.answers.?, self.params) catch {
            words.line(.{ .note = "The server ran out of memory." }) catch {};
            return;
        };
        // A question that got no answer is left in `asked`; otherwise the page shows the exchange that was kept.
        if (chat.asked == null) if (chat.talk) |id| {
            words.line(.{ .talk = id }) catch {};
            return;
        };
        words.line(.{ .note = chat.note orelse "No answer could be written." }) catch {};
    }
};

/// `/chat/live`: the question of `/chat`, answered as it is written, for the script on that page. The page then loads
/// the finished exchange, which is not asked again.
fn chatLive(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    if (try chatRefused(arena, services)) |r| return r;
    const live = try arena.create(LiveChat);
    live.* = .{ .arena = arena, .searcher = searcher, .services = services, .params = params };
    return .{ .status = .ok, .content_type = "application/x-ndjson; charset=utf-8", .body = "", .live = .{ .ctx = live, .run = LiveChat.run }, .headers = headersWith(arena, &.{ no_store, .{ .name = "x-accel-buffering", .value = "no" } }) };
}

/// The store of this visitor's research projects: an account's own, or the owner's. Others keep none.
fn projectStore(arena: Allocator, services: Services) error{OutOfMemory}!?*dk.projects.Store {
    if (services.user) |u| if (services.accounts) |a| return try a.projectStore(arena, u);
    return if (services.is_owner) services.projects else null;
}

/// The document `hex` names, if this caller may see it.
fn visibleDocument(arena: Allocator, searcher: dk.search.Searcher, services: Services, hex: []const u8) ?dk.search.Hit {
    var id: dk.document.Id = undefined;
    if (hex.len != 2 * @sizeOf(dk.document.Id)) return null;
    _ = std.fmt.hexToBytes(&id, hex) catch return null;
    const hit = (searcher.info(arena, id) catch return null) orelse return null;
    if (!services.scope.allows(hit.connector) or hitBlocked(services, hit)) return null;
    if (services.safe and !(searcher.visible(arena, id, true) catch false)) return null;
    return hit;
}

fn documentText(arena: Allocator, services: Services, id: dk.document.Id) []const u8 {
    const store = services.content orelse return "";
    return store.get(arena, id) catch "";
}

/// A source made from a citation: what is here, else at a peer, else only what was typed.
fn sourceFromCitation(arena: Allocator, searcher: dk.search.Searcher, services: Services, typed: []const u8) error{OutOfMemory}!struct { source: dk.projects.Source, found: bool } {
    var source: dk.projects.Source = .{ .id = 0, .title = typed, .cite = typed };
    const c = (try dk.cited.parse(arena, typed)) orelse if (try dk.citelink.at(arena, typed)) |l| dk.cited.Cite{ .legal = l } else return .{ .source = source, .found = false };
    if (!services.scope.none()) {
        var q: dk.search.Query = .{ .text = "" };
        try limitQuery(arena, &q, services);
        const targets = try citedTargets(arena, searcher, services, q, c);
        if (targets.len > 0) {
            const t = targets[0];
            source.title = dk.titles.forCitation(t.hit.title orelse typed);
            source.href = try citedHref(arena, t);
            source.from = t.hit.connector;
            if (t.at) |at| source.passage = dk.projects.excerpt(documentText(arena, services, t.hit.id), at);
            return .{ .source = source, .found = true };
        }
        const elsewhere = try citedAtPeers(arena, services, typed);
        if (elsewhere.items.len > 0) {
            source.title = elsewhere.items[0].title;
            source.href = elsewhere.items[0].href;
            source.from = elsewhere.items[0].source;
            return .{ .source = source, .found = true };
        }
    }
    return .{ .source = source, .found = false };
}

fn seeOther(arena: Allocator, to: []const u8) error{OutOfMemory}!Response {
    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = try arena.dupe(u8, to) }, no_store }) };
}

fn projectFailure(arena: Allocator, e: dk.projects.Error) error{OutOfMemory}!Response {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => htmlError(arena, .not_found, "Not found", "That project, group or source is not there."),
        error.Empty => htmlError(arena, .bad_request, "Bad request", "A name or a citation is needed."),
        error.TooMany => htmlError(arena, .payload_too_large, "Full", "That would be more than a project can hold."),
        error.Io => htmlError(arena, .service_unavailable, "Not saved", "The project could not be written."),
    };
}

/// `/projects`: research projects (docs/decisions/0116). The sign-in cookie is `SameSite=Lax`, so another site's
/// form does not carry it.
fn projectsPage(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to keep research projects.");
    if (method == .POST) {
        if (services.cross_site) return htmlError(arena, .forbidden, "Not allowed", "That form came from another site.");
        const form = query.parseForm(arena, std.mem.trimEnd(u8, caller.body, "\r\n")) catch return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        return projectAction(arena, searcher, services, store, form);
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    const id = params.get("id") orelse "";
    if (params.get("doc")) |hex| {
        const hit = visibleDocument(arena, searcher, services, hex) orelse return htmlError(arena, .not_found, "Not found", "No such document.");
        const at = std.fmt.parseInt(usize, params.get("at") orelse "0", 10) catch 0;
        const title = hit.title orelse hit.url orelse "(untitled)";
        const projects = try store.list(arena);
        const chosen_id: []const u8 = if (dk.projects.Store.validId(id)) id else if (projects.len > 0) try arena.dupe(u8, &projects[0].id) else "";
        const cite: []const u8 = if (try dk.citelink.at(arena, title)) |c| title[0..c.len] else "";
        const passage = if (at > 0) dk.projects.excerpt(documentText(arena, services, hit.id), at) else "";
        projectspage.writeSave(&aw.writer, .{ .doc = hex, .at = at, .title = title, .cite = cite, .passage = passage }, projects, try store.load(arena, chosen_id), chosen_id) catch return error.OutOfMemory;
    } else if (id.len > 0) {
        const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
        if (std.mem.eql(u8, params.get("format") orelse "", "md")) {
            return .{ .status = .ok, .content_type = "text/markdown; charset=utf-8", .body = try dk.projects.markdown(arena, project), .headers = headersWith(arena, &.{ .{ .name = "content-disposition", .value = try dk.originals.dispositionFor(arena, false, try std.fmt.allocPrint(arena, "{s}.md", .{project.title})) }, no_store }) };
        }
        const notice: ?[]const u8 = if (params.get("missing") != null) "No document was found for that citation, here or at a peer. It was kept as you typed it." else null;
        const find = params.get("find") orelse "";
        const rendered = try arena.alloc([]const u8, project.notes.len);
        for (project.notes, rendered) |n, *r| r.* = dk.render.note(arena, n.text) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => "<p class=\"muted\">This note cannot be shown formatted; see the raw Markdown.</p>",
        };
        var shown: projectspage.Notes = .{ .rendered = rendered, .open = std.fmt.parseInt(u32, params.get("note") orelse "0", 10) catch 0, .parent = std.fmt.parseInt(u32, params.get("parent") orelse "0", 10) catch 0, .editing = params.get("edit") != null };
        // What the right side shows: what was asked for, else the first note, else the sources.
        const view = params.get("view") orelse "";
        if (project.note(shown.open) != null) {
            shown.view = .note;
        } else if (std.mem.eql(u8, view, "new")) {
            shown.view = .new;
        } else if (std.mem.eql(u8, view, "tools")) {
            shown.view = .tools;
        } else if (!std.mem.eql(u8, view, "sources") and notice == null) for (project.notes) |n| {
            if (n.parent != 0) continue;
            shown.open = n.id;
            shown.view = .note;
            break;
        };
        projectspage.writeProject(&aw.writer, id, project, shown, hasDictionaries(services), notice, find, try findInProject(arena, store, id, project, find[0..@min(find.len, 200)])) catch return error.OutOfMemory;
    } else projectspage.writeList(&aw.writer, try store.list(arena)) catch return error.OutOfMemory;
    var resp = htmlResponse(arena, .ok, aw.written());
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// `/authorities`: a table of authorities from a draft (docs/decisions/0117). For those who may keep projects.
fn authoritiesPage(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to make a table of authorities.");
    const toa = dk.toa;
    var aw: std.Io.Writer.Allocating = .init(arena);
    var style_id: []const u8 = params.get("style") orelse "michigan";
    var notice: ?[]const u8 = null;
    var typed: ?[]const u8 = null;
    if (method == .POST) {
        if (services.cross_site) return htmlError(arena, .forbidden, "Not allowed", "That form came from another site.");
        if (multipart.boundaryOf(caller.content_type orelse "")) |boundary| {
            const parts = try multipart.parts(arena, caller.body, boundary) orelse return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
            style_id = multipart.field(parts, "style") orelse "michigan";
            const style = switch (try styleNamed(arena, store, style_id)) {
                .style => |s| s,
                .refused => |r| return r,
            };
            const data = for (parts) |part| {
                if (std.mem.eql(u8, part.name, "file")) break part.data;
            } else "";
            // A Word file gets the table and the marks put into it; its page numbers come from a PDF of it.
            const word = std.mem.startsWith(u8, data, "PK");
            var pdf = data;
            if (word) {
                pdf = for (parts) |part| {
                    if (std.mem.eql(u8, part.name, "pdf") and part.data.len > 0) break part.data;
                } else "";
                if (pdf.len == 0) if (services.docserver) |ds| {
                    pdf = try services.draft_pdf(arena, store.io, @constCast(ds), data) orelse return htmlError(arena, .service_unavailable, "Not converted", "The document server did not make a PDF of the file. Save one from your word processor and give both.");
                };
                if (pdf.len == 0) return htmlError(arena, .bad_request, "A PDF is needed too", "A Word file does not say where its pages break. Save a PDF of it from your word processor and give both.");
            }
            if (!std.mem.startsWith(u8, pdf, "%PDF-")) return htmlError(arena, .bad_request, "Not a PDF", "Give the draft as a Word file (.docx) or a PDF.");
            const first = std.fmt.parseInt(usize, std.mem.trim(u8, multipart.field(parts, "first") orelse "1", " "), 10) catch 1;
            const pages = toa.pdfPages(arena, store.io, store.dir, pdf) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unreadable => htmlError(arena, .bad_request, "Not read", "The PDF could not be read: it may be damaged or locked, or pdftotext (poppler-utils) is not installed."),
                error.Io => htmlError(arena, .service_unavailable, "Not read", "The draft could not be written to be read."),
            };
            const entries = try toa.table(arena, style, pages, first);
            if (word) {
                const made = dk.toaword.apply(arena, store.io, store.dir, style, data, .{ .paged = entries }) catch |e| return wordFailure(arena, e);
                if (made.rows.len == 0) return htmlError(arena, .bad_request, "Nothing found", "No citation was found in the file.");
                if (made.rows.len > max_review_rows) return htmlError(arena, .payload_too_large, "Too many", "The draft cites more authorities than can be reviewed at once. Give it as a PDF.");
                const token = keepDraft(arena, store.io, store.dir, data) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => htmlError(arena, .service_unavailable, "Not read", "The draft could not be held for review."),
                };
                const texts = try arena.alloc(Asked, made.rows.len);
                for (made.rows, texts) |row, *t| t.* = .{ .text = row.text, .case = holdsCases(style, row.section) };
                toapage.writeWordReview(&aw.writer, style, style_id, token, made.rows, try checkAuthorities(arena, store.io, searcher, services, texts)) catch return error.OutOfMemory;
            } else {
                const texts = try arena.alloc(Asked, entries.len);
                for (entries, texts) |e, *t| t.* = .{ .text = e.text, .case = holdsCases(style, e.section) };
                toapage.writeReview(&aw.writer, arena, style, style_id, entries, try checkAuthorities(arena, store.io, searcher, services, texts), try toa.draftText(arena, style, entries)) catch return error.OutOfMemory;
            }
            var resp = htmlResponse(arena, .ok, aw.written());
            resp.headers = headersWith(arena, &.{no_store});
            return resp;
        }
        const form = query.parseRows(arena, std.mem.trimEnd(u8, caller.body, "\r\n")) catch return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const action = form.get("action") orelse "";
        if (std.mem.eql(u8, action, "make-word")) return makeWord(arena, store, form);
        const name = std.mem.trim(u8, form.get("name") orelse "", " ");
        if (std.mem.eql(u8, action, "make")) {
            const style = switch (try styleNamed(arena, store, form.get("style") orelse "")) {
                .style => |s| s,
                .refused => |r| return r,
            };
            var line: []const u8 = "";
            const rows = toa.rowsOf(arena, style, form.get("table") orelse "", &line) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.BadLine => htmlError(arena, .bad_request, "Not made", try std.fmt.allocPrint(arena, "This line is under no section of the style; go back and put it under one: {s}", .{line})),
            };
            return .{ .status = .ok, .content_type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .body = try toa.docx(arena, style, rows), .headers = headersWith(arena, &.{ .{ .name = "content-disposition", .value = "attachment; filename=\"table-of-authorities.docx\"" }, no_store }) };
        }
        if (std.mem.eql(u8, action, "delete-style")) {
            if (!try toa.deleteStyle(arena, store.io, store.dir, name)) return htmlError(arena, .not_found, "Not found", "No such style.");
            return seeOther(arena, "/authorities");
        }
        if (!std.mem.eql(u8, action, "save-style")) return htmlError(arena, .bad_request, "Bad request", "Nothing to do.");
        typed = form.get("toml") orelse "";
        var why: []const u8 = "";
        if (toa.parseStyle(arena, typed.?, &why)) |_| {
            toa.saveStyle(arena, store.io, store.dir, name, typed.?) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.BadName => htmlError(arena, .bad_request, "Not saved", "A style's name is letters, numbers, spaces, - and _."),
                error.TooMany => htmlError(arena, .payload_too_large, "Not saved", "The style is too long, or you have too many."),
                error.Io => htmlError(arena, .service_unavailable, "Not saved", "The style could not be written."),
            };
            style_id = try std.fmt.allocPrint(arena, "own:{s}", .{name});
            notice = "Saved. It is in the list of styles.";
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadStyle => notice = try std.fmt.allocPrint(arena, "Not saved: {s}", .{why}),
        }
    }
    const text = typed orelse try toa.styleText(arena, store.io, store.dir, style_id) orelse toa.builtins[0].text;
    toapage.writeStart(&aw.writer, services.docserver != null, try toa.listStyles(arena, store.io, store.dir), style_id, text, notice) catch return error.OutOfMemory;
    var resp = htmlResponse(arena, .ok, aw.written());
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// The most rows a Word draft's review shows, and the most authorities looked up and for how long.
const max_review_rows = 500;
const max_checked = 200;
const check_seconds = 20;

const Asked = struct { text: []const u8, case: bool };

fn holdsCases(style: dk.toa.Style, section: usize) bool {
    if (section >= style.sections.len) return false;
    for (style.sections[section].holds) |k| if (std.mem.eql(u8, k, "cases")) return true;
    return false;
}

/// A volume, a reporter and a page.
fn reporterForm(text: []const u8) bool {
    if (text.len < 5 or text.len > 48) return false;
    const first = std.mem.indexOfScalar(u8, text, ' ') orelse return false;
    const last = std.mem.lastIndexOfScalar(u8, text, ' ').?;
    if (first == last) return false;
    for ([_][]const u8{ text[0..first], text[last + 1 ..] }) |number| {
        if (number.len == 0) return false;
        for (number) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return std.mem.indexOfAny(u8, text, ",;:()\"") == null;
}

/// Whether each authority is in the library here. Peers are not asked: what a draft cites stays on this machine.
fn checkAuthorities(arena: Allocator, io: std.Io, searcher: dk.search.Searcher, services: Services, texts: []const Asked) error{OutOfMemory}![]const toapage.Check {
    const out = try arena.alloc(toapage.Check, texts.len);
    @memset(out, .{});
    if (services.scope.none()) return out;
    var base: dk.search.Query = .{ .text = "" };
    try limitQuery(arena, &base, services);
    const started = std.Io.Clock.awake.now(io).toSeconds();
    for (texts, out, 0..) |entry, *check, n| {
        if (n >= max_checked or std.Io.Clock.awake.now(io).toSeconds() - started > check_seconds) break;
        const asked = toapage.lookFor(entry.text);
        const c = (try dk.cited.parse(arena, asked)) orelse
            if (try dk.citelink.at(arena, asked)) |l| dk.cited.Cite{ .legal = l } else
            // `459 Mich 23`: a reporter written without full stops is known to be one only because a case gave it.
            if (entry.case and reporterForm(asked)) dk.cited.Cite{ .legal = .{ .phrase = asked, .len = asked.len, .statute = false } } else continue;
        const targets = try citedTargets(arena, searcher, services, base, c);
        check.* = if (targets.len > 0) .{ .state = .found, .href = try citedHref(arena, targets[0]) } else .{ .state = .missing };
    }
    return out;
}

const pending_name = "toa-pending.docx";

/// Holds a Word draft while its rows are reviewed, one for each account, and says which it is.
fn keepDraft(arena: Allocator, io: std.Io, dir: []const u8, data: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const path = try std.fmt.allocPrint(arena, "{s}/" ++ pending_name, .{dir});
    const f = try cwd.createFile(io, path, .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
    defer f.close(io);
    try f.setPermissions(io, std.Io.File.Permissions.fromMode(0o600));
    try f.writePositionalAll(io, data, 0);
    return draftToken(arena, data);
}

fn draftToken(arena: Allocator, data: []const u8) error{OutOfMemory}![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(digest[0..16].*, .lower));
}

fn wordFailure(arena: Allocator, e: dk.toaword.Error) error{OutOfMemory}!Response {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotWord => htmlError(arena, .bad_request, "Not read", "That is not a Word file (.docx) that can be read."),
        error.TooLarge => htmlError(arena, .payload_too_large, "Too large", "The Word file unpacks to more than can be read."),
        error.Io => htmlError(arena, .service_unavailable, "Not read", "The draft could not be written to be read."),
    };
}

/// The Word file made from the draft held for review and what the person decided about its rows.
fn makeWord(arena: Allocator, store: *dk.projects.Store, form: query.Params) error{OutOfMemory}!Response {
    const toa = dk.toa;
    const style = switch (try styleNamed(arena, store, form.get("style") orelse "")) {
        .style => |s| s,
        .refused => |r| return r,
    };
    const path = try std.fmt.allocPrint(arena, "{s}/" ++ pending_name, .{store.dir});
    const gone = "The draft is no longer held here. Give it again.";
    const data = std.Io.Dir.cwd().readFileAlloc(store.io, path, arena, .limited(64 * 1024 * 1024)) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else htmlError(arena, .not_found, "Give it again", gone);
    };
    if (!std.mem.eql(u8, try draftToken(arena, data), form.get("token") orelse "")) return htmlError(arena, .not_found, "Give it again", gone);
    const count = std.fmt.parseInt(usize, form.get("rows") orelse "", 10) catch 0;
    if (count == 0 or count > max_review_rows) return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
    // The form's fields by name, so that each row is not a search through them all.
    var fields: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (form.pairs) |pair| try fields.put(arena, pair.name, pair.value);
    const edits = try arena.alloc(dk.toaword.Edit, count);
    for (edits, 0..) |*edit, i| {
        const of = struct {
            fn get(a: Allocator, m: *const std.StringHashMapUnmanaged([]const u8), name: []const u8, n: usize) error{OutOfMemory}![]const u8 {
                return m.get(try std.fmt.allocPrint(a, "{s}{d}", .{ name, n })) orelse "";
            }
        }.get;
        const found = try of(arena, &fields, "found", i);
        const text = std.mem.trim(u8, try of(arena, &fields, "text", i), " \t\r\n");
        edit.* = .{
            .found = found,
            .text = if (text.len > 0) text else found,
            .section = std.fmt.parseInt(usize, try of(arena, &fields, "section", i), 10) catch 0,
            .pages = std.mem.trim(u8, try of(arena, &fields, "pages", i), " "),
            .keep = (try of(arena, &fields, "keep", i)).len > 0,
        };
    }
    var line: []const u8 = "";
    const added = toa.rowsOf(arena, style, form.get("added") orelse "", &line) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadLine => htmlError(arena, .bad_request, "Not made", try std.fmt.allocPrint(arena, "This line is under no section of the style; go back and put it under one: {s}", .{line})),
    };
    const made = dk.toaword.apply(arena, store.io, store.dir, style, data, .{ .edits = edits, .added = added }) catch |e| return wordFailure(arena, e);
    std.Io.Dir.cwd().deleteFile(store.io, path) catch {};
    return .{ .status = .ok, .content_type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .body = made.file, .headers = headersWith(arena, &.{ .{ .name = "content-disposition", .value = "attachment; filename=\"draft-with-authorities.docx\"" }, no_store }) };
}

const Styled = union(enum) { style: dk.toa.Style, refused: Response };

fn styleNamed(arena: Allocator, store: *dk.projects.Store, id: []const u8) error{OutOfMemory}!Styled {
    const text = try dk.toa.styleText(arena, store.io, store.dir, id) orelse return .{ .refused = try htmlError(arena, .not_found, "Not found", "No such style.") };
    var why: []const u8 = "";
    const style = dk.toa.parseStyle(arena, text, &why) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadStyle => .{ .refused = try htmlError(arena, .bad_request, "Bad style", "The saved style can no longer be read.") },
    };
    return .{ .style = style };
}

/// The space an account's project files may take: its own limit, or 2 GB for the owner.
pub const Editing = struct { url: []const u8, folder: []const u8 };

/// The editor's shared folder is open to whoever uses the editor, so only the owner and admins may send files there.
fn editorFor(services: Services) ?Editing {
    const may = if (services.user) |u| u.admin else services.is_owner;
    return if (may) services.editor else null;
}

/// Every template this caller may choose: dksearch's own, the system's and their own.
fn templateList(arena: Allocator, io: std.Io, system_dir: []const u8, own_dir: []const u8) error{OutOfMemory}![]const projectspage.Template {
    var out: std.ArrayList(projectspage.Template) = .empty;
    for (std.enums.values(dk.templates.Kind)) |kind| {
        const group: []const u8 = if (kind.order() != null) "Service booklets" else "Documents, sheets and slides";
        try out.append(arena, .{ .key = try std.fmt.allocPrint(arena, "k:{t}", .{kind}), .title = kind.title(), .group = group, .file = try std.fmt.allocPrint(arena, "{t}.{s}", .{ kind, kind.extension() }) });
    }
    for (dk.scores.all) |s| try out.append(arena, .{ .key = try std.fmt.allocPrint(arena, "b:{s}", .{s.name}), .title = s.title, .group = "Music", .file = s.name });
    for (try dk.templatestore.list(arena, io, system_dir)) |name| try out.append(arena, .{ .key = try std.fmt.allocPrint(arena, "s:{s}", .{name}), .title = name, .group = "Added for everyone", .file = name, .added = .system });
    for (try dk.templatestore.list(arena, io, own_dir)) |name| try out.append(arena, .{ .key = try std.fmt.allocPrint(arena, "m:{s}", .{name}), .title = name, .group = "Yours", .file = name, .added = .mine });
    return out.items;
}

/// The bytes of the template `key` names, built for `project`.
fn templateBytes(arena: Allocator, io: std.Io, system_dir: []const u8, own_dir: []const u8, key: []const u8, project: ?dk.projects.Project) error{OutOfMemory}!?[]const u8 {
    if (key.len < 3 or key[1] != ':') return null;
    const name = key[2..];
    switch (key[0]) {
        'k' => {
            const kind = std.meta.stringToEnum(dk.templates.Kind, name) orelse return null;
            return try dk.templates.make(arena, kind, project);
        },
        'b' => for (dk.scores.all) |s| {
            if (std.mem.eql(u8, s.name, name)) return s.data;
        },
        's' => return try dk.templatestore.read(arena, io, system_dir, name),
        'm' => return try dk.templatestore.read(arena, io, own_dir, name),
        else => {},
    }
    return null;
}

/// `/templates`: all the templates, with a box to search them; the chosen ones are added to a project, and a person
/// keeps their own here. Only the owner, or an account that manages the server, changes the ones for everyone.
fn templatesPage(arena: Allocator, services: Services, method: http.Method, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to use the templates.");
    const data_dir = services.data_dir orelse return htmlError(arena, .not_found, "Not found", "This server keeps no templates.");
    const system_dir = try std.fmt.allocPrint(arena, "{s}/templates/system", .{data_dir});
    // An account's name has only letters, digits and a few signs, so it is safe as a folder; the owner's is one no account can have.
    const own_dir = try std.fmt.allocPrint(arena, "{s}/templates/users/{s}", .{ data_dir, if (services.user) |u| u.name else "_owner" });
    const can_system = if (services.user) |u| u.manages() else services.is_owner;
    const now = std.Io.Clock.real.now(store.io).toSeconds();
    var notice: ?[]const u8 = null;
    var id = params.get("id") orelse "";
    var search = params.get("q") orelse "";

    if (method == .POST) {
        if (multipart.boundaryOf(caller.content_type orelse "")) |boundary| {
            const parts = try multipart.parts(arena, caller.body, boundary) orelse return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
            id = multipart.field(parts, "id") orelse "";
            const everyone = std.mem.eql(u8, multipart.field(parts, "scope") orelse "", "system");
            if (everyone and !can_system) return htmlError(arena, .forbidden, "Not added", "Only an administrator adds templates for everyone.");
            for (parts) |part| {
                if (!std.mem.eql(u8, part.name, "file")) continue;
                const name = part.filename orelse continue;
                notice = if (dk.templatestore.add(arena, store.io, if (everyone) system_dir else own_dir, name, part.data)) |_| "The template is added." else |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadName => "That file name cannot be used.",
                    error.Unsupported => "That kind of file cannot be a template.",
                    error.TooLarge => "A template may be 20 MB at most.",
                    error.TooMany => "There is room for no more templates.",
                    error.Io => "The template could not be saved.",
                };
            }
        } else {
            const target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
            const form = (query.parseTarget(arena, target) catch return htmlError(arena, .bad_request, "Bad request", "The form could not be read.")).params;
            id = form.get("id") orelse "";
            if (form.get("remove")) |key| {
                if (std.mem.startsWith(u8, key, "m:")) try dk.templatestore.remove(arena, store.io, own_dir, key[2..]);
                if (std.mem.startsWith(u8, key, "s:")) {
                    if (!can_system) return htmlError(arena, .forbidden, "Not removed", "Only an administrator removes templates for everyone.");
                    try dk.templatestore.remove(arena, store.io, system_dir, key[2..]);
                }
                notice = "The template is removed.";
            } else {
                const project = try store.load(arena, id) orelse return htmlError(arena, .bad_request, "Choose a project", "Choose which project to add them to.");
                var added: u32 = 0;
                for (try templateList(arena, store.io, system_dir, own_dir)) |t| {
                    if (form.get(try std.fmt.allocPrint(arena, "t-{s}", .{t.key})) == null) continue;
                    const bytes = try templateBytes(arena, store.io, system_dir, own_dir, t.key, project) orelse continue;
                    _ = store.addFile(arena, id, t.file, bytes, projectSpace(services), now) catch |e| return switch (e) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.TooMany => htmlError(arena, .payload_too_large, "Not added", "Your project files would take more space than your account allows."),
                        else => htmlError(arena, .service_unavailable, "Not added", "A template could not be added."),
                    };
                    added += 1;
                }
                if (added > 0) return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}));
                notice = "Tick the templates to add first.";
            }
        }
        search = "";
    } else if (params.get("get")) |key| {
        const project = try store.load(arena, id);
        for (try templateList(arena, store.io, system_dir, own_dir)) |t| {
            if (!std.mem.eql(u8, t.key, key)) continue;
            const bytes = try templateBytes(arena, store.io, system_dir, own_dir, key, project) orelse break;
            const kind = dk.projects.fileKind(t.file) orelse break;
            return .{ .status = .ok, .content_type = kind.contentType(), .body = bytes, .headers = headersWith(arena, &.{ .{ .name = "content-disposition", .value = try std.fmt.allocPrint(arena, "attachment; filename=\"{s}\"", .{t.file}) }, .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
        }
        return htmlError(arena, .not_found, "Not found", "No such template.");
    }

    var aw: std.Io.Writer.Allocating = .init(arena);
    projectspage.writeTemplates(&aw.writer, try store.list(arena), id, try templateList(arena, store.io, system_dir, own_dir), search, can_system, notice) catch return error.OutOfMemory;
    return htmlResponse(arena, .ok, aw.written());
}

fn projectSpace(services: Services) u64 {
    return if (services.user) |u| @as(u64, u.max_mb) * 1024 * 1024 else 2 * 1024 * 1024 * 1024;
}

/// The words of a project's file, for the file's page: of drawings and text files.
fn fileWords(arena: Allocator, kind: dk.projects.FileKind, data: []const u8) error{OutOfMemory}![]const u8 {
    const words: []const u8 = switch (kind) {
        .svg => try dk.svgtext.extract(arena, data),
        .md, .txt, .gabc => data,
        .byzx => try dk.byzantine.words(arena, data),
        else => "",
    };
    // What is read for references, searched and shown: a longer file is read this far.
    var end = @min(words.len, 512 * 1024);
    while (end > 0 and end < words.len and (words[end] & 0xC0) == 0x80) end -= 1;
    return words[0..end];
}

/// The words of a project's file of any kind that has words; "" of the others.
fn projectWords(arena: Allocator, store: *dk.projects.Store, id: []const u8, n: u32, kind: dk.projects.FileKind) error{OutOfMemory}![]const u8 {
    const office: dk.officetext.Kind = switch (kind) {
        .docx => .docx,
        .odt => .odt,
        .xlsx => .xlsx,
        .ods => .ods,
        .pptx => .pptx,
        .odp => .odp,
        .svg, .md, .txt, .gabc, .byzx => return fileWords(arena, kind, try store.readFile(arena, id, n) orelse return ""),
        .png, .jpg, .pdf, .xcf, .kra, .blend, .fcstd, .musicxml, .mscz => return "",
        .byz => return zippedScoreWords(arena, store, id, n),
    };
    // An office file is unpacked from where it is kept.
    var file = std.Io.Dir.cwd().openFile(store.io, try store.filePath(arena, id, n), .{}) catch return "";
    defer file.close(store.io);
    var archive: dk.ziparchive.Archive = undefined;
    archive.open(arena, store.io, file) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "";
    const got = dk.officetext.extract(arena, &archive, office, 512 * 1024) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "";
    return got.text;
}

/// The words of a zipped Byzantine score: those of the `.byzx` inside it.
fn zippedScoreWords(arena: Allocator, store: *dk.projects.Store, id: []const u8, n: u32) error{OutOfMemory}![]const u8 {
    var file = std.Io.Dir.cwd().openFile(store.io, try store.filePath(arena, id, n), .{}) catch return "";
    defer file.close(store.io);
    var archive: dk.ziparchive.Archive = undefined;
    archive.open(arena, store.io, file) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "";
    for (archive.entries) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".byzx")) continue;
        const json = archive.readEntry(arena, entry, 16 * 1024 * 1024) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "";
        return fileWords(arena, .byzx, json);
    }
    return "";
}

/// The settings for writing drafts: an OnlyOffice server that signs what it sends, or a Collabora server.
fn draftSettings(services: Services) ?dk.docserver.Settings {
    const svc = services.docserver orelse return null;
    if (svc.settings.kind == .collabora) return svc.settings;
    const secret = svc.settings.jwt_secret orelse return null;
    return if (secret.len == 0) null else svc.settings;
}

/// What tokens for drafts are made from: the OnlyOffice secret, else this server's own.
fn draftSecret(svc: *const dk.docserver.Service) []const u8 {
    return svc.settings.jwt_secret orelse &svc.secret;
}

/// The editor page for the draft `file` of project `id` (docs/decisions/0124, 0128).
fn writeDraft(arena: Allocator, services: Services, id: []const u8, file: dk.projects.File, now: i64) error{OutOfMemory}!Response {
    const s = draftSettings(services) orelse return htmlError(arena, .not_found, "Not found", "Writing needs an OnlyOffice server with a JWT secret, or a Collabora server.");
    const user = if (services.user) |u| u.name else "";
    const secret = draftSecret(services.docserver.?);
    const key = dk.drafts.key(secret);
    const target: dk.drafts.Target = .{ .user = user, .project = id, .file = file.id, .expires = now + dk.drafts.token_ttl_seconds };
    const token = try dk.drafts.makeToken(arena, &key, target);
    // The library panel's token is its own: the document server is given the other one, and that one searches nothing.
    const library_key = dk.drafts.libraryKey(secret);
    const library_token = try dk.drafts.makeToken(arena, &library_key, target);
    const page = switch (s.kind) {
        .onlyoffice => blk: {
            const address = try std.fmt.allocPrint(arena, "{s}/draft-server?t={s}", .{ s.public_url, token });
            const session = try dk.drafts.sessionKey(arena, user, id, file.id, file.added, file.round);
            const panel = try std.fmt.allocPrint(arena, "/draft-library/{s}/config.json", .{library_token});
            break :blk try dk.drafts.editorPage(arena, s, address, address, session, file.name, user, panel);
        },
        .collabora => blk: {
            const file_id = try dk.drafts.sessionKey(arena, user, id, file.id, file.added, 0);
            const kind = (dk.docserver.formatOf(file.name) orelse dk.docserver.formats[0]).doc_type;
            const panel = try std.fmt.allocPrint(arena, "/draft-library/{s}/page.html?kind={s}", .{ library_token, kind });
            break :blk try dk.drafts.collaboraPage(arena, s, file_id, token, panel, file.name);
        },
    };
    var r = htmlResponse(arena, .ok, page.html);
    const headers = try arena.alloc(Header, 4);
    headers[0] = .{ .name = "content-security-policy", .value = page.csp };
    headers[1] = no_store;
    headers[2] = .{ .name = "referrer-policy", .value = "no-referrer" };
    headers[3] = .{ .name = "x-content-type-options", .value = "nosniff" };
    r.headers = headers;
    return r;
}

const Draft = struct { store: *dk.projects.Store, space: u64, file: dk.projects.File };

/// The draft a token is for, if the account may still sign in and the file is still one that is written.
fn draftOf(arena: Allocator, services: Services, target: dk.drafts.Target) error{OutOfMemory}!?Draft {
    const store: *dk.projects.Store, const space: u64 = if (target.user.len == 0)
        .{ services.projects orelse return null, 2 * 1024 * 1024 * 1024 }
    else blk: {
        const accounts = services.accounts orelse return null;
        const user = (try accounts.load(arena)).find(target.user) orelse return null;
        if (!user.enabled or user.pending) return null;
        break :blk .{ try accounts.projectStore(arena, user), @as(u64, user.max_mb) * 1024 * 1024 };
    };
    const project = try store.load(arena, target.project) orelse return null;
    const file = project.file(target.file) orelse return null;
    if (!(dk.projects.fileKind(file.name) orelse return null).isWritable()) return null;
    return .{ .store = store, .space = space, .file = file };
}

/// `/draft-server?t=TOKEN`: what OnlyOffice asks while a draft is written. A GET is the draft; a POST says how the
/// editing stands, and with status 2 or 6 where the saved file is.
fn draftServer(arena: Allocator, services: Services, method: http.Method, authorization: ?[]const u8, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const s = draftSettings(services) orelse return htmlError(arena, .not_found, "Not found", "That page does not exist.");
    if (s.kind != .onlyoffice) return htmlError(arena, .not_found, "Not found", "That page does not exist.");
    const refused = struct {
        fn at(a: Allocator) error{OutOfMemory}!Response {
            return apiError(a, .unauthorized, "invalid_token", "the token is missing, expired or not signed by the document server");
        }
    }.at;
    const svc = services.docserver.?;
    const now = svc.now();
    const key = dk.drafts.key(draftSecret(svc));
    const target = try dk.drafts.checkToken(arena, &key, params.get("t") orelse "", now) orelse return refused(arena);
    const draft = try draftOf(arena, services, target) orelse return refused(arena);
    const store = draft.store;
    const file = draft.file;
    if (method != .POST) {
        const data = try store.readFile(arena, target.project, file.id) orelse return refused(arena);
        return .{ .status = .ok, .content_type = "application/octet-stream", .body = data, .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
    }
    const said = try dk.drafts.callback(arena, s.jwt_secret.?, caller.body, authorization) orelse return refused(arena);
    // The document server reads the answer's `error`: anything but 0 and it keeps the changes and says so.
    const answer = struct {
        fn with(a: Allocator, ok: bool) error{OutOfMemory}!Response {
            var r = try jsonResponse(a, .ok, .{ .@"error" = @as(u8, if (ok) 0 else 1) });
            r.headers = headersWith(a, &.{no_store});
            return r;
        }
    }.with;
    // 2: all have left, with changes. 4: all have left without. 6: saved while open.
    if (said.status != 2 and said.status != 4 and said.status != 6) return answer(arena, true);
    // Only the session that is open now may write: an old page saving late would undo what came after it.
    const session = try dk.drafts.sessionKey(arena, target.user, target.project, file.id, file.added, file.round);
    if (!std.mem.eql(u8, said.key, session)) return answer(arena, said.status == 4);
    if (said.status == 4) {
        const same = try store.readFile(arena, target.project, file.id) orelse return refused(arena);
        store.saveDraft(arena, target.project, file.id, same, draft.space, true, 0, now) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return answer(arena, false),
        };
        return answer(arena, true);
    }
    const ext = file.name[(std.mem.lastIndexOfScalar(u8, file.name, '.') orelse 0) + 1 ..];
    if (said.filetype.len > 0 and !std.ascii.eqlIgnoreCase(said.filetype, ext)) return answer(arena, false);
    const url = try dk.drafts.rebase(arena, s.url, said.url) orelse return answer(arena, false);
    const data = try services.draft_fetch(arena, svc.io, url) orelse return answer(arena, false);
    store.saveDraft(arena, target.project, file.id, data, draft.space, said.status == 2, 0, now) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return answer(arena, false),
    };
    return answer(arena, true);
}

/// How far apart the states kept of a draft are when Collabora, which saves by itself often, writes it.
const collabora_versions_apart = 10 * 60;

/// `/wopi/drafts/ID` and `/wopi/drafts/ID/contents` (docs/decisions/0128): what Collabora asks while a draft is
/// written: the file's details, the file, and a POST of the file to keep. The access token names the draft.
fn wopiDraft(arena: Allocator, services: Services, method: http.Method, path: []const u8, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const s = draftSettings(services) orelse return htmlError(arena, .not_found, "Not found", "That page does not exist.");
    if (s.kind != .collabora) return htmlError(arena, .not_found, "Not found", "That page does not exist.");
    const refused = struct {
        fn at(a: Allocator) error{OutOfMemory}!Response {
            return apiError(a, .unauthorized, "invalid_token", "the access token is missing, expired or for another file");
        }
    }.at;
    const svc = services.docserver.?;
    const now = svc.now();
    const key = dk.drafts.key(draftSecret(svc));
    const target = try dk.drafts.checkToken(arena, &key, params.get("access_token") orelse "", now) orelse return refused(arena);
    const draft = try draftOf(arena, services, target) orelse return refused(arena);
    const file = draft.file;
    var id = path["/wopi/drafts/".len..];
    const contents = std.mem.endsWith(u8, id, "/contents");
    if (contents) id = id[0 .. id.len - "/contents".len];
    if (!std.mem.eql(u8, id, try dk.drafts.sessionKey(arena, target.user, target.project, file.id, file.added, 0))) return refused(arena);
    if (method == .POST) {
        if (!contents) return htmlError(arena, .not_found, "Not found", "That page does not exist.");
        draft.store.saveDraft(arena, target.project, file.id, caller.body, draft.space, false, collabora_versions_apart, now) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return apiError(arena, .payload_too_large, "too_large", "the file is too large"),
            else => return apiError(arena, .internal_server_error, "internal_error", "the file could not be saved"),
        };
        var r = try jsonResponse(arena, .ok, .{});
        r.headers = headersWith(arena, &.{no_store});
        return r;
    }
    const data = try draft.store.readFile(arena, target.project, file.id) orelse return refused(arena);
    if (contents) return .{ .status = .ok, .content_type = "application/octet-stream", .body = data, .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
    const who = if (target.user.len > 0) target.user else "owner";
    var r = try jsonResponse(arena, .ok, .{
        .BaseFileName = file.name,
        .Size = data.len,
        .OwnerId = who,
        .UserId = who,
        .UserFriendlyName = who,
        .Version = try std.fmt.allocPrint(arena, "{d}", .{file.version}),
        .UserCanWrite = true,
        .UserCanNotWriteRelative = true,
        .SupportsLocks = false,
        // Whose messages the editor takes: the page it is in. The page puts its own address in the file's.
        .PostMessageOrigin = params.get("origin") orelse "",
    });
    r.headers = headersWith(arena, &.{no_store});
    return r;
}

/// `/draft-library/TOKEN/…` (docs/decisions/0126): the panel beside a draft. The token names the account whose library
/// and project are searched; nothing here changes anything.
fn draftLibrary(arena: Allocator, searcher: dk.search.Searcher, services_in: Services, path: []const u8, params: query.Params) error{OutOfMemory}!Response {
    const gone = struct {
        fn page(a: Allocator) error{OutOfMemory}!Response {
            return htmlError(a, .not_found, "Not found", "That page does not exist.");
        }
    }.page;
    const s = draftSettings(services_in) orelse return gone(arena);
    const rest = path["/draft-library/".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return gone(arena);
    const name = rest[slash + 1 ..];
    const now = services_in.docserver.?.now();
    const key = dk.drafts.libraryKey(draftSecret(services_in.docserver.?));
    const target = try dk.drafts.checkToken(arena, &key, rest[0..slash], now) orelse
        return apiError(arena, .unauthorized, "invalid_token", "the token is missing, expired or wrong");

    var services = services_in;
    if (target.user.len == 0) {
        services.is_owner = true;
        services.keyed = true;
        services.scope = .{};
        services.safe = false;
    } else {
        const accounts = services.accounts orelse return gone(arena);
        const user = (try accounts.load(arena)).find(target.user) orelse return gone(arena);
        if (!user.enabled or user.pending) return gone(arena);
        services.user = user;
        services.keyed = true;
        services.scope = .{ .sources = if (user.allSources()) null else user.sources };
        services.safe = services.safe_default and !user.adult;
    }

    const origin = dk.drafts.originOf(s.url) orelse return gone(arena);
    const policy = try std.fmt.allocPrint(arena, "default-src 'none'; script-src 'self' 'unsafe-eval' {s}; connect-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self'; base-uri 'none'; frame-ancestors 'self' {s}", .{ origin, origin });
    // The document server's plugin script makes its functions with eval; the panel's own puts library words only as text.
    // Framed by the editor, and its configuration read by the editor from the document server's own address.
    const headers = try arena.dupe(Header, &.{
        .{ .name = "content-security-policy", .value = policy },
        .{ .name = "access-control-allow-origin", .value = origin },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        no_store,
    });
    var response: Response = .{ .status = .ok, .content_type = "application/json", .body = "", .headers = headers };
    if (std.mem.eql(u8, name, "config.json")) {
        response.body = try std.fmt.allocPrint(arena, "{{\"name\":\"Library\",\"guid\":\"{s}\",\"version\":\"1.0.0\",\"baseUrl\":\"\",\"variations\":[{{\"url\":\"index.html?kind={s}\",\"type\":\"panel\",\"icons\":[\"icon.svg\",\"icon.svg\"],\"isViewer\":false,\"EditorsSupport\":[\"word\",\"slide\",\"cell\"],\"isVisual\":true,\"isModal\":false,\"isInsideMode\":true,\"initDataType\":\"none\",\"initData\":\"\",\"buttons\":[]}}]}}", .{ dk.drafts.panel_guid, try panelKind(arena, services, target) });
    } else if (std.mem.eql(u8, name, "index.html")) {
        response.content_type = "text/html; charset=utf-8";
        response.body = try std.mem.replaceOwned(u8, arena, @embedFile("draftpanel/panel.html"), "@DOCSERVER@", s.url);
    } else if (std.mem.eql(u8, name, "page.html")) {
        // The same panel on dksearch's own page, beside Collabora: without the OnlyOffice plugin's script.
        response.content_type = "text/html; charset=utf-8";
        response.body = try std.mem.replaceOwned(u8, arena, @embedFile("draftpanel/panel.html"), "<script src=\"@DOCSERVER@/sdkjs-plugins/v1/plugins.js\"></script>\n", "");
    } else if (std.mem.eql(u8, name, "panel.js")) {
        response.content_type = "text/javascript; charset=utf-8";
        response.body = @embedFile("draftpanel/panel.js");
    } else if (std.mem.eql(u8, name, "panel.css")) {
        response.content_type = css_ct;
        response.body = @embedFile("draftpanel/panel.css");
    } else if (std.mem.eql(u8, name, "icon.svg")) {
        response.content_type = "image/svg+xml";
        response.body = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\" viewBox=\"0 0 20 20\" fill=\"none\" stroke=\"#444\" stroke-width=\"1.5\"><path d=\"M3 4h4v13H3zM8 4h4v13H8zM13 5l3-1 3 12-3 1z\"/></svg>";
    } else if (std.mem.eql(u8, name, "find")) {
        response.body = try libraryFind(arena, searcher, services, target, std.mem.trim(u8, params.get("q") orelse "", " \t\r\n\""));
    } else return gone(arena);
    return response;
}

/// Which editor the draft a token names is written in: `word`, `cell` or `slide`.
fn panelKind(arena: Allocator, services: Services, target: dk.drafts.Target) error{OutOfMemory}![]const u8 {
    const draft = try draftOf(arena, services, target) orelse return "word";
    return (dk.docserver.formatOf(draft.file.name) orelse dk.docserver.formats[0]).doc_type;
}

/// What the panel shows for `words`, as JSON: with none, the project's sources; else the Scripture or the document a
/// reference names, and the passages of works that hold the words.
fn libraryFind(arena: Allocator, searcher: dk.search.Searcher, services: Services, target: dk.drafts.Target, words: []const u8) error{OutOfMemory}![]const u8 {
    var items: std.ArrayList(quotepage.Item) = .empty;
    var notice: []const u8 = "";
    if (words.len == 0) {
        const store = try projectStore(arena, services) orelse return "{\"notice\":\"No project.\",\"items\":[]}";
        if (try store.load(arena, target.project)) |project| for (project.sources) |source| {
            const both = source.cite.len > 0 and source.title.len > 0 and !std.mem.eql(u8, source.cite, source.title);
            try items.append(arena, .{
                .heading = if (source.title.len > 0) source.title else source.cite,
                .text = source.passage,
                // A case is cited by its name and where it is; anything else by where it is.
                .cite = if (both and dk.chart.caseName(source.title)) try std.fmt.allocPrint(arena, "{s}, {s}", .{ source.title, source.cite }) else if (source.cite.len > 0) source.cite else source.title,
                .href = source.href,
                .note = source.note,
            });
        };
        if (items.items.len == 0) notice = "This project has no sources yet. Search the library above.";
    } else if (words.len > 200) {
        notice = "That is too long.";
    } else if ((try bibles(arena, services)).any() and try dk.scripture.parseRef(arena, words) != null) {
        var page: quotepage.Page = .{ .ref = words };
        try quoted(arena, searcher, services, &page);
        try items.appendSlice(arena, page.items);
        notice = page.notice;
    } else {
        // The document a citation names comes first.
        if (!services.scope.none()) if (try dk.cited.parse(arena, words)) |c| {
            var q: dk.search.Query = .{ .text = "" };
            try limitQuery(arena, &q, services);
            const label = try dk.cited.label(arena, c, words);
            for (try citedTargets(arena, searcher, services, q, c)) |found| {
                if (items.items.len == 5) break;
                try items.append(arena, .{
                    .heading = found.hit.title orelse label,
                    .text = if (found.at) |at| dk.projects.excerpt(documentText(arena, services, found.hit.id), at) else "",
                    .cite = label,
                    .href = try citedHref(arena, found),
                });
            }
        };
        var page: quotepage.Page = .{ .words = words, .works = true };
        try quoted(arena, searcher, services, &page);
        try items.appendSlice(arena, page.items);
        if (items.items.len == 0) notice = page.notice;
    }
    // Citations mark italics with `*`, which the editor would take as written.
    for (items.items) |*item| item.cite = try std.mem.replaceOwned(u8, arena, item.cite, "*", "");
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .notice = notice, .items = items.items }, .{})});
}

/// The authorities a file names, for adding to the project's sources.
fn citationsIn(arena: Allocator, words: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, try dk.cited.inText(arena, words));
    var why: []const u8 = "";
    const style = dk.toa.parseStyle(arena, dk.toa.builtins[1].text, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadStyle => return out.items,
    };
    for (try dk.toa.table(arena, style, &.{words}, 1)) |entry| {
        if (out.items.len >= 1000) break;
        try out.append(arena, entry.text);
    }
    return out.items;
}

/// `/projects/file`: a file kept in a project. A POST adds one; a GET sends it, or with `view=1` its page.
fn projectFile(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to keep research projects.");
    const now = std.Io.Clock.real.now(store.io).toSeconds();
    if (method == .POST) {
        if (services.cross_site) return htmlError(arena, .forbidden, "Not allowed", "That form came from another site.");
        const boundary = multipart.boundaryOf(caller.content_type orelse "") orelse return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const parts = try multipart.parts(arena, caller.body, boundary) orelse return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const id = multipart.field(parts, "id") orelse "";
        for (parts) |part| {
            if (!std.mem.eql(u8, part.name, "file")) continue;
            const name = part.filename orelse continue;
            _ = store.addFile(arena, id, name, part.data, projectSpace(services), now) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unsupported => htmlError(arena, .bad_request, "Not added", "Add a picture, PDF, Markdown, text, Word or OpenDocument file, or a GIMP, Krita, Blender or FreeCAD one."),
                error.TooLarge => htmlError(arena, .payload_too_large, "Not added", "A file may be 100 MB at most."),
                error.TooMany => htmlError(arena, .payload_too_large, "Not added", "Your project files would take more space than your account allows."),
                error.NotFound => htmlError(arena, .not_found, "Not found", "That project is not there."),
                else => htmlError(arena, .service_unavailable, "Not added", "The file could not be saved."),
            };
        }
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}));
    }
    const id = params.get("id") orelse "";
    const n = std.fmt.parseInt(u32, params.get("n") orelse "0", 10) catch 0;
    const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
    const file = project.file(n) orelse return htmlError(arena, .not_found, "Not found", "That file is not there.");
    const kind = dk.projects.fileKind(file.name) orelse return htmlError(arena, .not_found, "Not found", "That file is not there.");
    if (kind.isWritable() and params.get("write") != null) return writeDraft(arena, services, id, file, now);
    if (params.get("v")) |asked| {
        const v = std.fmt.parseInt(u32, asked, 10) catch return htmlError(arena, .not_found, "Not found", "That version is not there.");
        const old = std.Io.Dir.cwd().readFileAlloc(store.io, try store.versionPath(arena, id, file.id, v), arena, .limited(dk.projects.max_file_upload + 1)) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else htmlError(arena, .not_found, "Not found", "That version is no longer kept.");
        };
        return .{ .status = .ok, .content_type = kind.contentType(), .body = old, .headers = headersWith(arena, &.{ .{ .name = "content-disposition", .value = try std.fmt.allocPrint(arena, "attachment; filename=\"version-{d}.docx\"", .{v + 1}) }, .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
    }
    // Where the file is: the project's own, or the library's, which is checked each time.
    const path: ?[]const u8 = if (file.library.len > 0) try libraryPdf(arena, searcher, services, file.library) else try store.filePath(arena, id, n);
    if (kind == .pdf) {
        if (params.get("spots") != null) return spotsJson(arena, file);
        const asked_words = params.get("words");
        const asked_page = params.get("page");
        if (asked_words != null or asked_page != null) {
            const there = path orelse return htmlError(arena, .not_found, "Not found", "That PDF is not available.");
            return if (asked_words) |w| pdfWords(arena, store.io, there, w) else pdfPicture(arena, store.io, there, asked_page.?, params.get("crop"));
        }
    }
    if (file.library.len > 0 and params.get("view") == null) return seeOther(arena, try std.fmt.allocPrint(arena, "/doc/{s}/pdf", .{file.library}));
    const data = if (file.library.len > 0) "" else try store.readFile(arena, id, n) orelse return htmlError(arena, .not_found, "Not found", "That file is not there.");
    if (params.get("view") != null) {
        const words = try projectWords(arena, store, id, file.id, kind);
        var aw: std.Io.Writer.Allocating = .init(arena);
        const douay = std.mem.eql(u8, params.get("num") orelse "", "douay");
        var cites = try citationsIn(arena, words);
        if (douay) {
            const marked = try arena.alloc([]const u8, cites.len);
            for (marked, cites) |*m, c| m.* = if (std.mem.startsWith(u8, c, "Psalm ") or std.mem.indexOf(u8, c, " Kings ") != null) try std.fmt.allocPrint(arena, "{s} (Douay)", .{c}) else c;
            cites = marked;
        }
        const suggestions = try dk.scripture.check(arena, try bibles(arena, services), words);
        const edit: ?projectspage.Edit = if (editorFor(services)) |e| if (kind != .pdf and kind != .md and kind != .txt) blk: {
            const copy = try dk.editing.copyName(arena, id, n, file.name);
            break :blk .{ .url = e.url, .copy = copy, .out = dk.editing.exists(store.io, arena, e.folder, copy) };
        } else null else null;
        projectspage.writeFile(&aw.writer, id, project, file, kind, words, cites, douay, suggestions, edit, if (kind == .md or kind == .txt) try dk.projects.paragraphs(arena, words) else &.{}, draftSettings(services) != null, if (kind == .md) dk.render.markdown(arena, words, null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => "",
        } else "", hasDictionaries(services), if (kind != .pdf) 0 else if (path) |there| try pdfPageCount(arena, store.io, there) else 0) catch return error.OutOfMemory;
        var resp = htmlResponse(arena, .ok, aw.written());
        resp.headers = headersWith(arena, &.{no_store});
        return resp;
    }
    // A drawing can carry script: sandboxed, and allowed to load nothing from anywhere.
    const download = params.get("download") != null;
    const headers = try arena.dupe(Header, headersWith(arena, &.{
        .{ .name = "content-disposition", .value = try dk.originals.dispositionFor(arena, !download, file.name) },
        no_store,
    }));
    for (headers) |*h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        h.value = if (kind == .pdf) "frame-ancestors 'none'" else "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; sandbox";
    };
    return .{ .status = .ok, .content_type = kind.contentType(), .body = data, .headers = headers };
}

fn spotsJson(arena: Allocator, file: dk.projects.File) error{OutOfMemory}!Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(.{ .spots = file.spots }, .{}, &aw.writer) catch return error.OutOfMemory;
    return .{ .status = .ok, .content_type = "application/json", .body = aw.written(), .headers = headersWith(arena, &.{no_store}) };
}

/// Pages being drawn at once, over all requests.
var pdf_drawing: std.atomic.Value(u32) = .init(0);

/// One of the poppler tools on a project's PDF, with its output and time bounded; null if it failed.
fn poppler(arena: Allocator, io: std.Io, argv: []const []const u8) error{OutOfMemory}!?[]const u8 {
    const r = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(32 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return if (r.term == .exited and r.term.exited == 0) r.stdout else null;
}

/// 0 when it cannot be read.
fn pdfPageCount(arena: Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!u32 {
    const out = try poppler(arena, io, &.{ "pdfinfo", path }) orelse return 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Pages:")) continue;
        return @min(std.fmt.parseInt(u32, std.mem.trim(u8, line[6..], " \t\r"), 10) catch 0, 5000);
    }
    return 0;
}

/// The words of one page with their places, as `pdftotext -bbox` writes them. Sent as plain text: the reader
/// takes only the numbers and the words from it.
fn pdfWords(arena: Allocator, io: std.Io, path: []const u8, asked: []const u8) error{OutOfMemory}!Response {
    var buf: [12]u8 = undefined;
    const page = std.fmt.bufPrint(&buf, "{d}", .{std.fmt.parseInt(u32, asked, 10) catch 0}) catch unreachable;
    const out = try poppler(arena, io, &.{ "pdftotext", "-bbox", "-f", page, "-l", page, path, "-" }) orelse return htmlError(arena, .not_found, "Not found", "That page could not be read.");
    return .{ .status = .ok, .content_type = "text/plain; charset=utf-8", .body = out, .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, no_store }) };
}

/// One page as a PNG, or with `crop` ("x,y,w,h" in ten-thousandths) that part of it.
fn pdfPicture(arena: Allocator, io: std.Io, path: []const u8, asked: []const u8, crop: ?[]const u8) error{OutOfMemory}!Response {
    const none = "That page could not be drawn.";
    const number_of = std.fmt.parseInt(u32, asked, 10) catch 0;
    if (number_of == 0) return htmlError(arena, .not_found, "Not found", none);
    if (pdf_drawing.fetchAdd(1, .acquire) >= 4) {
        _ = pdf_drawing.fetchSub(1, .release);
        return htmlError(arena, .service_unavailable, "Busy", "Several pages are being drawn; try again in a moment.");
    }
    defer _ = pdf_drawing.fetchSub(1, .release);
    const page = try std.fmt.allocPrint(arena, "{d}", .{number_of});
    var png = try poppler(arena, io, &.{ "pdftoppm", "-f", page, "-l", page, "-r", "130", "-png", "-singlefile", path }) orelse return htmlError(arena, .not_found, "Not found", none);
    if (png.len < 24 or !std.mem.startsWith(u8, png, "\x89PNG")) return htmlError(arena, .not_found, "Not found", none);
    if (crop) |text| {
        const rects = try dk.projects.parseRects(arena, text) orelse return htmlError(arena, .bad_request, "Bad request", "That part could not be read.");
        const r = rects[0];
        // The page's size in pixels, from the picture's own header.
        const wide: u64 = std.mem.readInt(u32, png[16..20], .big);
        const high: u64 = std.mem.readInt(u32, png[20..24], .big);
        var at: [4][]const u8 = undefined;
        for (&at, [4]u64{ r.x * wide / 10000, r.y * high / 10000, @max(1, r.w * wide / 10000), @max(1, r.h * high / 10000) }) |*out, v| out.* = try std.fmt.allocPrint(arena, "{d}", .{v});
        png = try poppler(arena, io, &.{ "pdftoppm", "-f", page, "-l", page, "-r", "130", "-x", at[0], "-y", at[1], "-W", at[2], "-H", at[3], "-png", "-singlefile", path }) orelse return htmlError(arena, .not_found, "Not found", none);
    }
    return .{ .status = .ok, .content_type = "image/png", .body = png, .headers = headersWith(arena, &.{ .{ .name = "x-content-type-options", .value = "nosniff" }, .{ .name = "cache-control", .value = "private, max-age=3600" } }) };
}

fn bibles(arena: Allocator, services: Services) error{OutOfMemory}!dk.scripture.Library {
    const dir = services.data_dir orelse return .{};
    const store = services.projects orelse return .{};
    return dk.scripture.Library.load(arena, store.io, dir);
}

/// What `page` asks to have quoted, put into its items, or a notice saying why there is none.
fn quoted(arena: Allocator, searcher: dk.search.Searcher, services: Services, page: *quotepage.Page) error{OutOfMemory}!void {
    var items: std.ArrayList(quotepage.Item) = .empty;
    const library = try bibles(arena, services);
    const no_bibles = "No Bible is installed: put douay.txt, vulgate.txt or kjv.txt in the bibles folder of the data directory.";
    if (page.ref.len > 0) {
        if (!library.any()) {
            page.notice = no_bibles;
        } else if (try dk.scripture.parseRef(arena, page.ref)) |ref| {
            for (dk.scripture.versions) |v| {
                const p = try dk.scripture.passage(arena, library, v, ref) orelse continue;
                try items.append(arena, .{
                    .heading = try std.fmt.allocPrint(arena, "{s}, {s}", .{ p.cite, v.title() }),
                    .text = try dk.scripture.quotation(arena, p),
                    .cite = try std.fmt.allocPrint(arena, "({s}, {s})", .{ p.cite, v.title() }),
                });
            }
            if (items.items.len == 0) page.notice = "No Bible here has that place.";
        } else page.notice = "That was not read as a Bible reference.";
    } else if (page.words.len > 0 and !page.works) {
        if (!library.any()) page.notice = no_bibles;
        for (dk.scripture.versions) |v| {
            for (try dk.scripture.find(arena, library, v, page.words, 20)) |f| {
                const cite = try std.fmt.allocPrint(arena, "{s} {d}:{d}", .{ f.book, f.chapter, f.verse });
                try items.append(arena, .{
                    .heading = try std.fmt.allocPrint(arena, "{s}, {s}", .{ cite, v.title() }),
                    .text = f.text,
                    .cite = try std.fmt.allocPrint(arena, "({s}, {s})", .{ cite, v.title() }),
                });
            }
        }
        if (items.items.len == 0 and page.notice.len == 0) page.notice = "No verse holds those words together.";
    } else if (page.words.len > 0 and !services.scope.none()) {
        var q: dk.search.Query = .{ .text = try std.fmt.allocPrint(arena, "\"{s}\" -tag:image", .{page.words}), .limit = 15 };
        try limitQuery(arena, &q, services);
        const found = searcher.search(arena, q) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (found) |f| for (f.hits) |hit| {
            if (hitBlocked(services, hit) or (services.safe and !(searcher.visible(arena, hit.id, true) catch false))) continue;
            const quote = try dk.quoting.around(arena, documentText(arena, services, hit.id), page.words) orelse continue;
            const info = (searcher.info(arena, hit.id) catch null) orelse hit;
            const title = info.title orelse hit.title orelse "(untitled)";
            const year: ?i32 = if (info.published_at) |t| 1970 + @as(i32, @intCast(@divFloor(t, 31_556_952))) else null;
            var missing: std.ArrayList([]const u8) = .empty;
            if (info.author == null) try missing.append(arena, "author");
            if (year == null) try missing.append(arena, "year");
            if (quote.page == null) try missing.append(arena, "page");
            try items.append(arena, .{
                .heading = title,
                .text = quote.text,
                .cite = try dk.quoting.citation(arena, page.style, .{ .title = dk.titles.forCitation(title), .author = info.author, .year = year }, quote.page),
                .href = try std.fmt.allocPrint(arena, "/doc/{s}?at={d}", .{ &std.fmt.bytesToHex(hit.id, .lower), quote.at }),
                .note = if (missing.items.len == 0) "" else try std.fmt.allocPrint(arena, "Not recorded for this copy, so fill it in yourself: {s}. A page given is the page of the file, which may differ from the printed number.", .{try std.mem.join(arena, ", ", missing.items)}),
            });
        };
        if (items.items.len == 0) page.notice = "No work was found holding those words together.";
    }
    page.items = items.items;
}

/// `/quote` (docs/decisions/0119).
fn quotePage(arena: Allocator, searcher: dk.search.Searcher, services: Services, params: query.Params) error{OutOfMemory}!Response {
    var page: quotepage.Page = .{
        .ref = std.mem.trim(u8, params.get("q") orelse "", " \t\r\n"),
        .words = std.mem.trim(u8, params.get("w") orelse "", " \t\r\n\""),
        .works = std.mem.eql(u8, params.get("in") orelse "", "works"),
        .style = std.meta.stringToEnum(dk.quoting.Style, params.get("style") orelse "") orelse .chicago,
    };
    if (page.ref.len > 100 or page.words.len > 200) return htmlError(arena, .bad_request, "Bad request", "That is too long.");
    if (try projectStore(arena, services)) |store| page.projects = try store.list(arena);
    try quoted(arena, searcher, services, &page);
    var aw: std.Io.Writer.Allocating = .init(arena);
    quotepage.write(&aw.writer, page) catch return error.OutOfMemory;
    var resp = htmlResponse(arena, .ok, aw.written());
    resp.headers = headersWith(arena, &.{no_store});
    return resp;
}

/// The pairs of sources where the first's document names the second's citation: arrows that may be added.
fn proposedRelations(arena: Allocator, searcher: dk.search.Searcher, services: Services, p: dk.projects.Project) error{OutOfMemory}![]const dk.projects.Relation {
    var out: std.ArrayList(dk.projects.Relation) = .empty;
    var read: usize = 0;
    for (p.sources) |from| {
        if (!std.mem.startsWith(u8, from.href, "/doc/") or from.href.len < 37 or read == 60) continue;
        const hit = visibleDocument(arena, searcher, services, from.href[5..37]) orelse continue;
        read += 1;
        const text = documentText(arena, services, hit.id);
        for (p.sources) |to| {
            if (to.id == from.id or to.cite.len < 7 or out.items.len == 100) continue;
            // The same document cited twice over is not one relying on itself.
            if (std.mem.eql(u8, to.href, from.href)) continue;
            const known = for (p.relations) |r| {
                if (r.from == from.id and r.to == to.id) break true;
            } else false;
            if (!known and std.mem.indexOf(u8, text, to.cite) != null) try out.append(arena, .{ .from = from.id, .to = to.id, .label = "cites" });
        }
    }
    return out.items;
}

/// The first few different numbers given as `name`.
fn numbersOf(arena: Allocator, params: query.Params, name: []const u8) error{OutOfMemory}![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (try params.all(arena, name)) |text| {
        const n = std.fmt.parseInt(u32, text, 10) catch continue;
        if (n == 0 or std.mem.indexOfScalar(u32, out.items, n) != null) continue;
        try out.append(arena, n);
        if (out.items.len == dk.chart.max_trees) break;
    }
    return out.items;
}

/// `/projects/chart` (docs/decisions/0120): the drawing, its page with `view=1`, and a POST of a moved drawing whose
/// box positions are to be kept.
fn projectChart(arena: Allocator, searcher: dk.search.Searcher, services: Services, method: http.Method, caller: Caller, params: query.Params) error{OutOfMemory}!Response {
    const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to keep research projects.");
    if (method == .POST) {
        if (services.cross_site) return htmlError(arena, .forbidden, "Not allowed", "That form came from another site.");
        const boundary = multipart.boundaryOf(caller.content_type orelse "") orelse return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const parts = try multipart.parts(arena, caller.body, boundary) orelse return htmlError(arena, .bad_request, "Bad request", "The form could not be read.");
        const id = multipart.field(parts, "id") orelse "";
        const drawing = for (parts) |part| {
            if (std.mem.eql(u8, part.name, "file")) break part.data;
        } else "";
        if (std.mem.eql(u8, multipart.field(parts, "what") orelse "", "dia")) return importDia(arena, store, id, multipart.field(parts, "name") orelse "", drawing);
        const at = try dk.chart.places(arena, drawing);
        if (at.len == 0) return htmlError(arena, .bad_request, "Nothing read", "That drawing holds no box of a chart made here.");
        store.change(arena, id, .{ .place = at }, std.Io.Clock.real.now(store.io).toSeconds()) catch |e| return projectFailure(arena, e);
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/chart?id={s}&view=1", .{id}));
    }
    const id = params.get("id") orelse "";
    const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
    const part: dk.chart.Part = .{ .group = std.fmt.parseInt(u32, params.get("group") orelse "0", 10) catch 0, .trees = try numbersOf(arena, params, "tree"), .hidden = try numbersOf(arena, params, "hide") };
    const drawn = try dk.chart.svg(arena, project, part);
    if (params.get("view") != null) {
        var aw: std.Io.Writer.Allocating = .init(arena);
        projectspage.writeChart(&aw.writer, id, project, part, drawn != null, try proposedRelations(arena, searcher, services, project)) catch return error.OutOfMemory;
        var resp = htmlResponse(arena, .ok, aw.written());
        resp.headers = headersWith(arena, &.{no_store});
        return resp;
    }
    const data = drawn orelse return htmlError(arena, .not_found, "No chart", "Nothing there is related to anything yet.");
    const headers = try arena.dupe(Header, headersWith(arena, &.{ .{ .name = "content-disposition", .value = try dk.originals.dispositionFor(arena, params.get("download") == null, try std.fmt.allocPrint(arena, "{s} chart.svg", .{project.title})) }, no_store }));
    for (headers) |*h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        h.value = "default-src 'none'; style-src 'unsafe-inline'; sandbox";
    };
    return .{ .status = .ok, .content_type = "image/svg+xml", .body = data, .headers = headers };
}

/// `/projects/template`: a starting document, filled from the project `id` (docs/decisions/0121).
fn projectTemplate(arena: Allocator, services: Services, params: query.Params) error{OutOfMemory}!Response {
    const store = try projectStore(arena, services) orelse return htmlError(arena, .forbidden, "Sign in", "Sign in to use the templates.");
    const kind = std.meta.stringToEnum(dk.templates.Kind, params.get("kind") orelse "") orelse return htmlError(arena, .bad_request, "Bad request", "No such template.");
    const project = try store.load(arena, params.get("id") orelse "");
    return .{ .status = .ok, .content_type = kind.contentType(), .body = try dk.templates.make(arena, kind, project), .headers = headersWith(arena, &.{ .{ .name = "content-disposition", .value = try std.fmt.allocPrint(arena, "attachment; filename=\"{t}.{s}\"", .{ kind, kind.extension() }) }, no_store }) };
}

/// A Dia chart added to a project: each box a source, cited by the first of its lines that holds a reference.
fn importDia(arena: Allocator, store: *dk.projects.Store, id: []const u8, name: []const u8, data: []const u8) error{OutOfMemory}!Response {
    const chart = dk.diaimport.parse(arena, data) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotDia => return htmlError(arena, .bad_request, "Not imported", "That is not a chart saved by Dia."),
    };
    if (chart.boxes.len == 0) return htmlError(arena, .bad_request, "Nothing to import", "No box with words in it was found in that chart.");
    const boxes = try arena.alloc(dk.projects.Source, chart.boxes.len);
    for (chart.boxes, boxes) |box, *source| {
        var lines = std.mem.splitScalar(u8, box.text, '\n');
        const title = std.mem.trim(u8, lines.first(), " \t\r");
        const rest = std.mem.trim(u8, lines.rest(), " \t\r\n");
        var cite: []const u8 = "";
        var all = std.mem.splitScalar(u8, box.text, '\n');
        while (all.next()) |line| {
            if ((try citationsIn(arena, line)).len == 0) continue;
            cite = std.mem.trim(u8, line, " \t\r");
            break;
        }
        source.* = .{ .id = 0, .title = title, .cite = cite, .note = rest, .x = box.x, .y = box.y };
    }
    const arrows = try arena.alloc(dk.projects.Relation, chart.arrows.len);
    for (chart.arrows, arrows) |a, *r| r.* = .{ .from = a.from, .to = a.to, .label = "relies on" };
    store.change(arena, id, .{ .import = .{ .name = name, .boxes = boxes, .arrows = arrows } }, std.Io.Clock.real.now(store.io).toSeconds()) catch |e| return projectFailure(arena, e);
    return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/chart?id={s}&view=1", .{id}));
}

fn projectAction(arena: Allocator, searcher: dk.search.Searcher, services: Services, store: *dk.projects.Store, form: query.Params) error{OutOfMemory}!Response {
    const action = form.get("action") orelse "";
    var id = form.get("id") orelse "";
    const now = std.Io.Clock.real.now(store.io).toSeconds();
    const number = struct {
        fn of(p: query.Params, name: []const u8) u32 {
            return std.fmt.parseInt(u32, p.get(name) orelse "0", 10) catch 0;
        }
    }.of;
    const name = form.get("title") orelse "";
    // A library PDF read in a project: the one chosen, or a new one.
    if (std.mem.eql(u8, action, "read-library")) {
        const doc = form.get("doc") orelse "";
        const hit = visibleDocument(arena, searcher, services, doc) orelse return htmlError(arena, .not_found, "Not found", "No such document.");
        if (!try hasPdf(arena, services, hit)) return htmlError(arena, .not_found, "Not found", "This document has no PDF here.");
        const title = hit.title orelse "document";
        var new: dk.projects.Id = undefined;
        if (id.len == 0) {
            new = store.create(arena, if (std.mem.trim(u8, name, " ").len > 0) name else title, now) catch |e| return projectFailure(arena, e);
            id = &new;
        }
        store.change(arena, id, .{ .add_library = .{ .doc = doc, .name = title, .added = now } }, now) catch |e| return projectFailure(arena, e);
        const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
        const file = for (project.files) |f| {
            if (std.mem.eql(u8, f.library, doc)) break f;
        } else return projectFailure(arena, error.NotFound);
        const page = number(form, "page");
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1{s}", .{ id, file.id, if (page > 0) try std.fmt.allocPrint(arena, "#page-{d}", .{page}) else "" }));
    }
    if (std.mem.eql(u8, action, "create")) {
        const made = store.create(arena, name, now) catch |e| return projectFailure(arena, e);
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{&made}));
    }
    if (std.mem.eql(u8, action, "delete")) {
        if (form.get("sure") == null) return htmlError(arena, .bad_request, "Bad request", "Tick the box to delete a project.");
        if (!try store.delete(arena, id)) return projectFailure(arena, error.NotFound);
        return seeOther(arena, "/projects");
    }
    if (std.mem.eql(u8, action, "relate") or std.mem.eql(u8, action, "unrelate") or std.mem.eql(u8, action, "unplace")) {
        const what: dk.projects.Change = if (std.mem.eql(u8, action, "relate"))
            .{ .add_relation = .{ .from = number(form, "from"), .to = number(form, "to"), .label = form.get("label") orelse "" } }
        else if (std.mem.eql(u8, action, "unrelate"))
            .{ .remove_relation = .{ .from = number(form, "from"), .to = number(form, "to") } }
        else
            .unplace;
        store.change(arena, id, what, now) catch |e| return projectFailure(arena, e);
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/chart?id={s}&view=1", .{id}));
    }
    if (std.mem.eql(u8, action, "new-draft")) {
        const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
        const kind = std.meta.stringToEnum(dk.templates.Kind, form.get("kind") orelse "") orelse return htmlError(arena, .bad_request, "Bad request", "No such template.");
        const n = store.addFile(arena, id, try std.fmt.allocPrint(arena, "{t}.{s}", .{ kind, kind.extension() }), try dk.templates.make(arena, kind, project), projectSpace(services), now) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return htmlError(arena, .bad_request, "No draft", "The draft could not be saved: there may be no room for it."),
        };
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1", .{ id, n }));
    }
    if (std.mem.eql(u8, action, "keep-copy")) {
        const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
        const source = project.source(number(form, "source")) orelse return projectFailure(arena, error.NotFound);
        if (!std.mem.startsWith(u8, source.href, "/doc/") or source.href.len < 37) return htmlError(arena, .bad_request, "No copy", "Only a document of this server can be copied.");
        const hit = visibleDocument(arena, searcher, services, source.href[5..37]) orelse return htmlError(arena, .not_found, "Not found", "No such document.");
        const text = documentText(arena, services, hit.id);
        if (text.len == 0) return htmlError(arena, .not_found, "No copy", "The text of that document is not kept here.");
        const year_day = (std.time.epoch.EpochSeconds{ .secs = @intCast(@max(now, 0)) }).getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day = try std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2}", .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 });
        const copy = try std.fmt.allocPrint(arena, "{s}\n\nCopy kept {s} from {s}\n\n{s}", .{ source.title, day, hit.url orelse source.href, text });
        // The title as a file called: no folders, and short enough.
        var called: std.ArrayList(u8) = .empty;
        for (source.title) |c| {
            if (called.items.len == 80) break;
            try called.append(arena, if (c == '/' or c == '\\' or c < 0x20) '-' else c);
        }
        while (called.items.len > 0 and !std.unicode.utf8ValidateSlice(called.items)) _ = called.pop();
        try called.appendSlice(arena, ".md");
        const n = store.addFile(arena, id, called.items, copy, projectSpace(services), now) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return htmlError(arena, .bad_request, "No copy", "The copy could not be saved: there may be no room for it."),
        };
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1", .{ id, n }));
    }
    if (std.mem.eql(u8, action, "mark") or std.mem.eql(u8, action, "unmark")) {
        const n = number(form, "n");
        const para = number(form, "para");
        const what: dk.projects.Change = if (action[0] == 'm')
            .{ .add_mark = .{ .file = n, .mark = .{ .para = para, .words = form.get("words") orelse "", .note = form.get("note") orelse "" } } }
        else
            .{ .remove_mark = .{ .file = n, .at = number(form, "at") } };
        store.change(arena, id, what, now) catch |e| return projectFailure(arena, e);
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1#p{d}", .{ id, n, para }));
    }
    if (std.mem.startsWith(u8, action, "edit-")) {
        const editor = editorFor(services) orelse return htmlError(arena, .forbidden, "Not allowed", "Editing is not set up, or is not yours to use.");
        const n = number(form, "n");
        const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
        const file = project.file(n) orelse return projectFailure(arena, error.NotFound);
        const copy = try dk.editing.copyName(arena, id, n, file.name);
        if (std.mem.eql(u8, action, "edit-out")) {
            const data = try store.readFile(arena, id, n) orelse return projectFailure(arena, error.NotFound);
            dk.editing.send(store.io, arena, editor.folder, copy, data) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.PathAlreadyExists => {},
                else => return htmlError(arena, .internal_server_error, "Not copied", "The shared folder could not be written."),
            };
        } else if (std.mem.eql(u8, action, "edit-back")) {
            const data = try dk.editing.receive(store.io, arena, editor.folder, copy, dk.projects.max_file_upload) orelse return htmlError(arena, .not_found, "Nothing there", "The working copy is missing, too large, or not a plain file.");
            const as = try std.fmt.allocPrint(arena, "edited {s}", .{file.name});
            _ = store.addFile(arena, id, as, data, projectSpace(services), now) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return htmlError(arena, .bad_request, "Not brought back", "The copy is not a file of its kind, or there is no room for it."),
            };
            dk.editing.discard(store.io, arena, editor.folder, copy);
            return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}));
        } else if (std.mem.eql(u8, action, "edit-drop")) {
            dk.editing.discard(store.io, arena, editor.folder, copy);
        } else return htmlError(arena, .bad_request, "Bad request", "No such action.");
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects/file?id={s}&n={d}&view=1", .{ id, n }));
    }
    if (std.mem.eql(u8, action, "add-passage")) {
        store.change(arena, id, .{ .add_source = .{ .id = 0, .title = name, .cite = form.get("cite") orelse "", .href = form.get("href") orelse "", .passage = form.get("passage") orelse "", .note = form.get("note") orelse "", .added = now } }, now) catch |e| return projectFailure(arena, e);
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}));
    }
    if (std.mem.eql(u8, action, "remove-file")) {
        store.removeFile(arena, id, number(form, "file"), now) catch |e| return projectFailure(arena, e);
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}));
    }
    if (std.mem.eql(u8, action, "add-cites")) {
        var added: usize = 0;
        for (form.pairs) |pair| {
            if (!std.mem.eql(u8, pair.name, "c") or added == 100) continue;
            const typed = std.mem.trim(u8, pair.value, " \t\r\n");
            if (typed.len == 0 or typed.len > dk.projects.max_name_bytes) continue;
            const made = try sourceFromCitation(arena, searcher, services, typed);
            var source = made.source;
            source.added = now;
            store.change(arena, id, .{ .add_source = source }, now) catch |e| return projectFailure(arena, e);
            added += 1;
        }
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}", .{id}));
    }
    // A passage from a chat answer: the form is shown filled in, to choose where it goes.
    if (std.mem.eql(u8, action, "draft")) {
        const hex = form.get("doc") orelse "";
        const hit = visibleDocument(arena, searcher, services, hex) orelse return htmlError(arena, .not_found, "Not found", "No such document.");
        const title = hit.title orelse hit.url orelse "(untitled)";
        const listed = try store.list(arena);
        const first_id: []const u8 = if (listed.len > 0) try arena.dupe(u8, &listed[0].id) else "";
        const cite: []const u8 = if (try dk.citelink.at(arena, title)) |c| title[0..c.len] else "";
        var aw: std.Io.Writer.Allocating = .init(arena);
        projectspage.writeSave(&aw.writer, .{ .doc = hex, .at = 0, .title = title, .cite = cite, .passage = form.get("passage") orelse "" }, listed, try store.load(arena, first_id), first_id) catch return error.OutOfMemory;
        var resp = htmlResponse(arena, .ok, aw.written());
        resp.headers = headersWith(arena, &.{no_store});
        return resp;
    }
    // The PDF reader's highlights, and passages it copies into a note.
    if (std.mem.eql(u8, action, "spot") or std.mem.eql(u8, action, "unspot") or std.mem.eql(u8, action, "spot-note")) {
        const n = number(form, "n");
        const what: dk.projects.Change = if (std.mem.eql(u8, action, "unspot"))
            .{ .remove_spot = .{ .file = n, .at = number(form, "at") } }
        else if (std.mem.eql(u8, action, "spot-note"))
            .{ .note_spot = .{ .file = n, .at = number(form, "at"), .note = form.get("note") orelse "" } }
        else
            .{ .add_spot = .{ .file = n, .spot = .{ .page = number(form, "page"), .color = @intCast(@min(number(form, "color"), 3)), .rects = try dk.projects.parseRects(arena, form.get("rects") orelse "") orelse return htmlError(arena, .bad_request, "Bad request", "That place could not be read."), .words = form.get("words") orelse "", .note = form.get("note") orelse "" } } };
        store.change(arena, id, what, now) catch |e| return projectFailure(arena, e);
        const project = try store.load(arena, id) orelse return projectFailure(arena, error.NotFound);
        return spotsJson(arena, project.file(n) orelse return projectFailure(arena, error.NotFound));
    }
    if (std.mem.eql(u8, action, "capture")) {
        const at = number(form, "note");
        store.change(arena, id, .{ .append_note = .{ .id = at, .title = form.get("title") orelse "", .text = form.get("text") orelse "", .updated = now } }, now) catch |e| return projectFailure(arena, e);
        const made = if (at == 0) (try store.load(arena, id) orelse return projectFailure(arena, error.NotFound)).last else at;
        return .{ .status = .ok, .content_type = "application/json", .body = try std.fmt.allocPrint(arena, "{{\"note\":{d}}}", .{made}), .headers = headersWith(arena, &.{no_store}) };
    }
    // The editor's preview: the words as they would be shown, nothing saved.
    if (std.mem.eql(u8, action, "preview")) {
        const text = form.get("text") orelse "";
        const shown = if (text.len > dk.projects.max_note_bytes) "<p class=\"muted\">Too long for one note.</p>" else dk.render.note(arena, try std.mem.replaceOwned(u8, arena, text, "\r\n", "\n")) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => "<p class=\"muted\">This cannot be shown formatted.</p>",
        };
        return .{ .status = .ok, .content_type = "text/html; charset=utf-8", .body = shown, .headers = headersWith(arena, &.{no_store}) };
    }
    if (std.mem.eql(u8, action, "add-note") or std.mem.eql(u8, action, "edit-note")) {
        const adding = std.mem.eql(u8, action, "add-note");
        const note: dk.projects.Note = .{ .id = number(form, "note"), .title = name, .text = form.get("text") orelse "", .parent = number(form, "parent"), .updated = now };
        store.change(arena, id, if (adding) .{ .add_note = note } else .{ .edit_note = note }, now) catch |e| return projectFailure(arena, e);
        // Back to the note, open. A new one has the last number given.
        const made = if (adding) (try store.load(arena, id) orelse return projectFailure(arena, error.NotFound)).last else note.id;
        return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}&note={d}{s}", .{ id, made, if (adding) "" else "&edit=1" }));
    }
    var missing = false;
    const change: dk.projects.Change = if (std.mem.eql(u8, action, "rename"))
        .{ .rename = name }
    else if (std.mem.eql(u8, action, "add-group"))
        .{ .add_group = .{ .name = name, .parent = number(form, "parent") } }
    else if (std.mem.eql(u8, action, "rename-group"))
        .{ .rename_group = .{ .id = number(form, "group"), .name = name } }
    else if (std.mem.eql(u8, action, "remove-group"))
        .{ .remove_group = number(form, "group") }
    else if (std.mem.eql(u8, action, "edit-source"))
        .{ .edit_source = .{ .id = number(form, "source"), .group = number(form, "group"), .cite = form.get("cite") orelse "", .passage = form.get("passage") orelse "", .note = form.get("note") orelse "" } }
    else if (std.mem.eql(u8, action, "remove-note"))
        .{ .remove_note = number(form, "note") }
    else if (std.mem.eql(u8, action, "remove-source"))
        .{ .remove_source = number(form, "source") }
    else if (std.mem.eql(u8, action, "add-cite")) blk: {
        const typed = std.mem.trim(u8, form.get("cite") orelse "", " \t\r\n");
        if (typed.len == 0 or typed.len > dk.projects.max_name_bytes) return projectFailure(arena, error.Empty);
        const made = try sourceFromCitation(arena, searcher, services, typed);
        missing = !made.found;
        var source = made.source;
        source.group = number(form, "group");
        source.note = form.get("note") orelse "";
        source.added = now;
        break :blk .{ .add_source = source };
    } else if (std.mem.eql(u8, action, "save")) blk: {
        const hex = form.get("doc") orelse "";
        const hit = visibleDocument(arena, searcher, services, hex) orelse return htmlError(arena, .not_found, "Not found", "No such document.");
        const at = std.fmt.parseInt(usize, form.get("at") orelse "0", 10) catch 0;
        if (id.len == 0) {
            const made = store.create(arena, name, now) catch |e| return projectFailure(arena, e);
            id = try arena.dupe(u8, &made);
        }
        break :blk .{ .add_source = .{
            .id = 0,
            .group = number(form, "group"),
            .title = dk.titles.forCitation(hit.title orelse hit.url orelse "(untitled)"),
            .cite = form.get("cite") orelse "",
            .href = if (at > 0) try std.fmt.allocPrint(arena, "/doc/{s}?at={d}", .{ hex, at }) else try std.fmt.allocPrint(arena, "/doc/{s}", .{hex}),
            .from = hit.connector,
            .passage = form.get("passage") orelse "",
            .note = form.get("note") orelse "",
            .added = now,
        } };
    } else return htmlError(arena, .bad_request, "Bad request", "That is not something a project can do.");
    store.change(arena, id, change, now) catch |e| return projectFailure(arena, e);
    return seeOther(arena, try std.fmt.allocPrint(arena, "/projects?id={s}{s}", .{ id, if (missing) "&missing=1" else "" }));
}

/// `/chats`: the owner renames or deletes a saved conversation (POST `id`, `action`, `title`). The sign-in cookie is
/// `SameSite=Lax`, so another site's form does not carry it.
fn chatsAction(arena: Allocator, services: Services, method: http.Method, caller: Caller) error{OutOfMemory}!Response {
    if (method != .POST) {
        var resp = plain(.method_not_allowed, "use POST\n");
        resp.headers = headersWith(arena, &.{ .{ .name = "allow", .value = "POST" }, no_store });
        return resp;
    }
    const store = try chatStore(arena, services) orelse return plain(.forbidden, "log in to manage saved chats\n");
    const form_target = try std.fmt.allocPrint(arena, "/?{s}", .{std.mem.trimEnd(u8, caller.body, "\r\n")});
    const t = query.parseTarget(arena, form_target) catch return plain(.bad_request, "the form could not be read\n");
    const id = t.params.get("id") orelse "";
    const action = t.params.get("action") orelse "";
    const held = if (std.mem.eql(u8, action, "delete")) try store.load(arena, id) else null;
    if (held) |chat| for (chat.turns) |turn| for (try dk.attachments.refs(arena, turn.files)) |ref| {
        try dk.attachments.remove(store.io, arena, try std.fmt.allocPrint(arena, "{s}.files", .{store.dir}), ref);
    };
    const done = if (std.mem.eql(u8, action, "delete"))
        try store.delete(arena, id)
    else if (std.mem.eql(u8, action, "rename"))
        store.rename(arena, id, t.params.get("title") orelse "") catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Io => return plain(.service_unavailable, "the chat could not be saved\n"),
        }
    else
        return plain(.bad_request, "action must be rename or delete\n");
    if (!done) return htmlError(arena, .not_found, "Not found", "That chat is not there, or the name was empty.");
    return .{ .status = .see_other, .content_type = "text/plain; charset=utf-8", .body = "", .headers = headersWith(arena, &.{ .{ .name = "location", .value = "/chat" }, no_store }) };
}


/// What a visitor may see, as one number: a conversation is only given back to a visitor who may see the same.
fn viewerKey(services: Services) u64 {
    var h = std.hash.Wyhash.init(0);
    if (services.user) |u| h.update(u.name);
    h.update(&.{ @intFromBool(services.is_owner), @intFromBool(services.safe), @intFromBool(services.scope.sources == null) });
    if (services.scope.sources) |list| for (list) |name| {
        h.update(name);
        h.update(&.{0});
    };
    return h.final();
}

/// The opt-in fallback for the page: when the local search found few results, links to other engines and, if
/// providers are configured, a way to ask them (or their results, with `web=1` or `fallback.auto`).
fn applyFallback(arena: Allocator, services: Services, params: query.Params, form: *html.Form, local: usize, offset: u32) error{OutOfMemory}!void {
    const fb = services.fallback orelse return;
    if (services.scope.none() or offset != 0 or form.q.len == 0) return;
    if (!fb.wanted(local)) return;
    const links = try arena.alloc(html.FallbackLink, fb.engines.len);
    for (fb.engines, links) |e, *l| l.* = .{ .label = e.label, .href = try dk.fallback.linkFor(arena, e.url, form.q) };
    form.fallback_links = links;
    const svc = fb.service orelse return;
    const asked = if (params.get("web")) |v| std.mem.eql(u8, v, "1") else false;
    if (services.throttled or (!asked and !fb.auto)) {
        var names: std.ArrayList(u8) = .empty;
        for (svc.providers, 0..) |p, i| {
            if (i > 0) try names.appendSlice(arena, ", ");
            try names.appendSlice(arena, p.name);
        }
        var enc: std.Io.Writer.Allocating = .init(arena);
        query.writeEncoded(&enc.writer, form.q) catch return error.OutOfMemory;
        form.web_href = try std.fmt.allocPrint(arena, "/search?q={s}&web=1", .{enc.written()});
        form.web_names = names.items;
        return;
    }
    const replies = try svc.ask(arena, form.q);
    var ext: std.ArrayList(dk.fallback.External) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    for (replies) |r| switch (r.status) {
        .ok => try ext.appendSlice(arena, r.results),
        .limited => try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: this server has reached its limit of web requests for this minute; try again shortly.", .{r.provider})),
        .failed, .unavailable => try notes.append(arena, try std.fmt.allocPrint(arena, "{s}: no answer.", .{r.provider})),
    };
    form.external = ext.items;
    form.external_notes = notes.items;
}

fn renderHtml(arena: Allocator, status: http.Status, comptime f: fn (*std.Io.Writer) anyerror!void) error{OutOfMemory}!Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    f(&aw.writer) catch return error.OutOfMemory;
    return htmlResponse(arena, status, aw.written());
}

pub fn htmlResponse(arena: Allocator, status: http.Status, body: []const u8) Response {
    return .{ .status = status, .content_type = html_ct, .body = body, .headers = headersWith(arena, &.{no_store}) };
}

pub fn htmlError(arena: Allocator, status: http.Status, title: []const u8, message: []const u8) error{OutOfMemory}!Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    html.writeError(&aw.writer, title, message) catch return error.OutOfMemory;
    return htmlResponse(arena, status, aw.written());
}

pub fn plain(status: http.Status, body: []const u8) Response {
    return .{ .status = status, .content_type = "text/plain; charset=utf-8", .body = body, .headers = &common_headers };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Searcher fake: returns a canned result and records the last query.
const FakeSearch = struct {
    result: dk.search.Error!dk.search.Page,
    last: ?dk.search.Query = null,
    chunks_time_out: bool = false,

    fn search(ptr: *anyopaque, _: Allocator, q: dk.search.Query) dk.search.Error!dk.search.Page {
        const self: *FakeSearch = @ptrCast(@alignCast(ptr));
        self.last = q;
        return self.result;
    }
    fn searcher(self: *FakeSearch) dk.search.Searcher {
        const only_search: *const dk.search.Searcher.VTable = &.{ .search = search };
        const with_slow: *const dk.search.Searcher.VTable = &.{ .search = search, .search_chunks = slowChunks };
        return .{ .ptr = self, .vtable = if (self.chunks_time_out) with_slow else only_search };
    }
    fn slowChunks(_: *anyopaque, _: Allocator, _: dk.search.Query, _: u32) dk.search.Error![]const dk.search.ChunkHit {
        return error.Timeout;
    }
};

const sample_hits = [_]dk.search.Hit{.{
    .id = .{ 0xab, 0xcd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .connector = "wiki",
    .url = "https://e.org/x",
    .title = "Title \"quoted\"",
    .snippet = "a \x02b\x03",
    .score = 2.5,
}};

fn run(fake: *FakeSearch, method: http.Method, target: []const u8, arena: *std.heap.ArenaAllocator) Response {
    return handle(arena.allocator(), fake.searcher(), method, target);
}

fn headerValue(r: Response, name: []const u8) ?[]const u8 {
    for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

test "API search returns JSON with hex ids and passes parameters through" {
    var f: FakeSearch = .{ .result = .{ .hits = &sample_hits, .has_more = true } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = run(&f, .GET, "/api/v1/search?q=hello+world&language=en&connector=wiki&limit=5&offset=10", &ar);

    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqualStrings("application/json", r.content_type);
    try testing.expectEqualStrings("hello world", f.last.?.text);
    try testing.expectEqualStrings("en", f.last.?.language.?);
    try testing.expectEqualStrings("wiki", f.last.?.connector.?);
    try testing.expectEqual(@as(u32, 5), f.last.?.limit);
    try testing.expectEqual(@as(u32, 10), f.last.?.offset);

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
    defer parsed.deinit();
    const hit = parsed.value.object.get("hits").?.array.items[0].object;
    try testing.expectEqualStrings("abcd0000000000000000000000000000", hit.get("id").?.string);
    try testing.expectEqualStrings("Title \"quoted\"", hit.get("title").?.string);
    try testing.expectEqualStrings("a \x02b\x03", hit.get("snippet").?.string);
    try testing.expect(parsed.value.object.get("has_more").?.bool);
}

test "API errors are JSON with a stable code" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const cases = [_]struct { e: dk.search.Error, status: http.Status, code: []const u8 }{
        .{ .e = error.EmptyQuery, .status = .bad_request, .code = "empty_query" },
        .{ .e = error.InvalidQuery, .status = .bad_request, .code = "invalid_query" },
        .{ .e = error.Io, .status = .internal_server_error, .code = "internal_error" },
    };
    for (cases) |c| {
        var f: FakeSearch = .{ .result = c.e };
        const r = run(&f, .GET, "/api/v1/search?q=x", &ar);
        try testing.expectEqual(c.status, r.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(c.code, parsed.value.object.get("error").?.object.get("code").?.string);
    }
}

test "engine failure details never reach the client" {
    var f: FakeSearch = .{ .result = error.Io };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = run(&f, .GET, "/api/v1/search?q=x", &ar);
    try testing.expect(std.mem.indexOf(u8, r.body, "sqlite") == null);
    try testing.expectEqual(http.Status.internal_server_error, r.status);
}

test "bad parameters are 400 and never reach the searcher" {
    var f: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        "/api/v1/search?q=x&limit=abc",
        "/api/v1/search?q=x&limit=-1",
        "/api/v1/search?q=x&offset=1.5",
        "/api/v1/search?q=x&language=en%00",
        "/api/v1/search?q=x&language=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "/api/v1/search?q=%ff",
        "/api/v1/search?q=%zz",
    }) |t| {
        const r = run(&f, .GET, t, &ar);
        try testing.expectEqual(http.Status.bad_request, r.status);
        try testing.expect(f.last == null);
    }
}

test "health, routing and methods" {
    var f: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();

    const h = run(&f, .GET, "/api/v1/health", &ar);
    try testing.expectEqual(http.Status.ok, h.status);
    try testing.expectEqualStrings("{\"status\":\"ok\"}\n", h.body);

    const nf = run(&f, .GET, "/api/v1/nope", &ar);
    try testing.expectEqual(http.Status.not_found, nf.status);
    try testing.expectEqualStrings("application/json", nf.content_type);
    const nf_html = run(&f, .GET, "/nope", &ar);
    try testing.expectEqual(http.Status.not_found, nf_html.status);
    try testing.expect(std.mem.startsWith(u8, nf_html.content_type, "text/html"));
    // Path is matched exactly: no decoding, no trailing-slash magic.
    try testing.expectEqual(http.Status.not_found, run(&f, .GET, "/%73earch?q=x", &ar).status);
    try testing.expectEqual(http.Status.not_found, run(&f, .GET, "/search/?q=x", &ar).status);

    for ([_]http.Method{ .POST, .PUT, .DELETE, .PATCH, .OPTIONS }) |m| {
        const r = run(&f, m, "/api/v1/search?q=x", &ar);
        try testing.expectEqual(http.Status.method_not_allowed, r.status);
        try testing.expectEqualStrings("GET, HEAD", headerValue(r, "allow").?);
    }
    try testing.expect(f.last == null);
    try testing.expectEqual(http.Status.ok, run(&f, .HEAD, "/api/v1/health", &ar).status);
}

test "malformed targets get a plain 400" {
    var f: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "", "search", "*", "http://x/", "/a b", "/\x00" }) |t| {
        const r = run(&f, .GET, t, &ar);
        try testing.expectEqual(http.Status.bad_request, r.status);
        try testing.expect(std.mem.startsWith(u8, r.content_type, "text/plain"));
    }
}

test "every response carries the security headers" {
    var f: FakeSearch = .{ .result = .{ .hits = &sample_hits, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "/", "/search?q=x", "/api/v1/search?q=x", "/api/v1/health", "/assets/style.css", "/nope", "/api/x", "/bad target" }) |t| {
        const r = run(&f, .GET, t, &ar);
        try testing.expectEqualStrings("nosniff", headerValue(r, "x-content-type-options").?);
        try testing.expectEqualStrings("same-origin", headerValue(r, "referrer-policy").?);
        const policy = headerValue(r, "content-security-policy").?;
        try testing.expect(std.mem.indexOf(u8, policy, "default-src 'none'") != null);
        // Scripts only from this origin (the admin interface's one file): never inline, never eval.
        try testing.expect(std.mem.indexOf(u8, policy, "script-src 'self'") != null);
        try testing.expect(std.mem.indexOf(u8, policy, "unsafe") == null);
        try testing.expect(std.mem.indexOf(u8, policy, "default-src 'none'") != null);
    }
}

test "HTML search page: form, results, fixed page size, empty box" {
    var f: FakeSearch = .{ .result = .{ .hits = &sample_hits, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();

    const home = run(&f, .GET, "/", &ar);
    try testing.expectEqual(http.Status.ok, home.status);
    try testing.expect(std.mem.indexOf(u8, home.body, "<form class=\"search\" action=\"/search\"") != null);

    // The page size is not user-controlled, even if `limit` is supplied.
    const r = run(&f, .GET, "/search?q=hello&limit=100", &ar);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqual(html_page_size, f.last.?.limit);
    try testing.expect(std.mem.indexOf(u8, r.body, "Title &quot;quoted&quot;") != null);
    try testing.expect(std.mem.indexOf(u8, r.body, "<mark>b</mark>") != null);

    var empty: FakeSearch = .{ .result = error.EmptyQuery };
    const e = run(&empty, .GET, "/search?q=", &ar);
    try testing.expectEqual(http.Status.ok, e.status);
    try testing.expect(std.mem.indexOf(u8, e.body, "Enter something to search for.") != null);

    var invalid: FakeSearch = .{ .result = error.InvalidQuery };
    try testing.expectEqual(http.Status.bad_request, run(&invalid, .GET, "/search?q=x", &ar).status);
}

test "reflected input is escaped in the HTML page" {
    var f: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = run(&f, .GET, "/search?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E&language=%22%3E%3Cimg%3E", &ar);
    try testing.expect(std.mem.indexOf(u8, r.body, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, r.body, "<img>") == null);
    try testing.expect(std.mem.indexOf(u8, r.body, "&lt;script&gt;alert(1)&lt;/script&gt;") != null);
}

test "stylesheet is served with caching" {
    var f: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = run(&f, .GET, "/assets/style.css", &ar);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(std.mem.startsWith(u8, r.content_type, "text/css"));
    try testing.expect(r.body.len > 100);
    try testing.expect(std.mem.indexOf(u8, headerValue(r, "cache-control").?, "max-age") != null);
}

test "end to end against the real index" {
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const d: dk.document.Document = .{ .connector = "gutenberg", .source_id = "1342", .title = "Pride and Prejudice", .text = "It is a truth universally acknowledged", .canonical_url = "https://example.org/pg1342" };
    try idx.indexer().add(d.id(), d);

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const api = handle(ar.allocator(), idx.searcher(), .GET, "/api/v1/search?q=%22truth+universally%22");
    try testing.expectEqual(http.Status.ok, api.status);
    try testing.expect(std.mem.indexOf(u8, api.body, "Pride and Prejudice") != null);

    const page = handle(ar.allocator(), idx.searcher(), .GET, "/search?q=truth");
    try testing.expectEqual(http.Status.ok, page.status);
    try testing.expect(std.mem.indexOf(u8, page.body, "href=\"https://example.org/pg1342\"") != null);

    // Hostile search text must produce a clean 4xx, never a 500.
    for ([_][]const u8{ "/api/v1/search?q=%22", "/api/v1/search?q=title%3Ax+OR+*", "/api/v1/search?q=%00", "/api/v1/search?q=NEAR(" }) |t| {
        const r = handle(ar.allocator(), idx.searcher(), .GET, t);
        try testing.expect(r.status == .ok or r.status == .bad_request);
    }
}

test "the API tells what it knows about each hit, takes filter and sort parameters, and refuses bad ones" {
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const day = 86400;
    const docs = [_]dk.document.Document{
        .{ .connector = "notes", .source_id = "a", .title = "Alpha", .text = "kernel notes", .canonical_url = "https://docs.example.org/guide/a.pdf", .content_type = "application/pdf", .author = "Jo", .language = "en", .modified_at = 20 * day, .extra = &.{.{ .key = "file_size", .value = "4096" }} },
        .{ .connector = "notes", .source_id = "b", .title = "Beta", .text = "kernel readme", .canonical_url = "https://example.org/b.md", .content_type = "text/markdown", .modified_at = 10 * day },
    };
    for (docs) |d| try idx.indexer().add(d.id(), d);
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const r = handle(a, idx.searcher(), .GET, "/api/v1/search?q=kernel&sort=oldest");
    try testing.expectEqual(http.Status.ok, r.status);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{});
    const hits = parsed.object.get("hits").?.array.items;
    try testing.expectEqual(@as(usize, 2), hits.len);
    try testing.expectEqualStrings("Beta", hits[0].object.get("title").?.string); // oldest first
    const first = hits[1].object;
    try testing.expectEqualStrings("pdf", first.get("kind").?.string);
    try testing.expectEqualStrings("docs.example.org", first.get("domain").?.string);
    try testing.expectEqualStrings("application/pdf", first.get("content_type").?.string);
    try testing.expectEqualStrings("Jo", first.get("author").?.string);
    try testing.expectEqual(@as(i64, 4096), first.get("size").?.integer);
    try testing.expectEqual(@as(i64, 20 * day), first.get("modified_at").?.integer);
    try testing.expect(std.mem.startsWith(u8, first.get("view_url").?.string, "/doc/"));

    // Repeated filter parameters, in the query language's spelling.
    const f = handle(a, idx.searcher(), .GET, "/api/v1/search?q=kernel&filter=ext:md&filter=-domain:docs.example.org");
    const only = (try std.json.parseFromSliceLeaky(std.json.Value, a, f.body, .{})).object.get("hits").?.array.items;
    try testing.expectEqual(@as(usize, 1), only.len);
    try testing.expectEqualStrings("Beta", only[0].object.get("title").?.string);
    // Mistakes are 400 with a name, never a crash.
    for ([_][]const u8{ "/api/v1/search?q=kernel&sort=sideways", "/api/v1/search?q=kernel&filter=nonsense:1", "/api/v1/search?q=kernel&filter=size:big" }) |t| {
        errdefer std.debug.print("target: {s}\n", .{t});
        try testing.expectEqual(http.Status.bad_request, handle(a, idx.searcher(), .GET, t).status);
    }
    // The page keeps the chosen order and offers it.
    const page = handle(a, idx.searcher(), .GET, "/search?q=kernel&sort=newest");
    try testing.expect(std.mem.indexOf(u8, page.body, "<option value=\"newest\" selected>Newest</option>") != null);
}

test "API keys and the anonymous scope decide what search, documents and articles show" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const wiki: dk.document.Document = .{ .connector = "wiki", .source_id = "1", .title = "Wiki page", .text = "the shared word lives here" };
    const notes: dk.document.Document = .{ .connector = "notes", .source_id = "1", .title = "Note", .text = "the shared word is also here" };
    try idx.indexer().add(wiki.id(), wiki);
    try idx.indexer().add(notes.id(), notes);

    const colls = [_]dk.config.Collection{
        .{ .name = "public", .sources = &.{"notes"} },
        .{ .name = "reference", .sources = &.{"wiki"} },
    };
    var store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer store.deinit();
    var tok_ref: [dk.access.token_len]u8 = undefined;
    var tok_all: [dk.access.token_len]u8 = undefined;
    var keys = try dk.access.add(a, testing.io, &.{}, "ref", &.{"reference"}, 1, &tok_ref);
    keys = try dk.access.add(a, testing.io, keys, "all", &.{"*"}, 2, &tok_all);
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);

    // Anonymous visitors see only the "public" collection; keys see theirs.
    const services: Services = .{ .collections = &colls, .anonymous = &.{"public"}, .keys = &store };
    const get = struct {
        fn at(arena: Allocator, searcher: dk.search.Searcher, sv: Services, target: []const u8, auth: ?[]const u8) Response {
            return handleAuthorized(arena, searcher, sv, .GET, target, auth);
        }
    }.at;
    const bearer = struct {
        fn of(arena: Allocator, token: []const u8) ![]const u8 {
            return std.fmt.allocPrint(arena, "Bearer {s}", .{token});
        }
    }.of;
    const wiki_hex = std.fmt.bytesToHex(wiki.id(), .lower);
    const notes_hex = std.fmt.bytesToHex(notes.id(), .lower);

    const anon = get(a, idx.searcher(), services, "/api/v1/search?q=shared", null);
    try testing.expectEqual(http.Status.ok, anon.status);
    try testing.expect(std.mem.indexOf(u8, anon.body, "\"connector\":\"notes\"") != null);
    try testing.expect(std.mem.indexOf(u8, anon.body, "\"connector\":\"wiki\"") == null);
    // The same through the page, and with the source named in the query or the parameters: still limited.
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), services, "/search?q=shared+source%3Awiki", null).body, "Wiki page") == null);
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), services, "/api/v1/search?q=shared&connector=wiki", null).body, "\"connector\":\"wiki\"") == null);
    // Documents outside the scope are as good as absent; those inside are shown.
    try testing.expectEqual(http.Status.not_found, get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/doc/{s}", .{wiki_hex}), null).status);
    try testing.expectEqual(http.Status.ok, get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/doc/{s}", .{notes_hex}), null).status);
    // A key for "reference" sees the wiki and not the notes; the key for everything sees both.
    const ref = get(a, idx.searcher(), services, "/api/v1/search?q=shared", try bearer(a, &tok_ref));
    try testing.expect(std.mem.indexOf(u8, ref.body, "\"connector\":\"wiki\"") != null and std.mem.indexOf(u8, ref.body, "\"connector\":\"notes\"") == null);
    try testing.expectEqual(http.Status.ok, get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/doc/{s}", .{wiki_hex}), try bearer(a, &tok_ref)).status);
    try testing.expectEqual(http.Status.not_found, get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/doc/{s}", .{notes_hex}), try bearer(a, &tok_ref)).status);
    const everything = get(a, idx.searcher(), services, "/api/v1/search?q=shared", try bearer(a, &tok_all));
    try testing.expect(std.mem.indexOf(u8, everything.body, "\"connector\":\"wiki\"") != null and std.mem.indexOf(u8, everything.body, "\"connector\":\"notes\"") != null);
    // The collection choice: the page offers the collections the caller may use, and "collection:" works in a query.
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), services, "/", null).body, "value=\"collection:public\"") != null);
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), services, "/", null).body, "value=\"collection:reference\"") == null);
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), services, "/", try bearer(a, &tok_all)).body, "value=\"collection:reference\"") != null);
    const by_coll = get(a, idx.searcher(), services, "/api/v1/search?q=shared+collection%3Areference", try bearer(a, &tok_all));
    try testing.expect(std.mem.indexOf(u8, by_coll.body, "\"connector\":\"wiki\"") != null and std.mem.indexOf(u8, by_coll.body, "\"connector\":\"notes\"") == null);
    // A key that is not valid is refused, not treated as anonymous.
    try testing.expectEqual(http.Status.unauthorized, get(a, idx.searcher(), services, "/api/v1/search?q=shared", "Bearer dkk_notakeynotakeynotakeynotakeynotakeynotake").status);
    try testing.expectEqual(http.Status.unauthorized, get(a, idx.searcher(), .{ .collections = &colls }, "/api/v1/search?q=shared", "Bearer dkk_x").status); // no key store
    // Nothing for anonymous visitors: the API needs a key, the page still loads and finds nothing.
    const closed: Services = .{ .collections = &colls, .anonymous = &.{}, .keys = &store };
    const need = get(a, idx.searcher(), closed, "/api/v1/search?q=shared", null);
    try testing.expectEqual(http.Status.unauthorized, need.status);
    try testing.expect(std.mem.indexOf(u8, need.body, "key_required") != null);
    try testing.expectEqual(http.Status.ok, get(a, idx.searcher(), closed, "/api/v1/health", null).status);
    try testing.expectEqual(http.Status.ok, get(a, idx.searcher(), closed, "/", null).status);
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), closed, "/search?q=shared", null).body, "Wiki page") == null);
    try testing.expectEqual(http.Status.ok, get(a, idx.searcher(), closed, "/api/v1/search?q=shared", try bearer(a, &tok_all)).status);
    // Without any access settings everything is open, as before.
    try testing.expectEqual(http.Status.ok, get(a, idx.searcher(), .{}, "/api/v1/search?q=shared", null).status);
}

test "retrieval: the best passages of the candidate documents, with headings, spans, neighbours and attribution" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id_a: dk.document.Id = .{ 0xaa, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const id_b: dk.document.Id = .{ 0xbb, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id_a, "# Mythology\n\n## Norse\n\nOdin had two ravens, Huginn and Muninn, who flew over the world.\n\n## Greek\n\nZeus ruled from Olympus and threw thunderbolts.");
    try mem.store().put(id_b, "A cookbook about bread and soup, with nothing about birds.");
    const hits = [_]dk.search.Hit{
        .{ .id = id_a, .connector = "books", .url = "file:///x/myth.md", .title = "Myths", .snippet = null, .score = 2 },
        .{ .id = id_b, .connector = "cooking", .url = null, .title = "Cooking", .snippet = null, .score = 1 },
    };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    const services: Services = .{ .content = mem.store() };
    const r = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=odin+ravens&k=3&context=1&chunk_chars=200&overlap=0");
    try testing.expectEqual(http.Status.ok, r.status);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
    defer parsed.deinit();
    const chunks = parsed.value.object.get("chunks").?.array.items;
    try testing.expect(chunks.len >= 1);
    const first = chunks[0].object;
    try testing.expectEqualStrings("books", first.get("source").?.string);
    try testing.expect(std.mem.indexOf(u8, first.get("text").?.string, "ravens") != null);
    try testing.expectEqualStrings("Mythology", first.get("heading").?.array.items[0].string);
    try testing.expect(std.mem.startsWith(u8, first.get("view_url").?.string, "/doc/aa"));
    try testing.expect(first.get("end").?.integer > first.get("start").?.integer);
    try testing.expect(first.get("of").?.integer >= 1);
    try testing.expect(first.get("page").? == .null);
    for (chunks) |c| try testing.expect(!std.mem.eql(u8, c.object.get("source").?.string, "cooking")); // no matching passage
    try testing.expectEqual(@as(i64, 2), parsed.value.object.get("candidates").?.integer);
    // The candidates were asked for like a search: the query's words, the sources picked.
    _ = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=odin&source=books&candidates=5");
    try testing.expectEqual(@as(u32, 5), fake.last.?.limit);
    try testing.expectEqualStrings("books", fake.last.?.filters[0].text);
    // A question is searched by its meaningful words, joined by OR.
    _ = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=What+did+the+ravens+of+Odin+do");
    try testing.expectEqualStrings("ravens OR Odin", fake.last.?.text);
    // The same work in two formats is one candidate (the Markdown one); dedupe=0 keeps both.
    const id_c: dk.document.Id = .{ 0xcc, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id_c, "Odin had two ravens (the PDF copy).");
    const dup_hits = [_]dk.search.Hit{
        .{ .id = id_c, .connector = "books", .url = "file:///x/myth.pdf", .title = "Myths", .snippet = null, .score = 3 },
        hits[0],
    };
    fake.result = .{ .hits = &dup_hits, .has_more = false };
    const merged = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=odin+ravens");
    var mp = try std.json.parseFromSlice(std.json.Value, testing.allocator, merged.body, .{});
    defer mp.deinit();
    try testing.expectEqual(@as(i64, 1), mp.value.object.get("candidates").?.integer);
    try testing.expectEqual(@as(i64, 1), mp.value.object.get("duplicates_merged").?.integer);
    for (mp.value.object.get("chunks").?.array.items) |c| try testing.expect(std.mem.startsWith(u8, c.object.get("view_url").?.string, "/doc/aa"));
    const both = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=odin+ravens&dedupe=0");
    var bp = try std.json.parseFromSlice(std.json.Value, testing.allocator, both.body, .{});
    defer bp.deinit();
    try testing.expectEqual(@as(i64, 2), bp.value.object.get("candidates").?.integer);
    // Bad parameters and a query with no words are refused, and so is a server with no stored texts.
    try testing.expectEqual(http.Status.bad_request, handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=odin&k=0").status);
    try testing.expectEqual(http.Status.bad_request, handleServices(ar.allocator(), fake.searcher(), services, .GET, "/api/v1/retrieve?q=ext%3Amd").status);
    try testing.expectEqual(http.Status.service_unavailable, handleServices(ar.allocator(), fake.searcher(), .{}, .GET, "/api/v1/retrieve?q=odin").status);
}

test "the Source filter is a list of tick boxes grouped by kind; the ticked ones are searched and stay ticked" {
    var store = dk.sourcestore.Store.init(testing.allocator, testing.io, &.{
        .{ .name = "wiki", .kind = "wikipedia" },
        .{ .name = "notes", .kind = "files" },
        .{ .name = "docs", .kind = "files" },
        .{ .name = "knots", .kind = "zim" },
        .{ .name = "chemistry", .kind = "zim" },
        .{ .name = "off", .kind = "files", .enabled = false },
    });
    defer store.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const services: Services = .{ .sources = &store };
    const home = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/");
    for ([_][]const u8{
        "<fieldset class=\"sources\">",
        "<strong>Local files</strong><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"kind:files\"> all of these</label><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"docs\"> docs</label><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"notes\"> notes</label>",
        "<strong>ZIM files</strong><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"kind:zim\"> all of these</label><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"chemistry\"> chemistry</label>",
        "<strong>Wikipedia</strong><label class=\"check\"><input type=\"checkbox\" name=\"source\" value=\"wiki\"> wiki</label>", // one source: no "all" box
    }) |n| {
        errdefer std.debug.print("missing: {s}\n", .{n});
        try testing.expect(std.mem.indexOf(u8, home.body, n) != null);
    }
    try testing.expect(std.mem.indexOf(u8, home.body, "value=\"off\"") == null); // disabled sources are not offered
    try testing.expect(std.mem.indexOf(u8, home.body, " checked>") == null); // nothing ticked: all sources

    // Several ticked sources are alternatives, stay ticked, and travel with the paging links.
    const two = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/search?q=x&source=wiki&source=notes");
    try testing.expect(std.mem.indexOf(u8, two.body, "value=\"wiki\" checked>") != null);
    try testing.expect(std.mem.indexOf(u8, two.body, "value=\"notes\" checked>") != null);
    try testing.expect(std.mem.indexOf(u8, two.body, "value=\"docs\" checked>") == null);
    const used2 = fake.last.?;
    try testing.expect(used2.connector == null);
    try testing.expectEqual(@as(usize, 2), used2.filters.len);
    try testing.expectEqualStrings("wiki", used2.filters[0].text);
    try testing.expectEqualStrings("notes", used2.filters[1].text);

    // "All of these" for a kind searches every source of the kind and ticks them all.
    const kind = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/search?q=x&source=kind:zim&source=wiki");
    try testing.expect(std.mem.indexOf(u8, kind.body, "value=\"kind:zim\" checked>") != null);
    try testing.expect(std.mem.indexOf(u8, kind.body, "value=\"knots\" checked>") != null);
    const used = fake.last.?;
    try testing.expectEqual(@as(usize, 3), used.filters.len);
    try testing.expectEqualStrings("chemistry", used.filters[0].text);
    try testing.expectEqualStrings("knots", used.filters[1].text);
    try testing.expectEqualStrings("wiki", used.filters[2].text);

    // The older single `connector=` parameter still works.
    const old = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/search?q=x&connector=wiki");
    try testing.expect(std.mem.indexOf(u8, old.body, "value=\"wiki\" checked>") != null);
    try testing.expectEqualStrings("wiki", fake.last.?.connector.?);

    // A kind with no sources matches nothing, never everything.
    _ = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/search?q=x&source=kind:feeds");
    try testing.expectEqual(@as(usize, 1), fake.last.?.filters.len);
    try testing.expectEqualStrings("(no source of that kind)", fake.last.?.filters[0].text);

    // A name that is not in the list stays ticked (escaped), so it can be unticked.
    const odd = handleServices(ar.allocator(), fake.searcher(), services, .GET, "/search?q=x&source=gone%3Cb%3E");
    try testing.expect(std.mem.indexOf(u8, odd.body, "<strong>Not configured</strong>") != null);
    try testing.expect(std.mem.indexOf(u8, odd.body, "value=\"gone&lt;b&gt;\" checked>") != null);
    // With no source store there is no list at all.
    const bare = handleServices(ar.allocator(), fake.searcher(), .{}, .GET, "/");
    try testing.expect(std.mem.indexOf(u8, bare.body, "fieldset") == null);
}

test "pages link the stylesheet by a content fingerprint, and the versioned address serves it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const home = handle(ar.allocator(), fake.searcher(), .GET, "/");
    const want = "href=\"/assets/style.css?v=" ++ html.style_version ++ "\"";
    try testing.expect(std.mem.indexOf(u8, home.body, want) != null);
    const css = handle(ar.allocator(), fake.searcher(), .GET, "/assets/style.css?v=" ++ html.style_version);
    try testing.expectEqual(http.Status.ok, css.status);
    try testing.expect(std.mem.indexOf(u8, css.body, ".sidetoggle") != null);
}

test "the document viewer shows what is known and the stored text, escaped; unknown ids are 404" {
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var store = dk.memory.MemoryContentStore.init(testing.allocator);
    defer store.deinit();
    const d: dk.document.Document = .{ .connector = "notes", .source_id = "a", .title = "Trip <plan>", .text = "Packing list & <b>route</b>", .canonical_url = "file:///home/me/notes/trip.md", .content_type = "text/markdown", .author = "Jo", .modified_at = 1_700_000_000, .language = "en" };
    try idx.indexer().add(d.id(), d);
    try store.store().put(d.id(), d.text.?);

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const hex = std.fmt.bytesToHex(d.id(), .lower);
    const target = try std.fmt.allocPrint(ar.allocator(), "/doc/{s}", .{hex});
    const r = handleServices(ar.allocator(), idx.searcher(), .{ .content = store.store() }, .GET, target);
    try testing.expectEqual(http.Status.ok, r.status);
    for ([_][]const u8{ "Trip &lt;plan&gt;", "Packing list &amp; <b>route</b>", "file:///home/me/notes/trip.md", "markdown", "2023-11-14", "Jo", "notes" }) |needle| {
        errdefer std.debug.print("missing: {s}\n{s}\n", .{ needle, r.body });
        try testing.expect(std.mem.indexOf(u8, r.body, needle) != null);
    }
    // Markdown is formatted, safely; the plain view is the escaped text.
    try testing.expect(std.mem.indexOf(u8, r.body, "class=\"doctext rendered\"") != null);
    const as_text = handleServices(ar.allocator(), idx.searcher(), .{ .content = store.store() }, .GET, try std.fmt.allocPrint(ar.allocator(), "{s}?view=text", .{target}));
    try testing.expect(std.mem.indexOf(u8, as_text.body, "<pre class=\"doctext\">") != null);
    try testing.expect(std.mem.indexOf(u8, as_text.body, "Packing list &amp; &lt;b&gt;route&lt;/b&gt;") != null); // plain text is escaped
    try testing.expect(std.mem.indexOf(u8, as_text.body, "Show it formatted") != null);
    // The file address is shown as text, never as a link a browser cannot follow.
    try testing.expect(std.mem.indexOf(u8, r.body, "href=\"file:") == null);

    // Without the content store only the metadata is shown.
    const bare = handleServices(ar.allocator(), idx.searcher(), .{}, .GET, target);
    try testing.expectEqual(http.Status.ok, bare.status);
    try testing.expect(std.mem.indexOf(u8, bare.body, "not stored on this server") != null);

    // Results link to the viewer when the address cannot be opened.
    const found = handleServices(ar.allocator(), idx.searcher(), .{}, .GET, "/search?q=packing");
    try testing.expect(std.mem.indexOf(u8, found.body, target) != null);

    for ([_][]const u8{ "/doc/", "/doc/zz", "/doc/00112233445566778899aabbccddeeff", "/doc/0011223344556677889900aabbccddeeffaa", "/doc/../etc/passwd" }) |t| {
        const nf = handleServices(ar.allocator(), idx.searcher(), .{}, .GET, t);
        errdefer std.debug.print("target: {s}\n", .{t});
        try testing.expectEqual(http.Status.not_found, nf.status);
    }
}

test "ZIM articles are served from the file: sanitized, links and images through us, redirects followed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sample.zim", .data = dk.zim_sample });
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const abs = try tmp.dir.realPathFileAlloc(testing.io, "sample.zim", a);
    const archives = [_]dk.zimserve.Archive{.{ .connector = "sea", .path = abs }};
    const svc: dk.zimserve.Service = .{ .io = testing.io, .gpa = testing.allocator, .archives = &archives };
    const services: Services = .{ .zims = &svc };
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const get = struct {
        fn at(arena: Allocator, f: *FakeSearch, sv: Services, path: []const u8) Response {
            return handleServices(arena, f.searcher(), sv, .GET, path);
        }
    }.at;

    const page = get(a, &fake, services, "/zim/sea/Lighthouse");
    try testing.expectEqual(http.Status.ok, page.status);
    try testing.expect(std.mem.startsWith(u8, page.content_type, "text/html"));
    for ([_][]const u8{ "<h1>Lighthouse</h1>", "A lighthouse is a tower", "polished the lens" }) |n| {
        errdefer std.debug.print("missing {s}\n{s}\n", .{ n, page.body });
        try testing.expect(std.mem.indexOf(u8, page.body, n) != null);
    }
    // The article's own script and style never reach the page.
    try testing.expect(std.mem.indexOf(u8, page.body, "var x=") == null);
    try testing.expect(std.mem.indexOf(u8, page.body, "p{}") == null);
    // A redirect shows its target; a picture and plain text are sent as they are.
    try testing.expect(std.mem.indexOf(u8, get(a, &fake, services, "/zim/sea/Light").body, "A lighthouse is a tower") != null);
    const logo = get(a, &fake, services, "/zim/sea/logo.png");
    try testing.expectEqualStrings("image/png", logo.content_type);
    try testing.expect(std.mem.startsWith(u8, logo.body, "\x89PNG"));
    const notes = get(a, &fake, services, "/zim/sea/notes.txt");
    try testing.expectEqualStrings("text/plain; charset=utf-8", notes.content_type);
    try testing.expect(std.mem.indexOf(u8, notes.body, "Spring tides") != null);
    // Percent-encoded paths work; unknown names and paths are 404, never an error page of ours.
    try testing.expectEqual(http.Status.ok, get(a, &fake, services, "/zim/sea/%4Cighthouse").status);
    for ([_][]const u8{ "/zim/sea/Nope", "/zim/other/Lighthouse", "/zim/sea/", "/zim/sea", "/zim/Sea/Lighthouse", "/zim/sea/%zz", "/zim/sea/M/Title", "/zim/../Lighthouse" }) |p| {
        errdefer std.debug.print("path: {s}\n", .{p});
        try testing.expectEqual(http.Status.not_found, get(a, &fake, services, p).status);
    }
    // Not configured: nothing is served.
    try testing.expectEqual(http.Status.not_found, get(a, &fake, .{}, "/zim/sea/Lighthouse").status);
}

test "office files open in the document server: the viewer link, Collabora's redirect, OnlyOffice's page, and WOPI with a token" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "notes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/report.docx", .data = "PK fake docx bytes" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/a.pdf", .data = "%PDF-1.4 fake" });
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = try std.fmt.allocPrint(a, "{s}/notes", .{try tmp.dir.realPathFileAlloc(testing.io, ".", a)});
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const docx: dk.document.Document = .{ .connector = "notes", .source_id = "d", .title = "Report", .text = "text", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/report.docx", .{base}), .modified_at = 1700000000 };
    const pdf: dk.document.Document = .{ .connector = "notes", .source_id = "p", .title = "P", .text = "text", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/a.pdf", .{base}) };
    const hidden: dk.document.Document = .{ .connector = "other", .source_id = "h", .title = "H", .text = "text", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/report.docx", .{base}) };
    for ([_]dk.document.Document{ docx, pdf, hidden }) |d| try idx.indexer().add(d.id(), d);
    const roots = [_]dk.originals.Root{ .{ .connector = "notes", .base = base }, .{ .connector = "other", .base = base } };
    const originals: dk.originals.Service = .{ .io = testing.io, .roots = &roots };
    var collabora = try dk.docserver.Service.init(testing.io, .{ .kind = .collabora, .url = "http://127.0.0.1:9980", .public_url = "http://172.17.0.1:8080" });
    var onlyoffice = try dk.docserver.Service.init(testing.io, .{ .kind = .onlyoffice, .url = "http://127.0.0.1:8090", .public_url = "http://172.17.0.1:8080", .jwt_secret = "s3cret" });
    const hex = std.fmt.bytesToHex(docx.id(), .lower);
    const pdf_hex = std.fmt.bytesToHex(pdf.id(), .lower);
    const hidden_hex = std.fmt.bytesToHex(hidden.id(), .lower);
    const with_c: Services = .{ .originals = &originals, .docserver = &collabora };
    const with_o: Services = .{ .originals = &originals, .docserver = &onlyoffice };
    const get = struct {
        fn at(arena: Allocator, searcher: dk.search.Searcher, sv: Services, target: []const u8) Response {
            return handleServices(arena, searcher, sv, .GET, target);
        }
    }.at;

    // The viewer offers the link for an office file only, and only when a document server is set up.
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/doc/{s}", .{hex})).body, "/open\">Open in the document viewer") != null);
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/doc/{s}", .{pdf_hex})).body, "document viewer") == null);
    try testing.expect(std.mem.indexOf(u8, get(a, idx.searcher(), .{ .originals = &originals }, try std.fmt.allocPrint(a, "/doc/{s}", .{hex})).body, "document viewer") == null);
    try testing.expectEqual(http.Status.not_found, get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/doc/{s}/open", .{pdf_hex})).status);
    try testing.expectEqual(http.Status.not_found, get(a, idx.searcher(), .{ .originals = &originals }, try std.fmt.allocPrint(a, "/doc/{s}/open", .{hex})).status);

    // Collabora: a redirect to its editor with the WOPI address and a token.
    const red = get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/doc/{s}/open", .{hex}));
    try testing.expectEqual(http.Status.see_other, red.status);
    var location: []const u8 = "";
    for (red.headers) |h| if (std.mem.eql(u8, h.name, "location")) {
        location = h.value;
    };
    try testing.expect(std.mem.startsWith(u8, location, "http://127.0.0.1:9980/browser/dist/cool.html?WOPISrc=http%3A%2F%2F172.17.0.1%3A8080%2Fwopi%2Ffiles%2F"));
    const token = location[std.mem.indexOf(u8, location, "access_token=").? + "access_token=".len ..];

    // WOPI with that token: the details and the file; with another document's id, a wrong token or none: refused.
    const info = get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/wopi/files/{s}?access_token={s}", .{ hex, token }));
    try testing.expectEqual(http.Status.ok, info.status);
    try testing.expect(std.mem.indexOf(u8, info.body, "\"BaseFileName\":\"report.docx\"") != null);
    try testing.expect(std.mem.indexOf(u8, info.body, "\"UserCanWrite\":false") != null);
    try testing.expect(std.mem.indexOf(u8, info.body, "\"Size\":18") != null);
    const body = get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/wopi/files/{s}/contents?access_token={s}", .{ hex, token }));
    try testing.expectEqual(http.Status.ok, body.status);
    try testing.expectEqualStrings("PK fake docx bytes", body.body);
    try testing.expectEqual(http.Status.unauthorized, get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/wopi/files/{s}/contents?access_token={s}", .{ hidden_hex, token })).status);
    try testing.expectEqual(http.Status.unauthorized, get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/wopi/files/{s}/contents", .{hex})).status);
    try testing.expectEqual(http.Status.unauthorized, get(a, idx.searcher(), with_c, try std.fmt.allocPrint(a, "/wopi/files/{s}/contents?access_token=nonsense", .{hex})).status);
    // Collabora also sends the token as an Authorization header; that must not be taken for an API key.
    const with_header = handleAuthorized(a, idx.searcher(), with_c, .GET, try std.fmt.allocPrint(a, "/wopi/files/{s}?access_token={s}", .{ hex, token }), try std.fmt.allocPrint(a, "Bearer {s}", .{token}));
    try testing.expectEqual(http.Status.ok, with_header.status);
    // A token from another server (another secret) is no good, and without a document server the paths do not exist.
    try testing.expectEqual(http.Status.unauthorized, get(a, idx.searcher(), with_o, try std.fmt.allocPrint(a, "/wopi/files/{s}/contents?access_token={s}", .{ hex, token })).status);
    try testing.expectEqual(http.Status.not_found, get(a, idx.searcher(), .{ .originals = &originals }, try std.fmt.allocPrint(a, "/wopi/files/{s}/contents?access_token={s}", .{ hex, token })).status);

    // A document the caller may not see cannot be opened, even though the document server could fetch it.
    const colls = [_]dk.config.Collection{.{ .name = "mine", .sources = &.{"notes"} }};
    const limited: Services = .{ .originals = &originals, .docserver = &collabora, .collections = &colls, .anonymous = &.{"mine"} };
    try testing.expectEqual(http.Status.see_other, get(a, idx.searcher(), limited, try std.fmt.allocPrint(a, "/doc/{s}/open", .{hex})).status);
    try testing.expectEqual(http.Status.not_found, get(a, idx.searcher(), limited, try std.fmt.allocPrint(a, "/doc/{s}/open", .{hidden_hex})).status);

    // OnlyOffice: a page with its viewer script, the file's token address, a JWT, and a policy that allows that script.
    const page = get(a, idx.searcher(), with_o, try std.fmt.allocPrint(a, "/doc/{s}/open", .{hex}));
    try testing.expectEqual(http.Status.ok, page.status);
    try testing.expect(std.mem.indexOf(u8, page.body, "http://127.0.0.1:8090/web-apps/apps/api/documents/api.js") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "DocsAPI.DocEditor") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "\"mode\":\"view\"") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, ",\"token\":\"ey") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "/wopi/files/") != null);
    var policy: []const u8 = "";
    for (page.headers) |h| if (std.mem.eql(u8, h.name, "content-security-policy")) {
        policy = h.value;
    };
    try testing.expect(std.mem.indexOf(u8, policy, "'sha256-") != null);
    var policies: usize = 0;
    for (page.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "content-security-policy")) {
        policies += 1;
    };
    try testing.expectEqual(@as(usize, 1), policies);
    try testing.expect(std.mem.indexOf(u8, policy, "frame-src http://127.0.0.1:8090") != null);
}

/// `resp` with the file it would send read into its body, and closed.
fn received(arena: Allocator, resp: Response) !Response {
    var got = resp;
    const f = resp.file orelse return got;
    defer f.file.close(f.io);
    const bytes = try arena.alloc(u8, @intCast(f.size));
    _ = try f.file.readPositionalAll(f.io, bytes, 0);
    got.body = bytes;
    got.file = null;
    return got;
}

test "original files are served only for sources that allow it, from inside their folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "notes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/a.pdf", .data = "%PDF-1.4 fake" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes/page.html", .data = "<script>alert(1)</script>" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "outside" });

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const abs = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const base = try std.fmt.allocPrint(a, "{s}/notes", .{abs});

    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const mk = struct {
        fn doc(connector: []const u8, id: []const u8, url: []const u8) dk.document.Document {
            return .{ .connector = connector, .source_id = id, .title = id, .text = "text", .canonical_url = url };
        }
    };
    const pdf = mk.doc("notes", "pdf", try std.fmt.allocPrint(a, "file://{s}/a.pdf", .{base}));
    const html_doc = mk.doc("notes", "html", try std.fmt.allocPrint(a, "file://{s}/page.html", .{base}));
    const outside = mk.doc("notes", "out", try std.fmt.allocPrint(a, "file://{s}/secret.txt", .{abs}));
    const other = mk.doc("elsewhere", "other", try std.fmt.allocPrint(a, "file://{s}/a.pdf", .{base}));
    for ([_]dk.document.Document{ pdf, html_doc, outside, other }) |d| try idx.indexer().add(d.id(), d);

    const roots = [_]dk.originals.Root{.{ .connector = "notes", .base = base }};
    const svc: dk.originals.Service = .{ .io = testing.io, .roots = &roots };
    const services: Services = .{ .originals = &svc };
    const get = struct {
        fn at(arena: Allocator, searcher: dk.search.Searcher, sv: Services, d: dk.document.Document, suffix: []const u8) !Response {
            const hex = std.fmt.bytesToHex(d.id(), .lower);
            return received(arena, handleServices(arena, searcher, sv, .GET, try std.fmt.allocPrint(arena, "/doc/{s}{s}", .{ hex, suffix })));
        }
    }.at;

    const r = try get(a, idx.searcher(), services, pdf, "/file");
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqualStrings("application/pdf", r.content_type);
    try testing.expectEqualStrings("%PDF-1.4 fake", r.body);
    var disposition: []const u8 = "";
    for (r.headers) |h| if (std.mem.eql(u8, h.name, "content-disposition")) {
        disposition = h.value;
    };
    try testing.expect(std.mem.startsWith(u8, disposition, "inline;"));

    // HTML is only ever shown as text.
    const h = try get(a, idx.searcher(), services, html_doc, "/file");
    try testing.expectEqualStrings("text/plain; charset=utf-8", h.content_type);

    // The viewer offers the original only where it can be opened.
    const page = try get(a, idx.searcher(), services, pdf, "");
    try testing.expect(std.mem.indexOf(u8, page.body, "/file\">Open the original file") != null);
    const page_off = try get(a, idx.searcher(), .{}, pdf, "");
    try testing.expect(std.mem.indexOf(u8, page_off.body, "Open the original file") == null);

    // Not allowed: no service, another source, a file outside the folder.
    try testing.expectEqual(http.Status.not_found, (try get(a, idx.searcher(), .{}, pdf, "/file")).status);
    try testing.expectEqual(http.Status.not_found, (try get(a, idx.searcher(), services, other, "/file")).status);
    try testing.expectEqual(http.Status.not_found, (try get(a, idx.searcher(), services, outside, "/file")).status);
    try testing.expectEqual(http.Status.not_found, (try get(a, idx.searcher(), services, pdf, "/file/x")).status);
}

test "peers: asked only on request, reported when they fail, never for a limited caller, and the page offers the box" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hits = [_]dk.search.Hit{.{ .id = .{ 0x11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .connector = "notes", .url = "https://e.org/a", .title = "Note", .snippet = null, .score = 1 }};
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    const peers_cfg = [_]dk.config.Peer{.{ .name = "office", .url = "http://127.0.0.1:1", .timeout_ms = 500 }};
    const svc = try dk.peers.Service.init(testing.allocator, testing.io, "home", &peers_cfg);
    defer svc.deinit();
    const colls = [_]dk.config.Collection{.{ .name = "public", .sources = &.{"notes"} }};
    const open: Services = .{ .peers = svc };
    // Not asked unless the request says so.
    const unasked = handleServices(a, fake.searcher(), open, .GET, "/api/v1/search?q=note");
    try testing.expect(std.mem.indexOf(u8, unasked.body, "\"peers\":null") != null);
    // Asked: the peer is down, the local result is still there and the peer is named in the report.
    const asked = handleServices(a, fake.searcher(), open, .GET, "/api/v1/search?q=note&peers=1");
    try testing.expectEqual(http.Status.ok, asked.status);
    try testing.expect(std.mem.indexOf(u8, asked.body, "\"peer\":\"office\"") != null);
    try testing.expect(std.mem.indexOf(u8, asked.body, "\"status\":\"down\"") != null);
    try testing.expect(std.mem.indexOf(u8, asked.body, "\"title\":\"Note\"") != null);
    // The page: the box on the home page and the results page, the note above the results.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), open, .GET, "/").body, "Also ask peers (office)") != null);
    const page = handleServices(a, fake.searcher(), open, .GET, "/search?q=note&peers=1");
    // (The peer failed a moment ago, so it is skipped now; either way the page says so.)
    try testing.expect(std.mem.indexOf(u8, page.body, "<strong>office</strong> was skipped") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "checked") != null);
    // Passages: asked for in the same way, reported in the same way; a limited caller gets none.
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    try mem.store().put(hits[0].id, "Odin had two ravens.");
    const with_content: Services = .{ .peers = svc, .content = mem.store() };
    svc.peers[0].quiet_until.store(0, .monotonic);
    const rp = handleServices(a, fake.searcher(), with_content, .GET, "/api/v1/retrieve?q=odin+ravens&peers=1");
    try testing.expectEqual(http.Status.ok, rp.status);
    try testing.expect(std.mem.indexOf(u8, rp.body, "\"peer\":\"office\"") != null);
    try testing.expect(std.mem.indexOf(u8, rp.body, "Odin had two ravens") != null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), with_content, .GET, "/api/v1/retrieve?q=odin+ravens").body, "\"peers\":null") != null);
    // A caller whose view is limited gets neither the box nor the peers.
    const limited: Services = .{ .peers = svc, .collections = &colls, .anonymous = &.{"public"} };
    const lim = handleServices(a, fake.searcher(), limited, .GET, "/api/v1/search?q=note&peers=1");
    try testing.expect(std.mem.indexOf(u8, lim.body, "\"peers\":null") != null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), limited, .GET, "/").body, "Also ask peers") == null);
}

test "results carry an identity that does not depend on the node: the address for web pages, the text for files" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id_a: dk.document.Id = .{ 0xa1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const id_b: dk.document.Id = .{ 0xb1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const id_c: dk.document.Id = .{ 0xc1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id_a, "the very same text");
    try mem.store().put(id_b, "the very same text");
    try mem.store().put(id_c, "another text");
    const hits = [_]dk.search.Hit{
        .{ .id = id_a, .connector = "disk1", .url = "file:///home/a/x.txt", .title = "A", .snippet = null, .score = 3 },
        .{ .id = id_b, .connector = "disk2", .url = "file:///mnt/b/y.txt", .title = "B", .snippet = null, .score = 2 },
        .{ .id = id_c, .connector = "disk2", .url = "file:///mnt/b/z.txt", .title = "C", .snippet = null, .score = 1 },
    };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    const r = handleServices(a, fake.searcher(), .{ .content = mem.store() }, .GET, "/api/v1/search?q=text");
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("hits").?.array.items;
    const ia = items[0].object.get("ident").?.string;
    try testing.expectEqual(@as(usize, 32), ia.len);
    try testing.expectEqualStrings(ia, items[1].object.get("ident").?.string); // the same text elsewhere
    try testing.expect(!std.mem.eql(u8, ia, items[2].object.get("ident").?.string));
    // Without stored text a file has no identity; a web page always does.
    const none = handleServices(a, fake.searcher(), .{}, .GET, "/api/v1/search?q=text");
    try testing.expect(std.mem.indexOf(u8, none.body, "\"ident\":null") != null);
}

test "a key with a limit gets 429 and retry-after once it is over it; other callers are not affected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer store.deinit();
    var tok_slow: [dk.access.token_len]u8 = undefined;
    var tok_free: [dk.access.token_len]u8 = undefined;
    var keys = try dk.access.addRated(a, testing.io, &.{}, "slow", &.{"*"}, 1, 2, &tok_slow);
    keys = try dk.access.add(a, testing.io, keys, "free", &.{"*"}, 2, &tok_free);
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const services: Services = .{ .keys = &store };
    const bearer = struct {
        fn of(arena: Allocator, t: []const u8) ![]const u8 {
            return std.fmt.allocPrint(arena, "Bearer {s}", .{t});
        }
    }.of;
    const slow = try bearer(a, &tok_slow);
    for (0..2) |_| try testing.expectEqual(http.Status.ok, handleAuthorized(a, fake.searcher(), services, .GET, "/api/v1/search?q=x", slow).status);
    const over = handleAuthorized(a, fake.searcher(), services, .GET, "/api/v1/search?q=x", slow);
    try testing.expectEqual(http.Status.too_many_requests, over.status);
    try testing.expect(std.mem.indexOf(u8, over.body, "rate_limited") != null);
    var retry: []const u8 = "";
    for (over.headers) |h| if (std.mem.eql(u8, h.name, "retry-after")) {
        retry = h.value;
    };
    try testing.expect((std.fmt.parseInt(u32, retry, 10) catch 0) >= 1);
    // The page says it too; anonymous callers and the key without a limit are not counted.
    try testing.expectEqual(http.Status.too_many_requests, handleAuthorized(a, fake.searcher(), services, .GET, "/search?q=x", slow).status);
    for (0..5) |_| try testing.expectEqual(http.Status.ok, handleAuthorized(a, fake.searcher(), services, .GET, "/api/v1/search?q=x", try bearer(a, &tok_free)).status);
    try testing.expectEqual(http.Status.ok, handleServices(a, fake.searcher(), services, .GET, "/api/v1/search?q=x").status);
}

test "source list with counts, the sources page, a default collection with the way out, and duplicates folded" {
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const docs = [_]dk.document.Document{
        .{ .connector = "books", .source_id = "1", .title = "Edda", .text = "ravens of the north", .canonical_url = "file:///b/edda.txt", .acquired_at = 1700000000 },
        .{ .connector = "backup", .source_id = "1", .title = "Edda copy", .text = "ravens of the north", .canonical_url = "file:///bk/edda.txt", .acquired_at = 1700000500 },
        .{ .connector = "notes", .source_id = "1", .title = "Note", .text = "ravens in my notes", .canonical_url = "file:///n/note.txt", .acquired_at = 1600000000 },
    };
    for (docs) |d| {
        try idx.indexer().add(d.id(), d);
        try mem.store().put(d.id(), d.text.?);
    }
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cfgs = [_]dk.config.Source{
        .{ .name = "books", .kind = "files", .options = &.{} },
        .{ .name = "backup", .kind = "files", .options = &.{} },
        .{ .name = "notes", .kind = "files", .options = &.{} },
    };
    var store = dk.sourcestore.Store.init(testing.allocator, testing.io, &cfgs);
    defer store.deinit();
    var stats = dk.sourcestats.Cache.init(testing.allocator, testing.io);
    defer stats.deinit();
    const colls = [_]dk.config.Collection{.{ .name = "reading", .sources = &.{ "books", "backup" } }};
    // Counted beside the requests: wait for the first count.
    _ = try stats.get(a, idx.searcher());
    stats.wait();
    const services: Services = .{ .sources = &store, .source_stats = &stats, .content = mem.store(), .collections = &colls, .default_collection = "reading" };

    // The picker shows how many documents each source has; the sources page lists them with their collections.
    const home = handleServices(a, idx.searcher(), services, .GET, "/");
    try testing.expect(std.mem.indexOf(u8, home.body, "books <small class=\"muted\">(1)</small>") != null);
    const sp = handleServices(a, idx.searcher(), services, .GET, "/sources");
    try testing.expectEqual(http.Status.ok, sp.status);
    try testing.expect(std.mem.indexOf(u8, sp.body, "<strong>notes</strong>") != null);
    try testing.expect(std.mem.indexOf(u8, sp.body, "reading") != null);
    try testing.expect(std.mem.indexOf(u8, sp.body, "href=\"/search?q=source%3Abooks\"") != null);

    // Nothing picked: the default collection, with a note and the link to everything; the notes source is left out.
    const def = handleServices(a, idx.searcher(), services, .GET, "/search?q=ravens");
    try testing.expect(std.mem.indexOf(u8, def.body, "Searching only <strong>reading</strong>") != null);
    try testing.expect(std.mem.indexOf(u8, def.body, "Note") == null);
    try testing.expect(std.mem.indexOf(u8, def.body, "sources=all") != null);
    // The same text in two sources is one result naming the other.
    try testing.expect(std.mem.indexOf(u8, def.body, "same text in ") != null);
    try testing.expect(std.mem.indexOf(u8, def.body, "Edda copy") == null);
    // Everything on request; the pager keeps that; a pick or group=0 changes it.
    const all = handleServices(a, idx.searcher(), services, .GET, "/search?q=ravens&sources=all");
    try testing.expect(std.mem.indexOf(u8, all.body, "Note") != null);
    try testing.expect(std.mem.indexOf(u8, all.body, "Searching only") == null);
    const picked = handleServices(a, idx.searcher(), services, .GET, "/search?q=ravens&source=notes");
    try testing.expect(std.mem.indexOf(u8, picked.body, "Searching only") == null and std.mem.indexOf(u8, picked.body, "Note") != null);
    const ungrouped = handleServices(a, idx.searcher(), services, .GET, "/search?q=ravens&sources=all&group=0");
    try testing.expect(std.mem.indexOf(u8, ungrouped.body, "Edda copy") != null);
    // The API is not limited by the default, and folds duplicates only when asked.
    const api = handleServices(a, idx.searcher(), services, .GET, "/api/v1/search?q=ravens");
    try testing.expect(std.mem.indexOf(u8, api.body, "\"Note\"") != null and std.mem.indexOf(u8, api.body, "Edda copy") != null);
    const grouped = handleServices(a, idx.searcher(), services, .GET, "/api/v1/search?q=ravens&group=1");
    try testing.expect(std.mem.indexOf(u8, grouped.body, "Edda copy") == null);
    try testing.expect(std.mem.indexOf(u8, grouped.body, "\"same_in\":[\"backup\"]") != null or std.mem.indexOf(u8, grouped.body, "\"same_in\":[\"books\"]") != null);
    // A caller who cannot see all of the default collection is not given the default.
    const partial = [_]dk.config.Collection{ .{ .name = "reading", .sources = &.{ "books", "backup" } }, .{ .name = "bk", .sources = &.{"books"} } };
    const limited: Services = .{ .sources = &store, .source_stats = &stats, .content = mem.store(), .collections = &partial, .default_collection = "reading", .anonymous = &.{"bk"} };
    const lim = handleServices(a, idx.searcher(), limited, .GET, "/search?q=ravens");
    try testing.expect(std.mem.indexOf(u8, lim.body, "Searching only") == null);
}

test "semantic=1 says why when it cannot reorder, and the plain results are still returned" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hits = [_]dk.search.Hit{.{ .id = .{ 0x21, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .connector = "n", .url = null, .title = "Lamp", .snippet = null, .score = 1 }};
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    // Not configured.
    const none = handleServices(a, fake.searcher(), .{}, .GET, "/api/v1/search?q=lamp&semantic=1");
    try testing.expectEqual(http.Status.ok, none.status);
    try testing.expect(std.mem.indexOf(u8, none.body, "no embedding model configured") != null);
    try testing.expect(std.mem.indexOf(u8, none.body, "\"title\":\"Lamp\"") != null);
    // Not asked for: no note at all.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), .{}, .GET, "/api/v1/search?q=lamp").body, "\"semantic\":null") != null);
    // Configured, but no vectors made yet.
    const client = try dk.embed.Client.init(testing.allocator, testing.io, .{ .url = "http://127.0.0.1:1", .model = "m", .timeout_ms = 300 });
    defer client.deinit();
    const svc: dk.embed.Service = .{ .client = client, .vectors_path = "/nonexistent-dksearch/vectors.db" };
    const nov = handleServices(a, fake.searcher(), .{ .embed = &svc }, .GET, "/api/v1/search?q=lamp&semantic=1");
    try testing.expect(std.mem.indexOf(u8, nov.body, "no vectors yet") != null);
    // Vectors exist, the model server is down: the query cannot be embedded.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const vp = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/vectors.db", .{tmp.sub_path}, 0);
    var store = try dk.embed.Store.open(vp);
    try store.put(hits[0].id, "m", &.{ 1.0, 0.0 });
    store.close();
    const svc2: dk.embed.Service = .{ .client = client, .vectors_path = vp };
    const down = handleServices(a, fake.searcher(), .{ .embed = &svc2 }, .GET, "/api/v1/search?q=lamp&semantic=1");
    try testing.expectEqual(http.Status.ok, down.status);
    try testing.expect(std.mem.indexOf(u8, down.body, "could not be reached") != null);
    // Paging past the first page is not reordered.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), .{ .embed = &svc2 }, .GET, "/api/v1/search?q=lamp&semantic=1&offset=10").body, "first page") != null);
    // The search page offers the choice when a model is set up (and not otherwise), and says what happened.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), .{}, .GET, "/").body, "Also search by meaning") == null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), .{ .embed = &svc2 }, .GET, "/").body, "Also search by meaning (AI)") != null);
    const page = handleServices(a, fake.searcher(), .{ .embed = &svc2 }, .GET, "/search?q=lamp&semantic=1");
    try testing.expectEqual(http.Status.ok, page.status);
    try testing.expect(std.mem.indexOf(u8, page.body, "name=\"semantic\" value=\"1\" checked") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Not ordered by meaning") != null and std.mem.indexOf(u8, page.body, "could not be reached") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Lamp") != null); // the plain results are still shown
}

test "export: only shared sources, only with a key that covers them, paged with a cursor, with their text and rights" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const docs = [_]dk.document.Document{
        .{ .connector = "books", .source_id = "1", .title = "Edda", .text = "ravens of the north", .canonical_url = "https://e.org/edda", .modified_at = 500 },
        .{ .connector = "books", .source_id = "2", .title = "Saga", .text = "a second book", .canonical_url = "file:///b/saga.txt" },
        .{ .connector = "diary", .source_id = "1", .title = "Diary", .text = "private words" },
        .{ .connector = "secret", .source_id = "1", .title = "Secret", .text = "forbidden words" },
    };
    for (docs) |d| {
        try idx.indexer().add(d.id(), d);
        try mem.store().put(d.id(), d.text.?);
    }
    const cfgs = [_]dk.config.Source{
        .{ .name = "books", .kind = "files", .share = true, .rights = .allowed },
        .{ .name = "diary", .kind = "files" },
        .{ .name = "secret", .kind = "files", .share = true, .rights = .forbidden }, // refused by the file's validation; here for the API's own check
        .{ .name = "off", .kind = "files", .enabled = false, .share = true },
    };
    var sources = dk.sourcestore.Store.init(testing.allocator, testing.io, &cfgs);
    defer sources.deinit();
    var keys_store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer keys_store.deinit();
    var tok_all: [dk.access.token_len]u8 = undefined;
    var tok_diary: [dk.access.token_len]u8 = undefined;
    var keys = try dk.access.add(a, testing.io, &.{}, "all", &.{"*"}, 1, &tok_all);
    keys = try dk.access.add(a, testing.io, keys, "diaryonly", &.{"onlydiary"}, 2, &tok_diary);
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);
    const colls = [_]dk.config.Collection{.{ .name = "onlydiary", .sources = &.{"diary"} }};
    const services: Services = .{ .sources = &sources, .content = mem.store(), .keys = &keys_store, .collections = &colls };
    const get = struct {
        fn at(arena: Allocator, searcher: dk.search.Searcher, sv: Services, target: []const u8, token: ?[]const u8) !Response {
            const auth: ?[]const u8 = if (token) |t| try std.fmt.allocPrint(arena, "Bearer {s}", .{t}) else null;
            return handleAuthorized(arena, searcher, sv, .GET, target, auth);
        }
    }.at;

    // No key: refused, however open the server is.
    try testing.expectEqual(http.Status.unauthorized, (try get(a, idx.searcher(), services, "/api/v1/export?source=books", null)).status);
    // A key for everything: the shared source, with text, rights and an identity.
    const r = try get(a, idx.searcher(), services, "/api/v1/export?source=books&limit=1", &tok_all);
    try testing.expectEqual(http.Status.ok, r.status);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
    defer parsed.deinit();
    const first = parsed.value.object.get("documents").?.array.items;
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("ravens of the north", first[0].object.get("text").?.string);
    try testing.expectEqualStrings("allowed", first[0].object.get("redistribution").?.string);
    try testing.expectEqual(@as(usize, 32), first[0].object.get("ident").?.string.len);
    const next = parsed.value.object.get("next").?.string;
    // The next page continues after the cursor and ends.
    const r2 = try get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/api/v1/export?source=books&limit=1&after={s}", .{next}), &tok_all);
    try testing.expect(std.mem.indexOf(u8, r2.body, "a second book") != null and std.mem.indexOf(u8, r2.body, "ravens") == null);
    const r3 = try get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/api/v1/export?source=books&limit=50&after={s}", .{next}), &tok_all);
    try testing.expect(std.mem.indexOf(u8, r3.body, "\"next\":null") != null);
    // Not shared, forbidden, switched off, unknown, or outside the key's collections: all the same answer.
    for ([_][]const u8{ "diary", "secret", "off", "nosuch" }) |name| {
        const x = try get(a, idx.searcher(), services, try std.fmt.allocPrint(a, "/api/v1/export?source={s}", .{name}), &tok_all);
        try testing.expectEqual(http.Status.not_found, x.status);
    }
    try testing.expectEqual(http.Status.not_found, (try get(a, idx.searcher(), services, "/api/v1/export?source=books", &tok_diary)).status);
    // Bad parameters.
    try testing.expectEqual(http.Status.bad_request, (try get(a, idx.searcher(), services, "/api/v1/export", &tok_all)).status);
    try testing.expectEqual(http.Status.bad_request, (try get(a, idx.searcher(), services, "/api/v1/export?source=books&limit=1000", &tok_all)).status);
    try testing.expectEqual(http.Status.bad_request, (try get(a, idx.searcher(), services, "/api/v1/export?source=books&after=-1", &tok_all)).status);
}

test "peers offered for introduction: only with a key, only those marked, with name and address and nothing else" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var keys_store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer keys_store.deinit();
    var tok: [dk.access.token_len]u8 = undefined;
    const keys = try dk.access.add(a, testing.io, &.{}, "k", &.{"*"}, 1, &tok);
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);
    const cfgs = [_]dk.config.Peer{
        .{ .name = "lab", .url = "https://lab.example.org", .key = "dkk_secretsecret", .introduce = true },
        .{ .name = "hidden", .url = "https://hidden.example.org", .key = "dkk_other" },
        .{ .name = "off", .url = "https://off.example.org", .introduce = true, .enabled = false },
    };
    const svc = try dk.peers.Service.init(testing.allocator, testing.io, "home", &cfgs);
    defer svc.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const services: Services = .{ .peers = svc, .keys = &keys_store };
    try testing.expectEqual(http.Status.unauthorized, handleServices(a, fake.searcher(), services, .GET, "/api/v1/peers").status);
    const r = handleAuthorized(a, fake.searcher(), services, .GET, "/api/v1/peers", try std.fmt.allocPrint(a, "Bearer {s}", .{&tok}));
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(std.mem.indexOf(u8, r.body, "\"name\":\"lab\"") != null and std.mem.indexOf(u8, r.body, "https://lab.example.org") != null);
    try testing.expect(std.mem.indexOf(u8, r.body, "hidden") == null and std.mem.indexOf(u8, r.body, "off.example") == null);
    try testing.expect(std.mem.indexOf(u8, r.body, "secret") == null and std.mem.indexOf(u8, r.body, "dkk_") == null); // no key ever leaves
    try testing.expect(std.mem.indexOf(u8, r.body, "\"node\":\"home\"") != null);
}

test "a key bound to a node works only with that node's signature on that very request; answers are signed for callers that ask" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const caller = dk.identity.Identity.generate(testing.io);
    const stranger = dk.identity.Identity.generate(testing.io);
    const me = dk.identity.Identity.generate(testing.io);
    var caller_id: [dk.identity.id_len]u8 = undefined;
    var keys_store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer keys_store.deinit();
    var tok_bound: [dk.access.token_len]u8 = undefined;
    var tok_plain: [dk.access.token_len]u8 = undefined;
    var keys = try dk.access.addBound(a, testing.io, &.{}, "bound", &.{"*"}, 1, 0, caller.idText(&caller_id), &tok_bound);
    keys = try dk.access.add(a, testing.io, keys, "plain", &.{"*"}, 2, &tok_plain);
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);
    var replay = dk.identity.Replay.init(testing.allocator, testing.io);
    defer replay.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const services: Services = .{ .keys = &keys_store, .identity = &me, .replay = &replay };
    const target = "/api/v1/search?q=odin";
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{&tok_bound});
    const host = "peer.example.org:8080";

    // No signature, or a bad one: refused, with the reason.
    const unsigned = handleSigned(a, fake.searcher(), services, .GET, target, bearer, .{ .host = host });
    try testing.expectEqual(http.Status.unauthorized, unsigned.status);
    try testing.expect(std.mem.indexOf(u8, unsigned.body, "signed request") != null);
    const by_stranger = try dk.identity.signRequest(a, testing.io, &stranger, "GET", target, host);
    const wrong = handleSigned(a, fake.searcher(), services, .GET, target, bearer, .{ .host = host, .signed = .{ .node = by_stranger.node, .time = by_stranger.time, .nonce = by_stranger.nonce, .sig = by_stranger.sig } });
    try testing.expectEqual(http.Status.unauthorized, wrong.status);
    try testing.expect(std.mem.indexOf(u8, wrong.body, "another node") != null);
    // The bound node's own signature: accepted, and the answer is signed over the nonce.
    const h = try dk.identity.signRequest(a, testing.io, &caller, "GET", target, host);
    const signed: dk.identity.Signed = .{ .node = h.node, .time = h.time, .nonce = h.nonce, .sig = h.sig };
    const ok = handleSigned(a, fake.searcher(), services, .GET, target, bearer, .{ .host = host, .signed = signed });
    try testing.expectEqual(http.Status.ok, ok.status);
    var dk_node: []const u8 = "";
    var dk_sig: []const u8 = "";
    for (ok.headers) |hd| {
        if (std.mem.eql(u8, hd.name, "dk-node")) dk_node = hd.value;
        if (std.mem.eql(u8, hd.name, "dk-sig")) dk_sig = hd.value;
    }
    var my_id: [dk.identity.id_len]u8 = undefined;
    try testing.expectEqualStrings(me.idText(&my_id), dk_node);
    try testing.expect(dk.identity.verifyResponse(a, me.publicKey(), dk_sig, h.nonce, 200, ok.body));
    // The same signed request again, for another path, or for another host: refused.
    const again = handleSigned(a, fake.searcher(), services, .GET, target, bearer, .{ .host = host, .signed = signed });
    try testing.expectEqual(http.Status.unauthorized, again.status);
    try testing.expect(std.mem.indexOf(u8, again.body, "already used") != null);
    const h2 = try dk.identity.signRequest(a, testing.io, &caller, "GET", target, host);
    const s2: dk.identity.Signed = .{ .node = h2.node, .time = h2.time, .nonce = h2.nonce, .sig = h2.sig };
    try testing.expectEqual(http.Status.unauthorized, handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=thor", bearer, .{ .host = host, .signed = s2 }).status);
    try testing.expectEqual(http.Status.unauthorized, handleSigned(a, fake.searcher(), services, .GET, target, bearer, .{ .host = "evil.example.org", .signed = s2 }).status);
    // A key that is not bound needs no signature; a node without an identity cannot honour a bound key.
    try testing.expectEqual(http.Status.ok, handleSigned(a, fake.searcher(), services, .GET, target, try std.fmt.allocPrint(a, "Bearer {s}", .{&tok_plain}), .{}).status);
    const no_identity: Services = .{ .keys = &keys_store };
    try testing.expectEqual(http.Status.unauthorized, handleSigned(a, fake.searcher(), no_identity, .GET, target, bearer, .{ .host = host, .signed = signed }).status);
    // A caller that only sends a nonce gets a signed answer, without having proved who it is.
    const nonce_only = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/health", null, .{ .nonce_only = "abcdefghijklmnopqrstuv" });
    var has_sig = false;
    for (nonce_only.headers) |hd| if (std.mem.eql(u8, hd.name, "dk-sig")) {
        has_sig = true;
    };
    try testing.expect(has_sig);
}

test "the fallback: nothing without it, links when local results are few, web results only when asked, labelled external" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hit: dk.search.Hit = .{ .id = .{ 0x31, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .connector = "n", .url = null, .title = "Lamp", .snippet = null, .score = 1 };
    const one = [_]dk.search.Hit{hit};
    var few: FakeSearch = .{ .result = .{ .hits = &one, .has_more = false } };
    var none: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    // Off: no mention of other engines at all.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, few.searcher(), .{}, .GET, "/search?q=lamp").body, "Search elsewhere") == null);
    const engines = [_]dk.fallback.Engine{ dk.fallback.builtin("duckduckgo").?, .{ .name = "mine", .label = "Mine <b>", .url = "https://s.example.org/?q=%s" } };
    var settings: dk.fallback.Settings = .{ .engines = &engines, .min_results = 3 };
    const services: Services = .{ .fallback = &settings };
    const page = handleServices(a, few.searcher(), services, .GET, "/search?q=odin+%26+ravens");
    try testing.expect(std.mem.indexOf(u8, page.body, "Search elsewhere") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "https://duckduckgo.com/?q=odin+%26+ravens") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Mine &lt;b&gt;") != null); // the label is escaped
    try testing.expect(std.mem.indexOf(u8, page.body, "rel=\"noopener noreferrer nofollow\"") != null);
    // Enough local results: the links are not shown; with the minimum at 0 they always are.
    settings.min_results = 1;
    try testing.expect(std.mem.indexOf(u8, handleServices(a, few.searcher(), services, .GET, "/search?q=lamp").body, "Search elsewhere") == null);
    settings.min_results = 0;
    try testing.expect(std.mem.indexOf(u8, handleServices(a, few.searcher(), services, .GET, "/search?q=lamp").body, "Search elsewhere") != null);
    settings.min_results = 3;
    // Nothing found at all: the links are there.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, none.searcher(), services, .GET, "/search?q=zzz").body, "Search elsewhere") != null);
    // Providers: offered, not asked by default; asked on request, a failure is said, the limit is said.
    const provs = [_]dk.fallback.Provider{.{ .name = "mine", .kind = .searxng, .url = "http://127.0.0.1:1", .timeout_ms = 300 }};
    const svc = try dk.fallback.Service.init(testing.allocator, testing.io, &provs, 2);
    defer svc.deinit();
    settings.service = svc;
    const offered = handleServices(a, few.searcher(), services, .GET, "/search?q=lamp");
    try testing.expect(std.mem.indexOf(u8, offered.body, "Also search the web through mine") != null);
    try testing.expect(std.mem.indexOf(u8, offered.body, "From the web") == null);
    const asked = handleServices(a, few.searcher(), services, .GET, "/search?q=lamp&web=1");
    try testing.expect(std.mem.indexOf(u8, asked.body, "mine: no answer") != null);
    // The API only with fallback=1, and not for a caller who cannot search.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, few.searcher(), services, .GET, "/api/v1/search?q=lamp").body, "\"external\":null") != null);
    const api = handleServices(a, few.searcher(), services, .GET, "/api/v1/search?q=lamp&fallback=1");
    try testing.expect(std.mem.indexOf(u8, api.body, "\"external_status\":[{\"provider\":\"mine\"") != null);
    const colls = [_]dk.config.Collection{.{ .name = "c", .sources = &.{"n"} }};
    const closed: Services = .{ .fallback = &settings, .collections = &colls, .anonymous = &.{} };
    try testing.expect(std.mem.indexOf(u8, handleServices(a, few.searcher(), closed, .GET, "/search?q=lamp").body, "Search elsewhere") == null);
}

test "suggestions complete the last word; an empty result offers a spelling that finds something" {
    const Spell = struct {
        var hit = [_]dk.search.Hit{.{ .id = @splat(7), .connector = "t", .url = "https://e.org/e", .title = "Elephants", .snippet = null, .score = 1 }};
        fn search(_: *anyopaque, _: Allocator, q: dk.search.Query) dk.search.Error!dk.search.Page {
            if (std.mem.eql(u8, q.text, "elephant")) return .{ .hits = &hit, .has_more = false };
            return .{ .hits = &.{}, .has_more = false };
        }
        fn words(_: *anyopaque, arena: Allocator, w: []const u8, kind: dk.search.WordKind, _: u32) dk.search.Error![]const []const u8 {
            const list = try arena.alloc([]const u8, 1);
            if (kind == .known) return &.{}; // nothing typed in this test is a word the index has
            list[0] = if (kind == .prefix) "elephant" else if (std.mem.eql(u8, w, "elefant")) "elephant" else "zzz";
            return if (kind == .spelling and !std.mem.eql(u8, w, "elefant")) &.{} else list;
        }
    };
    var dummy: u8 = 0;
    const s: dk.search.Searcher = .{ .ptr = &dummy, .vtable = &.{ .search = Spell.search, .words = Spell.words } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const sug = handle(a, s, .GET, "/api/v1/suggest?q=big+ele");
    try testing.expectEqual(http.Status.ok, sug.status);
    try testing.expect(std.mem.indexOf(u8, sug.body, "\"big elephant\"") != null);
    // Operators and an empty or finished (trailing space) query give nothing.
    try testing.expect(std.mem.indexOf(u8, handle(a, s, .GET, "/api/v1/suggest?q=ele*").body, "\"suggestions\":[]") != null);
    try testing.expect(std.mem.indexOf(u8, handle(a, s, .GET, "/api/v1/suggest?q=").body, "\"suggestions\":[]") != null);
    const page = handle(a, s, .GET, "/search?q=elefant");
    try testing.expect(std.mem.indexOf(u8, page.body, "Did you mean") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "q=elephant") != null);
    // A query that found something, or whose correction finds nothing, offers nothing.
    try testing.expect(std.mem.indexOf(u8, handle(a, s, .GET, "/search?q=elephant").body, "Did you mean") == null);
    try testing.expect(std.mem.indexOf(u8, handle(a, s, .GET, "/search?q=qqqq").body, "Did you mean") == null);
}

test "snippets=N adds further excerpts from the stored text, in the page and in the API, and the pager keeps the choice" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id: dk.document.Id = .{ 0x51, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "The raven opens the tale. ");
    for (0..30) |_| try text.appendSlice(testing.allocator, "Filler about harvests and the weather in the valley. ");
    try text.appendSlice(testing.allocator, "A second raven watches from the roof of the hall. ");
    try mem.store().put(id, text.items);
    var hits = [_]dk.search.Hit{.{ .id = id, .connector = "books", .url = "https://e.org/saga", .title = "Saga", .snippet = "The \x02raven\x03 opens the tale.", .score = 1 }};
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = true } };
    const services: Services = .{ .content = mem.store() };
    // Not asked: nothing more.
    const unasked = handleServices(a, fake.searcher(), services, .GET, "/api/v1/search?q=raven");
    try testing.expect(std.mem.indexOf(u8, unasked.body, "\"more_snippets\":[]") != null);
    // Asked: the second place of the word appears, marked.
    const api = handleServices(a, fake.searcher(), services, .GET, "/api/v1/search?q=raven&snippets=3");
    try testing.expect(std.mem.indexOf(u8, api.body, "roof of the hall") != null);
    try testing.expect(std.mem.indexOf(u8, api.body, "\\u0002raven\\u0003") != null);
    const page = handleServices(a, fake.searcher(), services, .GET, "/search?q=raven&snippets=3");
    try testing.expect(std.mem.indexOf(u8, page.body, "<p class=\"snippet more\">") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "snippets=3") != null); // kept by the next-page link
    // A hit whose text is not stored, or a silly value, is shown as usual.
    var other = [_]dk.search.Hit{.{ .id = @splat(9), .connector = "books", .url = "https://e.org/x", .title = "X", .snippet = null, .score = 1 }};
    fake.result = .{ .hits = &other, .has_more = false };
    try testing.expect(std.mem.indexOf(u8, handleServices(a, fake.searcher(), services, .GET, "/search?q=raven&snippets=99").body, "snippet more") == null);
}

test "similar documents: the words that set a document apart are searched for, the document itself and what the caller may not see are left out" {
    const Sim = struct {
        var query_seen: [200]u8 = undefined;
        var query_len: usize = 0;
        var hits = [_]dk.search.Hit{
            .{ .id = @splat(1), .connector = "books", .url = "https://e.org/self", .title = "Self", .snippet = null, .score = 3 },
            .{ .id = @splat(2), .connector = "books", .url = "https://e.org/a", .title = "Other A", .snippet = null, .score = 2 },
            .{ .id = @splat(3), .connector = "books", .url = "https://e.org/b", .title = "Other B", .snippet = null, .score = 1 },
        };
        fn search(_: *anyopaque, _: Allocator, q: dk.search.Query) dk.search.Error!dk.search.Page {
            query_len = @min(q.text.len, query_seen.len);
            @memcpy(query_seen[0..query_len], q.text[0..query_len]);
            return .{ .hits = &hits, .has_more = false };
        }
        fn info(_: *anyopaque, _: Allocator, id: dk.document.Id) dk.search.Error!?dk.search.Hit {
            for (hits) |h| if (std.mem.eql(u8, &h.id, &id)) return h;
            return null;
        }
        fn docFreq(_: *anyopaque, arena: Allocator, words: []const []const u8) dk.search.Error![]const u32 {
            const out = try arena.alloc(u32, words.len);
            for (words, out) |w, *o| o.* = if (std.mem.eql(u8, w, "raven")) 3 else if (std.mem.eql(u8, w, "valley")) 90 else 5;
            return out;
        }
        fn stats(_: *anyopaque, arena: Allocator) dk.search.Error![]const dk.search.SourceStat {
            const out = try arena.alloc(dk.search.SourceStat, 1);
            out[0] = .{ .name = "books", .docs = 100, .last_added = null };
            return out;
        }
    };
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    try mem.store().put(@splat(1), "The raven and the valley. Raven again, ravens everywhere, valley valley valley, ancient sagas.");
    var dummy: u8 = 0;
    const s: dk.search.Searcher = .{ .ptr = &dummy, .vtable = &.{ .search = Sim.search, .info = Sim.info, .doc_freq = Sim.docFreq, .source_stats = Sim.stats } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hex = "01010101010101010101010101010101";
    const r = handleServices(a, s, .{ .content = mem.store() }, .GET, "/api/v1/similar?id=" ++ hex);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expect(std.mem.indexOf(u8, r.body, "Other A") != null and std.mem.indexOf(u8, r.body, "Other B") != null);
    try testing.expect(std.mem.indexOf(u8, r.body, "\"Self\"") == null); // not itself
    try testing.expect(std.mem.indexOf(u8, Sim.query_seen[0..Sim.query_len], "raven") != null);
    try testing.expect(std.mem.indexOf(u8, Sim.query_seen[0..Sim.query_len], "valley") == null); // too common
    try testing.expect(std.mem.indexOf(u8, Sim.query_seen[0..Sim.query_len], " OR ") != null);
    // The document page lists them.
    const page = handleServices(a, s, .{ .content = mem.store() }, .GET, "/doc/" ++ hex);
    try testing.expect(std.mem.indexOf(u8, page.body, "Similar documents") != null);
    // Bad ids and unknown documents.
    try testing.expectEqual(http.Status.bad_request, handleServices(a, s, .{ .content = mem.store() }, .GET, "/api/v1/similar?id=zz").status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, .{ .content = mem.store() }, .GET, "/api/v1/similar?id=09090909090909090909090909090909").status);
    try testing.expectEqual(http.Status.bad_request, handleServices(a, s, .{ .content = mem.store() }, .GET, "/api/v1/similar?id=" ++ hex ++ "&limit=0").status);
    // Without the stored text there is nothing to go on.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, s, .{}, .GET, "/api/v1/similar?id=" ++ hex).body, "\"hits\":[]") != null);
}

test "blocked domains: their documents are not found by id, not offered as similar, not taken from peers or fallbacks" {
    var lists: dk.domainlist.Lists = .{};
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    _ = try lists.blocked.add(a, "bad.example");
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id_bad: dk.document.Id = @splat(0x61);
    const id_ok: dk.document.Id = @splat(0x62);
    try mem.store().put(id_bad, "text of a blocked page");
    try mem.store().put(id_ok, "text of a fine page");
    var hits = [_]dk.search.Hit{
        .{ .id = id_bad, .connector = "web", .url = "https://www.bad.example/x", .title = "Bad", .snippet = null, .score = 2, .domain = "www.bad.example" },
        .{ .id = id_ok, .connector = "web", .url = "https://good.example/y", .title = "Good", .snippet = null, .score = 1, .domain = "good.example" },
    };
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    const Info = struct {
        var all: []const dk.search.Hit = &.{};
        fn info(_: *anyopaque, _: Allocator, id: dk.document.Id) dk.search.Error!?dk.search.Hit {
            for (all) |h| if (std.mem.eql(u8, &h.id, &id)) return h;
            return null;
        }
        fn search(ptr: *anyopaque, _: Allocator, q: dk.search.Query) dk.search.Error!dk.search.Page {
            _ = q;
            _ = ptr;
            return .{ .hits = all, .has_more = false };
        }
    };
    Info.all = &hits;
    _ = &fake;
    var dummy: u8 = 0;
    const s: dk.search.Searcher = .{ .ptr = &dummy, .vtable = &.{ .search = Info.search, .info = Info.info } };
    const services: Services = .{ .content = mem.store(), .lists = &lists };
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, services, .GET, "/doc/61616161616161616161616161616161").status);
    try testing.expectEqual(http.Status.ok, handleServices(a, s, services, .GET, "/doc/62626262626262626262626262626262").status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, services, .GET, "/api/v1/similar?id=61616161616161616161616161616161").status);
    // Without the lists the same document opens.
    try testing.expectEqual(http.Status.ok, handleServices(a, s, .{ .content = mem.store() }, .GET, "/doc/61616161616161616161616161616161").status);
    try testing.expect(hitBlocked(services, hits[0]) and !hitBlocked(services, hits[1]));
    const kept = try withoutBlocked(a, services, &hits);
    try testing.expectEqual(@as(usize, 1), kept.len);
    // A hit with no domain is judged by its address.
    var bare = hits[0];
    bare.domain = null;
    try testing.expect(hitBlocked(services, bare));
}

test "results on hidden networks are marked, and per_domain is checked" {
    var hits = [_]dk.search.Hit{
        .{ .id = @splat(1), .connector = "web", .url = "http://abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion/", .title = "Hidden", .snippet = null, .score = 2 },
        .{ .id = @splat(2), .connector = "web", .url = "https://example.org/", .title = "Plain", .snippet = null, .score = 1 },
    };
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const api = run(&fake, .GET, "/api/v1/search?q=hidden", &ar);
    try testing.expect(std.mem.indexOf(u8, api.body, "\"network\":\"onion\"") != null);
    try testing.expect(std.mem.indexOf(u8, api.body, "\"network\":null") != null);
    const page = run(&fake, .GET, "/search?q=hidden", &ar);
    try testing.expect(std.mem.indexOf(u8, page.body, ">Tor</span>") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Tor Browser") != null);
    // per_domain reaches the search; silly values are refused.
    _ = run(&fake, .GET, "/api/v1/search?q=hidden&per_domain=2", &ar);
    try testing.expectEqual(@as(u32, 2), fake.last.?.per_domain);
    try testing.expectEqual(http.Status.bad_request, run(&fake, .GET, "/api/v1/search?q=hidden&per_domain=99", &ar).status);
    try testing.expectEqual(http.Status.bad_request, run(&fake, .GET, "/api/v1/search?q=hidden&per_domain=x", &ar).status);
    // The server's default applies when the request says nothing.
    _ = handleServices(a, fake.searcher(), .{ .per_domain = 3 }, .GET, "/api/v1/search?q=hidden");
    try testing.expectEqual(@as(u32, 3), fake.last.?.per_domain);
}

test "safe search: on for visitors, a PIN unlocks a browser for a while, an adult key is never filtered, the ban is never lifted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var pin_secret: dk.secrets.Secrets = .{};
    defer pin_secret.deinit(testing.allocator);
    try pin_secret.setPassword(testing.allocator, testing.io, "4321");
    try dk.secrets.save(testing.io, tmp.dir, dk.safesearch.pin_file_name, pin_secret);
    var unlock = try dk.safesearch.Unlock.init(testing.allocator, testing.io, tmp.dir, 8);
    defer unlock.deinit();
    var lists: dk.domainlist.Lists = .{};
    _ = try lists.blocked.add(a, "banned.example");
    _ = try lists.safe.add(a, "adult.example");
    var keys_store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer keys_store.deinit();
    var tok_adult: [dk.access.token_len]u8 = undefined;
    var tok_kid: [dk.access.token_len]u8 = undefined;
    var keys = try dk.access.add(a, testing.io, &.{}, "adult", &.{"*"}, 1, &tok_adult);
    keys = try dk.access.withAdult(a, keys, "adult");
    keys = try dk.access.add(a, testing.io, keys, "kid", &.{"*"}, 2, &tok_kid);
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const services: Services = .{ .lists = &lists, .safe_default = true, .unlock = &unlock, .keys = &keys_store };
    // The visitor's search is marked safe; the key marked adult is not.
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{});
    try testing.expect(fake.last.?.safe_search);
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", try std.fmt.allocPrint(a, "Bearer {s}", .{&tok_adult}), .{});
    try testing.expect(!fake.last.?.safe_search);
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", try std.fmt.allocPrint(a, "Bearer {s}", .{&tok_kid}), .{});
    try testing.expect(fake.last.?.safe_search);
    // The page says so, with a way to unlock.
    const home = handleSigned(a, fake.searcher(), services, .GET, "/", null, .{});
    try testing.expect(std.mem.indexOf(u8, home.body, "Safe search is on.") != null and std.mem.indexOf(u8, home.body, "action=\"/unlock\"") != null and std.mem.indexOf(u8, home.body, "name=\"pin\"") != null);
    // The unlock form: a wrong PIN is told so and sets nothing; the right one sets a cookie.
    try testing.expectEqual(http.Status.ok, handleSigned(a, fake.searcher(), services, .GET, "/unlock", null, .{}).status);
    const wrong = handleSigned(a, fake.searcher(), services, .POST, "/unlock", null, .{ .body = "pin=0000" });
    try testing.expect(std.mem.indexOf(u8, wrong.body, "not right") != null);
    try testing.expect(headerValue(wrong, "set-cookie") == null);
    const right = handleSigned(a, fake.searcher(), services, .POST, "/unlock", null, .{ .body = "pin=4321" });
    try testing.expectEqual(http.Status.see_other, right.status);
    const set = headerValue(right, "set-cookie").?;
    try testing.expect(std.mem.startsWith(u8, set, "dks_adult=") and std.mem.indexOf(u8, set, "HttpOnly") != null and std.mem.indexOf(u8, set, "Max-Age=28800") != null);
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    // With the cookie the search is not safe, the page says so, and the ban is still on.
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = cookie });
    try testing.expect(!fake.last.?.safe_search);
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/", null, .{ .cookie = cookie }).body, "Safe search is off in this browser") != null);
    var unlocked_services = services;
    unlocked_services.safe = false;
    try testing.expect(hitBlocked(unlocked_services, .{ .id = @splat(1), .connector = "w", .url = "https://banned.example/x", .title = null, .snippet = null, .score = 1 }));
    try testing.expect(!hitBlocked(unlocked_services, .{ .id = @splat(2), .connector = "w", .url = "https://adult.example/x", .title = null, .snippet = null, .score = 1 }));
    var safe_services = services;
    safe_services.safe = true;
    try testing.expect(hitBlocked(safe_services, .{ .id = @splat(2), .connector = "w", .url = "https://adult.example/x", .title = null, .snippet = null, .score = 1 }));
    // Turning it back on ends the unlock.
    const back = handleSigned(a, fake.searcher(), services, .POST, "/lock", null, .{ .cookie = cookie });
    try testing.expectEqual(http.Status.see_other, back.status);
    try testing.expect(std.mem.indexOf(u8, headerValue(back, "set-cookie").?, "Max-Age=0") != null);
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = cookie });
    try testing.expect(fake.last.?.safe_search);
    // For a browser signed in with an adult key, "Turn it back on" sets a cookie that keeps safe search on.
    const adult_cookie = try std.fmt.allocPrint(a, "dks_key={s}", .{&tok_adult});
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = adult_cookie });
    try testing.expect(!fake.last.?.safe_search);
    var sets_forced = false;
    for (back.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "set-cookie") and std.mem.startsWith(u8, h.value, "dks_safe=on")) {
        sets_forced = true;
    };
    try testing.expect(sets_forced);
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = try std.fmt.allocPrint(a, "{s}; dks_safe=on", .{adult_cookie}) });
    try testing.expect(fake.last.?.safe_search);
    // The buttons return to the search the visitor was on (never to another address).
    const on_search = handleSigned(a, fake.searcher(), services, .GET, "/search?q=odin&type=images", null, .{});
    try testing.expect(std.mem.indexOf(u8, on_search.body, "name=\"back\" value=\"/search?q=odin&amp;type=images\"") != null);
    const back_ok = handleSigned(a, fake.searcher(), services, .POST, "/lock", null, .{ .cookie = cookie, .body = "back=%2Fsearch%3Fq%3Dodin%26type%3Dimages" });
    try testing.expectEqualStrings("/search?q=odin&type=images", headerValue(back_ok, "location").?);
    const back_bad = handleSigned(a, fake.searcher(), services, .POST, "/lock", null, .{ .cookie = cookie, .body = "back=https%3A%2F%2Fevil.example%2F" });
    try testing.expectEqualStrings("/", headerValue(back_bad, "location").?);
    const back_slashes = handleSigned(a, fake.searcher(), services, .POST, "/lock", null, .{ .cookie = cookie, .body = "back=%2F%2Fevil.example" });
    try testing.expectEqualStrings("/", headerValue(back_slashes, "location").?);
    const unlock_back = handleSigned(a, fake.searcher(), services, .POST, "/unlock", null, .{ .body = "pin=4321&back=%2Fsearch%3Fq%3Dodin" });
    try testing.expectEqualStrings("/search?q=odin", headerValue(unlock_back, "location").?);
    // Without a PIN, or with safe search off, there is nothing to unlock.
    const no_unlock: Services = .{ .lists = &lists, .safe_default = true };
    try testing.expectEqual(http.Status.not_found, handleSigned(a, fake.searcher(), no_unlock, .GET, "/unlock", null, .{}).status);
    _ = handleSigned(a, fake.searcher(), .{ .lists = &lists }, .GET, "/api/v1/search?q=odin", null, .{});
    try testing.expect(!fake.last.?.safe_search);
}

test "sign in with a key: the browser gets the key's collections, an adult key skips safe search, a bad or removed key is anonymous again" {
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var keys_store = dk.access.KeyStore.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer keys_store.deinit();
    const cols = [_]dk.config.Collection{
        .{ .name = "web", .description = "", .sources = &.{"curated"} },
        .{ .name = "books", .description = "", .sources = &.{"folklore"} },
    };
    var tok_me: [dk.access.token_len]u8 = undefined;
    var tok_adult: [dk.access.token_len]u8 = undefined;
    var keys = try dk.access.add(a, testing.io, &.{}, "me", &.{"*"}, 1, &tok_me);
    keys = try dk.access.add(a, testing.io, keys, "grown-up", &.{"*"}, 2, &tok_adult);
    keys = try dk.access.withAdult(a, keys, "grown-up");
    try dk.access.save(a, testing.io, tmp.dir, dk.access.file_name, keys);
    const made_token: []const u8 = &tok_me;
    const adult_token: []const u8 = &tok_adult;
    var lists: dk.domainlist.Lists = .{};
    const services: Services = .{ .keys = &keys_store, .collections = &cols, .anonymous = &.{"web"}, .lists = &lists, .safe_default = true };
    // Anonymous: only the public collection, safe search on, and the page offers signing in.
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{});
    try testing.expect(fake.last.?.safe_search);
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/", null, .{}).body, "class=\"loginbtn\"><a href=\"/login\">Login</a>") != null);
    try testing.expectEqual(http.Status.ok, handleSigned(a, fake.searcher(), services, .GET, "/login", null, .{}).status);
    // A wrong key is told so and sets nothing; a good one sets the cookie.
    const wrong = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=dkk_nope" });
    try testing.expectEqual(http.Status.ok, wrong.status);
    try testing.expect(std.mem.indexOf(u8, wrong.body, "not valid") != null and headerValue(wrong, "set-cookie") == null);
    const good = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = try std.fmt.allocPrint(a, "credential={s}", .{made_token}) });
    try testing.expectEqual(http.Status.see_other, good.status);
    const set = headerValue(good, "set-cookie").?;
    try testing.expect(std.mem.startsWith(u8, set, "dks_key=dkk_") and std.mem.indexOf(u8, set, "HttpOnly") != null and std.mem.indexOf(u8, set, "Secure") == null);
    const cookie = try std.fmt.allocPrint(a, "other=1; dks_key={s}", .{made_token});
    // With the cookie: the key's scope (everything, for --all), keyed, the page offers signing out.
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = cookie });
    try testing.expect(fake.last.?.safe_search); // this key is not an adult key
    const signed = handleSigned(a, fake.searcher(), services, .GET, "/", null, .{ .cookie = cookie });
    try testing.expect(std.mem.indexOf(u8, signed.body, "action=\"/logout\"") != null and std.mem.indexOf(u8, signed.body, ">Logout<") != null);
    // An adult key skips safe search.
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = try std.fmt.allocPrint(a, "dks_key={s}", .{adult_token}) });
    try testing.expect(!fake.last.?.safe_search);
    // A key that is not valid (any more) is anonymous, not an error.
    const stale = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = "dks_key=dkk_removed" });
    try testing.expectEqual(http.Status.ok, stale.status);
    try testing.expect(fake.last.?.safe_search);
    // Signing out clears the cookie. Behind HTTPS the cookie is Secure.
    const out = handleSigned(a, fake.searcher(), services, .POST, "/logout", null, .{ .cookie = cookie });
    try testing.expectEqual(http.Status.see_other, out.status);
    try testing.expect(std.mem.indexOf(u8, headerValue(out, "set-cookie").?, "Max-Age=0") != null);
    var https = services;
    https.cookie_secure = true;
    const secure_login = handleSigned(a, fake.searcher(), https, .POST, "/login", null, .{ .body = try std.fmt.allocPrint(a, "credential={s}", .{made_token}) });
    try testing.expect(std.mem.indexOf(u8, headerValue(secure_login, "set-cookie").?, "; Secure") != null);
    // A server without keys has no sign-in page.
    try testing.expectEqual(http.Status.not_found, handleSigned(a, fake.searcher(), .{}, .GET, "/login", null, .{}).status);
}

test "an account logs in by name, sees its own sources, and a required login shuts visitors out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var accounts: dk.accounts.Store = .{ .io = testing.io, .data_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    try accounts.put(testing.allocator, a, .{ .name = "tyler", .hash = "", .sources = &.{"books"} }, "long enough");
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const services: Services = .{ .accounts = &accounts };

    const good = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "name=Tyler&credential=long+enough" });
    const set = headerValue(good, "set-cookie").?;
    try testing.expect(std.mem.startsWith(u8, set, "dks_user=tyler."));
    const header = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    const scope = try scopeFor(a, services, null, .{ .cookie = header }, .GET, "/");
    try testing.expectEqualStrings("books", scope.ok.scope.sources.?[0]);
    try testing.expect(!scope.ok.owner);

    // Visitors see everything until a login is required, then nothing.
    try testing.expect((try scopeFor(a, services, null, .{}, .GET, "/")).ok.scope.sources == null);
    try accounts.setRequireLogin(a, true);
    try testing.expect((try scopeFor(a, services, null, .{}, .GET, "/")).ok.scope.none());
    try testing.expect((try scopeFor(a, services, null, .{ .cookie = header }, .GET, "/")).ok.user != null);
}

test "owner login: the password gives the full view with safe search lifted, a wrong one is told so, and logout clears the cookie" {
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    const cols = [_]dk.config.Collection{.{ .name = "web", .description = "", .sources = &.{"curated"} }};
    var lists: dk.domainlist.Lists = .{};
    const services: Services = .{ .owner = &owner, .collections = &cols, .anonymous = &.{"web"}, .lists = &lists, .safe_default = true };
    // No password yet: no button, and the page says what to do.
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/", null, .{}).body, "loginbtn") == null);
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=whatever" }).body, "no owner password") != null);
    try owner.setPassword("correct horse battery");
    // A visitor: the public collection, safe search on, and a Login button.
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{});
    try testing.expect(fake.last.?.safe_search);
    try testing.expect(fake.last.?.scope != null); // only the public collection
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/", null, .{}).body, ">Login</a>") != null);
    // A wrong password is told so and sets nothing; the right one sets the owner cookie.
    const wrong = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=not+the+password" });
    try testing.expect(std.mem.indexOf(u8, wrong.body, "not right") != null and headerValue(wrong, "set-cookie") == null);
    const good = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" });
    try testing.expectEqual(http.Status.see_other, good.status);
    const set = headerValue(good, "set-cookie").?;
    try testing.expect(std.mem.startsWith(u8, set, "dks_owner=") and std.mem.indexOf(u8, set, "HttpOnly") != null and std.mem.indexOf(u8, set, "Max-Age=2592000") != null);
    // With the cookie: every source (no scope), safe search lifted, a Logout button.
    const cookie = set["dks_owner=".len..std.mem.indexOfScalar(u8, set, ';').?];
    const header = try std.fmt.allocPrint(a, "other=1; dks_owner={s}", .{cookie});
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = header });
    try testing.expect(!fake.last.?.safe_search);
    try testing.expect(fake.last.?.scope == null); // no limit: every source
    const home = handleSigned(a, fake.searcher(), services, .GET, "/", null, .{ .cookie = header });
    try testing.expect(std.mem.indexOf(u8, home.body, ">Logout<") != null and std.mem.indexOf(u8, home.body, ">Login</a>") == null);
    // Logout clears the three sign-in cookies; a changed password ends every login.
    const out = handleSigned(a, fake.searcher(), services, .POST, "/logout", null, .{ .cookie = header });
    try testing.expectEqual(http.Status.see_other, out.status);
    var cleared: u32 = 0;
    for (out.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "set-cookie") and std.mem.indexOf(u8, h.value, "Max-Age=0") != null) {
        cleared += 1;
    };
    try testing.expectEqual(@as(u32, 3), cleared);
    try owner.setPassword("a different password");
    _ = handleSigned(a, fake.searcher(), services, .GET, "/api/v1/search?q=odin", null, .{ .cookie = header });
    try testing.expect(fake.last.?.safe_search);
}

test "the search pages load the script that makes the box multi-line, and serve it" {
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const home = run(&fake, .GET, "/", &ar);
    try testing.expect(std.mem.indexOf(u8, home.body, "<script src=\"/assets/search.js?v=") != null);
    // The box is still a plain input, so the page works without the script (Enter searches).
    try testing.expect(std.mem.indexOf(u8, home.body, "<input type=\"search\" name=\"q\"") != null);
    try testing.expect(std.mem.indexOf(u8, run(&fake, .GET, "/search?q=odin", &ar).body, "/assets/search.js") != null);
    const js = run(&fake, .GET, "/assets/search.js", &ar);
    try testing.expectEqual(http.Status.ok, js.status);
    try testing.expect(std.mem.startsWith(u8, js.content_type, "text/javascript"));
    try testing.expect(std.mem.indexOf(u8, js.body, "shiftKey") != null and std.mem.indexOf(u8, js.body, "requestSubmit") != null);
    // A query with a line break searches like one with a space.
    try testing.expectEqual(http.Status.ok, run(&fake, .GET, "/search?q=odin%0D%0Aoneeye", &ar).status);
}

test "thumbnails: made on first use from the original, kept, served after the original is gone; what cannot be shrunk goes to the original; off means none" {
    if (!dk.image.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "pics");
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = try std.fmt.allocPrint(a, "{s}/pics", .{try tmp.dir.realPathFileAlloc(testing.io, ".", a)});
    // A real picture (made by the encoder) and a file that is a picture only by its name.
    const raw = try a.alloc(u8, 400 * 300 * 3);
    for (raw, 0..) |*b, i| b.* = @intCast((i * 7) % 256);
    const big = try dk.jpegenc.encodeRgb(testing.allocator, raw, 400, 300, 90);
    defer testing.allocator.free(big);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pics/sky.jpg", .data = big });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pics/logo.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\"/>" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pics/scan.tif", .data = "II*\x00 not read here" });
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const sky: dk.document.Document = .{ .connector = "pics", .source_id = "sky", .title = "sky", .text = "blue sky", .content_type = "image/jpeg", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/sky.jpg", .{base}) };
    const logo: dk.document.Document = .{ .connector = "pics", .source_id = "logo", .title = "logo", .text = "a logo", .content_type = "image/svg+xml", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/logo.svg", .{base}) };
    const page: dk.document.Document = .{ .connector = "pics", .source_id = "page", .title = "page", .text = "words", .content_type = "text/plain", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/sky.jpg", .{base}) };
    const scan: dk.document.Document = .{ .connector = "pics", .source_id = "scan", .title = "scan", .text = "a scan", .content_type = "image/tiff", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/scan.tif", .{base}) };
    for ([_]dk.document.Document{ sky, logo, page, scan }) |d| try idx.indexer().add(d.id(), d);
    const roots = [_]dk.originals.Root{.{ .connector = "pics", .base = base }};
    const originals: dk.originals.Service = .{ .io = testing.io, .roots = &roots };
    const thumb_dir = try std.fmt.allocPrint(a, "{s}/thumbs", .{try tmp.dir.realPathFileAlloc(testing.io, ".", a)});
    var cache = dk.thumbcache.Cache.init(testing.allocator, testing.io, .{ .dir = thumb_dir, .max_bytes = 1 << 28, .px = 100, .quality = 70 });
    defer cache.deinit();
    const services: Services = .{ .originals = &originals, .thumbs = &cache };
    const s = idx.searcher();
    const sky_hex = std.fmt.bytesToHex(sky.id(), .lower);
    const logo_hex = std.fmt.bytesToHex(logo.id(), .lower);
    const page_hex = std.fmt.bytesToHex(page.id(), .lower);
    // First use: made from the original, small, and stored.
    const first = handleServices(a, s, services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&sky_hex}));
    try testing.expectEqual(http.Status.ok, first.status);
    try testing.expectEqualStrings("image/jpeg", first.content_type);
    try testing.expect(first.body.len < big.len);
    const got = try dk.image.info(first.body);
    try testing.expect(got.width == 100 and got.height == 75);
    try testing.expect(std.mem.indexOf(u8, headerValue(first, "cache-control").?, "max-age=86400") != null);
    try testing.expectEqual(@as(u64, 1), cache.stats(a).files);
    // The original is replaced by another picture: the thumbnail is made again.
    try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    const other = try dk.jpegenc.encodeRgb(testing.allocator, raw, 300, 400, 90);
    defer testing.allocator.free(other);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pics/sky.jpg", .data = other });
    const redrawn = handleServices(a, s, services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&sky_hex}));
    try testing.expectEqual(@as(u32, 75), (try dk.image.info(redrawn.body)).width);
    // The original goes away: the stored thumbnail is still served.
    try tmp.dir.deleteFile(testing.io, "pics/sky.jpg");
    const again = handleServices(a, s, services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&sky_hex}));
    try testing.expectEqual(http.Status.ok, again.status);
    try testing.expectEqualSlices(u8, redrawn.body, again.body);
    // An SVG is drawn.
    const drawn = handleServices(a, s, services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&logo_hex}));
    try testing.expectEqual(http.Status.ok, drawn.status);
    try testing.expectEqualStrings("image/jpeg", drawn.content_type);
    // A picture format that is not shrunk here goes to the original; a document that is not a picture is not found.
    const scan_hex = std.fmt.bytesToHex(scan.id(), .lower);
    const tif = handleServices(a, s, services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&scan_hex}));
    try testing.expectEqual(http.Status.see_other, tif.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "/doc/{s}/file", .{&scan_hex}), headerValue(tif, "location").?);
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&page_hex})).status);
    // Off: no route. On: the gallery asks for thumbnails.
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, .{ .originals = &originals }, .GET, try std.fmt.allocPrint(a, "/doc/{s}/thumb", .{&sky_hex})).status);
    const gallery = handleServices(a, s, services, .GET, "/search?q=sky&images=1");
    try testing.expect(std.mem.indexOf(u8, gallery.body, "/thumb\"") != null);
    const without = handleServices(a, s, .{ .originals = &originals }, .GET, "/search?q=sky&images=1");
    try testing.expect(std.mem.indexOf(u8, without.body, "/thumb\"") == null);
}

test "trusted first: asked for by the server's default or by a request, and then no cursor is offered" {
    var hits = [_]dk.search.Hit{.{ .id = @splat(1), .connector = "books", .url = "https://e.org/a", .title = "A", .snippet = null, .score = 2 }};
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = true } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    _ = run(&fake, .GET, "/api/v1/search?q=odin", &ar);
    try testing.expect(fake.last.?.trusted_first == null);
    const with_cursor = run(&fake, .GET, "/api/v1/search?q=odin", &ar);
    try testing.expect(std.mem.indexOf(u8, with_cursor.body, "next_cursor\":\"") != null);
    _ = run(&fake, .GET, "/api/v1/search?q=odin&trusted=1", &ar);
    try testing.expect(fake.last.?.trusted_first.?);
    const trusted = run(&fake, .GET, "/api/v1/search?q=odin&trusted=1", &ar);
    try testing.expect(std.mem.indexOf(u8, trusted.body, "next_cursor\":null") != null);
    try testing.expectEqual(http.Status.bad_request, run(&fake, .GET, "/api/v1/search?q=odin&trusted=maybe", &ar).status);
    _ = handleServices(a, fake.searcher(), .{ .trusted_first = true, .trusted_min_boost = 200 }, .GET, "/api/v1/search?q=odin");
    try testing.expect(fake.last.?.trusted_first.? and fake.last.?.trusted_min_percent == 200);
    _ = handleServices(a, fake.searcher(), .{ .trusted_first = true }, .GET, "/api/v1/search?q=odin&trusted=0");
    try testing.expect(!fake.last.?.trusted_first.?);
}

test "the Images button shows only pictures as a gallery, from this server's own files, and the pager keeps the choice" {
    var hits = [_]dk.search.Hit{
        .{ .id = @splat(1), .connector = "pics", .url = "file:///pics/blue-sky.png", .title = "blue-sky", .snippet = null, .score = 2, .kind = "image" },
        .{ .id = @splat(2), .connector = "pics", .url = "file:///pics/other.svg", .title = "other", .snippet = null, .score = 1, .kind = "image" },
    };
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = true } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // The form has the button; an ordinary search is the usual list and asks for no kind.
    try testing.expect(std.mem.indexOf(u8, run(&fake, .GET, "/", &ar).body, "name=\"type\" value=\"images\"") != null);
    const ordinary = run(&fake, .GET, "/search?q=wallpapers", &ar);
    try testing.expect(std.mem.indexOf(u8, ordinary.body, "class=\"gallery\"") == null and std.mem.indexOf(u8, ordinary.body, "<ol class=\"results\"") != null);
    // An ordinary search leaves pictures out (the button finds them), unless the search itself asks for a kind of file.
    var left_out = false;
    for (fake.last.?.filter_strings) |f| if (std.mem.eql(u8, f, "-kind:image")) {
        left_out = true;
    };
    try testing.expect(left_out);
    _ = run(&fake, .GET, "/search?q=wallpapers+kind%3Aimage", &ar);
    for (fake.last.?.filter_strings) |f| try testing.expect(!std.mem.eql(u8, f, "-kind:image"));
    // The gallery is not held to a few pictures per site (it would show a row or two); a text search is, and the box may be empty.
    _ = handleServices(ar.allocator(), fake.searcher(), .{ .per_domain = 3 }, .GET, "/search?q=sky&type=images");
    try testing.expectEqual(@as(u32, 0), fake.last.?.per_domain);
    _ = handleServices(ar.allocator(), fake.searcher(), .{ .per_domain = 3 }, .GET, "/search?q=&type=images");
    try testing.expectEqual(@as(u32, 0), fake.last.?.per_domain);
    _ = handleServices(ar.allocator(), fake.searcher(), .{ .per_domain = 3 }, .GET, "/search?q=&type=docs");
    try testing.expectEqual(@as(u32, 0), fake.last.?.per_domain);
    _ = handleServices(ar.allocator(), fake.searcher(), .{ .per_domain = 3 }, .GET, "/search?q=sky");
    try testing.expectEqual(@as(u32, 3), fake.last.?.per_domain);
    _ = run(&fake, .GET, "/search?q=wallpapers&filter=ext%3Apng", &ar);
    for (fake.last.?.filter_strings) |f| try testing.expect(!std.mem.eql(u8, f, "-kind:image"));
    // With the button: the kind filter is added, the page is a grid of 40, and the pager keeps `images=1`.
    const g = run(&fake, .GET, "/search?q=wallpapers&images=1", &ar);
    try testing.expectEqual(http.Status.ok, g.status);
    var has_kind = false;
    for (fake.last.?.filter_strings) |f| if (std.mem.eql(u8, f, "kind:image")) {
        has_kind = true;
    };
    try testing.expect(has_kind);
    try testing.expectEqual(@as(u32, gallery_page_size), fake.last.?.limit);
    try testing.expect(std.mem.indexOf(u8, g.body, "<ul class=\"gallery\">") != null and std.mem.indexOf(u8, g.body, "<ol class=\"results\"") == null);
    try testing.expect(std.mem.indexOf(u8, g.body, "type=images") != null); // in the next-page link
    // The older `images=1` is the same as `type=images`.
    _ = run(&fake, .GET, "/search?q=wallpapers&type=images", &ar);
    try testing.expectEqual(@as(u32, gallery_page_size), fake.last.?.limit);
    // Without served originals there is no picture to show, only the names; the pages still open.
    try testing.expect(std.mem.indexOf(u8, g.body, "no preview") != null and std.mem.indexOf(u8, g.body, "<img") == null);
    try testing.expect(std.mem.indexOf(u8, g.body, "href=\"/doc/01010101") != null);
    _ = a;
}

test "search types: each adds its own condition, the bar marks the chosen one, and the Search button and the links keep it" {
    var hits = [_]dk.search.Hit{.{ .id = @splat(1), .connector = "web", .url = "https://e.org/a.pdf", .title = "A", .snippet = null, .score = 2 }};
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = true } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const cases = [_]struct { mode: []const u8, filter: []const u8 }{
        .{ .mode = "video", .filter = "meta.type:video" },
        .{ .mode = "docs", .filter = "ext:pdf,doc,docx,odt,rtf,epub" },
        .{ .mode = "sheets", .filter = "ext:xls,xlsx,ods,csv,tsv" },
        .{ .mode = "slides", .filter = "ext:ppt,pptx,odp,key" },
    };
    for (cases) |c| {
        const r = run(&fake, .GET, try std.fmt.allocPrint(ar.allocator(), "/search?q=report&type={s}", .{c.mode}), &ar);
        try testing.expectEqual(http.Status.ok, r.status);
        var found = false;
        for (fake.last.?.filter_strings) |f| if (std.mem.eql(u8, f, c.filter)) {
            found = true;
        };
        try testing.expect(found);
        // The chosen type is lit, the Search button carries it (so Enter keeps it), and the next-page link keeps it.
        try testing.expect(std.mem.indexOf(u8, r.body, try std.fmt.allocPrint(ar.allocator(), "value=\"{s}\" class=\"mode on\" aria-pressed=\"true\"", .{c.mode})) != null);
        try testing.expect(std.mem.indexOf(u8, r.body, try std.fmt.allocPrint(ar.allocator(), "<button type=\"submit\" name=\"type\" value=\"{s}\">Search</button>", .{c.mode})) != null);
        try testing.expect(std.mem.indexOf(u8, r.body, try std.fmt.allocPrint(ar.allocator(), "&amp;type={s}", .{c.mode})) != null);
    }
    // All is the plain search: no type condition, a plain Search button, nothing lit but All.
    const all = run(&fake, .GET, "/search?q=report", &ar);
    try testing.expect(std.mem.indexOf(u8, all.body, "<button type=\"submit\">Search</button>") != null);
    try testing.expect(std.mem.indexOf(u8, all.body, "value=\"all\" class=\"mode on\"") != null);
    // An unknown type is All.
    _ = run(&fake, .GET, "/search?q=report&type=nonsense", &ar);
    for (fake.last.?.filter_strings) |f| try testing.expect(std.mem.indexOf(u8, f, "ext:") == null);
}

test "the gallery shows a picture once, by the address of the picture; group=0 shows every record" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    try mem.store().put(@splat(1), "Image: https://example.org/a.png\nPage: https://example.org/walls\nSky");
    try mem.store().put(@splat(2), "Image: https://example.org/a.png\nPage: https://example.org/walls\nSky");
    try mem.store().put(@splat(3), "Image: https://example.org/b.png\nPage: https://example.org/walls\nSky");
    const hits = [_]dk.search.Hit{
        .{ .id = @splat(1), .connector = "curated", .url = "https://example.org/walls", .title = "Sky", .snippet = null, .score = 3, .kind = "image", .size = 60 },
        .{ .id = @splat(2), .connector = "curated-images", .url = "https://example.org/walls", .title = "Sky", .snippet = null, .score = 2, .kind = "image", .size = 60 },
        // The same page, words and size, but another file: a different picture.
        .{ .id = @splat(3), .connector = "curated", .url = "https://example.org/walls", .title = "Sky", .snippet = null, .score = 1, .kind = "image", .size = 60 },
    };
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const once = handleServices(ar.allocator(), fake.searcher(), .{ .content = mem.store() }, .GET, "/search?q=sky&type=images");
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, once.body, "<li><a href=\"/doc/"));
    const all = handleServices(ar.allocator(), fake.searcher(), .{ .content = mem.store() }, .GET, "/search?q=sky&type=images&group=0");
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, all.body, "<li><a href=\"/doc/"));
}

test "web pictures: the gallery shows them through the relay, which fetches the recorded address and stores nothing" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = "http://127.0.0.1:1";
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id_ok: dk.document.Id = @splat(0x71);
    const id_bad: dk.document.Id = @splat(0x72);
    const id_page: dk.document.Id = @splat(0x73);
    try mem.store().put(id_ok, try std.fmt.allocPrint(a, "Image: {s}/pic.png\nPage: https://gallery.example/p\nBlue sky\n", .{base}));
    try mem.store().put(id_bad, try std.fmt.allocPrint(a, "Image: {s}/not.html\nPage: https://gallery.example/p\n", .{base}));
    try mem.store().put(id_page, "A page of words, not a picture record");
    var hits = [_]dk.search.Hit{
        .{ .id = id_ok, .connector = "web", .url = "https://gallery.example/p", .title = "Blue sky", .snippet = null, .score = 3, .kind = "image" },
        .{ .id = id_bad, .connector = "web", .url = "https://gallery.example/p", .title = "Not a picture", .snippet = null, .score = 2, .kind = "image" },
        .{ .id = id_page, .connector = "web", .url = "https://gallery.example/q", .title = "A page", .snippet = null, .score = 1, .kind = "page" },
    };
    const Info = struct {
        var all: []const dk.search.Hit = &.{};
        fn info(_: *anyopaque, _: Allocator, id: dk.document.Id) dk.search.Error!?dk.search.Hit {
            for (all) |h| if (std.mem.eql(u8, &h.id, &id)) return h;
            return null;
        }
        fn search(_: *anyopaque, _: Allocator, _: dk.search.Query) dk.search.Error!dk.search.Page {
            return .{ .hits = all, .has_more = false };
        }
    };
    Info.all = &hits;
    var dummy: u8 = 0;
    const s: dk.search.Searcher = .{ .ptr = &dummy, .vtable = &.{ .search = Info.search, .info = Info.info } };
    var relay: dk.imagerelay.Relay = .{ .gpa = testing.allocator, .io = testing.io, .allow_private = true };
    const services: Services = .{ .content = mem.store(), .relay = &relay };
    // An address that cannot be reached (the fetch itself is tested in imagerelay.zig), a document that is not a picture
    // record, and a server with no relay: not found.
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, services, .GET, "/doc/72727272727272727272727272727272/image").status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, services, .GET, "/doc/73737373737373737373737373737373/image").status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, .{ .content = mem.store() }, .GET, "/doc/71717171717171717171717171717171/image").status);
    // Too many at once: told to wait.
    var busy: dk.imagerelay.Relay = .{ .gpa = testing.allocator, .io = testing.io, .allow_private = true, .max_concurrent = 0 };
    const waiting = handleServices(a, s, .{ .content = mem.store(), .relay = &busy }, .GET, "/doc/71717171717171717171717171717171/image");
    try testing.expectEqual(http.Status.service_unavailable, waiting.status);
    // The gallery shows web pictures from the relay, and only the names when there is none.
    const gallery = handleServices(a, s, services, .GET, "/search?q=sky&images=1");
    try testing.expect(std.mem.indexOf(u8, gallery.body, "src=\"/doc/71717171717171717171717171717171/image\"") != null);
    const none = handleServices(a, s, .{ .content = mem.store() }, .GET, "/search?q=sky&images=1");
    try testing.expect(std.mem.indexOf(u8, none.body, "<img") == null and std.mem.indexOf(u8, none.body, "no preview") != null);
    // A picture's own page keeps the search type: Enter in its box searches pictures again.
    const photo = handleServices(a, s, services, .GET, "/doc/71717171717171717171717171717171");
    try testing.expectEqual(http.Status.ok, photo.status);
    try testing.expect(std.mem.indexOf(u8, photo.body, "<button type=\"submit\" name=\"type\" value=\"images\">Search</button>") != null);
}

test "answers: off by default, a question is needed, nothing is asked of the model without passages, and an unreachable model is said" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id: dk.document.Id = .{ 0x41, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id, "# Edda\n\nOdin had two ravens, Huginn and Muninn.");
    const hits = [_]dk.search.Hit{.{ .id = id, .connector = "books", .url = "file:///x/edda.md", .title = "Edda", .snippet = null, .score = 1 }};
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var found: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    var empty: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    // Off: 404 on the API, and no box on the page.
    try testing.expectEqual(http.Status.not_found, handleServices(a, found.searcher(), .{ .content = mem.store() }, .GET, "/api/v1/answer?q=who+had+ravens").status);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, found.searcher(), .{ .content = mem.store() }, .GET, "/").body, "AI model") == null);
    const client = try dk.ollama.Client.init(testing.allocator, testing.io, "http://127.0.0.1:1");
    defer client.deinit();
    var svc: dk.answer.Service = .{ .client = client, .model = "m", .passages = 4, .max_chars = 4000, .timeout_s = 2, .max_per_minute = 5, .io = testing.io };
    const services: Services = .{ .content = mem.store(), .answers = &svc };
    try testing.expectEqual(http.Status.bad_request, handleServices(a, found.searcher(), services, .GET, "/api/v1/answer?q=hi").status);
    // No passage: an empty answer with the reason, and the model is not asked (the limit is not used).
    const none = handleServices(a, empty.searcher(), services, .GET, "/api/v1/answer?q=who+had+ravens");
    try testing.expectEqual(http.Status.ok, none.status);
    try testing.expect(std.mem.indexOf(u8, none.body, "\"answer\":null") != null);
    try testing.expectEqual(@as(u32, 0), svc.used);
    // Passages found, the model does not answer: 503 with the reason.
    const down = handleServices(a, found.searcher(), services, .GET, "/api/v1/answer?q=who+had+ravens");
    try testing.expectEqual(http.Status.service_unavailable, down.status);
    try testing.expect(std.mem.indexOf(u8, down.body, "model_unavailable") != null);
    // The page offers the box, and says when the model did not respond.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, found.searcher(), services, .GET, "/").body, "Also write an answer") != null);
    const page = handleServices(a, found.searcher(), services, .GET, "/search?q=who+had+ravens&answer=1");
    try testing.expect(std.mem.indexOf(u8, page.body, "the model did not respond") != null);
    // The chat screen: empty to begin with, and not there without a model.
    try testing.expect(std.mem.indexOf(u8, handleServices(a, found.searcher(), services, .GET, "/").body, "name=\"answer\" value=\"1\" class=\"mode\"") != null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, found.searcher(), services, .GET, "/search?q=&answer=1").body, "class=\"ask\"") != null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, found.searcher(), services, .GET, "/chat").body, "class=\"ask\"") != null);
    try testing.expectEqual(http.Status.not_found, handleServices(a, found.searcher(), .{ .content = mem.store() }, .GET, "/chat").status);
    // A conversation already held: each exchange has its own sources, and a reload does not ask the model again.
    const talk = (try svc.talks.add(testing.io, null, viewerKey(services), .{ .question = "who had ravens", .asked = "who had ravens", .answer = "Odin had two ravens [1].", .model = "m", .sources = &.{.{ .n = 1, .title = "Edda", .href = "/doc/1", .source = "books", .text = "Odin had two ravens, Huginn and Muninn." }} })).?;
    const used = svc.used;
    const again = handleServices(a, found.searcher(), services, .GET, try std.fmt.allocPrint(a, "/chat?talk={s}&q=who+had+ravens", .{&talk}));
    try testing.expectEqual(used, svc.used);
    for ([_][]const u8{ "class=\"you\">who had ravens", "href=\"#src-1-1\"", "id=\"facts-1\"", "id=\"src-1-1\"", "action=\"/chat#latest\"" }) |want|
        try testing.expect(std.mem.indexOf(u8, again.body, want) != null);
    // A follow-up the model cannot take is shown with why, after what was said before.
    const next = handleServices(a, found.searcher(), services, .GET, try std.fmt.allocPrint(a, "/chat?talk={s}&q=and+their+names", .{&talk}));
    try testing.expect(std.mem.indexOf(u8, next.body, "id=\"facts-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, next.body, "the model did not respond") != null);
}

test "a cited provision is read from its beginning, then by the question" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Make = struct {
        fn at(arena: Allocator, doc: []const u8, index: i64) !std.json.Value {
            var o: std.json.ObjectMap = .empty;
            try o.put(arena, "doc_id", .{ .string = doc });
            try o.put(arena, "index", .{ .integer = index });
            return .{ .object = o };
        }
    };
    const wide = [_]std.json.Value{ try Make.at(a, "r", 7), try Make.at(a, "r", 1), try Make.at(a, "x", 0), try Make.at(a, "r", 0), try Make.at(a, "r", 2) };
    const ranked = [_]std.json.Value{ try Make.at(a, "r", 7), try Make.at(a, "r", 1), try Make.at(a, "x", 0) };
    const got = try openingFirst(a, &wide, &ranked, 4);
    const want = [_]i64{ 0, 1, 7, 0 };
    try testing.expectEqual(want.len, got.len);
    for (got, want) |g, w| try testing.expectEqual(w, g.object.get("index").?.integer);
}

test "chats: the owner's are saved, listed, renamed and deleted; a live answer comes in pieces; visitors' are not saved" {
    var srv: dk.nettest.TestServer = undefined;
    // Streamed and not streamed requests get the same reply: the last line alone is a whole reply too.
    try srv.start(&.{.{ .path = "/api/chat", .content_type = "application/x-ndjson", .body = "{\"message\":{\"content\":\"Two ravens [1].\"},\"done\":true}\n" }});
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id: dk.document.Id = .{ 0x41, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id, "# Edda\n\nOdin had two ravens, Huginn and Muninn.");
    const hits = [_]dk.search.Hit{.{ .id = id, .connector = "books", .url = "file:///x/edda.md", .title = "Edda", .snippet = null, .score = 1 }};
    var found: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    var ub: [64]u8 = undefined;
    const client = try dk.ollama.Client.init(testing.allocator, testing.io, std.mem.trimEnd(u8, srv.url(&ub, "/"), "/"));
    defer client.deinit();
    var svc: dk.answer.Service = .{ .client = client, .model = "m", .passages = 4, .max_chars = 4000, .timeout_s = 20, .max_per_minute = 50, .io = testing.io };
    var store: dk.chats.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/chats", .{tmp.sub_path}) };
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    const services: Services = .{ .content = mem.store(), .answers = &svc, .chats = &store, .owner = &owner };

    // A visitor is answered and nothing is written.
    const visitor = handleSigned(a, found.searcher(), services, .GET, "/chat?q=who+had+ravens", null, .{});
    try testing.expect(std.mem.indexOf(u8, visitor.body, "Two ravens") != null);
    try testing.expect(std.mem.indexOf(u8, visitor.body, "past-chats") == null);
    try testing.expectEqual(@as(usize, 0), (try store.list(a)).len);

    const login = handleSigned(a, found.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" });
    const set = headerValue(login, "set-cookie").?;
    const as_owner: Caller = .{ .cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?] };

    // The owner's question, answered live: status lines, the words, then the conversation's identifier.
    const live = handleSigned(a, found.searcher(), services, .GET, "/chat/live?q=who+had+ravens", null, as_owner);
    try testing.expectEqualStrings("application/x-ndjson; charset=utf-8", live.content_type);
    const Got = struct {
        text: std.ArrayList(u8) = .empty,
        fn send(ctx: *anyopaque, bytes: []const u8) error{Gone}!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text.appendSlice(testing.allocator, bytes) catch return error.Gone;
        }
    };
    var got: Got = .{};
    defer got.text.deinit(testing.allocator);
    live.live.?.run(live.live.?.ctx, .{ .ctx = &got, .send = Got.send });
    const saved = try store.list(a);
    try testing.expectEqual(@as(usize, 1), saved.len);
    try testing.expectEqualStrings("who had ravens", saved[0].title);
    for ([_][]const u8{ "{\"s\":\"Searching", "{\"t\":\"Two ravens [1].\"}", try std.fmt.allocPrint(a, "{{\"talk\":\"{s}\"}}", .{saved[0].id}) }) |want|
        try testing.expect(std.mem.indexOf(u8, got.text.items, want) != null);

    // The page of that conversation asks nothing again, and lists it.
    const used = svc.used;
    const page = handleSigned(a, found.searcher(), services, .GET, try std.fmt.allocPrint(a, "/chat?talk={s}&q=who+had+ravens", .{saved[0].id}), null, as_owner);
    try testing.expectEqual(used, svc.used);
    try testing.expect(std.mem.indexOf(u8, page.body, "Chats (1)") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Two ravens") != null);
    // Another visitor who has its address is told it is not held.
    const stranger = handleSigned(a, found.searcher(), services, .GET, try std.fmt.allocPrint(a, "/chat?talk={s}", .{saved[0].id}), null, .{});
    try testing.expect(std.mem.indexOf(u8, stranger.body, "Two ravens") == null);

    const rename = try std.fmt.allocPrint(a, "id={s}&action=rename&title=Ravens", .{saved[0].id});
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, found.searcher(), services, .POST, "/chats", null, .{ .body = rename }).status);
    try testing.expectEqual(http.Status.see_other, handleSigned(a, found.searcher(), services, .POST, "/chats", null, .{ .body = rename, .cookie = as_owner.cookie }).status);
    try testing.expectEqualStrings("Ravens", (try store.list(a))[0].title);
    const delete = try std.fmt.allocPrint(a, "id={s}&action=delete", .{saved[0].id});
    try testing.expectEqual(http.Status.see_other, handleSigned(a, found.searcher(), services, .POST, "/chats", null, .{ .body = delete, .cookie = as_owner.cookie }).status);
    try testing.expectEqual(@as(usize, 0), (try store.list(a)).len);
}

test "answers: a passage search that runs out of time is said, not taken for no match" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var slow: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false }, .chunks_time_out = true };
    const client = try dk.ollama.Client.init(testing.allocator, testing.io, "http://127.0.0.1:1");
    defer client.deinit();
    var svc: dk.answer.Service = .{ .client = client, .model = "m", .passages = 4, .max_chars = 4000, .timeout_s = 2, .max_per_minute = 5, .io = testing.io };
    const services: Services = .{ .content = mem.store(), .answers = &svc };
    const found = handleServices(a, slow.searcher(), services, .GET, "/api/v1/retrieve?q=ravens");
    try testing.expect(std.mem.indexOf(u8, found.body, "\"passages_timed_out\":true") != null);
    const api = handleServices(a, slow.searcher(), services, .GET, "/api/v1/answer?q=who+had+ravens");
    try testing.expectEqual(http.Status.service_unavailable, api.status);
    try testing.expect(std.mem.indexOf(u8, api.body, "search_timeout") != null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, slow.searcher(), services, .GET, "/chat?q=who+had+ravens").body, "does not mean nothing matches") != null);
}

test "retrieval cache: the same answer twice, served from the cache, and a changed document is read again" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id_a: dk.document.Id = .{ 0xaa, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id_a, "# Mythology\n\nOdin had two ravens, Huginn and Muninn, who flew over the world.");
    const hits = [_]dk.search.Hit{.{ .id = id_a, .connector = "books", .url = "file:///x/myth.md", .title = "Myths", .snippet = null, .score = 2 }};
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    var cache = dk.retrievecache.Cache.init(testing.allocator, testing.io, 1024 * 1024);
    defer cache.deinit();
    const services: Services = .{ .content = mem.store(), .retrieve_cache = &cache };
    const target = "/api/v1/retrieve?q=odin+ravens";
    const first = handleServices(ar.allocator(), fake.searcher(), services, .GET, target);
    try testing.expectEqual(http.Status.ok, first.status);
    try testing.expectEqual(@as(u64, 0), cache.hits.load(.monotonic));
    const second = handleServices(ar.allocator(), fake.searcher(), services, .GET, target);
    try testing.expectEqual(@as(u64, 1), cache.hits.load(.monotonic));
    try testing.expectEqualStrings(first.body, second.body);
    // The document changes: its stored hash differs, so the cached chunks are not used.
    try mem.store().put(id_a, "# Mythology\n\nOdin had two ravens and a spear called Gungnir.");
    const third = handleServices(ar.allocator(), fake.searcher(), services, .GET, target);
    try testing.expectEqual(@as(u64, 1), cache.hits.load(.monotonic));
    try testing.expect(std.mem.indexOf(u8, third.body, "Gungnir") != null);
    try testing.expect(std.mem.indexOf(u8, third.body, "Huginn") == null);
}

test "retrieval: a Markdown work without page breaks gets pages from its PDF twin; entry names are listed" {
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id_m: dk.document.Id = .{ 0x11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const id_p: dk.document.Id = .{ 0x22, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id_m, "# Myths\n\n**URD:** The first page tells of rivers and mountains in the old north country.\n\n**MUNINN:** On the second page Odin sends Huginn and Muninn out over the whole world every morning.\n\n**FENRIR:** The third page is about wolves, moons and the end of all things at Ragnarok.");
    try mem.store().put(id_p, "The first page tells of rivers and mountains in the old north country.\n\n\x0c\n\nOn the second page Odin sends Huginn and Muninn out over the whole world every morning.\n\n\x0c\n\nThe third page is about wolves, moons and the end of all things at Ragnarok.");
    const hits = [_]dk.search.Hit{
        .{ .id = id_p, .connector = "books", .url = "file:///b/myths.pdf", .title = "Myths", .snippet = null, .score = 2 },
        .{ .id = id_m, .connector = "books", .url = "file:///b/myths.md", .title = "Myths", .snippet = null, .score = 1 },
    };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    const r = handleServices(ar.allocator(), fake.searcher(), .{ .content = mem.store() }, .GET, "/api/v1/retrieve?q=Odin+Huginn+Muninn+morning&chunk_chars=200&overlap=0");
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
    defer parsed.deinit();
    const first = parsed.value.object.get("chunks").?.array.items[0].object;
    try testing.expectEqualStrings("/doc/11", first.get("view_url").?.string[0..7]); // the Markdown copy was kept
    try testing.expectEqual(@as(i64, 2), first.get("page").?.integer);
    try testing.expectEqualStrings("pdf", first.get("page_source").?.string);
    const entries = first.get("entries").?.array.items;
    try testing.expect(entries.len >= 1);
    var has_muninn = false;
    for (entries) |e| if (std.mem.eql(u8, e.string, "MUNINN")) {
        has_muninn = true;
    };
    try testing.expect(has_muninn);
}

test "pictures embedded in a Markdown original are served from it, and shown in the viewer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "books");
    // Two tiny pictures (1x1 PNG, then a GIF header) among text; and one of a type that is not served.
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";
    const file = "# Title\n\n![Image](data:image/png;base64," ++ png ++ ")\n\nText.\n\n![](data:image/gif;base64,R0lGODlhAQABAAAAACw=)\n\n![](data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=)\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "books/b.md", .data = file });
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const abs = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const base = try std.fmt.allocPrint(a, "{s}/books", .{abs});
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const d: dk.document.Document = .{ .connector = "books", .source_id = "b", .title = "B", .text = "# Title\n\n![](dkimg:0)\n\nText.\n\n![](dkimg:1)\n\n![](dkimg:2)", .canonical_url = try std.fmt.allocPrint(a, "file://{s}/b.md", .{base}), .content_type = "text/markdown" };
    try idx.indexer().add(d.id(), d);
    try mem.store().put(d.id(), d.text.?);
    const roots = [_]dk.originals.Root{.{ .connector = "books", .base = base }};
    const svc: dk.originals.Service = .{ .io = testing.io, .roots = &roots };
    const services: Services = .{ .originals = &svc, .content = mem.store() };
    const hex = std.fmt.bytesToHex(d.id(), .lower);
    const img = handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/image/0", .{hex}));
    try testing.expectEqual(http.Status.ok, img.status);
    try testing.expectEqualStrings("image/png", img.content_type);
    try testing.expectEqualStrings("\x89PNG", img.body[0..4]);
    try testing.expectEqualStrings("image/gif", handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/image/1", .{hex})).content_type);
    // A type that could carry script is not served; neither is a number that does not exist, or a source without originals.
    try testing.expectEqual(http.Status.not_found, handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/image/2", .{hex})).status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/image/9", .{hex})).status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "/doc/{s}/image/x", .{hex})).status);
    try testing.expectEqual(http.Status.not_found, handleServices(a, idx.searcher(), .{ .content = mem.store() }, .GET, try std.fmt.allocPrint(a, "/doc/{s}/image/0", .{hex})).status);
    // The viewer shows them through that address.
    const page = handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "/doc/{s}", .{hex}));
    try testing.expect(std.mem.indexOf(u8, page.body, try std.fmt.allocPrint(a, "<img src=\"/doc/{s}/image/0\"", .{hex})) != null);
    const page_off = handleServices(a, idx.searcher(), .{ .content = mem.store() }, .GET, try std.fmt.allocPrint(a, "/doc/{s}", .{hex}));
    try testing.expect(std.mem.indexOf(u8, page_off.body, "<img") == null);
}

// ----------------------------------------------------- regular-expression filter

const RegexFixture = struct {
    store: dk.memory.MemoryContentStore,
    fake: FakeSearch,
    svc: dk.regexsearch.Service,
    hits: [2]dk.search.Hit,

    fn init(f: *RegexFixture, limits: dk.regexsearch.Limits) !void {
        f.store = dk.memory.MemoryContentStore.init(testing.allocator);
        const ids = [2]dk.document.Id{ dk.document.idFromSource("t", "a"), dk.document.idFromSource("t", "b") };
        try f.store.store().put(ids[0], "The order number is 123-456 today");
        try f.store.store().put(ids[1], "No digits in this order at all");
        for (&f.hits, ids, 0..) |*h, id, i| h.* = .{ .id = id, .connector = "t", .url = if (i == 0) "https://e.org/a" else null, .title = if (i == 0) "A" else "B", .snippet = null, .score = 3 - @as(f64, @floatFromInt(i)) };
        f.fake = .{ .result = .{ .hits = &f.hits, .has_more = false } };
        f.svc = dk.regexsearch.Service.init(testing.io, f.store.store(), limits);
    }
    fn deinit(f: *RegexFixture) void {
        f.store.deinit();
    }
    fn get(f: *RegexFixture, arena: *std.heap.ArenaAllocator, with_service: bool, target: []const u8) Response {
        return handleWith(arena.allocator(), f.fake.searcher(), if (with_service) &f.svc else null, .GET, target);
    }
};

test "API regex filter keeps matching documents and says how much was checked" {
    var f: RegexFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = f.get(&ar, true, "/api/v1/search?q=order&regex=%5Cd%7B3%7D-%5Cd%2B");
    try testing.expectEqual(http.Status.ok, r.status);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.body, .{});
    defer parsed.deinit();
    const hits = parsed.value.object.get("hits").?.array.items;
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqualStrings("A", hits[0].object.get("title").?.string);
    try testing.expect(std.mem.indexOf(u8, hits[0].object.get("snippet").?.string, "\x02123-456\x03") != null);
    const note = parsed.value.object.get("regex").?.object;
    try testing.expectEqual(@as(i64, 2), note.get("examined").?.integer);
    try testing.expect(!note.get("truncated").?.bool);

    // Ignore case through the flag.
    const r2 = f.get(&ar, true, "/api/v1/search?q=order&regex=ORDER&regex_flags=i");
    try testing.expectEqual(http.Status.ok, r2.status);
    try testing.expect(std.mem.indexOf(u8, r2.body, "\"title\":\"A\"") != null and std.mem.indexOf(u8, r2.body, "\"title\":\"B\"") != null);
}

test "re:/pattern/ in the query text works like the regex parameters" {
    var f: RegexFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const typed = f.get(&ar, true, "/api/v1/search?q=order%20re:/%5Cd%7B3%7D-%5Cd%2B/");
    const param = f.get(&ar, true, "/api/v1/search?q=order&regex=%5Cd%7B3%7D-%5Cd%2B");
    try testing.expectEqual(http.Status.ok, typed.status);
    try testing.expectEqualStrings(param.body, typed.body);
    // Negated: the documents that do not match.
    const neg = f.get(&ar, true, "/api/v1/search?q=order%20-re:/%5Cd%7B3%7D-%5Cd%2B/");
    try testing.expectEqual(http.Status.ok, neg.status);
    try testing.expect(!std.mem.eql(u8, neg.body, typed.body));
    // Mistakes get a message, and so does using both forms.
    for ([_][]const u8{ "/api/v1/search?q=order%20re:/abc", "/api/v1/search?q=order%20re:/a/g", "/api/v1/search?q=order%20re:/a/%20re:/b/", "/api/v1/search?q=order%20re:/a/&regex=b" }) |t| {
        const r = f.get(&ar, true, t);
        errdefer std.debug.print("target: {s}\n", .{t});
        try testing.expectEqual(http.Status.bad_request, r.status);
    }
    // Without the regex service it is refused as before, and the page keeps the typed text.
    const off = f.get(&ar, false, "/api/v1/search?q=order%20re:/a/");
    try testing.expectEqual(http.Status.bad_request, off.status);
    const page = f.get(&ar, true, "/search?q=order%20re:/%5Cd%2B/");
    try testing.expect(std.mem.indexOf(u8, page.body, "value=\"order re:/\\d+/\"") != null);
}

test "API regex errors are JSON with stable codes" {
    var f: RegexFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const cases = [_]struct { target: []const u8, service: bool, status: http.Status, code: []const u8 }{
        .{ .target = "/api/v1/search?q=order&regex=(unclosed", .service = true, .status = .bad_request, .code = "invalid_pattern" },
        .{ .target = "/api/v1/search?q=order&regex=a&regex_flags=x", .service = true, .status = .bad_request, .code = "invalid_parameter" },
        .{ .target = "/api/v1/search?q=order&regex=a&regex_dialect=pcre", .service = true, .status = .bad_request, .code = "invalid_parameter" },
        .{ .target = "/api/v1/search?q=order&regex=a", .service = false, .status = .bad_request, .code = "regex_disabled" },
    };
    for (cases) |c| {
        const r = f.get(&ar, c.service, c.target);
        try testing.expectEqual(c.status, r.status);
        const needle = try std.fmt.allocPrint(ar.allocator(), "\"code\":\"{s}\"", .{c.code});
        try testing.expect(std.mem.indexOf(u8, r.body, needle) != null);
    }
    // A pattern that cannot finish is refused as too complex (422).
    var hay: [60]u8 = @splat('a');
    hay[59] = 'b';
    try f.store.store().put(f.hits[0].id, &hay);
    try f.store.store().put(f.hits[1].id, &hay);
    var small: RegexFixture = undefined;
    try small.init(.{ .max_complex = 1, .max_steps = 20_000 });
    defer small.deinit();
    try small.store.store().put(small.hits[0].id, &hay);
    const r = small.get(&ar, true, "/api/v1/search?q=order&regex=(a%2B)%2B%5C1%24");
    try testing.expectEqual(http.Status.unprocessable_entity, r.status);
    try testing.expect(std.mem.indexOf(u8, r.body, "pattern_too_complex") != null);
}

test "a busy regex service answers 429 with Retry-After" {
    var f: RegexFixture = undefined;
    try f.init(.{ .concurrency = 1, .queue_ms = 10 });
    defer f.deinit();
    f.svc.permits.waitUncancelable(testing.io); // another query holds the only turn
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const r = f.get(&ar, true, "/api/v1/search?q=order&regex=order");
    try testing.expectEqual(http.Status.too_many_requests, r.status);
    try testing.expectEqualStrings("2", headerValue(r, "retry-after").?);
    f.svc.permits.post(testing.io);
}

test "the HTML page offers the regex field only when enabled, escapes it and keeps it when paging" {
    var f: RegexFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const home_off = f.get(&ar, false, "/");
    // The regex is part of the query language: no separate box, and the side panel
    // explains it only when the server has it.
    try testing.expect(std.mem.indexOf(u8, home_off.body, "name=\"regex\"") == null);
    try testing.expect(std.mem.indexOf(u8, home_off.body, "re:/") == null);
    const home_on = f.get(&ar, true, "/");
    try testing.expect(std.mem.indexOf(u8, home_on.body, "name=\"regex\"") == null);
    try testing.expect(std.mem.indexOf(u8, home_on.body, "re:/") != null);
    try testing.expect(std.mem.indexOf(u8, home_on.body, "class=\"side\"") != null);

    // A pattern typed in the box is shown escaped (never as markup) and kept in the box.
    const r = f.get(&ar, true, "/search?q=order%20re:/%3Cb%3E%5Cd%2B/");
    try testing.expect(std.mem.indexOf(u8, r.body, "<b>\\d+") == null);
    try testing.expect(std.mem.indexOf(u8, r.body, "&lt;b&gt;\\d+") != null);

    const bad = f.get(&ar, true, "/search?q=order&regex=(x");
    try testing.expectEqual(http.Status.bad_request, bad.status);
    try testing.expect(std.mem.indexOf(u8, bad.body, "invalid pattern") != null);

    // The pager link carries the regex.
    f.fake.result = .{ .hits = &f.hits, .has_more = true };
    const paged = f.get(&ar, true, "/search?q=order&regex=order&regex_flags=i");
    try testing.expect(std.mem.indexOf(u8, paged.body, "regex=order&amp;regex_flags=i") != null or std.mem.indexOf(u8, paged.body, "regex=order") != null);
}

test "help pages explain the search syntax and regex, with this server's limits" {
    var f: RegexFixture = undefined;
    try f.init(.{ .max_candidates = 123, .budget_ms = 456 });
    defer f.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const tips = f.get(&ar, true, "/help/search");
    try testing.expectEqual(http.Status.ok, tips.status);
    for ([_][]const u8{ "AND", "OR", "NOT", "comp*", "compositor~", "~5", "a typo or two away", "regular expressions" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, tips.body, needle) != null);
    }
    try testing.expectEqualStrings(tips.body, f.get(&ar, true, "/help").body);
    const rx = f.get(&ar, true, "/help/regex");
    try testing.expect(std.mem.indexOf(u8, rx.body, "How a regex search works") != null);
    try testing.expect(std.mem.indexOf(u8, rx.body, "123 documents checked") != null);
    try testing.expect(std.mem.indexOf(u8, rx.body, "456 ms") != null);
    // Without regex enabled the tips page does not mention it, and the home page links the tips.
    const tips_off = f.get(&ar, false, "/help/search");
    try testing.expect(std.mem.indexOf(u8, tips_off.body, "/help/regex") == null);
    try testing.expect(std.mem.indexOf(u8, f.get(&ar, true, "/").body, "href=\"/help/search\"") != null);
    try testing.expect(std.mem.indexOf(u8, f.get(&ar, true, "/").body, "href=\"/help/regex\"") != null);
}

test "results report how the query was read and whether typos were allowed" {
    var f: FakeSearch = .{ .result = .{ .hits = &sample_hits, .has_more = false, .interpreted = "linux OR bsd", .fuzzy = true } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const api = run(&f, .GET, "/api/v1/search?q=linux+OR+bsd&fuzzy=1", &ar);
    try testing.expectEqual(http.Status.ok, api.status);
    try testing.expect(std.mem.indexOf(u8, api.body, "\"interpreted\":\"linux OR bsd\"") != null);
    try testing.expect(std.mem.indexOf(u8, api.body, "\"fuzzy\":true") != null);
    try testing.expectEqual(dk.search.Fuzzy.on, f.last.?.fuzzy);
    _ = run(&f, .GET, "/api/v1/search?q=x&fuzzy=0", &ar);
    try testing.expectEqual(dk.search.Fuzzy.off, f.last.?.fuzzy);
    _ = run(&f, .GET, "/api/v1/search?q=x", &ar);
    try testing.expectEqual(dk.search.Fuzzy.default, f.last.?.fuzzy);
    const bad = run(&f, .GET, "/api/v1/search?q=x&fuzzy=maybe", &ar);
    try testing.expectEqual(http.Status.bad_request, bad.status);
    // The page tells the person, and offers the exact search back.
    const page = run(&f, .GET, "/search?q=linux+OR+bsd", &ar);
    try testing.expect(std.mem.indexOf(u8, page.body, "similar spellings") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "&amp;fuzzy=0\">Search exactly as typed") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Searching for: <code>linux OR bsd</code>") != null);
}

test "the browser's Accept-Language reaches the search, which ranks other languages lower" {
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    _ = handleSigned(a, fake.searcher(), .{}, .GET, "/search?q=odin", null, .{ .accept_language = "fr-CA,fr;q=0.9,en;q=0.5" });
    try testing.expectEqual(@as(usize, 2), fake.last.?.prefer_languages.len);
    try testing.expectEqualStrings("fr", fake.last.?.prefer_languages[0]);
    _ = handleSigned(a, fake.searcher(), .{}, .GET, "/api/v1/search?q=odin", null, .{});
    try testing.expectEqual(@as(usize, 0), fake.last.?.prefer_languages.len);
}

test "feedback: only the owner signed in sees the buttons and can mark a result; the mark is kept for eval" {
    var hits = [_]dk.search.Hit{.{ .id = @splat(1), .connector = "web", .url = "https://e.org/c", .title = "Learn C", .snippet = null, .score = 2, .kind = "page" }};
    var fake: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    var store = dk.feedback.Store.init(testing.io, tmp.dir);
    const services: Services = .{ .owner = &owner, .feedback = &store };
    // A visitor: no buttons, and a mark is refused and writes nothing.
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/search?q=c", null, .{}).body, "data-feedback") == null);
    try testing.expect(!fake.last.?.explain);
    const refused = handleSigned(a, fake.searcher(), services, .POST, "/feedback", null, .{ .body = "q=c&url=https%3A%2F%2Fe.org%2Fc&grade=1" });
    try testing.expectEqual(http.Status.forbidden, refused.status);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, dk.feedback.file_name, .{}));
    // The owner: buttons on the list (with the query), and the mark is written.
    const good = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" });
    const set = headerValue(good, "set-cookie").?;
    const header = try std.fmt.allocPrint(a, "dks_owner={s}", .{set["dks_owner=".len..std.mem.indexOfScalar(u8, set, ';').?]});
    const page = handleSigned(a, fake.searcher(), services, .GET, "/search?q=how+to+c", null, .{ .cookie = header });
    try testing.expect(fake.last.?.explain); // the owner is shown the parts of each score; a visitor is not (above)
    try testing.expect(std.mem.indexOf(u8, page.body, "<ol class=\"results\" start=\"1\" data-feedback=\"1\" data-q=\"how to c\">") != null);
    const ok = handleSigned(a, fake.searcher(), services, .POST, "/feedback", null, .{ .cookie = header, .body = "q=how+to+c&url=https%3A%2F%2Fe.org%2Fc&grade=1" });
    try testing.expectEqual(http.Status.ok, ok.status);
    const bad_grade = handleSigned(a, fake.searcher(), services, .POST, "/feedback", null, .{ .cookie = header, .body = "q=how+to+c&url=https%3A%2F%2Fe.org%2Fc&grade=5" });
    try testing.expectEqual(http.Status.bad_request, bad_grade.status);
    try testing.expectEqual(http.Status.method_not_allowed, handleSigned(a, fake.searcher(), services, .GET, "/feedback", null, .{ .cookie = header }).status);
    const text = try tmp.dir.readFileAlloc(testing.io, dk.feedback.file_name, a, .limited(10_000));
    try testing.expect(std.mem.indexOf(u8, text, "\"query\":\"how to c\"") != null and std.mem.indexOf(u8, text, "\"grade\":1") != null);
    // Without a store there are no buttons even for the owner.
    const without_store: Services = .{ .owner = &owner };
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), without_store, .GET, "/search?q=c", null, .{ .cookie = header }).body, "data-feedback") == null);
    try testing.expectEqual(http.Status.not_found, handleSigned(a, fake.searcher(), without_store, .POST, "/feedback", null, .{ .cookie = header, .body = "q=c&url=u&grade=1" }).status);
}

test "a spelling suggestion respells only the words the index does not have" {
    const Spell = struct {
        var hit = [_]dk.search.Hit{.{ .id = @splat(7), .connector = "t", .url = "https://e.org/l", .title = "Linux", .snippet = null, .score = 1 }};
        fn search(_: *anyopaque, _: Allocator, q: dk.search.Query) dk.search.Error!dk.search.Page {
            if (std.mem.indexOf(u8, q.text, "language") != null) return .{ .hits = &hit, .has_more = false };
            return .{ .hits = &.{}, .has_more = false };
        }
        fn words(_: *anyopaque, arena: Allocator, w: []const u8, kind: dk.search.WordKind, _: u32) dk.search.Error![]const []const u8 {
            const list = try arena.alloc([]const u8, 1);
            switch (kind) {
                .known => {
                    if (!std.mem.eql(u8, w, "linux") and !std.mem.eql(u8, w, "what")) return &.{};
                    list[0] = w;
                },
                .spelling => {
                    list[0] = if (std.mem.eql(u8, w, "lanague")) "language" else if (std.mem.eql(u8, w, "linux")) "linus" else "wheat";
                },
                .prefix => return &.{},
            }
            return list;
        }
    };
    var dummy: u8 = 0;
    const s: dk.search.Searcher = .{ .ptr = &dummy, .vtable = &.{ .search = Spell.search, .words = Spell.words } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const page = handle(a, s, .GET, "/search?q=what+linux+lanague");
    try testing.expect(std.mem.indexOf(u8, page.body, "Did you mean") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "what linux language") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "linus") == null and std.mem.indexOf(u8, page.body, "wheat") == null);
}

test "suggest: only the owner can add a site; it goes to the crawl list and is kept as a good answer" {
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    var store = dk.feedback.Store.init(testing.io, tmp.dir);
    const services: Services = .{ .owner = &owner, .feedback = &store };
    // A visitor: no form, a suggestion is refused and nothing is written.
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/search?q=linux+rescue+cd", null, .{}).body, "form class=\"suggest\"") == null);
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .POST, "/suggest", null, .{ .body = "q=x&url=https%3A%2F%2Fclonezilla.org%2F" }).status);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, dk.feedback.suggested_file, .{}));
    // The owner: the form is on the page even with no results; the site is added once and kept as a good answer.
    const good = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" });
    const set = headerValue(good, "set-cookie").?;
    const header = try std.fmt.allocPrint(a, "dks_owner={s}", .{set["dks_owner=".len..std.mem.indexOfScalar(u8, set, ';').?]});
    const page = handleSigned(a, fake.searcher(), services, .GET, "/search?q=linux+rescue+cd", null, .{ .cookie = header });
    try testing.expect(std.mem.indexOf(u8, page.body, "<form class=\"suggest\" data-q=\"linux rescue cd\"><textarea name=\"url\"") != null);
    const first = handleSigned(a, fake.searcher(), services, .POST, "/suggest", null, .{ .cookie = header, .body = "q=linux+rescue+cd&url=https%3A%2F%2Fclonezilla.org%2F" });
    try testing.expectEqual(http.Status.ok, first.status);
    try testing.expect(std.mem.startsWith(u8, first.body, "added"));
    const again = handleSigned(a, fake.searcher(), services, .POST, "/suggest", null, .{ .cookie = header, .body = "q=linux+rescue+cd&url=https%3A%2F%2Fclonezilla.org%2F" });
    try testing.expect(std.mem.startsWith(u8, again.body, "already"));
    try testing.expectEqual(http.Status.bad_request, handleSigned(a, fake.searcher(), services, .POST, "/suggest", null, .{ .cookie = header, .body = "q=x&url=javascript%3Aalert(1)" }).status);
    try testing.expectEqual(http.Status.method_not_allowed, handleSigned(a, fake.searcher(), services, .GET, "/suggest", null, .{ .cookie = header }).status);
    try testing.expectEqualStrings("https://clonezilla.org/\n", try tmp.dir.readFileAlloc(testing.io, dk.feedback.suggested_file, a, .limited(10_000)));
    // Several at once, a line each: the new ones are added, the known one is counted, the rubbish is named.
    const many = handleSigned(a, fake.searcher(), services, .POST, "/suggest", null, .{ .cookie = header, .body = "q=linux+rescue+cd&url=https%3A%2F%2Fa.example.org%2F%0D%0Ahttps%3A%2F%2Fclonezilla.org%2F%0D%0Anot+an+address%0D%0Ahttps%3A%2F%2Fb.example.org%2Fx" });
    try testing.expectEqual(http.Status.ok, many.status);
    try testing.expect(std.mem.indexOf(u8, many.body, "added 2; already there 1; not an address: not, an, address") != null);
    try testing.expectEqualStrings("https://clonezilla.org/\nhttps://a.example.org/\nhttps://b.example.org/x\n", try tmp.dir.readFileAlloc(testing.io, dk.feedback.suggested_file, a, .limited(10_000)));
    try testing.expectEqual(http.Status.bad_request, handleSigned(a, fake.searcher(), services, .POST, "/suggest", null, .{ .cookie = header, .body = "q=x&url=" }).status);
    const marks = try tmp.dir.readFileAlloc(testing.io, dk.feedback.file_name, a, .limited(10_000));
    try testing.expect(std.mem.indexOf(u8, marks, "\"query\":\"linux rescue cd\"") != null and std.mem.indexOf(u8, marks, "https://clonezilla.org/") != null and std.mem.indexOf(u8, marks, "\"grade\":1") != null);
}

test "branding: the server's own name, logo, theme and footer are on its pages, and served" {
    brand.current = .{ .name = "Town <Library>", .footer = "Run by volunteers", .logo = .{ .bytes = "PNG", .content_type = "image/png" }, .css = ":root{--accent:#369}" };
    defer brand.current = .{};
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const home = run(&fake, .GET, "/", &ar).body;
    for ([_][]const u8{ "<title>Town &lt;Library&gt;</title>", "src=\"/assets/logo\" alt=\"Town &lt;Library&gt;\"", "/assets/brand.css?v=", "Run by volunteers" }) |want|
        try testing.expect(std.mem.indexOf(u8, home, want) != null);
    try testing.expectEqualStrings(":root{--accent:#369}", run(&fake, .GET, "/assets/brand.css", &ar).body);
    const logo = run(&fake, .GET, "/assets/logo", &ar);
    try testing.expectEqualStrings("image/png", logo.content_type);
    try testing.expect(std.mem.indexOf(u8, headerValue(logo, "content-security-policy").?, "sandbox") != null);
    try testing.expectEqual(http.Status.not_found, run(&fake, .GET, "/assets/favicon", &ar).status);
}

test "passages from several searches are taken in turn, each once" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const parse = struct {
        fn f(al: Allocator, text: []const u8) !std.json.Value {
            var o: std.json.ObjectMap = .empty;
            try o.put(al, "text", .{ .string = text });
            return .{ .object = o };
        }
    }.f;
    const first = [_]std.json.Value{ try parse(a, "one"), try parse(a, "two"), try parse(a, "three") };
    const second = [_]std.json.Value{ try parse(a, "two"), try parse(a, "four") };
    const got = try inTurn(a, &.{ &first, &second }, 4);
    const want = [_][]const u8{ "one", "two", "four", "three" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g.object.get("text").?.string);
}

test "passages by meaning: the nearest documents, though they share no word with the question, within the caller's scope" {
    var srv: dk.nettest.TestServer = undefined;
    try srv.start(&.{.{ .path = "/api/embed", .content_type = "application/json", .body = "{\"embeddings\":[[1,0]]}" }});
    defer srv.stop();
    var ub: [64]u8 = undefined;
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const vp = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/vectors.db", .{tmp.sub_path}, 0);
    var store = try dk.embed.Store.open(vp);
    const docs = [_]dk.document.Document{
        .{ .connector = "laws", .source_id = "1", .title = "Jurors", .text = "An employer shall not discharge a juror." },
        .{ .connector = "laws", .source_id = "2", .title = "Fire departments", .text = "Days off duty." },
        .{ .connector = "private", .source_id = "3", .title = "Diary", .text = "Kept to myself." },
    };
    // Nearest the question first: the private one, then the juror one, then the other.
    const vectors = [_][2]f32{ .{ 0.9, 0.1 }, .{ 0.1, 0.9 }, .{ 1, 0 } };
    for (docs, vectors) |d, v| {
        try idx.indexer().add(d.id(), d);
        try mem.store().put(d.id(), d.text.?);
        try store.put(d.id(), "m", &v);
    }
    store.close();
    const client = try dk.embed.Client.init(testing.allocator, testing.io, .{ .url = srv.url(&ub, ""), .model = "m", .timeout_ms = 2000 });
    defer client.deinit();
    var holder = dk.vindex.Holder.init(testing.allocator, testing.io, vp, "m", 1 << 20);
    defer holder.deinit();
    const svc: dk.embed.Service = .{ .client = client, .vectors_path = vp, .holder = &holder };
    const services: Services = .{ .embed = &svc, .content = mem.store(), .scope = .{ .sources = &.{"laws"} } };
    const got = try meaningPassages(a, idx.searcher(), services, "Can my boss fire me?", 2);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("Jurors", got[0].object.get("title").?.string);
    try testing.expectEqualStrings("Fire departments", got[1].object.get("title").?.string);
    // Without a vector index there is nothing to find this way.
    const none: dk.embed.Service = .{ .client = client, .vectors_path = vp };
    try testing.expectEqual(@as(usize, 0), (try meaningPassages(a, idx.searcher(), .{ .embed = &none, .content = mem.store() }, "q", 2)).len);
}

test "cited-by: later cases that cite a case, a warning first; not for other documents" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const docs = [_]dk.document.Document{
        .{ .connector = "cases", .source_id = "1", .title = "Old v. Rule, 1 U.S. 37 (1900)", .text = "The rule." },
        .{ .connector = "cases", .source_id = "2", .title = "Fine v. Cite, 2 U.S. 10 (1950)", .text = "As held in 1 U.S. 37, the rule stands." },
        .{ .connector = "cases", .source_id = "3", .title = "New v. Rule, 3 U.S. 5 (1940)", .text = "We now hold that 1 U.S. 37 is overruled." },
        .{ .connector = "cases", .source_id = "4", .title = "Too v. Early, 4 U.S. 1 (1800)", .text = "1 U.S. 37" },
        .{ .connector = "notes", .source_id = "5", .title = "My notes", .text = "1 U.S. 37 overruled?" },
    };
    for (docs) |d| {
        try idx.indexer().add(d.id(), d);
        try mem.store().put(d.id(), d.text.?);
    }
    const hex = std.fmt.bytesToHex(docs[0].id(), .lower);
    const s = idx.searcher();
    const page = handleServices(a, s, .{ .content = mem.store() }, .GET, try std.fmt.allocPrint(a, "/doc/{s}/cited-by", .{hex}));
    try testing.expectEqual(http.Status.ok, page.status);
    const new_at = std.mem.indexOf(u8, page.body, "New v. Rule").?;
    try testing.expect(new_at < std.mem.indexOf(u8, page.body, "Fine v. Cite").?);
    try testing.expect(std.mem.indexOf(u8, page.body, "overruled?</strong>") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "Too v. Early") == null and std.mem.indexOf(u8, page.body, "My notes") == null);
    try testing.expect(std.mem.indexOf(u8, handleServices(a, s, .{ .content = mem.store() }, .GET, try std.fmt.allocPrint(a, "/doc/{s}", .{hex})).body, "Later cases that cite this") != null);
    const notes = std.fmt.bytesToHex(docs[4].id(), .lower);
    try testing.expectEqual(http.Status.not_found, handleServices(a, s, .{ .content = mem.store() }, .GET, try std.fmt.allocPrint(a, "/doc/{s}/cited-by", .{notes})).status);
}

test "spelling suggestions come from the word list, and there are none without one" {
    var f: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqual(http.Status.not_found, run(&f, .GET, "/api/v1/spelling?q=teh", &ar).status);

    var d = try dk.spelling.Dictionary.load(testing.allocator, "the\nlantern\n");
    defer d.deinit();
    const r = handleServices(a, f.searcher(), .{ .spelling = &d }, .GET, "/api/v1/spelling?q=teh+lantern");
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqualStrings("{\"words\":[{\"word\":\"teh\",\"suggestions\":[\"the\"]}]}", std.mem.trimEnd(u8, r.body, "\n"));
}

test "suggestions show only words the caller's own search would find" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    for ([_]dk.document.Document{
        .{ .connector = "public", .source_id = "1", .title = "a", .text = "parking permit" },
        .{ .connector = "staff", .source_id = "2", .title = "b", .text = "parsimony" },
    }) |d| try idx.indexer().add(d.id(), d);
    const s = idx.searcher();
    const open = handleServices(a, s, .{}, .GET, "/api/v1/suggest?q=par").body;
    try testing.expect(std.mem.indexOf(u8, open, "parking") != null and std.mem.indexOf(u8, open, "parsimony") != null);
    const limited = handleServices(a, s, .{ .collections = &.{.{ .name = "open", .sources = &.{"public"} }}, .anonymous = &.{"open"} }, .GET, "/api/v1/suggest?q=par").body;
    try testing.expect(std.mem.indexOf(u8, limited, "parking") != null and std.mem.indexOf(u8, limited, "parsimony") == null);
}

test "anonymous visitors over the limit are still searched, without the costly extras; a key is not limited" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    const client = try dk.embed.Client.init(testing.allocator, testing.io, .{ .url = "http://127.0.0.1:1", .model = "m", .timeout_ms = 300 });
    defer client.deinit();
    const svc: dk.embed.Service = .{ .client = client, .vectors_path = "/nonexistent-dksearch/vectors.db" };
    var throttle: Throttle = .{ .per_minute = 1, .io = testing.io };
    const services: Services = .{ .embed = &svc, .throttle = &throttle };
    const first = handleServices(a, fake.searcher(), services, .GET, "/api/v1/search?q=lamp&semantic=1");
    try testing.expect(std.mem.indexOf(u8, first.body, "no vectors yet") != null);
    const second = handleServices(a, fake.searcher(), services, .GET, "/api/v1/search?q=lamp&semantic=1");
    try testing.expectEqual(http.Status.ok, second.status);
    try testing.expect(std.mem.indexOf(u8, second.body, "too many such searches") != null);
    // Plain searches are not counted or limited.
    try testing.expectEqual(http.Status.ok, handleServices(a, fake.searcher(), services, .GET, "/api/v1/search?q=lamp").status);
}

test "documents found only by meaning are added to a search of plain words alone" {
    try testing.expect(unconditional(.{ .text = "self-defense at home" }));
    for ([_][]const u8{ "site:example.org lamp", "lamp -oil", "-oil lamp", "\"oil lamp\"", "collection:staff lamp" }) |text|
        try testing.expect(!unconditional(.{ .text = text }));
    try testing.expect(!unconditional(.{ .text = "lamp", .filter_strings = &.{"ext:pdf"} }));
    try testing.expect(!unconditional(.{ .text = "lamp", .connector = "books" }));
}

test "translation: offered and made only when turned on, a part at a time" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var srv: dk.nettest.TestServer = undefined;
    try srv.start(&.{.{ .path = "/api/chat", .content_type = "application/json", .body = "{\"message\":{\"content\":\"Nothing <b> about the law.\"}}" }});
    defer srv.stop();
    var ub: [64]u8 = undefined;
    const client = try dk.ollama.Client.init(testing.allocator, testing.io, srv.url(&ub, ""));
    defer client.deinit();
    var svc: dk.answer.Service = .{ .client = client, .model = "m", .passages = 6, .max_chars = 1000, .timeout_s = 5, .max_per_minute = 10, .io = testing.io };
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const d: dk.document.Document = .{ .connector = "canon", .source_id = "1", .title = "Canon 1", .text = "Nihil de lege." };
    try idx.indexer().add(d.id(), d);
    try mem.store().put(d.id(), d.text.?);
    const services: Services = .{ .content = mem.store(), .answers = &svc };
    const hex = std.fmt.bytesToHex(d.id(), .lower);
    const path = try std.fmt.allocPrint(a, "/doc/{s}/translate", .{hex});
    try testing.expectEqual(http.Status.not_found, handleServices(a, idx.searcher(), services, .GET, path).status);
    svc.translate_to = "English";
    const page = handleServices(a, idx.searcher(), services, .GET, path);
    try testing.expectEqual(http.Status.ok, page.status);
    try testing.expect(std.mem.indexOf(u8, page.body, "Nothing &lt;b&gt; about the law.") != null and std.mem.indexOf(u8, page.body, "Part 1 of 1") != null);
    try testing.expectEqual(http.Status.not_found, handleServices(a, idx.searcher(), services, .GET, try std.fmt.allocPrint(a, "{s}?part=2", .{path})).status);
}

test "taking passages in turn, one document keeps to its share while others have something" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const parse = struct {
        fn list(al: Allocator, text: []const u8) ![]const std.json.Value {
            return (try std.json.parseFromSliceLeaky(std.json.Value, al, text, .{})).array.items;
        }
    }.list;
    const one = try parse(a, "[{\"doc_id\":\"a\",\"text\":\"1\"},{\"doc_id\":\"a\",\"text\":\"2\"}]");
    const two = try parse(a, "[{\"doc_id\":\"a\",\"text\":\"3\"},{\"doc_id\":\"b\",\"text\":\"4\"}]");
    const got = try inTurn(a, &.{ one, two }, 3);
    try testing.expectEqualStrings("4", got[1].object.get("text").?.string);
    try testing.expectEqualStrings("1", got[0].object.get("text").?.string);
    // With nothing else to give, the places are filled.
    try testing.expectEqual(@as(usize, 2), (try inTurn(a, &.{one}, 3)).len);
}

test "an answer draws only on the ticked sources" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const colls = [_]dk.config.Collection{.{ .name = "shelf", .sources = &.{ "books", "cases" } }};
    const services: Services = .{ .collections = &colls };
    const none = try choosingSources(a, services, (try query.parseTarget(a, "/chat?q=x")).params);
    try testing.expect(chosen(none, "anything"));
    const two = try choosingSources(a, services, (try query.parseTarget(a, "/chat?q=x&source=fija&source=collection%3Ashelf")).params);
    try testing.expect(chosen(two, "fija") and chosen(two, "cases") and !chosen(two, "other"));
    try testing.expectEqual(@as(usize, 2), two.answer_sources.len);
    const one = try choosingSources(a, services, (try query.parseTarget(a, "/chat?q=x&source=fija")).params);
    try testing.expect(chosen(one, "fija") and !chosen(one, "books"));
}

test "a chat asked what a word means is given the dictionaries' entries, named; there is no Dictionary mode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const id: dk.document.Id = .{ 0x42, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try mem.store().put(id, "lantern, n. a light in a case.\n\nESTOPPEL, n. A bar to denying what one said before.");
    const hits = [_]dk.search.Hit{.{ .id = id, .connector = "library", .url = "file:///x/words.md", .title = "A Small Dictionary", .snippet = null, .score = 1 }};
    var found: FakeSearch = .{ .result = .{ .hits = &hits, .has_more = false } };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.ifo", .data = "bookname=Invented Law Dictionary\nsametypesequence=m\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.idx", .data = "estoppel\x00\x00\x00\x00\x00\x00\x00\x00\x0f" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.dict", .data = "A bar in court." });
    const services: Services = .{ .content = mem.store(), .io = testing.io, .dictionaries = "tag:dictionary", .stardict = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    const got = try definitions(a, found.searcher(), services, "estoppel");
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("Invented Law Dictionary", got[0].title.?);
    try testing.expectEqualStrings("Dictionary entry from Invented Law Dictionary: A bar in court.", got[0].text);
    try testing.expect(std.mem.startsWith(u8, got[0].view_url, "/dictionary?q=estoppel&d=Invented"));
    try testing.expect(std.mem.startsWith(u8, got[1].text, "Dictionary entry from A Small Dictionary: ESTOPPEL"));
    var client = try dk.ollama.Client.init(testing.allocator, testing.io, "http://127.0.0.1:9");
    defer client.deinit();
    var svc: dk.answer.Service = .{ .client = client, .model = "m", .passages = 4, .max_chars = 4000, .timeout_s = 5, .max_per_minute = 50, .io = testing.io };
    var with = services;
    with.answers = &svc;
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, found.searcher(), with, .GET, "/chat", null, .{}).body, "value=\"dictionary\"") == null);
}

test "settings, answer modes and attached files are each account's own, within what it was given" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var accounts: dk.accounts.Store = .{ .io = testing.io, .data_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    try accounts.put(testing.allocator, a, .{ .name = "tyler", .hash = "", .sources = &.{"*"}, .balanced = false, .general = true, .default_mode = "general", .max_files = 1 }, "long enough");
    try accounts.put(testing.allocator, a, .{ .name = "guest", .hash = "", .sources = &.{"*"} }, "long enough");
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var ub = try dk.ollama.Client.init(testing.allocator, testing.io, "http://127.0.0.1:9");
    defer ub.deinit();
    var svc: dk.answer.Service = .{ .client = ub, .model = "m", .passages = 4, .max_chars = 4000, .timeout_s = 5, .max_per_minute = 50, .io = testing.io };
    const services: Services = .{ .accounts = &accounts, .answers = &svc, .library_folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/library", .{tmp.sub_path}) };

    var cookies: [2][]const u8 = undefined;
    for (&cookies, [_][]const u8{ "tyler", "guest" }) |*c, name| {
        const in = handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = try std.fmt.allocPrint(a, "name={s}&credential=long+enough", .{name}) });
        const set = headerValue(in, "set-cookie").?;
        c.* = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    }
    const tyler: Caller = .{ .cookie = cookies[0] };

    // Only the ticked modes are offered, and one that is not is not had by asking.
    const chat = handleSigned(a, fake.searcher(), services, .GET, "/chat?mode=balanced", null, tyler).body;
    try testing.expect(std.mem.indexOf(u8, chat, "value=\"general\" selected") != null);
    try testing.expect(std.mem.indexOf(u8, chat, "value=\"balanced\"") == null);
    try testing.expect(std.mem.indexOf(u8, chat, "href=\"/settings\"") != null);
    const guest = handleSigned(a, fake.searcher(), services, .GET, "/chat?mode=general", null, .{ .cookie = cookies[1] }).body;
    try testing.expect(std.mem.indexOf(u8, guest, "value=\"general\"") == null);

    // The profile is off until ticked, kept as TOML, and no one else's.
    _ = handleSigned(a, fake.searcher(), services, .POST, "/settings", null, .{ .cookie = cookies[0], .body = "enabled=1&notes=Studies+canon+law&mode=strict&action=save" });
    const toml = handleSigned(a, fake.searcher(), services, .GET, "/settings?toml=1", null, tyler).body;
    try testing.expect(std.mem.indexOf(u8, toml, "enabled = true") != null and std.mem.indexOf(u8, toml, "Studies canon law") != null);
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/settings?toml=1", null, .{ .cookie = cookies[1] }).body, "canon") == null);
    try testing.expectEqual(http.Status.see_other, handleSigned(a, fake.searcher(), services, .GET, "/settings", null, .{}).status);

    // An attached file: one only for this account, read by nobody else, and only an administrator keeps it.
    const form = "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"n.svg\"\r\n\r\n<svg><script>x()</script></svg>\r\n--b--\r\n";
    const upload: Caller = .{ .cookie = cookies[0], .body = form, .content_type = "multipart/form-data; boundary=b" };
    const added = handleSigned(a, fake.searcher(), services, .POST, "/chat/attach", null, upload);
    const location = headerValue(added, "location").?;
    const ref = location[std.mem.indexOf(u8, location, "files=").? + "files=".len ..];
    const view = try std.fmt.allocPrint(a, "/chat/file?id={s}", .{ref});
    const shown = handleSigned(a, fake.searcher(), services, .GET, view, null, tyler);
    try testing.expectEqualStrings("text/plain; charset=utf-8", shown.content_type);
    try testing.expectEqual(http.Status.not_found, handleSigned(a, fake.searcher(), services, .GET, view, null, .{ .cookie = cookies[1] }).status);
    try testing.expectEqual(http.Status.bad_request, handleSigned(a, fake.searcher(), services, .POST, "/chat/attach", null, upload).status);
    const keep = try std.fmt.allocPrint(a, "id={s}", .{ref});
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .POST, "/chat/keep", null, .{ .cookie = cookies[0], .body = keep }).status);

    // Dictating is for those signed in, and only a recording is taken.
    try testing.expect(std.mem.indexOf(u8, chat, "class=\"mic\"") != null);
    // Marking is for accounts ticked for it.
    var marks = dk.feedback.Store.init(testing.io, tmp.dir);
    var marking = services;
    marking.feedback = &marks;
    const mark: Caller = .{ .cookie = cookies[0], .body = "q=c&grade=1&answer=yes&mode=strict&sources=a" };
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), marking, .POST, "/feedback", null, mark).status);
    var ticked = (try accounts.load(a)).find("tyler").?;
    ticked.feedback = true;
    try accounts.put(testing.allocator, a, ticked, "");
    try testing.expectEqual(http.Status.ok, handleSigned(a, fake.searcher(), marking, .POST, "/feedback", null, mark).status);
    try testing.expect(std.mem.indexOf(u8, try tmp.dir.readFileAlloc(testing.io, dk.feedback.answers_file, a, .limited(10_000)), "\"answer\":\"yes\"") != null);
    // The devil's advocate is offered only to an account ticked for it, and the tick is kept.
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, "/chat?mode=against", null, tyler).body, "value=\"against\"") == null);
    var arguing = (try accounts.load(a)).find("tyler").?;
    arguing.against = true;
    try accounts.put(testing.allocator, a, arguing, "");
    try testing.expect((try accounts.load(a)).find("tyler").?.against);
    const offered = handleSigned(a, fake.searcher(), services, .GET, "/chat?mode=against", null, tyler).body;
    try testing.expect(std.mem.indexOf(u8, offered, "value=\"against\" selected") != null);
    try testing.expect(std.mem.indexOf(u8, offered, "<option value=\"socrates\">Socrates</option>") != null);
    try testing.expectEqual(http.Status.bad_request, handleSigned(a, fake.searcher(), services, .POST, "/chat/dictate", null, .{ .cookie = cookies[0], .body = "hello" }).status);
    try testing.expect(handleSigned(a, fake.searcher(), services, .POST, "/chat/dictate", null, .{ .body = "RIFF" }).status != .ok);
}

test "projects are the signed-in owner's: saved by citation, shown, downloaded, and refused to others" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: dk.projects.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/projects", .{tmp.sub_path}) };
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    const services: Services = .{ .projects = &store, .owner = &owner };
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .GET, "/projects", null, .{}).status);
    const set = headerValue(handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" }), "set-cookie").?;
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    const made = handleSigned(a, fake.searcher(), services, .POST, "/projects", null, .{ .body = "action=create&title=Travel", .cookie = cookie });
    try testing.expectEqual(http.Status.see_other, made.status);
    const to = headerValue(made, "location").?;
    const id = to["/projects?id=".len..];
    const add = try std.fmt.allocPrint(a, "action=add-cite&id={s}&cite=Crandall+v.+Nevada&note=%3Cb%3E", .{id});
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .POST, "/projects", null, .{ .body = add, .cookie = cookie, .cross_site = true }).status);
    try testing.expectEqual(http.Status.see_other, handleSigned(a, fake.searcher(), services, .POST, "/projects", null, .{ .body = add, .cookie = cookie }).status);
    const page = handleSigned(a, fake.searcher(), services, .GET, to, null, .{ .cookie = cookie });
    try testing.expect(std.mem.indexOf(u8, page.body, "Crandall v. Nevada") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, "&lt;b&gt;") != null and std.mem.indexOf(u8, page.body, "<b>") == null);
    const md = handleSigned(a, fake.searcher(), services, .GET, try std.fmt.allocPrint(a, "{s}&format=md", .{to}), null, .{ .cookie = cookie });
    try testing.expect(std.mem.startsWith(u8, md.body, "# Travel\n"));
}

test "a table of authorities is for those signed in, takes a PDF, and is made from corrected lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: dk.projects.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/projects", .{tmp.sub_path}) };
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    const services: Services = .{ .projects = &store, .owner = &owner };
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .GET, "/authorities", null, .{}).status);
    const set = headerValue(handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" }), "set-cookie").?;
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    const upload = "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"d.docx\"\r\n\r\nPK not a pdf\r\n--b--\r\n";
    const refused = handleSigned(a, fake.searcher(), services, .POST, "/authorities", null, .{ .body = upload, .content_type = "multipart/form-data; boundary=b", .cookie = cookie });
    try testing.expectEqual(http.Status.bad_request, refused.status);
    const make = "action=make&style=michigan&table=%23+Statutes%0D%0AMCL+600.1+%7C+2";
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .POST, "/authorities", null, .{ .body = make, .cookie = cookie, .cross_site = true }).status);
    const made = handleSigned(a, fake.searcher(), services, .POST, "/authorities", null, .{ .body = make, .cookie = cookie });
    try testing.expectEqual(http.Status.ok, made.status);
    try testing.expect(std.mem.indexOf(u8, made.body, "MCL 600.1") != null);
}

fn fakeDraftFetch(arena: Allocator, io: std.Io, url: []const u8) error{OutOfMemory}!?[]const u8 {
    _ = io;
    if (!std.mem.startsWith(u8, url, "http://127.0.0.1:8090/cache/")) return null;
    return try std.fmt.allocPrint(arena, "PK\x03\x04{s}", .{url[url.len - 3 ..]});
}

test "project search reads office files, and the sources download as a spreadsheet" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: dk.projects.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/projects", .{tmp.sub_path}) };
    const id = try store.create(a, "Lanterns", 1);
    try store.change(a, &id, .{ .add_source = .{ .id = 0, .title = "Ash v. Elm", .cite = "1 U.S. 1" } }, 2);
    const project = (try store.load(a, &id)).?;
    const essay = try store.addFile(a, &id, "essay.docx", try dk.templates.make(a, .essay, project), 1 << 20, 3);
    const sheet = try store.addFile(a, &id, "sources.xlsx", try dk.templates.make(a, .sources, project), 1 << 20, 4);
    try testing.expect(std.mem.indexOf(u8, try projectWords(a, &store, &id, essay, .docx), "The strongest objection") != null);
    try testing.expect(std.mem.indexOf(u8, try projectWords(a, &store, &id, sheet, .xlsx), "What it holds") != null);
    const found = try findInProject(a, &store, &id, (try store.load(a, &id)).?, "strongest objection");
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("essay.docx", found[0].name);

    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    const services: Services = .{ .projects = &store, .owner = &owner };
    const set = headerValue(handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" }), "set-cookie").?;
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    const got = handleSigned(a, fake.searcher(), services, .GET, try std.fmt.allocPrint(a, "/projects/template?id={s}&kind=sources", .{&id}), null, .{ .cookie = cookie });
    try testing.expectEqualStrings("attachment; filename=\"sources.xlsx\"", headerValue(got, "content-disposition").?);
    try testing.expect(std.mem.indexOf(u8, got.body, "1 U.S. 1") != null);
}

test "the library panel answers only its own token, shows the project's sources and changes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: dk.projects.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/projects", .{tmp.sub_path}) };
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var office = try dk.docserver.Service.init(testing.io, .{ .kind = .onlyoffice, .url = "http://127.0.0.1:8090/office", .public_url = "http://172.17.0.1:8080", .jwt_secret = "s3cret" });
    const services: Services = .{ .projects = &store, .docserver = &office };
    const id = try store.create(a, "Travel", 1);
    try store.change(a, &id, .{ .add_source = .{ .id = 0, .title = "Ash v. Elm", .cite = "1 U.S. 1", .passage = "A road <is> open." } }, 2);
    const later = office.now() + 100;
    const library = dk.drafts.libraryKey("s3cret");
    const token = try dk.drafts.makeToken(a, &library, .{ .user = "", .project = &id, .file = 1, .expires = later });
    const at = struct {
        fn path(arena: Allocator, t: []const u8, name: []const u8) ![]const u8 {
            return std.fmt.allocPrint(arena, "/draft-library/{s}/{s}", .{ t, name });
        }
    };
    const found = handleSigned(a, fake.searcher(), services, .GET, try at.path(a, token, "find?q="), null, .{});
    try testing.expectEqual(http.Status.ok, found.status);
    try testing.expect(std.mem.indexOf(u8, found.body, "\"cite\":\"Ash v. Elm, 1 U.S. 1\"") != null and std.mem.indexOf(u8, found.body, "A road <is> open.") != null);
    // The panel is framed by the document server and nobody else, and its configuration may be read from there.
    const frame = handleSigned(a, fake.searcher(), services, .GET, try at.path(a, token, "index.html"), null, .{});
    try testing.expect(std.mem.indexOf(u8, frame.body, "http://127.0.0.1:8090/office/sdkjs-plugins/v1/plugins.js") != null);
    try testing.expectEqualStrings("http://127.0.0.1:8090", headerValue(frame, "access-control-allow-origin").?);
    try testing.expect(std.mem.endsWith(u8, headerValue(frame, "content-security-policy").?, "frame-ancestors 'self' http://127.0.0.1:8090"));
    // The token the document server is sent opens nothing here, and the other way round.
    const saving = dk.drafts.key("s3cret");
    const other = try dk.drafts.makeToken(a, &saving, .{ .user = "", .project = &id, .file = 1, .expires = later });
    try testing.expectEqual(http.Status.unauthorized, handleSigned(a, fake.searcher(), services, .GET, try at.path(a, other, "find?q="), null, .{}).status);
    try testing.expectEqual(http.Status.unauthorized, handleSigned(a, fake.searcher(), services, .GET, try std.fmt.allocPrint(a, "/draft-server?t={s}", .{token}), null, .{}).status);
    const gone = try dk.drafts.makeToken(a, &library, .{ .user = "nobody", .project = &id, .file = 1, .expires = later });
    try testing.expectEqual(http.Status.not_found, handleSigned(a, fake.searcher(), services, .GET, try at.path(a, gone, "find?q="), null, .{}).status);
    try testing.expectEqual(http.Status.method_not_allowed, handleSigned(a, fake.searcher(), services, .POST, try at.path(a, token, "find"), null, .{}).status);
}

test "the templates page adds the ticked ones to a project, and only the owner changes those for everyone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var store: dk.projects.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, "{s}/projects", .{dir}) };
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    const services: Services = .{ .projects = &store, .owner = &owner, .data_dir = dir };
    const id = try store.create(a, "Feast", 1);
    const set = headerValue(handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" }), "set-cookie").?;
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];

    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .GET, "/templates", null, .{}).status);
    const page = handleSigned(a, fake.searcher(), services, .GET, "/templates?q=vespers", null, .{ .cookie = cookie }).body;
    try testing.expect(std.mem.indexOf(u8, page, "Great Vespers") != null);
    try testing.expect(std.mem.indexOf(u8, page, "Michigan pleading") == null);

    const body = try std.fmt.allocPrint(a, "id={s}&t-k%3Aevensong=1&t-b%3Ahymn.gabc=1", .{&id});
    const added = handleSigned(a, fake.searcher(), services, .POST, "/templates", null, .{ .cookie = cookie, .body = body });
    try testing.expectEqual(http.Status.see_other, added.status);
    const project = (try store.load(a, &id)).?;
    try testing.expectEqual(@as(usize, 2), project.files.len);
    try testing.expectEqualStrings("evensong.docx", project.files[0].name);
    try testing.expectEqualStrings("hymn.gabc", project.files[1].name);

    const form = "--b\r\nContent-Disposition: form-data; name=\"scope\"\r\n\r\nsystem\r\n--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"ours.md\"\r\n\r\nwords\r\n--b--\r\n";
    const up = handleSigned(a, fake.searcher(), services, .POST, "/templates", null, .{ .cookie = cookie, .body = form, .content_type = "multipart/form-data; boundary=b" });
    try testing.expect(std.mem.indexOf(u8, up.body, "Added for everyone") != null);
    const gone = handleSigned(a, fake.searcher(), services, .POST, "/templates", null, .{ .cookie = cookie, .body = "remove=s%3Aours.md" });
    try testing.expect(std.mem.indexOf(u8, gone.body, "Added for everyone") == null);
}

test "a draft is written back only by a signed document server, from its own address, and what was there is kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: dk.projects.Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/projects", .{tmp.sub_path}) };
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var owner = try dk.owner.OwnerLogin.init(testing.allocator, testing.io, tmp.dir, 30);
    defer owner.deinit();
    try owner.setPassword("correct horse battery");
    var office = try dk.docserver.Service.init(testing.io, .{ .kind = .onlyoffice, .url = "http://127.0.0.1:8090", .public_url = "http://172.17.0.1:8080", .jwt_secret = "s3cret" });
    const services: Services = .{ .projects = &store, .owner = &owner, .docserver = &office, .draft_fetch = fakeDraftFetch };
    const id = try store.create(a, "Travel", 1);
    const n = try store.addFile(a, &id, "brief.docx", "PK\x03\x04old", 1 << 20, 2);
    const set = headerValue(handleSigned(a, fake.searcher(), services, .POST, "/login", null, .{ .body = "credential=correct+horse+battery" }), "set-cookie").?;
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    const file_page = try std.fmt.allocPrint(a, "/projects/file?id={s}&n={d}&view=1", .{ &id, n });
    try testing.expect(std.mem.indexOf(u8, handleSigned(a, fake.searcher(), services, .GET, file_page, null, .{ .cookie = cookie }).body, "write=1\">Write in the document server") != null);
    const editor = try std.fmt.allocPrint(a, "/projects/file?id={s}&n={d}&write=1", .{ &id, n });
    try testing.expectEqual(http.Status.forbidden, handleSigned(a, fake.searcher(), services, .GET, editor, null, .{}).status);
    const page = handleSigned(a, fake.searcher(), services, .GET, editor, null, .{ .cookie = cookie }).body;
    const from = std.mem.indexOf(u8, page, "/draft-server?t=").?;
    const address = page[from..std.mem.indexOfScalarPos(u8, page, from, '"').?];
    try testing.expect(std.mem.indexOf(u8, page, "\"mode\":\"edit\"") != null);
    // No cookie: the token is what lets the document server in.
    try testing.expectEqualStrings("PK\x03\x04old", handleSigned(a, fake.searcher(), services, .GET, address, null, .{}).body);
    try testing.expectEqual(http.Status.unauthorized, handleSigned(a, fake.searcher(), services, .GET, "/draft-server?t=forged.token", null, .{}).status);
    const session = try dk.drafts.sessionKey(a, "", &id, n, 2, 0);
    const Say = struct {
        fn body(arena: Allocator, key: []const u8, status: u8, url: []const u8) ![]const u8 {
            const claims = try std.fmt.allocPrint(arena, "{{\"status\":{d},\"key\":\"{s}\",\"url\":\"{s}\",\"filetype\":\"docx\"}}", .{ status, key, url });
            return std.fmt.allocPrint(arena, "{{\"token\":\"{s}\"}}", .{try dk.docserver.jwt(arena, "s3cret", claims)});
        }
    };
    const unsigned = handleSigned(a, fake.searcher(), services, .POST, address, null, .{ .body = "{\"status\":2,\"url\":\"http://127.0.0.1:8090/cache/bad\"}" });
    try testing.expectEqual(http.Status.unauthorized, unsigned.status);
    // Whatever host it names, only the configured server is asked.
    const saved = handleSigned(a, fake.searcher(), services, .POST, address, null, .{ .body = try Say.body(a, session, 6, "http://evil.example/cache/one") });
    try testing.expectEqualStrings("{\"error\":0}", std.mem.trim(u8, saved.body, "\n"));
    try testing.expectEqualStrings("PK\x03\x04one", (try store.readFile(a, &id, n)).?);
    const closed = handleSigned(a, fake.searcher(), services, .POST, address, null, .{ .body = try Say.body(a, session, 2, "http://x/cache/two") });
    try testing.expectEqualStrings("{\"error\":0}", std.mem.trim(u8, closed.body, "\n"));
    // The session is over: its late saves change nothing.
    const late = handleSigned(a, fake.searcher(), services, .POST, address, null, .{ .body = try Say.body(a, session, 6, "http://x/cache/old") });
    try testing.expectEqualStrings("{\"error\":1}", std.mem.trim(u8, late.body, "\n"));
    try testing.expectEqualStrings("PK\x03\x04two", (try store.readFile(a, &id, n)).?);
    const first = handleSigned(a, fake.searcher(), services, .GET, try std.fmt.allocPrint(a, "/projects/file?id={s}&n={d}&v=0", .{ &id, n }), null, .{ .cookie = cookie });
    try testing.expectEqualStrings("PK\x03\x04old", first.body);
    try store.removeFile(a, &id, n, 9);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try store.versionPath(a, &id, n, 0), .{}));
}

test "the dictionary page quotes entries, and the search bar leads to it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const d: dk.document.Document = .{ .connector = "dicts", .source_id = "1", .title = "Invented dictionary", .text = "ESTOPPEL, n. A bar against denying what one has asserted." };
    try idx.indexer().add(d.id(), d);
    try mem.store().put(d.id(), d.text.?);
    const none = handleSigned(a, idx.searcher(), .{}, .GET, "/dictionary?q=estoppel", null, .{});
    try testing.expectEqual(std.http.Status.not_found, none.status);
    const services: Services = .{ .dictionaries = "source:dicts", .content = mem.store() };
    const found = handleSigned(a, idx.searcher(), services, .GET, "/dictionary?q=define+estoppel", null, .{});
    try testing.expect(std.mem.indexOf(u8, found.body, "A bar against denying") != null);
    const sent = handleSigned(a, idx.searcher(), services, .GET, "/search?q=res+judicata&dictionary=1", null, .{});
    try testing.expectEqual(std.http.Status.see_other, sent.status);
    const page = handleSigned(a, idx.searcher(), services, .GET, "/dictionary?q=%3Cb%3E", null, .{});
    try testing.expectEqual(std.http.Status.ok, page.status);
    try testing.expect(std.mem.indexOf(u8, page.body, "<b>") == null);
}

test "a Word draft's authorities are looked for in the library, cases written without full stops too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    var mem = dk.memory.MemoryContentStore.init(testing.allocator);
    defer mem.deinit();
    const d: dk.document.Document = .{ .connector = "law", .source_id = "1", .title = "People v Lantern, 459 Mich. 23", .text = "459 Mich. 23. Opinion." };
    try idx.indexer().add(d.id(), d);
    try mem.store().put(d.id(), d.text.?);
    const got = try checkAuthorities(a, testing.io, idx.searcher(), .{ .content = mem.store() }, &.{
        .{ .text = "People v Lantern, 459 Mich 23 (1998)", .case = true },
        .{ .text = "Roe v Invented, 300 Mich App 1 (2013)", .case = true },
        .{ .text = "Writer, A Title, 100 Mich L Rev 5 (2001)", .case = false },
    });
    try testing.expect(got[0].state == .found and got[1].state == .missing and got[2].state == .unchecked);
}

test "define in the search box shows the dictionary entry above the results; the Dictionary button has its own page" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var idx = try dk.index_sqlite.SqliteIndex.open(":memory:", .{});
    defer idx.close();
    const body = "A light in a case.";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.ifo", .data = "bookname=Invented Dictionary\nsametypesequence=m\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.idx", .data = "lantern\x00\x00\x00\x00\x00\x00\x00\x00\x12" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d.dict", .data = body });
    const services: Services = .{ .io = testing.io, .stardict = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    for ([_][]const u8{ "/search?q=define%3A+lantern", "/search?q=define+lantern" }) |target| {
        const results = handleSigned(a, idx.searcher(), services, .GET, target, null, .{});
        try testing.expectEqual(std.http.Status.ok, results.status);
        try testing.expect(std.mem.indexOf(u8, results.body, "class=\"defcard\"") != null);
        try testing.expect(std.mem.indexOf(u8, results.body, "Invented Dictionary") != null);
        try testing.expect(std.mem.indexOf(u8, results.body, body) != null);
    }
    // No dictionary has it: without the colon it is only a search; with the colon the card says so.
    const plain_search = handleSigned(a, idx.searcher(), services, .GET, "/search?q=define+gramophone", null, .{});
    try testing.expect(std.mem.indexOf(u8, plain_search.body, "class=\"defcard\"") == null);
    const none = handleSigned(a, idx.searcher(), services, .GET, "/search?q=define%3Agramophone", null, .{});
    try testing.expect(std.mem.indexOf(u8, none.body, "No dictionary has that word.") != null);
    try testing.expect(definitionAsked("define a macro in the c language") == null);
    const sent = handleSigned(a, idx.searcher(), services, .GET, "/search?q=lantern&dictionary=1", null, .{});
    try testing.expectEqual(std.http.Status.see_other, sent.status);
    const page = handleSigned(a, idx.searcher(), services, .GET, "/dictionary?q=lantern", null, .{});
    try testing.expect(std.mem.indexOf(u8, page.body, "Invented Dictionary") != null);
    try testing.expect(std.mem.indexOf(u8, page.body, body) != null);
}

test "a chat that is turned off is not offered and asks the model nothing" {
    var fake: FakeSearch = .{ .result = .{ .hits = &.{}, .has_more = false } };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const client = try dk.ollama.Client.init(testing.allocator, testing.io, "http://127.0.0.1:1");
    defer client.deinit();
    var svc: dk.answer.Service = .{ .client = client, .model = "m", .passages = 3, .max_chars = 1000, .timeout_s = 5, .max_per_minute = 5, .io = testing.io };
    svc.off.store(true, .release);
    const services: Services = .{ .answers = &svc };
    const home = handleServices(a, fake.searcher(), services, .GET, "/");
    try testing.expect(std.mem.indexOf(u8, home.body, "name=\"answer\"") == null);
    const asked = handleServices(a, fake.searcher(), services, .GET, "/search?q=anything&answer=1");
    try testing.expect(std.mem.indexOf(u8, asked.body, "class=\"answer") == null);
}
