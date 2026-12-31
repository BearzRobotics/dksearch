//! The `crawl` connector: fetches a configured list of web pages over HTTP or
//! HTTPS and emits one document per page.
//!
//! It is polite by construction (docs/decisions/0018):
//!
//! - nothing is fetched unless a source of this kind is configured and run;
//! - the administrator must set the user agent, and it is sent unchanged;
//! - `robots.txt` is fetched first for every host (RFC 9309), and a page it
//!   disallows is never requested. A `robots.txt` that cannot be fetched
//!   (network error, 5xx) disallows the host for the run; a 4xx answer means
//!   no rules, as the RFC says. A source with `ignore_robots = true` still
//!   reads the file (for its crawl delay and sitemaps) but does not apply its
//!   allow and disallow rules (docs/decisions/0107);
//! - requests to one host are at least `delay_ms` apart (more if the site's
//!   `crawl-delay` asks), one at a time: several seeds are crawled at once
//!   (`workers`), but a host is only ever asked by one of them at a time;
//! - redirects are followed only within the same host (a leading `www.` is
//!   ignored) and each hop is checked against `robots.txt`;
//! - bodies are capped (`max_page_bytes`) and every request has a deadline.
//!
//! Only the listed URLs are fetched: it follows no links and reads no
//! sitemaps (a later step). Pages are converted to text with the same HTML
//! converter as feed entries.

const std = @import("std");
const officetext = @import("../officetext.zig");
const ziparchive = @import("../ziparchive.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;
const config = @import("../config.zig");
const api = @import("../connector.zig");
const doc = @import("../document.zig");
const events = @import("../events.zig");
const files = @import("files.zig");
const langprefer = @import("../langprefer.zig");
const htmltext = @import("../htmltext.zig");
const robots = @import("crawl/robots.zig");
const fetch = @import("crawl/fetch.zig");
const hidden = @import("crawl/hidden.zig");
const frontier = @import("crawl/frontier.zig");
const feedlinks = @import("crawl/feedlinks.zig");
const mediawiki = @import("crawl/mediawiki.zig");
const toml = @import("toml");
const domainlist = @import("../domainlist.zig");
const cabundle = @import("crawl/cabundle.zig");
const xml = @import("../xml.zig");

pub const kind = "crawl";
pub const default_delay_ms: u32 = 1000;
pub const min_delay_ms: u32 = 100;
/// The least `delay_ms` of a source with `ignore_robots`: the site has not agreed to this crawl, so it is slow.
pub const ignored_robots_delay_ms: u32 = 5000;
pub const max_delay_ms: u32 = 3_600_000;

fn spacing(configured: ?i64, ignore_robots: bool) u32 {
    const delay: u32 = if (configured) |d| @intCast(d) else default_delay_ms;
    return if (ignore_robots) @max(delay, ignored_robots_delay_ms) else delay;
}

fn delayOf(source: config.Source) u32 {
    return spacing(source.optionInt("delay_ms"), source.optionBool("ignore_robots") orelse false);
}
pub const default_max_page_bytes: u32 = 2 * 1024 * 1024;
pub const hard_max_page_bytes: u32 = 32 * 1024 * 1024;
/// The same for a PDF or office file, where those are read (`pdf_text`, `office`).
pub const default_max_document_bytes: u32 = 16 * 1024 * 1024;
pub const hard_max_document_bytes: u32 = 64 * 1024 * 1024;
pub const default_max_depth: u32 = 3;
pub const hard_max_depth: u32 = 10;
pub const default_max_pages: u32 = 1000;
pub const hard_max_pages: u32 = 1_000_000;
pub const default_max_hosts: u32 = 100;
pub const hard_max_hosts: u32 = 100_000;
pub const default_timeout_s: u32 = 30;
pub const default_workers: u32 = 8;
pub const default_window: u32 = 100;
pub const max_window: u32 = 10_000;
pub const max_workers: u32 = 64;
pub const max_timeout_s: u32 = 300;
const max_redirects = 5;
/// Links taken from one page, pending URLs per tree, and URLs remembered per run.
const max_links_per_page = 2000;
/// When a level's queue is empty and only pages of busy sites are left, the level waits this many seconds for them and then
/// ends; what is left goes on into the next level. (Each site is asked by one worker at a time, so one big site's queue
/// would otherwise hold every worker, and every other site's next level, for hours.)
const tail_grace_s: i64 = 120;

/// Pages found per level by one worker are kept up to this many (bounds the memory of a level).
const max_level_items = 100_000;
const max_visited = 2_000_000;
const max_sitemap_urls = 50_000;
const max_sitemap_bytes = 10 * 1024 * 1024;
const max_sitemap_files = 50;
const accept_sitemap = "application/xml,text/xml;q=0.9,text/plain;q=0.5";
const max_seeds = 10_000;
const max_seeds_file_bytes = 4 * 1024 * 1024;
/// A site's `crawl-delay` is honored up to this many seconds.
const max_crawl_delay_s = 60;
const checkpoint_every = 10;
/// While one address is still being crawled, the work so far is committed every this many pages
/// (with the position of the last finished address), so a crash loses a few pages, not the whole crawl.
const save_every_pages = 25;
const max_user_agent = 200;
const accept_pages = "text/html,application/xhtml+xml,text/plain;q=0.9";
const accept_feed = "application/rss+xml,application/atom+xml,application/xml;q=0.9,text/xml;q=0.8";
const max_feed_bytes = 2 * 1024 * 1024;
const accept_json = "application/json,text/json;q=0.9";
const max_api_bytes = 4 * 1024 * 1024;
/// The most calls to a wiki's list of articles in one run (500 titles each).
const max_mediawiki_calls = 200;
/// The most entries taken from one site's feed.
const feed_cap = 100;
const accept_robots = "text/plain";

const allowed_options = [_][]const u8{ "user_agent", "seeds_file", "delay_ms", "max_page_bytes", "max_depth", "max_pages", "follow_external", "allow_private_addresses", "max_hosts", "max_pages_per_host", "timeout_seconds", "ca_bundle", "language", "workers", "window", "validators_file", "tor_socks", "i2p_proxy", "hidden_links", "allow_unbanned_onions", "seeds_sections", "seeds_skip", "recrawl_adaptive", "recrawl_min_hours", "recrawl_max_days", "index_images", "max_images_per_page", "report_file", "robots_sitemaps", "use_feeds", "mediawiki", "mediawiki_max_pages", "render_command", "render_args", "render_hosts", "render_timeout_seconds", "render_max_pages", "watch_seeds", "office", "pdf_text", "max_document_bytes", "ignore_robots" };

// ------------------------------------------------------------ validation

pub fn key(buf: []u8, source: config.Source, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "source[{s}].{s}", .{ source.name, name }) catch name;
}

pub fn needString(source: config.Source, name: []const u8, required: bool, diag: *config.Diagnostic) config.Error!?[]const u8 {
    var kbuf: [128]u8 = undefined;
    const v = source.option(name) orelse {
        if (required) {
            diag.set("", key(&kbuf, source, name), "is required for kind \"{s}\"", .{source.kind});
            return error.InvalidValue;
        }
        return null;
    };
    switch (v) {
        .string => |s| {
            if (s.len == 0) {
                diag.set("", key(&kbuf, source, name), "must not be empty", .{});
                return error.InvalidValue;
            }
            return s;
        },
        else => {
            diag.set("", key(&kbuf, source, name), "expected string", .{});
            return error.WrongType;
        },
    }
}

pub fn intOption(source: config.Source, name: []const u8, lo: u32, hi: u32, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    const v = source.option(name) orelse return;
    switch (v) {
        .integer => |n| if (n < lo or n > hi) {
            diag.set("", key(&kbuf, source, name), "must be between {d} and {d}, got {d}", .{ lo, hi, n });
            return error.InvalidValue;
        },
        else => {
            diag.set("", key(&kbuf, source, name), "expected integer", .{});
            return error.WrongType;
        },
    }
}

pub fn boolOption(source: config.Source, name: []const u8, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    const v = source.option(name) orelse return;
    switch (v) {
        .boolean => {},
        else => {
            diag.set("", key(&kbuf, source, name), "expected boolean", .{});
            return error.WrongType;
        },
    }
}

/// A user agent is one header line of printable ASCII with a product token.
pub fn validUserAgent(ua: []const u8) bool {
    if (ua.len == 0 or ua.len > max_user_agent) return false;
    for (ua) |c| if (c < 0x20 or c > 0x7e) return false;
    return robots.productToken(ua).len > 0;
}

pub fn validate(source: config.Source, diag: *config.Diagnostic) config.Error!void {
    var kbuf: [128]u8 = undefined;
    for (source.options) |o| {
        var known = false;
        for (allowed_options) |k| {
            if (std.mem.eql(u8, k, o.key)) known = true;
        }
        if (!known) {
            diag.set("", key(&kbuf, source, o.key), "unknown option for kind \"crawl\"", .{});
            return error.UnknownKey;
        }
    }
    const ua = (try needString(source, "user_agent", true, diag)).?;
    if (!validUserAgent(ua)) {
        diag.set("", key(&kbuf, source, "user_agent"), "must be 1-{d} printable ASCII characters starting with a product name, e.g. \"mysearch/1.0 (+https://example.org/about)\"", .{max_user_agent});
        return error.InvalidValue;
    }
    _ = (try needString(source, "seeds_file", true, diag)).?;
    try intOption(source, "delay_ms", min_delay_ms, max_delay_ms, diag);
    try intOption(source, "max_page_bytes", 1, hard_max_page_bytes, diag);
    try intOption(source, "max_depth", 0, hard_max_depth, diag);
    try intOption(source, "max_pages", 1, hard_max_pages, diag);
    try intOption(source, "max_hosts", 1, hard_max_hosts, diag);
    try intOption(source, "max_pages_per_host", 1, hard_max_pages, diag);
    try boolOption(source, "follow_external", diag);
    try boolOption(source, "allow_private_addresses", diag);
    try intOption(source, "timeout_seconds", 1, max_timeout_s, diag);
    try intOption(source, "workers", 1, max_workers, diag);
    try intOption(source, "window", 0, max_window, diag);
    _ = try needString(source, "ca_bundle", false, diag);
    _ = try needString(source, "validators_file", false, diag);
    try boolOption(source, "hidden_links", diag);
    try boolOption(source, "allow_unbanned_onions", diag);
    try boolOption(source, "recrawl_adaptive", diag);
    try boolOption(source, "index_images", diag);
    try boolOption(source, "office", diag);
    try boolOption(source, "pdf_text", diag);
    try intOption(source, "max_document_bytes", 1, hard_max_document_bytes, diag);
    try boolOption(source, "robots_sitemaps", diag);
    try boolOption(source, "ignore_robots", diag);
    try boolOption(source, "use_feeds", diag);
    try boolOption(source, "mediawiki", diag);
    try boolOption(source, "watch_seeds", diag);
    try intOption(source, "mediawiki_max_pages", 1, 100000, diag);
    try intOption(source, "render_timeout_seconds", 5, 300, diag);
    try intOption(source, "render_max_pages", 1, 100000, diag);
    _ = try needString(source, "render_args", false, diag);
    _ = try needString(source, "render_hosts", false, diag);
    if (try needString(source, "render_command", false, diag)) |cmd| if (cmd.len == 0 or cmd[0] != '/' or cmd.len > 500) {
        diag.set("", key(&kbuf, source, "render_command"), "must be the absolute path of a program (starting with /), for example \"/usr/bin/chromium\"", .{});
        return error.InvalidValue;
    };
    if (source.optionString("render_hosts") != null and source.optionString("render_command") == null) {
        diag.set("", key(&kbuf, source, "render_hosts"), "needs render_command (the program that renders a page)", .{});
        return error.InvalidValue;
    }
    try intOption(source, "max_images_per_page", 1, 50, diag);
    try intOption(source, "recrawl_min_hours", 1, 24 * 30, diag);
    try intOption(source, "recrawl_max_days", 1, 365, diag);
    if ((source.optionBool("recrawl_adaptive") orelse false) and source.optionString("validators_file") == null) {
        diag.set("", key(&kbuf, source, "recrawl_adaptive"), "needs validators_file (where the crawler keeps what it learned about each page)", .{});
        return error.InvalidValue;
    }
    _ = try needString(source, "report_file", false, diag);
    _ = try needString(source, "seeds_sections", false, diag);
    _ = try needString(source, "seeds_skip", false, diag);
    inline for (.{ "tor_socks", "i2p_proxy" }) |k| if (try needString(source, k, false, diag)) |v| if (hidden.parseProxy(v) == null) {
        diag.set("", key(&kbuf, source, k), "must be the address of the proxy as IP:port, e.g. \"127.0.0.1:9050\"", .{});
        return error.InvalidValue;
    };
    if (try needString(source, "language", false, diag)) |l| if (!files.validLanguageTag(l)) {
        diag.set("", key(&kbuf, source, "language"), "must be a language tag such as \"en\" (letters, digits and '-', at most 35 characters)", .{});
        return error.InvalidValue;
    };
}

// ------------------------------------------------------------- the connector

/// Where the report of a crawl source is kept: its `report_file`, else its validators file with `.report.tsv` added, else
/// nowhere. The result is allocated from `gpa` (null: no report).
pub fn reportPathOf(gpa: Allocator, source: config.Source) ?Allocator.Error![]const u8 {
    if (source.optionString("report_file")) |p| return gpa.dupe(u8, p);
    if (source.optionString("validators_file")) |p| return std.fmt.allocPrint(gpa, "{s}.report.tsv", .{p});
    return null;
}

pub const CrawlConnector = struct {
    gpa: Allocator,
    io: Io,
    name: []const u8,
    user_agent: []const u8,
    seeds_file: []const u8,
    delay_ms: u32,
    max_page_bytes: u32,
    max_depth: u32,
    max_pages: u32,
    max_hosts: u32,
    /// The most requests one site gets in a run (0: no limit); the rest of its pages are skipped, so a site with
    /// tens of thousands of pages cannot hold every worker for days (a site is asked by one worker at a time).
    max_pages_per_host: u32,
    follow_external: bool,
    /// Fetch pages that robots.txt disallows (docs/decisions/0107). Off unless the source asks for it.
    ignore_robots: bool,
    allow_private: bool,
    timeout_s: u32,
    /// How many seeds are crawled at once (each in its own task, with its own connection).
    workers: u32,
    /// How many seeds are crawled together, breadth-first (0: all of them); the resume position moves per window.
    window: u32,
    ca: cabundle.Choice,
    language: ?[]const u8,
    /// Where to keep the `ETag` and `Last-Modified` of the pages at the depth limit between runs (none: no
    /// conditional requests).
    validators_file: ?[]const u8,
    /// A Tor SOCKS5 proxy and an I2P HTTP proxy, when `.onion` and `.i2p` sites may be crawled (docs/decisions/0044).
    tor: ?std.Io.net.IpAddress,
    i2p: ?std.Io.net.IpAddress,
    /// Per-page recrawl schedule (needs `validators_file`): a page at the depth limit is asked again only when its own
    /// interval has passed. The interval grows by a fifth when the page did not change and shrinks by a fifth when it did,
    /// between `recrawl_min_hours` and `recrawl_max_days`.
    /// Record the pictures of each stored page as small documents (address, alt text, page), not the pictures themselves
    /// (`index_images`); at most `max_images_per_page` of each page.
    index_images: bool,
    /// Read `.docx`, `.odt` and `.epub` files found on a site (`office = true`).
    office: bool = false,
    /// Read PDF files with the external `pdftotext` program (`pdf_text = true`).
    pdf_text: bool = false,
    max_document_bytes: u32 = default_max_document_bytes,
    max_images_per_page: u32,
    recrawl_adaptive: bool,
    recrawl_min_s: u32,
    recrawl_max_s: u32,
    /// For a TOML seeds file: the sections to take (comma-separated names; empty: all) and the sections to leave out.
    seeds_sections: ?[]const u8,
    seeds_skip: ?[]const u8,
    /// Follow links from other sites into the hidden networks (a source whose seeds are there already stays there).
    hidden_links: bool,
    /// Where the report of each run is written (a tab-separated file, one line per site): `report_file`, or the
    /// validators file's name with `.report.tsv` added; none when neither is set.
    report_file: ?[]const u8,
    /// Take the pages of the sitemaps that a site's robots.txt names, for the sites listed as seeds (docs/decisions/0058).
    robots_sitemaps: bool,
    /// Take the newest entries of the feed (RSS or Atom) that the first page of a listed site names, so new pages are
    /// found without waiting for a deep crawl to reach them (docs/decisions/0058).
    use_feeds: bool,
    /// For a listed site whose first page says it is a MediaWiki, take its articles from the wiki's own API (the list of
    /// all pages) instead of relying on the links of its front page; at most `mediawiki_max_pages` articles per wiki.
    mediawiki: bool,
    mediawiki_max_pages: u32,
    /// Pages of the sites in `render_hosts` are read by an external program that runs the page's scripts and prints the
    /// resulting HTML (a headless browser), for sites whose text only appears after JavaScript runs (docs/decisions/0060).
    /// Off unless both are set. `render_args` come before the address; the program is given `render_timeout_s` seconds for a
    /// page and at most `render_max_pages` pages are rendered in a run (the rest are fetched plainly).
    render_command: ?[]const u8,
    render_args: ?[]const u8,
    render_hosts: ?[]const u8,
    render_timeout_s: u32,
    render_max_pages: u32,
    /// The first extra wait after a refusal (429 or 503), when the site did not say how long: at least this, then doubled.
    backoff_ms: u32 = 2000,
    checkpoint_buf: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, io: Io, source: config.Source) Allocator.Error!CrawlConnector {
        const name = try gpa.dupe(u8, source.name);
        errdefer gpa.free(name);
        const user_agent = try gpa.dupe(u8, source.optionString("user_agent").?);
        errdefer gpa.free(user_agent);
        const seeds_file = try gpa.dupe(u8, source.optionString("seeds_file").?);
        errdefer gpa.free(seeds_file);
        var ca: cabundle.Choice = .builtin;
        if (source.optionString("ca_bundle")) |c| {
            if (std.mem.eql(u8, c, "system")) {
                ca = .system;
            } else if (!std.mem.eql(u8, c, "builtin")) {
                ca = .{ .file = try gpa.dupe(u8, c) };
            }
        }
        errdefer switch (ca) {
            .file => |p| gpa.free(p),
            else => {},
        };
        const language = if (source.optionString("language")) |l| try gpa.dupe(u8, l) else null;
        errdefer if (language) |l| gpa.free(l);
        const validators_file = if (source.optionString("validators_file")) |l| try gpa.dupe(u8, l) else null;
        errdefer if (validators_file) |l| gpa.free(l);
        const report_file = if (reportPathOf(gpa, source)) |p| (p catch return error.OutOfMemory) else null;
        return .{
            .gpa = gpa,
            .io = io,
            .name = name,
            .user_agent = user_agent,
            .seeds_file = seeds_file,
            .delay_ms = delayOf(source),
            .max_page_bytes = @intCast(source.optionInt("max_page_bytes") orelse default_max_page_bytes),
            .max_depth = @intCast(source.optionInt("max_depth") orelse default_max_depth),
            .max_pages = @intCast(source.optionInt("max_pages") orelse default_max_pages),
            .max_hosts = @intCast(source.optionInt("max_hosts") orelse default_max_hosts),
            .max_pages_per_host = @intCast(source.optionInt("max_pages_per_host") orelse 0),
            .follow_external = source.optionBool("follow_external") orelse false,
            .ignore_robots = source.optionBool("ignore_robots") orelse false,
            .allow_private = source.optionBool("allow_private_addresses") orelse false,
            .timeout_s = @intCast(source.optionInt("timeout_seconds") orelse default_timeout_s),
            .workers = @intCast(source.optionInt("workers") orelse default_workers),
            .window = @intCast(source.optionInt("window") orelse default_window),
            .ca = ca,
            .language = language,
            .validators_file = validators_file,
            .report_file = report_file,
            .robots_sitemaps = source.optionBool("robots_sitemaps") orelse false,
            .use_feeds = source.optionBool("use_feeds") orelse false,
            .mediawiki = source.optionBool("mediawiki") orelse false,
            .mediawiki_max_pages = @intCast(source.optionInt("mediawiki_max_pages") orelse 5000),
            .render_command = if (source.optionString("render_command")) |v| try gpa.dupe(u8, v) else null,
            .render_args = if (source.optionString("render_args")) |v| try gpa.dupe(u8, v) else null,
            .render_hosts = if (source.optionString("render_hosts")) |v| try gpa.dupe(u8, v) else null,
            .render_timeout_s = @intCast(source.optionInt("render_timeout_seconds") orelse 30),
            .render_max_pages = @intCast(source.optionInt("render_max_pages") orelse 500),
            .tor = if (source.optionString("tor_socks")) |v| hidden.parseProxy(v) else null,
            .i2p = if (source.optionString("i2p_proxy")) |v| hidden.parseProxy(v) else null,
            .hidden_links = source.optionBool("hidden_links") orelse false,
            .index_images = source.optionBool("index_images") orelse false,
            .office = source.optionBool("office") orelse false,
            .pdf_text = source.optionBool("pdf_text") orelse false,
            .max_document_bytes = @intCast(source.optionInt("max_document_bytes") orelse default_max_document_bytes),
            .max_images_per_page = @intCast(source.optionInt("max_images_per_page") orelse 12),
            .recrawl_adaptive = source.optionBool("recrawl_adaptive") orelse false,
            .recrawl_min_s = @intCast((source.optionInt("recrawl_min_hours") orelse 6) * 3600),
            .recrawl_max_s = @intCast((source.optionInt("recrawl_max_days") orelse 60) * 86400),
            .seeds_sections = if (source.optionString("seeds_sections")) |v| try gpa.dupe(u8, v) else null,
            .seeds_skip = if (source.optionString("seeds_skip")) |v| try gpa.dupe(u8, v) else null,
        };
    }

    /// The kind of file a response of this media type is, if this source reads that kind.
    fn documentKind(self: *const CrawlConnector, media: []const u8) ?FileKind {
        if (self.pdf_text and std.mem.eql(u8, media, "application/pdf")) return .pdf;
        if (self.office) for (std.enums.values(officetext.Kind)) |k| {
            if (std.mem.eql(u8, media, k.contentType())) return .{ .office = k };
        };
        return null;
    }

    /// The kind of file an address names by its ending, if this source reads that kind.
    fn documentAt(self: *const CrawlConnector, address: []const u8) ?FileKind {
        const path = address[0 .. std.mem.indexOfAny(u8, address, "?#") orelse address.len];
        if (self.pdf_text and std.ascii.endsWithIgnoreCase(path, ".pdf")) return .pdf;
        if (self.office) if (officetext.kindOf(path)) |k| return .{ .office = k };
        return null;
    }

    /// Whether a link is not worth asking for: a kind of file this source does not read.
    fn skipsPath(self: *const CrawlConnector, path: std.Uri.Component) bool {
        return looksBinary(path) and self.documentAt(componentText(path)) == null;
    }

    /// How to reach `host`: directly, through the configured Tor or I2P proxy for a name of those networks, or null
    /// when it belongs to a hidden network that has no proxy here (it must then not be contacted at all).
    fn routeFor(self: *const CrawlConnector, host: []const u8) ?hidden.Via {
        const net_of = hidden.networkOf(host) orelse return .direct;
        return switch (net_of) {
            .onion => if (self.tor) |a| (if (hidden.validOnion(host)) hidden.Via{ .tor = a } else null) else null,
            .i2p => if (self.i2p) |a| .{ .i2p = a } else null,
        };
    }

    pub fn deinit(self: *CrawlConnector) void {
        self.gpa.free(self.name);
        self.gpa.free(self.user_agent);
        self.gpa.free(self.seeds_file);
        switch (self.ca) {
            .file => |p| self.gpa.free(p),
            else => {},
        }
        if (self.language) |l| self.gpa.free(l);
        if (self.validators_file) |l| self.gpa.free(l);
        if (self.report_file) |l| self.gpa.free(l);
        if (self.render_command) |l| self.gpa.free(l);
        if (self.render_args) |l| self.gpa.free(l);
        if (self.render_hosts) |l| self.gpa.free(l);
        if (self.seeds_sections) |l| self.gpa.free(l);
        if (self.seeds_skip) |l| self.gpa.free(l);
        self.checkpoint_buf.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn connector(self: *CrawlConnector) api.Connector {
        return .{ .ptr = self, .vtable = &.{ .info = info, .run = run, .committed = committed } };
    }

    fn info(_: *anyopaque) api.Info {
        return .{ .kind = kind, .requires_network = true, .resumable = true };
    }

    /// The pages of the run are saved: what it learned about them may now keep them from being fetched again.
    fn committed(ptr: *anyopaque) void {
        const self: *CrawlConnector = @ptrCast(@alignCast(ptr));
        const path = self.validators_file orelse return;
        const pending = std.fmt.allocPrint(self.gpa, "{s}.pending", .{path}) catch return;
        defer self.gpa.free(pending);
        Io.Dir.cwd().rename(pending, Io.Dir.cwd(), path, self.io) catch {};
    }

    fn run(ptr: *anyopaque, sink: api.Sink, control: *api.Control, resume_from: ?[]const u8) api.RunError!api.Outcome {
        const self: *CrawlConnector = @ptrCast(@alignCast(ptr));
        var run_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer run_arena.deinit();

        if (self.pdf_text and !files.pdftotextWorks(self.gpa, self.io)) {
            std.debug.print("crawl source \"{s}\": pdf_text = true needs the pdftotext program (on Ubuntu: sudo apt install poppler-utils), and it could not be run\n", .{self.name});
            return error.SourceFailed;
        }

        const seeds = self.readSeeds(run_arena.allocator()) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSource,
        };

        var start: usize = 0;
        if (resume_from) |at| {
            for (seeds, 0..) |sd, i| if (std.mem.eql(u8, sd.line, at)) {
                start = i + 1;
            };
        }
        if (start >= seeds.len) return .{};

        var locked: LockedSink = .{ .inner = sink, .io = self.io };
        var sh: Shared = .{ .first_seed = start };
        if (self.validators_file) |path| self.loadValidators(run_arena.allocator(), path, &sh.old);
        sh.finished = try run_arena.allocator().alloc(bool, seeds.len - start);
        @memset(sh.finished, false);
        sh.last_done = if (start > 0) seeds[start - 1].line else null;

        // One client and one `Run` per worker, kept for the whole crawl.
        const n_workers: usize = @max(1, @min(self.workers, seeds.len - start));
        const clients = try self.gpa.alloc(http.Client, n_workers);
        defer self.gpa.free(clients);
        const runs = try self.gpa.alloc(Run, n_workers);
        defer self.gpa.free(runs);
        var made: usize = 0;
        defer for (clients[0..made]) |*cl| cl.deinit();
        for (clients, runs) |*cl, *rn| {
            cl.* = .{ .allocator = self.gpa, .io = self.io };
            made += 1;
            cabundle.load(&cl.ca_bundle, self.gpa, self.io, self.ca) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidSource,
            };
            cl.now = Io.Clock.real.now(self.io);
            rn.* = .{ .conn = self, .arena = run_arena.allocator(), .client = cl, .sink = locked.sink(), .control = control, .sh = &sh };
        }
        const outs = try self.gpa.alloc(std.ArrayList(Task), n_workers);
        defer {
            for (outs) |*o| o.deinit(self.gpa);
            self.gpa.free(outs);
        }
        @memset(outs, .empty);

        // The seeds are taken in windows. Inside a window the crawl is breadth-first: every seed's first page, then
        // every page one link away, and so on, so a window covers many sites early instead of one site deeply.
        // The resume position moves forward a window at a time.
        var first = start;
        windows: while (first < seeds.len) {
            const end = if (self.window == 0) seeds.len else @min(first + self.window, seeds.len);
            // Level 0: the seeds themselves (a sitemap seed contributes its pages, which follow no links).
            var level: std.ArrayList(Task) = .empty;
            defer level.deinit(self.gpa);
            for (seeds[first..end], first..) |seed, index| {
                if (control.isCancelled() or sh.stop.load(.monotonic)) break :windows;
                const u = parseUrl(seed.url) orelse {
                    _ = runs[0].reject(.limit);
                    continue;
                };
                if (!seed.sitemap) {
                    const keep = (runs[0].firstVisit(seed.url) catch return error.OutOfMemory) orelse continue;
                    try level.append(self.gpa, .{ .url = keep, .depth = 0, .seed = @intCast(index), .root = true, .site = u.host });
                } else {
                    var arena = std.heap.ArenaAllocator.init(self.gpa);
                    defer arena.deinit();
                    const a = arena.allocator();
                    var pages: std.ArrayList([]const u8) = .empty;
                    var n_files: u32 = 0;
                    if (runs[0].sitemapPages(a, seed.url, u.host, 0, &n_files, &pages) catch return error.OutOfMemory) break :windows;
                    for (pages.items) |page| {
                        const keep = (runs[0].firstVisit(page) catch return error.OutOfMemory) orelse continue;
                        try level.append(self.gpa, .{ .url = keep, .depth = self.max_depth, .seed = @intCast(index), .root = true, .site = u.host });
                    }
                }
            }
            var depth: u32 = 0;
            while (level.items.len > 0) : (depth += 1) {
                if (self.max_depth == 0) control.setProgress(first, seeds.len) else control.setProgress(sh.fetched.load(.monotonic), self.max_pages);
                var ctx: LevelContext = .{ .conn = self, .items = level.items, .runs = runs, .outs = outs };
                defer ctx.deferred.deinit(self.gpa);
                var group: Io.Group = .init;
                var started: usize = 0;
                while (started + 1 < n_workers) : (started += 1) {
                    group.concurrent(self.io, levelWorker, .{ &ctx, started + 1 }) catch break;
                }
                levelWorker(&ctx, 0) catch {};
                group.await(self.io) catch {};
                const all_taken = ctx.next.load(.monotonic) >= level.items.len and !sh.stop.load(.monotonic) and !sh.exhausted.load(.monotonic);
                // The next level: what the workers found, taken a seed at a time so that consecutive pages are on
                // different sites (a site is asked by one worker at a time, so a run of one site's pages would
                // leave the others idle).
                var next = try self.nextLevel(outs, first, end);
                // A level cut short (see `tail_grace_s`) hands the pages still set aside on to the next one.
                if (ctx.cut.load(.monotonic) and ctx.deferred.items.len > 0) {
                    const joined = try self.gpa.alloc(Task, ctx.deferred.items.len + next.len);
                    @memcpy(joined[0..next.len], next);
                    @memcpy(joined[next.len..], ctx.deferred.items);
                    self.gpa.free(next);
                    next = joined;
                }
                // Stopped part-way through the window: it is not finished (unless this was its last level and every
                // page of it was fetched, in which case there is nothing left to repeat).
                if ((control.isCancelled() or sh.stop.load(.monotonic) or sh.exhausted.load(.monotonic)) and !(all_taken and next.len == 0)) {
                    self.gpa.free(next);
                    break :windows;
                }
                level.clearRetainingCapacity();
                try level.appendSlice(self.gpa, next);
                self.gpa.free(next);
            }
            // The window is done: its seeds are finished, in order.
            for (first..end) |index| self.finishSeed(&sh, seeds, index, locked.sink());
            if (sh.stop.load(.monotonic) or control.isCancelled()) break;
            first = end;
        }

        if (sh.out_of_memory.load(.monotonic)) return error.OutOfMemory;
        if (self.validators_file) |path| {
            // Held aside until the runner says the documents are stored (`committed`).
            if (std.fmt.allocPrint(self.gpa, "{s}.pending", .{path})) |pending| {
                defer self.gpa.free(pending);
                self.saveValidators(pending, &sh);
            } else |_| {}
        }
        if (self.report_file) |path| self.saveReport(path, &sh);
        sh.mutex.lockUncancelable(self.io);
        const done = sh.last_done;
        sh.mutex.unlock(self.io);
        if (control.isCancelled() or sh.stop.load(.monotonic)) return self.stopped(done);
        // Out of pages with seeds never started: not finished. The next run goes on from the last finished seed. (Seeds
        // that all fit in the last window were each started, and `max_pages` is then only the size of the crawl.)
        if (sh.exhausted.load(.monotonic) and self.window != 0 and @min(first + self.window, seeds.len) < seeds.len) return self.stopped(done);
        // Not one page could be reached: the network is the likely cause.
        // Pages answering "not changed", or not yet due, show the network is there.
        if (sh.stored.load(.monotonic) == 0 and sh.not_modified.load(.monotonic) == 0 and sh.not_due.load(.monotonic) == 0 and sh.network_failures.load(.monotonic) > 0) return error.Offline;
        return .{};
    }

    /// One page of the crawl: the address, how many links from its seed it is, which seed it belongs to (and so its
    /// site, which decides which links may be followed), and whether the administrator named it.
    const Task = struct {
        url: []const u8,
        depth: u32,
        seed: u32,
        root: bool = false,
        site: []const u8,
    };

    const LevelContext = struct {
        conn: *CrawlConnector,
        items: []const Task,
        runs: []Run,
        outs: []std.ArrayList(Task),
        next: std.atomic.Value(usize) = .init(0),
        /// Pages set aside because their site was busy; fetched when the level's queue is empty.
        deferred: std.ArrayList(Task) = .empty,
        deferred_mutex: Io.Mutex = .init,
        /// When the queue first ran empty with pages still set aside (0: not yet), and whether the level was cut short.
        tail_since: i64 = 0,
        cut: std.atomic.Value(bool) = .init(false),
    };

    /// How many different sites the last pages of `tasks` (the ones taken next) belong to, looking at up to 64 of them.
    fn distinctSites(tasks: []const Task) usize {
        var seen: [64][]const u8 = undefined;
        var n: usize = 0;
        const from = tasks.len -| 64;
        for (tasks[from..]) |t| {
            var known = false;
            for (seen[0..n]) |h| if (std.mem.eql(u8, h, t.site)) {
                known = true;
                break;
            };
            if (!known) {
                seen[n] = t.site;
                n += 1;
            }
        }
        return n;
    }

    /// A worker of one level: takes the next page of the level until there are none, fetching, storing and
    /// collecting the links of each into its own list.
    fn levelWorker(ctx: *LevelContext, w: usize) Io.Cancelable!void {
        const self = ctx.conn;
        const r = &ctx.runs[w];
        const sh = r.sh;
        while (true) {
            if (r.control.isCancelled() or sh.stop.load(.monotonic) or sh.exhausted.load(.monotonic) or ctx.cut.load(.monotonic)) return;
            var task: ?Task = null;
            const index = ctx.next.fetchAdd(1, .monotonic);
            if (index < ctx.items.len) {
                const t = ctx.items[index];
                // A site that is being asked right now would keep this worker waiting while other sites' pages wait
                // in the queue: set it aside for later (once the queue is empty everything left is simply fetched).
                if (r.hostBusy(t.url)) {
                    ctx.deferred_mutex.lockUncancelable(self.io);
                    ctx.deferred.append(self.gpa, t) catch {
                        ctx.deferred_mutex.unlock(self.io);
                        sh.out_of_memory.store(true, .monotonic);
                        sh.stop.store(true, .monotonic);
                        return;
                    };
                    ctx.deferred_mutex.unlock(self.io);
                    continue;
                }
                task = t;
            } else {
                ctx.deferred_mutex.lockUncancelable(self.io);
                defer ctx.deferred_mutex.unlock(self.io);
                if (ctx.deferred.items.len == 0) return;
                const now_s: i64 = Io.Clock.real.now(self.io).toSeconds();
                if (ctx.tail_since == 0) ctx.tail_since = now_s;
                // A tail of many different sites keeps the workers busy: only a tail of a few sites is cut.
                if (distinctSites(ctx.deferred.items) * 2 >= ctx.runs.len) ctx.tail_since = now_s;
                if (now_s - ctx.tail_since >= tail_grace_s) {
                    ctx.cut.store(true, .monotonic);
                    return;
                }
                // The oldest whose site can be asked now, so that a worker does not sleep through another's delay; with
                // none, the oldest of all. In order, since the pages near the top of a site were queued first.
                var pick: usize = 0;
                for (ctx.deferred.items[0..@min(ctx.deferred.items.len, 256)], 0..) |d, i| {
                    if (r.hostBusy(d.url)) continue;
                    pick = i;
                    break;
                }
                task = ctx.deferred.orderedRemove(pick);
            }
            const result = r.fetchOne(task.?, &ctx.outs[w]) catch {
                sh.out_of_memory.store(true, .monotonic);
                sh.stop.store(true, .monotonic);
                return;
            };
            if (result == .stopped) {
                sh.stop.store(true, .monotonic);
                return;
            }
        }
    }

    /// Merges the workers' found links into the next level, round-robin over the seeds of the window `first..end`.
    fn nextLevel(self: *CrawlConnector, outs: []std.ArrayList(Task), first: usize, end: usize) Allocator.Error![]Task {
        const n = end - first;
        const buckets = try self.gpa.alloc(std.ArrayList(Task), n);
        defer {
            for (buckets) |*b| b.deinit(self.gpa);
            self.gpa.free(buckets);
        }
        @memset(buckets, .empty);
        var total: usize = 0;
        for (outs) |*o| {
            for (o.items) |t| {
                try buckets[t.seed - first].append(self.gpa, t);
                total += 1;
            }
            o.clearRetainingCapacity();
        }
        // Within a seed the pages near the top of the site come first (they are the ones that get the page budget when it
        // runs out), the deep and parameterised ones last.
        for (buckets) |*b| std.mem.sort(Task, b.items, {}, struct {
            fn better(_: void, x: Task, y: Task) bool {
                return frontier.score(x.url) < frontier.score(y.url);
            }
        }.better);
        const merged = try self.gpa.alloc(Task, total);
        var at: usize = 0;
        var round: usize = 0;
        while (at < total) : (round += 1) {
            for (buckets) |*b| {
                if (round < b.items.len) {
                    merged[at] = b.items[round];
                    at += 1;
                }
            }
        }
        return merged;
    }

    /// Records that seed `index` is finished and moves the resume position forward over every seed that is now
    /// finished in a row from the start; every few seeds the position is reported to the pipeline.
    fn finishSeed(self: *CrawlConnector, sh: *Shared, seeds: []const Seed, index: usize, sink: api.Sink) void {
        sh.mutex.lockUncancelable(self.io);
        sh.finished[index - sh.first_seed] = true;
        var moved = false;
        while (sh.prefix < sh.finished.len and sh.finished[sh.prefix]) {
            sh.last_done = seeds[sh.first_seed + sh.prefix].line;
            sh.prefix += 1;
            moved = true;
        }
        sh.unsaved = 0;
        var report: ?[]const u8 = null;
        if (moved) {
            sh.finished_since_checkpoint += 1;
            if (sh.finished_since_checkpoint >= checkpoint_every) {
                sh.finished_since_checkpoint = 0;
                report = sh.last_done;
            }
        }
        sh.mutex.unlock(self.io);
        if (report) |line| sink.checkpoint(line) catch |e| switch (e) {
            error.Stopped => sh.stop.store(true, .monotonic),
            else => {},
        };
    }

    fn stopped(self: *CrawlConnector, done: ?[]const u8) api.Outcome {
        const d = done orelse return .{ .interrupted = true };
        self.checkpoint_buf.clearRetainingCapacity();
        self.checkpoint_buf.appendSlice(self.gpa, d) catch return .{ .interrupted = true };
        return .{ .interrupted = true, .checkpoint = self.checkpoint_buf.items };
    }

    /// The validators of the last run: `URL<TAB>ETag<TAB>Last-Modified` per line (either validator may be empty).
    /// A file that is missing or damaged is no validators: every page is simply fetched in full.
    fn loadValidators(self: *CrawlConnector, arena: Allocator, path: []const u8, into: *std.StringHashMapUnmanaged(Validator)) void {
        const data = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_validators_bytes)) catch return;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const url = f.next() orelse continue;
            const etag = f.next() orelse continue;
            const lm = f.next() orelse continue;
            // Optional schedule fields: the hash of the body (hex), the interval (seconds) and when it is due.
            const hash = std.fmt.parseInt(u64, f.next() orelse "", 16) catch 0;
            const interval = std.fmt.parseInt(u32, f.next() orelse "", 10) catch 0;
            const due = std.fmt.parseInt(i64, f.next() orelse "", 10) catch 0;
            if (url.len == 0 or (etag.len == 0 and lm.len == 0 and interval == 0) or parseUrl(url) == null) continue;
            if (into.count() >= max_validators) break;
            into.put(arena, url, .{ .etag = if (etag.len > 0) etag else null, .last_modified = if (lm.len > 0) lm else null, .hash = hash, .interval = interval, .due = due }) catch return;
        }
    }

    /// Writes the validators back: this run's, and the earlier ones for pages this run did not reach (a partial run
    /// must not forget the rest). Replaced atomically; a failure only means the next run fetches in full.
    fn saveValidators(self: *CrawlConnector, path: []const u8, sh: *Shared) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        const add = struct {
            fn one(list: *std.ArrayList(u8), gpa: Allocator, url: []const u8, v: Validator) void {
                list.print(gpa, "{s}\t{s}\t{s}\t{x}\t{d}\t{d}\n", .{ url, v.etag orelse "", v.last_modified orelse "", v.hash, v.interval, v.due }) catch {};
            }
        }.one;
        sh.mutex.lockUncancelable(self.io);
        defer sh.mutex.unlock(self.io);
        var it = sh.fresh.iterator();
        while (it.next()) |e| add(&out, self.gpa, e.key_ptr.*, e.value_ptr.*);
        var old_it = sh.old.iterator();
        while (old_it.next()) |e| if (!sh.fresh.contains(e.key_ptr.*)) add(&out, self.gpa, e.key_ptr.*, e.value_ptr.*);
        const tmp = std.fmt.allocPrint(self.gpa, "{s}.tmp", .{path}) catch return;
        defer self.gpa.free(tmp);
        const cwd = Io.Dir.cwd();
        cwd.writeFile(self.io, .{ .sub_path = tmp, .data = out.items }) catch return;
        cwd.rename(tmp, cwd, path, self.io) catch {
            cwd.deleteFile(self.io, tmp) catch {};
        };
    }

    /// Writes the report of the run: one line per site, `host`, the counts, the last error status and a verdict in words,
    /// the sites with most pages stored first. The first line is a comment with the source and the time. Replaced
    /// atomically; a failure only means there is no report.
    fn saveReport(self: *CrawlConnector, path: []const u8, sh: *Shared) void {
        const Row = struct { host: []const u8, s: HostStats };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(self.gpa);
        sh.mutex.lockUncancelable(self.io);
        defer sh.mutex.unlock(self.io);
        var it = sh.stats.iterator();
        while (it.next()) |e| rows.append(self.gpa, .{ .host = e.key_ptr.*, .s = e.value_ptr.* }) catch return;
        std.mem.sort(Row, rows.items, {}, struct {
            fn more(_: void, a: Row, b: Row) bool {
                if (a.s.stored != b.s.stored) return a.s.stored > b.s.stored;
                return std.mem.lessThan(u8, a.host, b.host);
            }
        }.more);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        out.print(self.gpa, "# crawl report of {s} at {d}\n# host\tfetched\tstored\tunchanged\trobots\thttp_error\tnetwork\ttoo_large\tcertificate\tother\trefusals\tlast_status\ttraps\tverdict\n", .{ self.name, Io.Clock.real.now(self.io).toSeconds() }) catch return;
        for (rows.items) |r| {
            const s = r.s;
            out.print(self.gpa, "{s}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{s}\n", .{ r.host, s.fetched, s.stored, s.unchanged, s.robots, s.http_error, s.network, s.too_large, s.certificate, s.other, s.refusals, s.last_status, s.traps, verdictOf(s) }) catch return;
        }
        const tmp = std.fmt.allocPrint(self.gpa, "{s}.tmp", .{path}) catch return;
        defer self.gpa.free(tmp);
        const cwd = Io.Dir.cwd();
        cwd.writeFile(self.io, .{ .sub_path = tmp, .data = out.items }) catch return;
        cwd.rename(tmp, cwd, path, self.io) catch {
            cwd.deleteFile(self.io, tmp) catch {};
        };
    }

    /// One entry per line: an absolute http(s) URL, or `sitemap URL`. Blank
    /// lines and `#` comments are skipped, lines that are not usable are
    /// ignored.
    fn readTomlSeeds(self: *CrawlConnector, arena: Allocator, data: []const u8) ![]const Seed {
        return tomlSeeds(arena, data, self.seeds_sections, self.seeds_skip);
    }

    fn readSeeds(self: *CrawlConnector, arena: Allocator) ![]const Seed {
        const data = try Io.Dir.cwd().readFileAlloc(self.io, self.seeds_file, arena, .limited(max_seeds_file_bytes));
        if (std.mem.endsWith(u8, self.seeds_file, ".toml")) return self.readTomlSeeds(arena, data);
        var out: std.ArrayList(Seed) = .empty;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.mem.indexOfScalar(u8, line, '#')) |h| line = std.mem.trim(u8, line[0..h], " \t");
            var url = line;
            var sitemap = false;
            if (line.len > 8 and std.ascii.eqlIgnoreCase(line[0..7], "sitemap") and (line[7] == ' ' or line[7] == '\t')) {
                sitemap = true;
                url = std.mem.trim(u8, line[8..], " \t");
            }
            if (parseUrl(url) == null) continue;
            if (out.items.len >= max_seeds) break;
            try out.append(arena, .{ .line = line, .url = url, .sitemap = sitemap });
        }
        return out.items;
    }
};

/// Whether `name` is in a comma-separated list of section names (case-insensitive).
fn inNameList(list: ?[]const u8, name: []const u8) bool {
    const l = list orelse return false;
    var it = std.mem.tokenizeAny(u8, l, ", \t");
    while (it.next()) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return false;
}

/// Seeds from a TOML file: sections (`[computers]` with `[[computers.site]]` entries) or plain `[[site]]` entries, each
/// with a `url` (and `sitemap = true` for a sitemap). `seeds_sections` and `seeds_skip` choose sections.
fn tomlSeeds(arena: Allocator, data: []const u8, sections: ?[]const u8, skip: ?[]const u8) ![]const Seed {
    var tdiag: toml.Diagnostic = .{};
    const tdoc = toml.Document.parse(arena, data, .{}, &tdiag) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidToml;
    var out: std.ArrayList(Seed) = .empty;
    const SiteReader = struct {
        fn sites(a: Allocator, v: toml.Value, list: *std.ArrayList(Seed)) !void {
            const arr = switch (v) {
                .array => |x| x,
                else => return,
            };
            for (arr.items.items) |item| {
                const t = switch (item) {
                    .table => |x| x,
                    else => continue,
                };
                const url = t.getString("url") orelse continue;
                if (parseUrl(url) == null) continue;
                if (list.items.len >= max_seeds) return;
                const sm = if (t.get("sitemap")) |s| (switch (s) {
                    .boolean => |b| b,
                    else => false,
                }) else false;
                try list.append(a, .{ .line = try a.dupe(u8, url), .url = try a.dupe(u8, url), .sitemap = sm });
            }
        }
    };
    if (tdoc.root.get("site")) |v| try SiteReader.sites(arena, v, &out);
    for (tdoc.root.entries.keys(), tdoc.root.entries.values()) |name, value| {
        if (std.mem.eql(u8, name, "site")) continue;
        const section = switch (value) {
            .table => |x| x,
            else => continue,
        };
        if (sections != null and !inNameList(sections, name)) continue;
        if (inNameList(skip, name)) continue;
        if (section.get("site")) |v| try SiteReader.sites(arena, v, &out);
    }
    return out.items;
}

const Seed = struct {
    /// The whole line, which is also the resume position.
    line: []const u8,
    url: []const u8,
    sitemap: bool,
};

// ------------------------------------------------------------------ URLs

const Url = struct {
    uri: std.Uri,
    https: bool,
    /// Lower-case host without port or brackets handling beyond the raw text.
    host: []const u8,
};

/// `text` as an http(s) URL with a host and no credentials, or null. The
/// host points into `text`; it is lowercased by `hostKey` where compared.
fn parseUrl(text: []const u8) ?Url {
    if (text.len > 4096) return null;
    // A line break in a link would be written into the request as more headers, or a second request.
    for (text) |ch| if (std.ascii.isControl(ch)) return null;
    const uri = std.Uri.parse(text) catch return null;
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    if (uri.user != null or uri.password != null) return null;
    const host_c = uri.host orelse return null;
    const host = switch (host_c) {
        .raw, .percent_encoded => |h| h,
    };
    if (host.len == 0) return null;
    return .{ .uri = uri, .https = https, .host = host };
}

/// The host with a leading "www." removed, lowercased into `buf`; used to
/// decide whether a redirect stays on the same site.
fn siteKey(buf: []u8, host: []const u8) []const u8 {
    var h = host;
    if (h.len > 4 and std.ascii.eqlIgnoreCase(h[0..4], "www.")) h = h[4..];
    const n = @min(h.len, buf.len);
    return std.ascii.lowerString(buf[0..n], h[0..n]);
}

fn sameSite(a: []const u8, b: []const u8) bool {
    var ba: [256]u8 = undefined;
    var bb: [256]u8 = undefined;
    if (a.len > ba.len or b.len > bb.len) return false;
    return std.mem.eql(u8, siteKey(&ba, a), siteKey(&bb, b));
}

fn componentText(c: std.Uri.Component) []const u8 {
    return switch (c) {
        .raw, .percent_encoded => |s| s,
    };
}

/// The request target for robots matching: path plus query.
fn targetOf(arena: Allocator, u: Url) Allocator.Error![]const u8 {
    const path = if (u.uri.path.isEmpty()) "/" else componentText(u.uri.path);
    if (u.uri.query) |q| return std.fmt.allocPrint(arena, "{s}?{s}", .{ path, componentText(q) });
    return path;
}

/// "scheme://host[:port]" in lower case, the unit robots.txt applies to.
fn originOf(arena: Allocator, u: Url) Allocator.Error![]const u8 {
    const scheme: []const u8 = if (u.https) "https" else "http";
    const lower = try std.ascii.allocLowerString(arena, u.host);
    if (u.uri.port) |p| return std.fmt.allocPrint(arena, "{s}://{s}:{d}", .{ scheme, lower, p });
    return std.fmt.allocPrint(arena, "{s}://{s}", .{ scheme, lower });
}

/// True for hosts that name this machine or a private network: "localhost",
/// names with no dot or ending in a local-only suffix, IPv4 literals in
/// loopback, private, link-local, carrier-grade NAT, multicast or reserved
/// ranges, any IPv6 literal, and numbers that merely look like addresses
/// (decimal, hex or short forms some resolvers accept). A name that *resolves*
/// to a private address cannot be told from here.
/// True if `a` is an address that must not be reached from a crawl of the public web: unspecified, loopback,
/// private, link-local, shared (carrier-grade NAT), documentation, benchmarking, multicast or reserved; and the
/// IPv6 forms of those, including IPv4 addresses mapped into IPv6.
pub fn addressIsPrivate(a: std.Io.net.IpAddress) bool {
    switch (a) {
        .ip4 => |x| return ip4IsPrivate(x.bytes),
        .ip6 => |x| {
            const b = x.bytes;
            // ::ffff:a.b.c.d is the IPv4 address a.b.c.d.
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) return ip4IsPrivate(b[12..16].*);
            if (std.mem.allEqual(u8, b[0..15], 0) and (b[15] == 0 or b[15] == 1)) return true; // :: and ::1
            if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true; // fe80::/10 link-local
            if ((b[0] & 0xfe) == 0xfc) return true; // fc00::/7 unique local
            if (b[0] == 0xff) return true; // multicast
            if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0d and b[3] == 0xb8) return true; // documentation
            if (b[0] == 0x01 and b[1] == 0 and std.mem.allEqual(u8, b[2..8], 0)) return true; // discard-only 100::/64
            return false;
        },
    }
}

fn ip4IsPrivate(b: [4]u8) bool {
    return b[0] == 0 or b[0] == 10 or b[0] == 127 or b[0] >= 224 or
        (b[0] == 100 and b[1] >= 64 and b[1] <= 127) or
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and b[1] >= 16 and b[1] <= 31) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 192 and b[1] == 0 and b[2] == 0) or
        (b[0] == 192 and b[1] == 0 and b[2] == 2) or
        (b[0] == 198 and (b[1] == 18 or b[1] == 19)) or
        (b[0] == 198 and b[1] == 51 and b[2] == 100) or
        (b[0] == 203 and b[1] == 0 and b[2] == 113);
}

/// Resolves `host` and says whether any address it has is private (see `addressIsPrivate`). A name that does not
/// resolve is not private: the request will fail on its own. Names that look like addresses are judged by `isPrivateHost`.
pub fn resolvesToPrivate(io: Io, host: []const u8) bool {
    if (isPrivateHost(host)) return true;
    const hn = std.Io.net.HostName.init(host) catch return true;
    var buf: [32]std.Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buf);
    var name_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    var fut = io.async(std.Io.net.HostName.lookup, .{ hn, io, &queue, .{ .port = 443, .canonical_name_buffer = &name_buf } });
    defer fut.cancel(io) catch {};
    var private = false;
    while (true) {
        const r = queue.getOne(io) catch break; // closed: the lookup is finished (or failed)
        switch (r) {
            .address => |ad| if (addressIsPrivate(ad)) {
                private = true;
            },
            .canonical_name => {},
        }
    }
    return private;
}

fn isPrivateHost(host_in: []const u8) bool {
    var buf: [256]u8 = undefined;
    if (host_in.len == 0 or host_in.len > buf.len) return true;
    const host = std.ascii.lowerString(&buf, host_in);
    if (host[0] == '[' or std.mem.indexOfScalar(u8, host, ':') != null) return true; // IPv6 literal
    const trimmed = std.mem.trimEnd(u8, host, ".");
    if (trimmed.len == 0) return true;
    const suffixes = [_][]const u8{ ".localhost", ".local", ".internal", ".lan", ".home", ".home.arpa", ".corp", ".intranet", ".localdomain" };
    if (std.mem.eql(u8, trimmed, "localhost")) return true;
    for (suffixes) |x| if (std.mem.endsWith(u8, trimmed, x)) return true;
    if (std.mem.indexOfScalar(u8, trimmed, '.') == null) return true; // a bare name resolves through the local network
    // Anything made only of digits, dots and hex marks is an address in disguise.
    var numeric = true;
    for (trimmed) |c| if (!(std.ascii.isHex(c) or c == '.' or c == 'x')) {
        numeric = false;
    };
    if (!numeric) return false;
    const quad = std.Io.net.Ip4Address.parse(trimmed, 0) catch return true; // odd forms: refuse
    const b = quad.bytes;
    return ip4IsPrivate(b);
}

/// The URL without its fragment, as the page's identity.
fn withoutFragment(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const h = std.mem.indexOfScalar(u8, text, '#') orelse return text;
    return arena.dupe(u8, text[0..h]);
}

/// Resolves a redirect `location` against `base` (the URL just requested).
fn resolveRedirect(arena: Allocator, base: []const u8, location: []const u8) Allocator.Error!?[]const u8 {
    const loc = std.mem.trim(u8, location, " \t\r\n");
    if (loc.len == 0 or loc.len > 4096) return null;
    if (std.ascii.startsWithIgnoreCase(loc, "http://") or std.ascii.startsWithIgnoreCase(loc, "https://")) return try withoutFragment(arena, loc);
    const b = parseUrl(base) orelse return null;
    const scheme: []const u8 = if (b.https) "https" else "http";
    const origin = try originOf(arena, b);
    if (std.mem.startsWith(u8, loc, "//")) return try withoutFragment(arena, try std.fmt.allocPrint(arena, "{s}:{s}", .{ scheme, loc }));
    if (loc[0] == '/') return try withoutFragment(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ origin, loc }));
    // Any other scheme ("javascript:", "mailto:", ...) or a bare fragment.
    const colon = std.mem.indexOfScalar(u8, loc, ':');
    const slash = std.mem.indexOfScalar(u8, loc, '/');
    if (loc[0] == '#' or (colon != null and (slash == null or colon.? < slash.?))) return null;
    // Relative to the directory of the current path.
    const path = componentText(b.uri.path);
    const dir = if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| path[0 .. k + 1] else "/";
    return try withoutFragment(arena, try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ origin, dir, loc }));
}

// ---------------------------------------------------------------- the run

const Host = struct {
    rules: robots.Rules,
    /// When the last request to this origin finished (monotonic).
    last: ?Io.Timestamp = null,
    /// Held while this origin is being asked, so only one worker talks to it at a time (and, from creation
    /// until its `robots.txt` is read, so nobody uses rules that are not there yet).
    lock: Io.Mutex = .init,
    /// True while a worker holds `lock` for a request, so others can look for other work instead of waiting.
    busy: std.atomic.Value(bool) = .init(false),
    /// Monotonic milliseconds before which this origin is not asked again (its delay); 0: at once.
    ready_ms: std.atomic.Value(i64) = .init(0),
    /// Whether the name resolves to a private, loopback or link-local address; asked once, under `lock`.
    resolves_private: ?bool = null,
    /// Politeness learned from the site's own answers (docs/decisions/0057): extra spacing on top of `delay_ms`, doubled
    /// at every refusal (429 or 503) and halved after a run of good answers; no request before `not_before_ns`
    /// (monotonic) after a refusal asked for a wait; and a site that asks to be left alone for longer than we will wait is
    /// given up for the rest of the run.
    extra_delay_ms: u32 = 0,
    not_before_ns: i96 = 0,
    ok_streak: u32 = 0,
    /// Refusals in a row, with no other answer between: a site that does nothing else is given up for the run (the
    /// spacing doubles to a minute and the site is asked by one worker at a time, so a long queue of its pages would
    /// hold every worker for hours).
    refusal_run: u32 = 0,
    /// Requests made to this site in this run, against `max_pages_per_host`.
    requests: u32 = 0,
    gave_up: bool = false,
    /// The sitemaps named by robots.txt have been taken (once per site and run).
    sitemaps_done: std.atomic.Value(bool) = .init(false),
    /// The site's feed has been taken (once per site and run).
    feeds_done: std.atomic.Value(bool) = .init(false),
    /// The wiki's article list has been taken (once per site and run).
    mediawiki_done: std.atomic.Value(bool) = .init(false),
};

/// The most pages taken from the sitemaps of one site's robots.txt.
const robots_sitemap_cap = 5000;

/// How many times a page refused with 429 or 503 is asked for (the first request included).
const max_refusal_attempts = 3;
/// A site that refuses this many times in a row, with no other answer between, is given up for the rest of the run.
const max_refusal_run = 6;
/// The longest `Retry-After` that is waited for; a site that asks for more is left alone for the rest of the run.
const max_retry_after_s = 120;
/// The most extra spacing a refusing site can make us add to every request.
const max_extra_delay_ms = 60_000;

/// The seconds of a `Retry-After` header; null for a date or anything else (the backoff then decides).
pub fn parseRetryAfter(value: ?[]const u8) ?u64 {
    const v = std.mem.trim(u8, value orelse return null, " \t");
    return std.fmt.parseInt(u64, v, 10) catch null;
}

/// What the report counts for each site (docs/decisions/0057).
const HostStats = struct {
    fetched: u32 = 0,
    stored: u32 = 0,
    unchanged: u32 = 0,
    robots: u32 = 0,
    http_error: u32 = 0,
    network: u32 = 0,
    too_large: u32 = 0,
    certificate: u32 = 0,
    other: u32 = 0,
    refusals: u32 = 0,
    /// Addresses found on the site's pages that were not followed because they lead nowhere new (see `frontier.isTrap`).
    traps: u32 = 0,
    /// The last answer that was an error (400 and above), 0 for none.
    last_status: u16 = 0,
    gave_up: bool = false,
};

const StatKind = enum { fetched, stored, unchanged, robots, http_error, network, too_large, certificate, other, refusals, traps };

/// Why a site gave what it gave, in words, from its counts.
pub fn verdictOf(s: HostStats) []const u8 {
    if (s.gave_up) return "asks to be left alone (Retry-After); given up this run";
    if (s.stored == 0 and s.fetched == 0) {
        if (s.robots > 0 and s.http_error == 0 and s.network == 0) return "robots.txt disallows it";
        if (s.http_error > 0 and (s.last_status == 403 or s.last_status == 401)) return "blocked by the site (403): often a bot check, not bypassed";
        if (s.http_error > 0 and s.last_status == 429) return "rate limited (429)";
        if (s.network > 0 or s.certificate > 0) return "unreachable or certificate error";
        if (s.http_error > 0) return "errors from the site";
        return "nothing reached";
    }
    if (s.refusals > 0) return "rate limited (429/503): slowed down";
    if (s.stored == 0) return "pages fetched but none stored (no text or not a page)";
    return "ok";
}

/// What the workers of one run share. `mutex` guards the host table, the visited set and the position
/// bookkeeping; the counters are atomic.
/// What a server said about a page that lets us ask "has it changed?" next time.
const Validator = struct {
    etag: ?[]const u8,
    last_modified: ?[]const u8,
    /// Wyhash of the body the last time it was fetched (0: unknown), the page's own recrawl interval in seconds
    /// (0: not scheduled) and when it is next due (Unix seconds).
    hash: u64 = 0,
    interval: u32 = 0,
    due: i64 = 0,
};

/// The next interval of a page: the first time it is seen it is `start`; after that a fifth longer when it did not change
/// and a fifth shorter when it did, always within `lo` and `hi`.
pub fn nextInterval(previous: u32, changed: bool, first: bool, lo: u32, hi: u32) u32 {
    const start: u64 = 24 * 3600;
    var n: u64 = if (first or previous == 0) start else if (changed) previous * 4 / 5 else previous * 6 / 5;
    n = std.math.clamp(n, lo, hi);
    return @intCast(n);
}
/// Whether a rendered page is a bot check or an access block rather than the page: such pages are skipped, never solved.
pub fn looksLikeChallenge(html: []const u8) bool {
    if (html.len > 300_000) return false; // a real page is rarely this small and also a challenge
    const markers = [_][]const u8{ "Just a moment...", "cf-chl-", "challenge-platform", "Attention Required! | Cloudflare", "Checking your browser before accessing", "Enable JavaScript and cookies to continue", "ddos-guard", "Verify you are human" };
    for (markers) |m| if (std.ascii.findIgnoreCase(html, m) != null) return true;
    return false;
}

/// The page's text with its description (unless the text already says it) and its tags added, so that their words can be searched.
fn textWithTags(a: Allocator, text: []const u8, description: ?[]const u8, tags: []const []const u8) Allocator.Error![]const u8 {
    if (description == null and tags.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text);
    if (description) |d| if (std.ascii.findIgnoreCase(text, d[0..@min(d.len, 80)]) == null) try out.print(a, "\n\nDescription: {s}", .{d});
    if (tags.len > 0) {
        try out.appendSlice(a, "\n\nTags: ");
        for (tags, 0..) |t, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, t);
        }
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

/// "Tags: a, b, c" and a line end, or nothing when there are none (a picture's tags, from its `data-tags`).
fn tagsLine(a: Allocator, tags: []const []const u8) Allocator.Error![]const u8 {
    if (tags.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "Tags: ");
    for (tags, 0..) |t, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, t);
    }
    try out.append(a, '\n');
    return out.items;
}

/// The page's tags, then what it says about itself (`type`, `site`, `duration`, `resolution`), as extras of the document.
fn pageExtras(a: Allocator, tags: []const []const u8, facts: []const htmltext.Fact) Allocator.Error![]const doc.Extra {
    if (facts.len == 0) return tagExtras(a, tags, null);
    const base = try tagExtras(a, tags, null);
    const out = try a.alloc(doc.Extra, base.len + facts.len);
    @memcpy(out[0..base.len], base);
    for (facts, out[base.len..]) |f, *dst| dst.* = .{ .key = f.key, .value = f.value };
    return out;
}

/// Each tag as a `tag` of the document (the `tag:` search finds them), after `first` when given.
fn tagExtras(a: Allocator, tags: []const []const u8, first: ?[]const u8) Allocator.Error![]const doc.Extra {
    const n = tags.len + @as(usize, if (first != null) 1 else 0);
    if (n == 0) return &.{};
    const out = try a.alloc(doc.Extra, n);
    var k: usize = 0;
    if (first) |f| {
        out[0] = .{ .key = "tag", .value = f };
        k = 1;
    }
    for (tags) |t| {
        out[k] = .{ .key = "tag", .value = t };
        k += 1;
    }
    return out;
}

const max_validators = 2_000_000;
const max_images_seen = 2_000_000;
const max_validators_bytes = 512 * 1024 * 1024;

const Shared = struct {
    mutex: Io.Mutex = .init,
    /// The validators of the last run (read only while crawling) and the ones learned in this run (under `mutex`).
    old: std.StringHashMapUnmanaged(Validator) = .empty,
    fresh: std.StringHashMapUnmanaged(Validator) = .empty,
    /// Pages the server said had not changed (answered 304).
    not_modified: std.atomic.Value(u64) = .init(0),
    /// Pictures already recorded this run (by address), so one on many pages is recorded once (under `mutex`).
    images_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Pages left alone because their own interval had not passed (`recrawl_adaptive`).
    not_due: std.atomic.Value(u64) = .init(0),
    hosts: std.StringHashMapUnmanaged(*Host) = .empty,
    /// What happened to the pages of each site (by lower-case host name), for the report. Under `mutex`.
    stats: std.StringHashMapUnmanaged(HostStats) = .empty,
    /// Every URL fetched or queued this run, so none is requested twice.
    visited: std.StringHashMapUnmanaged(void) = .empty,
    /// Page requests made (robots.txt excluded), against `max_pages`.
    fetched: std.atomic.Value(u64) = .init(0),
    exhausted: std.atomic.Value(bool) = .init(false),
    stored: std.atomic.Value(u64) = .init(0),
    network_failures: std.atomic.Value(u64) = .init(0),
    /// Set when a worker has to stop the whole run (cancelled, the pipeline refused, out of memory).
    stop: std.atomic.Value(bool) = .init(false),
    out_of_memory: std.atomic.Value(bool) = .init(false),
    /// The next seed to hand out.
    next_seed: std.atomic.Value(usize) = .init(0),
    /// Seeds from `first_seed` on: which are finished, how many in a row from the start, and the line of the
    /// last of those (the position to resume from: everything before it is done). Under `mutex`.
    first_seed: usize = 0,
    finished: []bool = &.{},
    prefix: usize = 0,
    last_done: ?[]const u8 = null,
    finished_since_checkpoint: u32 = 0,
    /// Pages stored since the work was last committed. Under `mutex`.
    unsaved: u32 = 0,
    /// Pages given to the rendering program so far, against `render_max_pages`.
    rendered: std.atomic.Value(u32) = .init(0),
};

/// Serialises the pipeline's sink, which one thread at a time may use.
const LockedSink = struct {
    inner: api.Sink,
    io: Io,
    mutex: Io.Mutex = .init,

    fn sink(self: *LockedSink) api.Sink {
        return .{ .ptr = self, .vtable = &.{ .submit = submit, .checkpoint = checkpoint } };
    }

    fn submit(ptr: *anyopaque, d: doc.Document) api.Sink.Error!void {
        const self: *LockedSink = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inner.submit(d);
    }

    fn checkpoint(ptr: *anyopaque, position: []const u8) api.Sink.Error!void {
        const self: *LockedSink = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inner.checkpoint(position);
    }
};

const Run = struct {
    conn: *CrawlConnector,
    /// Lives for the whole run: host table and parsed robots rules.
    arena: Allocator,
    /// This worker's own HTTP client.
    client: *http.Client,
    /// The locked sink (shared by all workers).
    sink: api.Sink,
    control: *api.Control,
    sh: *Shared,
    /// The address being fetched, named in the examples of what was skipped (a copy, because the address
    /// itself lives in a short-lived arena).
    current_buf: [api.Control.max_sample_bytes]u8 = undefined,
    current_len: usize = 0,

    fn setCurrent(self: *Run, url: []const u8) void {
        const n = @min(url.len, self.current_buf.len);
        @memcpy(self.current_buf[0..n], url[0..n]);
        self.current_len = n;
    }

    const Result = enum { stored, skipped, stopped };

    fn reject(self: *Run, why: api.Reason) Result {
        self.control.rejectAt(why, self.current_buf[0..self.current_len]);
        return .skipped;
    }

    /// Sleeps until `host` may be contacted again, in short steps so a
    /// cancellation is noticed. Returns false if cancelled.
    fn nowMs(io: Io) i64 {
        return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
    }

    /// The time left between two requests to `host`.
    fn gapNs(self: *Run, host: *const Host) i64 {
        const delay_s: u64 = if (host.rules.crawl_delay_s) |s| @min(s, max_crawl_delay_s) else 0;
        return (@as(i64, @max(self.conn.delay_ms, @as(u32, @intCast(delay_s * 1000)))) + host.extra_delay_ms) * std.time.ns_per_ms;
    }

    fn waitTurn(self: *Run, host: *Host) bool {
        const io = self.conn.io;
        const gap_ns: i96 = self.gapNs(host);
        const last = host.last orelse (if (host.not_before_ns == 0) return !self.control.isCancelled() else null);
        while (true) {
            if (self.control.isCancelled()) return false;
            const now = Io.Timestamp.now(io, .awake);
            var left_ns: i96 = 0;
            if (last) |l| left_ns = gap_ns - l.durationTo(now).nanoseconds;
            if (host.not_before_ns > now.nanoseconds) left_ns = @max(left_ns, host.not_before_ns - now.nanoseconds);
            if (left_ns <= 0) return true;
            const left_ms: i64 = @intCast(@divTrunc(left_ns, std.time.ns_per_ms) + 1);
            io.sleep(.fromMilliseconds(@min(left_ms, 200)), .awake) catch return false;
        }
    }

    fn timeout(self: *Run) Io.Duration {
        return .fromSeconds(self.conn.timeout_s);
    }

    /// True if the origin of `url` is known and a worker is asking it right now, or its delay has not passed.
    fn hostBusy(self: *Run, url: []const u8) bool {
        const u = parseUrl(url) orelse return false;
        var buf: [300]u8 = undefined;
        const scheme: []const u8 = if (u.https) "https" else "http";
        const origin = (if (u.uri.port) |pt|
            std.fmt.bufPrint(&buf, "{s}://{s}:{d}", .{ scheme, u.host, pt })
        else
            std.fmt.bufPrint(&buf, "{s}://{s}", .{ scheme, u.host })) catch return false;
        for (origin) |*ch| ch.* = std.ascii.toLower(ch.*);
        const io = self.conn.io;
        self.sh.mutex.lockUncancelable(io);
        defer self.sh.mutex.unlock(io);
        const h = self.sh.hosts.get(origin) orelse return false;
        return h.busy.load(.monotonic) or h.ready_ms.load(.monotonic) > nowMs(io);
    }

    /// The (cached) robots rules for the origin of `u`.
    /// `listed` is true for a page the administrator named (a seed or a sitemap
    /// entry): such a site is always allowed; `max_hosts` bounds only sites
    /// reached by following links and redirects.
    fn hostFor(self: *Run, u: Url, listed: bool, foreign: bool) error{ OutOfMemory, Canceled, TooManyHosts, PrivateAddress }!*Host {
        const io = self.conn.io;
        const origin = try originOf(self.arena, u);
        self.sh.mutex.lockUncancelable(io);
        if (self.sh.hosts.get(origin)) |h| {
            self.sh.mutex.unlock(io);
            return h; // its rules are ready once its lock can be taken (see `Host.lock`)
        }
        // Before anything is sent there, robots.txt included: a site nobody listed must not be in the private network.
        if (foreign) {
            self.sh.mutex.unlock(io);
            if (resolvesToPrivate(io, u.host)) return error.PrivateAddress;
            self.sh.mutex.lockUncancelable(io);
            if (self.sh.hosts.get(origin)) |h| {
                self.sh.mutex.unlock(io);
                return h;
            }
        }
        if (!listed and self.sh.hosts.count() >= self.conn.max_hosts) {
            self.sh.mutex.unlock(io);
            return error.TooManyHosts;
        }
        const host = self.arena.create(Host) catch {
            self.sh.mutex.unlock(io);
            return error.OutOfMemory;
        };
        host.* = .{ .rules = .disallow_all };
        host.lock.lockUncancelable(io); // taken before anyone can find the host
        self.sh.hosts.put(self.arena, origin, host) catch {
            host.lock.unlock(io);
            self.sh.mutex.unlock(io);
            return error.OutOfMemory;
        };
        self.sh.mutex.unlock(io);
        defer host.lock.unlock(io);
        host.rules = try self.fetchRobots(origin, host);
        return host;
    }

    fn fetchRobots(self: *Run, origin: []const u8, host: *Host) error{ OutOfMemory, Canceled }!robots.Rules {
        var tmp = std.heap.ArenaAllocator.init(self.conn.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        var url: []const u8 = try std.fmt.allocPrint(a, "{s}/robots.txt", .{origin});
        var hops: u32 = 0;
        while (true) {
            if (!self.waitTurn(host)) return error.Canceled;
            const via = self.conn.routeFor((parseUrl(url) orelse return .disallow_all).host) orelse return .disallow_all;
            const resp = fetch.get(self.client, a, .{
                .url = url,
                .user_agent = self.conn.user_agent,
                .accept = accept_robots,
                .max_body_bytes = robots.max_bytes,
                .via = via,
            }, self.timeout());
            host.last = Io.Timestamp.now(self.conn.io, .awake);
            const got = resp catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.Network, error.Timeout => {
                    _ = self.sh.network_failures.fetchAdd(1, .monotonic);
                    return .disallow_all;
                },
                // Unusable or oversized: do not guess, stay away for this run.
                else => return .disallow_all,
            };
            if (got.status >= 300 and got.status < 400) {
                hops += 1;
                const loc = got.location orelse return .disallow_all;
                const next = (try resolveRedirect(a, url, loc)) orelse return .disallow_all;
                const here = parseUrl(url) orelse return .disallow_all;
                const there = parseUrl(next) orelse return .disallow_all;
                if (hops > max_redirects or !sameSite(here.host, there.host)) return .disallow_all;
                url = next;
                continue;
            }
            if (got.status >= 200 and got.status < 300) {
                return robots.parse(self.arena, got.body, robots.productToken(self.conn.user_agent));
            }
            if (got.status >= 400 and got.status < 500) return .allow_all;
            return .disallow_all;
        }
    }

    const Fetched = union(enum) {
        /// `url` is where the answer came from, after redirects.
        page: struct { url: []const u8, resp: fetch.Response },
        /// The server answered 304 to a conditional request: the stored copy is still current.
        unchanged,
        skipped,
        stopped,
    };

    /// One polite GET of `start`: robots.txt, the host's turn, the request and
    /// same-site redirects. Everything is allocated in `a`.
    fn get(self: *Run, a: Allocator, start: []const u8, site_host: []const u8, accept: []const u8, max_bytes: usize, listed: bool, cond: ?Validator) error{OutOfMemory}!Fetched {
        var url = try withoutFragment(a, start);
        var hops: u32 = 0;
        var refusals_seen: u32 = 0;
        // This page's share of `max_pages`, taken now so that workers cannot pass the limit together, and given back if
        // nothing is asked of any site (a full site, a ban, robots.txt).
        _ = self.sh.fetched.fetchAdd(1, .monotonic);
        var requested = false;
        defer if (!requested) {
            _ = self.sh.fetched.fetchSub(1, .monotonic);
        };
        self.setCurrent(url);
        while (true) {
            const u = parseUrl(url) orelse return self.skip(.limit);
            // A banned site is not contacted at all (not even for its robots.txt), seed or link.
            if (domainlist.global) |l| if (l.blocked.matches(u.host)) return self.skip(.banned);
            const foreign = !self.conn.allow_private and !sameSite(u.host, site_host) and
                if (self.conn.routeFor(u.host)) |route| route == .direct else false;
            const host = self.hostFor(u, listed and hops == 0, foreign) catch |e| switch (e) {
                error.PrivateAddress => return self.skip(.limit),
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return .stopped,
                error.TooManyHosts => return self.skip(.limit),
            };
            // One worker at a time asks a host: the lock is held through the wait for its turn and the request.
            host.lock.lockUncancelable(self.conn.io);
            host.busy.store(true, .monotonic);
            defer {
                host.busy.store(false, .monotonic);
                host.lock.unlock(self.conn.io);
            }
            if (host.gave_up) return self.skip(.http_status);
            if (self.conn.max_pages_per_host != 0 and host.requests >= self.conn.max_pages_per_host) return self.skip(.limit);
            // A name of a hidden network goes to the proxy by name, over http only, and is never resolved here; with no
            // proxy for it, it is not contacted at all.
            const via = self.conn.routeFor(u.host) orelse return self.skip(.limit);
            if (via != .direct and u.https) return self.skip(.limit);
            // A site the administrator did not list must not lead into the private network, whatever its name says:
            // every address the name resolves to is checked (once per host).
            if (via == .direct and !self.conn.allow_private and !sameSite(u.host, site_host)) {
                if (host.resolves_private == null) host.resolves_private = resolvesToPrivate(self.conn.io, u.host);
                if (host.resolves_private.?) return self.skip(.limit);
            }
            if (!self.conn.ignore_robots and !host.rules.allowed(try targetOf(a, u))) return self.skip(.robots);
            if (!self.waitTurn(host)) return .stopped;
            host.requests += 1;
            // The progress follows every page, not only the start of each breadth-first level (it lagged by a whole level).
            if (!requested and self.conn.max_depth != 0) self.control.setProgress(self.sh.fetched.load(.monotonic), self.conn.max_pages);
            requested = true;

            const resp = if (self.renders(u, via)) self.renderPage(a, url) else fetch.get(self.client, a, .{
                .url = url,
                .user_agent = self.conn.user_agent,
                .accept = accept,
                .max_body_bytes = max_bytes,
                .via = via,
                // Only the first request of the chain: after a redirect the validators are for another address.
                .if_none_match = if (hops == 0) (if (cond) |c| c.etag else null) else null,
                .if_modified_since = if (hops == 0) (if (cond) |c| c.last_modified else null) else null,
            }, self.timeout());
            host.last = Io.Timestamp.now(self.conn.io, .awake);
            host.ready_ms.store(nowMs(self.conn.io) + @divTrunc(self.gapNs(host), std.time.ns_per_ms), .monotonic);
            const got = resp catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return .stopped,
                error.Network, error.Timeout => {
                    _ = self.sh.network_failures.fetchAdd(1, .monotonic);
                    return self.skip(.network);
                },
                // A certificate that does not verify is a refusal, not an outage.
                error.Tls => return self.skip(.certificate),
                error.TooLarge => return self.skip(.too_large),
                else => return self.skip(.http_status),
            };

            // A site that refuses (429, 503) is slowed down for, asked again a few times, and given up if it asks to be left alone.
            if (got.status == 429 or got.status == 503) {
                refusals_seen += 1;
                self.noteRefusal(host, got.retry_after);
                self.bump(url, .refusals);
                self.noteStatus(url, got.status);
                if (host.gave_up) {
                    self.markGaveUp(url);
                    return self.skip(.http_status);
                }
                if (refusals_seen >= max_refusal_attempts) return self.skip(.http_status);
                continue;
            }
            host.refusal_run = 0;
            if (got.status >= 400) self.noteStatus(url, got.status) else if (got.status >= 200) self.noteOk(host);
            if (got.status == 304 and cond != null and hops == 0) {
                self.bump(url, .unchanged);
                return .unchanged;
            }
            if (got.status >= 300 and got.status < 400) {
                hops += 1;
                const loc = got.location orelse return self.skip(.redirect);
                const next = (try resolveRedirect(a, url, loc)) orelse return self.skip(.redirect);
                const there = parseUrl(next) orelse return self.skip(.redirect);
                if (hops > max_redirects or !self.mayVisit(site_host, there.host)) return self.skip(.redirect);
                url = next;
                continue;
            }
            if (got.status < 200 or got.status >= 300) return self.skip(.http_status);
            self.bump(url, .fetched);
            return .{ .page = .{ .url = url, .resp = got } };
        }
    }

    /// Whether a link or redirect to `host` may be followed from a crawl that
    /// started on `site`: the same site always; another site only if
    /// `follow_external` is on, and then never a private or local address
    /// unless `allow_private_addresses` says so.
    fn mayVisit(self: *Run, site: []const u8, host: []const u8) bool {
        if (sameSite(host, site)) return true;
        // The hidden networks are entered only on request, and never left again from inside: a crawl that began on an
        // onion or I2P site does not wander onto the open internet.
        if (hidden.networkOf(host) != null) return self.conn.hidden_links and self.conn.routeFor(host) != null;
        if (hidden.networkOf(site) != null) return false;
        if (!self.conn.follow_external) return false;
        return self.conn.allow_private or !isPrivateHost(host);
    }

    fn skip(self: *Run, why: api.Reason) Fetched {
        self.control.rejectAt(why, self.current_buf[0..self.current_len]);
        self.bump(self.current_buf[0..self.current_len], switch (why) {
            .robots => .robots,
            .http_status => .http_error,
            .network => .network,
            .too_large => .too_large,
            .certificate => .certificate,
            else => .other,
        });
        return .skipped;
    }

    /// Whether this page is read by the rendering program: one is set up, the site is one of `render_hosts`, it is reached
    /// directly, and the run's budget of rendered pages is not spent.
    fn renders(self: *Run, u: Url, via: hidden.Via) bool {
        const cmd = self.conn.render_command orelse return false;
        _ = cmd;
        if (via != .direct) return false;
        const list = self.conn.render_hosts orelse return false;
        var it = std.mem.tokenizeAny(u8, list, ", \t");
        var listed = false;
        while (it.next()) |h| if (sameSite(h, u.host)) {
            listed = true;
        };
        if (!listed) return false;
        return self.sh.rendered.fetchAdd(1, .monotonic) < self.conn.render_max_pages;
    }

    /// The page as the rendering program makes it: `render_command render_args... URL`, no shell, the program's output taken
    /// as the page's HTML. The program is killed at the deadline, its output is cut at `max_page_bytes`, and a page that is a
    /// bot check or a block ("Just a moment...") is reported as blocked (403): it is not worked around.
    fn renderPage(self: *Run, a: Allocator, url: []const u8) fetch.Failure!fetch.Response {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.conn.render_command.?);
        if (self.conn.render_args) |ra| {
            var it = std.mem.tokenizeAny(u8, ra, " \t");
            while (it.next()) |x| try argv.append(a, x);
        }
        try argv.append(a, url);
        const r = std.process.run(a, self.conn.io, .{
            .argv = argv.items,
            .stdout_limit = .limited(self.conn.max_page_bytes),
            .stderr_limit = .limited(16 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(self.conn.render_timeout_s), .clock = .awake } },
        }) catch |e| {
            const name = @errorName(e);
            if (std.mem.eql(u8, name, "OutOfMemory")) return error.OutOfMemory;
            if (std.mem.eql(u8, name, "StreamTooLong")) return error.TooLarge;
            if (std.mem.eql(u8, name, "Timeout")) return error.Timeout;
            if (std.mem.eql(u8, name, "Canceled")) return error.Canceled;
            events.add(self.conn.io, .warning, .program, "rendering program could not be run: {s}", .{name});
            return error.Network;
        };
        if (!r.term.success()) {
            events.add(self.conn.io, .warning, .program, "rendering program ended with an error", .{});
            return error.Network;
        }
        if (looksLikeChallenge(r.stdout)) return .{ .status = 403, .content_type = "text/html" };
        return .{ .status = 200, .content_type = "text/html; charset=utf-8", .body = r.stdout };
    }

    /// The site's own answer to a refusal: more spacing from now on, a wait if it asked for one, and giving up if it asked
    /// for more than is worth waiting.
    fn noteRefusal(self: *Run, host: *Host, retry_after: ?[]const u8) void {
        const asked_s = parseRetryAfter(retry_after) orelse 0;
        host.ok_streak = 0;
        host.refusal_run += 1;
        if (host.refusal_run >= max_refusal_run) {
            host.gave_up = true;
            return;
        }
        host.extra_delay_ms = if (host.extra_delay_ms == 0) @max(self.conn.delay_ms, self.conn.backoff_ms) else @min(host.extra_delay_ms * 2, max_extra_delay_ms);
        if (asked_s > max_retry_after_s) {
            host.gave_up = true;
            return;
        }
        const wait_ms: i96 = @max(@as(i96, @intCast(asked_s)) * 1000, host.extra_delay_ms);
        host.not_before_ns = Io.Timestamp.now(self.conn.io, .awake).nanoseconds + wait_ms * std.time.ns_per_ms;
    }

    /// A good answer: after a run of them the extra spacing is halved (and dropped when small).
    fn noteOk(self: *Run, host: *Host) void {
        _ = self;
        host.ok_streak += 1;
        if (host.ok_streak >= 20 and host.extra_delay_ms > 0) {
            host.extra_delay_ms /= 2;
            if (host.extra_delay_ms < 250) host.extra_delay_ms = 0;
            host.ok_streak = 0;
        }
    }

    /// Counts one thing that happened to a page of the site of `url`, for the report.
    fn bump(self: *Run, url: []const u8, what: StatKind) void {
        const stats = self.statsFor(url) orelse return;
        defer self.sh.mutex.unlock(self.conn.io);
        switch (what) {
            .fetched => stats.fetched +|= 1,
            .stored => stats.stored +|= 1,
            .unchanged => stats.unchanged +|= 1,
            .robots => stats.robots +|= 1,
            .http_error => stats.http_error +|= 1,
            .network => stats.network +|= 1,
            .too_large => stats.too_large +|= 1,
            .certificate => stats.certificate +|= 1,
            .other => stats.other +|= 1,
            .refusals => stats.refusals +|= 1,
            .traps => stats.traps +|= 1,
        }
    }

    fn noteStatus(self: *Run, url: []const u8, status: u16) void {
        const stats = self.statsFor(url) orelse return;
        defer self.sh.mutex.unlock(self.conn.io);
        stats.last_status = status;
    }

    fn markGaveUp(self: *Run, url: []const u8) void {
        const stats = self.statsFor(url) orelse return;
        defer self.sh.mutex.unlock(self.conn.io);
        stats.gave_up = true;
    }

    /// The counts of the site of `url`, with the run's mutex held (the caller unlocks it); null if the address is no URL.
    fn statsFor(self: *Run, url: []const u8) ?*HostStats {
        const u = parseUrl(url) orelse return null;
        var buf: [260]u8 = undefined;
        if (u.host.len > buf.len) return null;
        const lowered = std.ascii.lowerString(buf[0..u.host.len], u.host);
        const io = self.conn.io;
        self.sh.mutex.lockUncancelable(io);
        if (self.sh.stats.getPtr(lowered)) |p| return p;
        const owned = self.arena.dupe(u8, lowered) catch {
            self.sh.mutex.unlock(io);
            return null;
        };
        const gop = self.sh.stats.getOrPut(self.arena, owned) catch {
            self.sh.mutex.unlock(io);
            return null;
        };
        gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    /// True the first time `url` is seen this run; remembers it. Also false
    /// once the table is full, which keeps memory bounded.
    fn firstVisit(self: *Run, url: []const u8) error{OutOfMemory}!?[]const u8 {
        const io = self.conn.io;
        self.sh.mutex.lockUncancelable(io);
        defer self.sh.mutex.unlock(io);
        if (self.sh.visited.count() >= max_visited) return null;
        const gop = try self.sh.visited.getOrPut(self.arena, url);
        if (gop.found_existing) return null;
        gop.key_ptr.* = try self.arena.dupe(u8, url);
        return gop.key_ptr.*;
    }

    /// Expands the sitemap (or sitemap index) at `url` into page URLs on the
    /// sitemap's own site. Returns true if the run was stopped.
    fn sitemapPages(self: *Run, a: Allocator, url: []const u8, site: []const u8, level: u32, n_files: *u32, out: *std.ArrayList([]const u8)) error{OutOfMemory}!bool {
        if (n_files.* >= max_sitemap_files or self.sh.fetched.load(.monotonic) >= self.conn.max_pages) return false;
        n_files.* += 1;
        var tmp = std.heap.ArenaAllocator.init(self.conn.gpa);
        defer tmp.deinit();
        const t = tmp.allocator();
        const got = switch (try self.get(t, url, site, accept_sitemap, max_sitemap_bytes, level == 0, null)) {
            .stopped => return true,
            .skipped, .unchanged => return false,
            .page => |p| p,
        };
        // A sitemap may be served gzip-compressed as a file (sitemap.xml.gz),
        // which is not the same as a Content-Encoding the HTTP client undoes.
        const body = if (isGzip(got.resp.body)) (gunzip(t, got.resp.body, max_sitemap_bytes) orelse {
            _ = self.reject(.too_large);
            return false;
        }) else got.resp.body;
        var h: SitemapHandler = .{ .arena = a, .urls = .empty };
        defer h.text.deinit(self.conn.gpa);
        h.gpa = self.conn.gpa;
        var parser: xml.Parser(SitemapHandler) = undefined;
        parser.init(self.conn.gpa, &h) catch return error.OutOfMemory;
        defer parser.deinit();
        parser.feed(body, true) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Too many entries stops the parser on purpose; keep what we have.
            error.Stopped => {},
            error.Malformed => {
                _ = self.reject(.wrong_type);
                return false;
            },
        };
        for (h.urls.items) |loc| {
            const target = (try resolveRedirect(a, got.url, loc)) orelse continue;
            const tu = parseUrl(target) orelse continue;
            if (!sameSite(tu.host, site)) continue; // a sitemap may only name its own site
            if (h.is_index) {
                if (level >= 2) continue;
                if (try self.sitemapPages(a, target, site, level + 1, n_files, out)) return true;
            } else if (out.items.len < max_sitemap_urls) {
                try out.append(a, target);
            }
        }
        return false;
    }

    /// Fetches and stores one page of the crawl and appends the links worth following (to `out`).
    fn fetchOne(self: *Run, t: CrawlConnector.Task, out: *std.ArrayList(CrawlConnector.Task)) error{OutOfMemory}!Result {
        const gpa = self.conn.gpa;
        if (self.sh.fetched.load(.monotonic) >= self.conn.max_pages) {
            self.sh.exhausted.store(true, .monotonic);
            return .skipped;
        }
        var page = std.heap.ArenaAllocator.init(gpa);
        defer page.deinit();
        const a = page.allocator();
        // A page at the depth limit has no links to follow, so a server that says it has not changed lets us skip it.
        const leaf = t.depth >= self.conn.max_depth;
        const cond: ?Validator = if (leaf and self.conn.validators_file != null) self.sh.old.get(t.url) else null;
        const adaptive = leaf and self.conn.recrawl_adaptive and self.conn.validators_file != null;
        const now_s: i64 = Io.Clock.real.now(self.conn.io).toSeconds();
        // A scheduled page whose interval has not passed is left alone: no request at all.
        if (adaptive) if (cond) |c| if (c.due > now_s) {
            _ = self.sh.not_due.fetchAdd(1, .monotonic);
            return .skipped;
        };
        const got = switch (try self.get(a, t.url, t.site, accept_pages, if (self.conn.documentAt(t.url) != null) self.conn.max_document_bytes else self.conn.max_page_bytes, t.root, cond)) {
            .stopped => return .stopped,
            .skipped => return .skipped,
            .unchanged => {
                _ = self.sh.not_modified.fetchAdd(1, .monotonic);
                // Not changed: its interval grows, and it is asked again when that has passed.
                if (adaptive) if (cond) |c| try self.rememberSchedule(t.url, c, c.hash, nextInterval(c.interval, false, c.interval == 0, self.conn.recrawl_min_s, self.conn.recrawl_max_s), now_s);
                return .skipped;
            },
            .page => |p| p,
        };
        // A redirect target counts as seen too.
        if (!std.mem.eql(u8, got.url, t.url)) _ = try self.firstVisit(got.url);

        const stored = try self.store(a, got.url, got.resp);
        switch (stored.result) {
            .stopped => return .stopped,
            .stored => self.bump(got.url, .stored),
            .skipped => {},
        }
        if (adaptive) {
            // Compare the body with what it was last time: a different one shortens the interval, the same one lengthens it.
            const hash = std.hash.Wyhash.hash(0, got.resp.body);
            const before: Validator = cond orelse .{ .etag = null, .last_modified = null };
            const changed = cond == null or before.hash == 0 or before.hash != hash;
            const v: Validator = .{ .etag = got.resp.etag, .last_modified = got.resp.last_modified };
            try self.rememberSchedule(t.url, v, hash, nextInterval(before.interval, changed, cond == null, self.conn.recrawl_min_s, self.conn.recrawl_max_s), now_s);
        } else if (leaf and stored.result == .stored and self.conn.validators_file != null and (got.resp.etag != null or got.resp.last_modified != null)) try self.rememberValidators(t.url, got.resp);
        if (t.depth >= self.conn.max_depth) return stored.result;
        for (stored.links) |link| {
            if (out.items.len >= max_level_items) break;
            const resolved = (try resolveRedirect(a, got.url, link)) orelse continue;
            // One page, one address; and no following of what leads nowhere new.
            const target = try frontier.tidy(a, resolved);
            if (frontier.isTrap(target)) {
                self.bump(target, .traps);
                continue;
            }
            const tu = parseUrl(target) orelse continue;
            if (!self.mayVisit(t.site, tu.host) or self.conn.skipsPath(tu.uri.path)) continue;
            const keep = (try self.firstVisit(target)) orelse continue;
            try out.append(gpa, .{ .url = keep, .depth = t.depth + 1, .seed = t.seed, .site = t.site });
        }
        if (self.conn.robots_sitemaps and t.root and t.depth == 0) try self.robotsSitemaps(a, t, got.url, out);
        if (self.conn.use_feeds and t.root and t.depth == 0 and stored.feeds.len > 0) try self.feedPages(a, t, got.url, stored.feeds, out);
        if (self.conn.mediawiki and t.root and t.depth == 0 and mediawiki.isMediaWiki(stored.generator)) try self.mediawikiPages(a, t, got.url, stored.edit_uri, out);
        return stored.result;
    }

    /// The articles of a MediaWiki, from its API, once per site: the API's address from the page (or the usual places),
    /// the article path from the wiki's own description, then the list of all articles 500 at a time up to
    /// `mediawiki_max_pages`. They join the next level as pages at the depth limit. The calls go through the same polite
    /// fetching as pages (robots.txt, delay, backoff): a wiki that does not allow its API to crawlers is left to its links.
    fn mediawikiPages(self: *Run, a: Allocator, t: CrawlConnector.Task, page_url: []const u8, edit_uri: ?[]const u8, out: *std.ArrayList(CrawlConnector.Task)) error{OutOfMemory}!void {
        const u = parseUrl(page_url) orelse return;
        const host = self.hostFor(u, true, false) catch return;
        if (host.mediawiki_done.swap(true, .acq_rel)) return;
        const origin = try originOf(a, u);
        const hint: ?[]const u8 = if (edit_uri) |e| try mediawiki.apiFromEditUri(a, page_url, e) else null;
        var candidates: [3][]const u8 = undefined;
        var n: usize = 0;
        if (hint) |h| {
            candidates[n] = h;
            n += 1;
        }
        candidates[n] = try std.fmt.allocPrint(a, "{s}/api.php", .{origin});
        n += 1;
        candidates[n] = try std.fmt.allocPrint(a, "{s}/w/api.php", .{origin});
        n += 1;
        var tmp = std.heap.ArenaAllocator.init(self.conn.gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        // The first candidate that answers with the wiki's description is the API.
        var wiki_api: ?[]const u8 = null;
        var article_path: ?[]const u8 = null;
        for (candidates[0..n]) |cand| {
            const au = parseUrl(cand) orelse continue;
            if (!sameSite(au.host, t.site)) continue;
            const got = switch (try self.get(ta, try mediawiki.siteinfoUrl(ta, cand), t.site, accept_json, max_api_bytes, true, null)) {
                .stopped => return,
                .skipped, .unchanged => continue,
                .page => |p| p,
            };
            if (try mediawiki.parseArticlePath(a, got.resp.body)) |ap| {
                wiki_api = cand;
                article_path = ap;
                break;
            }
        }
        const api_url = wiki_api orelse return;
        const path = article_path.?;
        var cont: ?[]const u8 = null;
        var added: u32 = 0;
        var calls: u32 = 0;
        while (added < self.conn.mediawiki_max_pages and calls < max_mediawiki_calls) : (calls += 1) {
            const got = switch (try self.get(ta, try mediawiki.listUrl(ta, api_url, cont), t.site, accept_json, max_api_bytes, true, null)) {
                .stopped => return,
                .skipped, .unchanged => return,
                .page => |p| p,
            };
            const list = try mediawiki.parseList(ta, got.resp.body);
            for (list.titles) |title| {
                if (added >= self.conn.mediawiki_max_pages or out.items.len >= max_level_items) break;
                const target = try frontier.tidy(a, try mediawiki.articleUrl(a, origin, path, title));
                if (frontier.isTrap(target)) {
                    self.bump(target, .traps);
                    continue;
                }
                const keep = (try self.firstVisit(target)) orelse continue;
                try out.append(self.conn.gpa, .{ .url = keep, .depth = self.conn.max_depth, .seed = t.seed, .site = t.site });
                added += 1;
            }
            // Keep what the list said where to go on from: the answer's memory goes away with the next call.
            cont = if (list.next) |nx| try ta.dupe(u8, nx) else break;
        }
    }

    /// The newest entries of the feed a listed site's first page names (the first that is not a comments feed), once per
    /// site: they join the next level as pages at the depth limit. A feed on another site is not read.
    fn feedPages(self: *Run, a: Allocator, t: CrawlConnector.Task, page_url: []const u8, feeds: []const []const u8, out: *std.ArrayList(CrawlConnector.Task)) error{OutOfMemory}!void {
        const u = parseUrl(page_url) orelse return;
        const host = self.hostFor(u, true, false) catch return;
        if (host.feeds_done.swap(true, .acq_rel)) return;
        var chosen: ?[]const u8 = null;
        for (feeds) |f| {
            if (std.ascii.findIgnoreCase(f, "comment") != null) continue;
            chosen = (try resolveRedirect(a, page_url, f)) orelse continue;
            break;
        }
        const feed_url = chosen orelse return;
        const fu = parseUrl(feed_url) orelse return;
        if (!sameSite(fu.host, t.site)) return;
        var tmp = std.heap.ArenaAllocator.init(self.conn.gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const got = switch (try self.get(ta, feed_url, t.site, accept_feed, max_feed_bytes, true, null)) {
            .stopped, .skipped, .unchanged => return,
            .page => |p| p,
        };
        const entries = try feedlinks.links(ta, self.conn.gpa, got.resp.body, feed_cap);
        for (entries) |entry| {
            if (out.items.len >= max_level_items) break;
            const resolved = (try resolveRedirect(a, got.url, entry)) orelse continue;
            const target = try frontier.tidy(a, resolved);
            if (frontier.isTrap(target)) {
                self.bump(target, .traps);
                continue;
            }
            const tu = parseUrl(target) orelse continue;
            if (!sameSite(tu.host, t.site) or self.conn.skipsPath(tu.uri.path)) continue;
            const keep = (try self.firstVisit(target)) orelse continue;
            try out.append(self.conn.gpa, .{ .url = keep, .depth = self.conn.max_depth, .seed = t.seed, .site = t.site });
        }
    }

    /// The pages of the sitemaps that the robots.txt of a listed site names, taken once per site: they join the next level
    /// as pages at the depth limit (fetched, their links not followed).
    fn robotsSitemaps(self: *Run, a: Allocator, t: CrawlConnector.Task, page_url: []const u8, out: *std.ArrayList(CrawlConnector.Task)) error{OutOfMemory}!void {
        const u = parseUrl(page_url) orelse return;
        const host = self.hostFor(u, true, false) catch return;
        if (host.sitemaps_done.swap(true, .acq_rel)) return;
        var pages: std.ArrayList([]const u8) = .empty;
        var n_files: u32 = 0;
        for (host.rules.sitemaps) |sm| {
            const su = parseUrl(sm) orelse continue;
            if (!sameSite(su.host, t.site)) continue;
            if (try self.sitemapPages(a, sm, t.site, 0, &n_files, &pages)) return;
            if (pages.items.len >= robots_sitemap_cap) break;
        }
        var added: usize = 0;
        for (pages.items) |page| {
            if (added >= robots_sitemap_cap or out.items.len >= max_level_items) break;
            const target = try frontier.tidy(a, page);
            if (frontier.isTrap(target)) {
                self.bump(target, .traps);
                continue;
            }
            const keep = (try self.firstVisit(target)) orelse continue;
            try out.append(self.conn.gpa, .{ .url = keep, .depth = self.conn.max_depth, .seed = t.seed, .site = t.site });
            added += 1;
        }
    }

    /// Remembers a page's validators and its schedule: when it is next due.
    fn rememberSchedule(self: *Run, url: []const u8, v: Validator, hash: u64, interval: u32, now_s: i64) error{OutOfMemory}!void {
        const io = self.conn.io;
        self.sh.mutex.lockUncancelable(io);
        defer self.sh.mutex.unlock(io);
        if (self.sh.fresh.count() >= max_validators) return;
        const owned_url = try self.arena.dupe(u8, url);
        try self.sh.fresh.put(self.arena, owned_url, .{
            .etag = if (v.etag) |e| try self.arena.dupe(u8, e) else null,
            .last_modified = if (v.last_modified) |l| try self.arena.dupe(u8, l) else null,
            .hash = hash,
            .interval = interval,
            .due = now_s + interval,
        });
    }

    fn rememberValidators(self: *Run, url: []const u8, resp: fetch.Response) error{OutOfMemory}!void {
        const io = self.conn.io;
        self.sh.mutex.lockUncancelable(io);
        defer self.sh.mutex.unlock(io);
        if (self.sh.fresh.count() >= max_validators) return;
        const owned_url = try self.arena.dupe(u8, url);
        try self.sh.fresh.put(self.arena, owned_url, .{
            .etag = if (resp.etag) |e| try self.arena.dupe(u8, e) else null,
            .last_modified = if (resp.last_modified) |l| try self.arena.dupe(u8, l) else null,
        });
    }

    /// The picture type a file name suggests (`image/*` when it says nothing).
    fn imageType(src: []const u8) []const u8 {
        const end = std.mem.indexOfAny(u8, src, "?#") orelse src.len;
        const path = src[0..end];
        const table = [_]struct { []const u8, []const u8 }{
            .{ ".jpg", "image/jpeg" },  .{ ".jpeg", "image/jpeg" }, .{ ".png", "image/png" }, .{ ".gif", "image/gif" },
            .{ ".webp", "image/webp" }, .{ ".avif", "image/avif" }, .{ ".bmp", "image/bmp" }, .{ ".svg", "image/svg+xml" },
        };
        for (table) |t| if (std.ascii.endsWithIgnoreCase(path, t[0])) return t[1];
        return "image/*";
    }

    /// Records the pictures of a stored page as documents of their own: the text is where the picture is, which page shows
    /// it and the words the page gives it; the picture is not fetched or kept. The document's address is the page, so
    /// results open the page and the page's domain decides what the ban and safe-search lists hide. False if the run was stopped.
    fn submitImages(self: *Run, a: Allocator, page_url: []const u8, page_host: []const u8, page_title: ?[]const u8, images: []const htmltext.PageImage) error{OutOfMemory}!bool {
        const io = self.conn.io;
        for (images) |img| {
            const abs = (try resolveRedirect(a, page_url, img.src)) orelse continue;
            const iu = parseUrl(abs) orelse continue;
            // Only http(s) pictures the relay can fetch: not those of hidden networks, not of banned domains.
            if (hidden.networkOf(iu.host) != null) continue;
            if (domainlist.global) |l| if (l.blocked.matches(iu.host)) continue;
            self.sh.mutex.lockUncancelable(io);
            const gop = self.sh.images_seen.getOrPut(self.arena, abs) catch {
                self.sh.mutex.unlock(io);
                return error.OutOfMemory;
            };
            const fresh = !gop.found_existing and self.sh.images_seen.count() <= max_images_seen;
            if (!gop.found_existing) gop.key_ptr.* = self.arena.dupe(u8, abs) catch {
                self.sh.mutex.unlock(io);
                return error.OutOfMemory;
            };
            self.sh.mutex.unlock(io);
            if (!fresh) continue;
            const stem = blk: {
                const end = std.mem.indexOfAny(u8, abs, "?#") orelse abs.len;
                const slash = std.mem.lastIndexOfScalar(u8, abs[0..end], '/') orelse 0;
                const dot = std.mem.lastIndexOfScalar(u8, abs[slash..end], '.');
                break :blk abs[slash + @min(1, abs.len - slash) .. if (dot) |d| slash + d else end];
            };
            const label = if (img.alt.len > 0) img.alt else if (img.title.len > 0) img.title else stem;
            const text = try std.fmt.allocPrint(a, "Image: {s}\nPage: {s}\n{s}\n{s}\nFrom the page: {s}\n{s}", .{ abs, page_url, img.alt, img.title, page_title orelse "", try tagsLine(a, img.tags) });
            const d: doc.Document = .{
                .connector = self.conn.name,
                .source_id = abs,
                .canonical_url = page_url,
                .source_dataset = page_host,
                .title = label,
                .text = text,
                .language = self.conn.language,
                .content_type = imageType(abs),
                .extra = try tagExtras(a, img.tags, "image"),
                .rights = .{
                    .attribution = try std.fmt.allocPrint(a, "A picture on a page of {s}", .{page_host}),
                    .access_notes = "Only the picture's address and words are kept; it belongs to its publisher.",
                    .redistribution = .unknown,
                },
            };
            self.sink.submit(d) catch |e| switch (e) {
                error.Rejected => continue,
                error.Stopped => return false,
                error.OutOfMemory => return error.OutOfMemory,
            };
            _ = self.control.submitted.fetchAdd(1, .monotonic);
        }
        return true;
    }

    /// A PDF or office file: its text, under its own title or else its file name. It has no links to follow.
    fn storeFile(self: *Run, a: Allocator, url: []const u8, body: []const u8, file_kind: FileKind) error{OutOfMemory}!Stored {
        const found = (try fileText(a, self.conn, body, file_kind)) orelse return .{ .result = self.reject(.no_text) };
        const u = parseUrl(url).?;
        const path = componentText(u.uri.path);
        const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0..];
        const d: doc.Document = .{
            .connector = self.conn.name,
            .source_id = url,
            .canonical_url = url,
            .source_dataset = u.host,
            // A download's address is often a code, so the first line of its text is a better name than that.
            .title = found.title orelse firstLine(found.text) orelse if (name.len > 0 and std.unicode.utf8ValidateSlice(name)) name else null,
            .text = found.text,
            .author = found.author,
            .language = self.conn.language orelse found.language orelse langprefer.languageOfText(found.text),
            .content_type = switch (file_kind) {
                .pdf => "application/pdf",
                .office => |k| k.contentType(),
            },
            .rights = .{
                .attribution = try std.fmt.allocPrint(a, "Fetched from {s}", .{u.host}),
                .access_notes = "Page content belongs to its publisher; check its terms before reuse.",
                .redistribution = .unknown,
            },
        };
        self.sink.submit(d) catch |e| switch (e) {
            error.Rejected => return .{ .result = .skipped },
            error.Stopped => return .{ .result = .stopped },
            error.OutOfMemory => return error.OutOfMemory,
        };
        _ = self.control.submitted.fetchAdd(1, .monotonic);
        _ = self.sh.stored.fetchAdd(1, .monotonic);
        return .{ .result = .stored };
    }

    const Stored = struct { result: Result, links: []const []const u8 = &.{}, feeds: []const []const u8 = &.{}, generator: ?[]const u8 = null, edit_uri: ?[]const u8 = null };

    fn store(self: *Run, a: Allocator, url: []const u8, got: fetch.Response) error{OutOfMemory}!Stored {
        const ct = parseContentType(got.content_type);
        if (self.conn.documentKind(ct.media)) |file_kind| return self.storeFile(a, url, got.body, file_kind);
        const is_html = ct.media.len == 0 or std.mem.eql(u8, ct.media, "text/html") or std.mem.eql(u8, ct.media, "application/xhtml+xml");
        if (!is_html and !std.mem.eql(u8, ct.media, "text/plain")) return .{ .result = self.reject(.wrong_type) };

        const utf8 = (try toUtf8(a, got.body, ct.charset)) orelse return .{ .result = self.reject(.encoding) };
        const scanned: htmltext.Scan = if (is_html) try htmltext.scanWith(a, utf8, max_links_per_page, if (self.conn.index_images) self.conn.max_images_per_page else 0) else .{};
        // The page may say "do not index" yet still lead to pages that are fine.
        if (scanned.noindex) return .{ .result = self.reject(.no_text), .links = scanned.links };
        const body_text = if (is_html) try htmltext.toText(a, utf8) else std.mem.trim(u8, utf8, " \t\r\n");
        // The page's own description and tags (docs/decisions/0074) are part of what it says: a page with nothing else to read
        // but them (a gallery whose text is script-built) is still indexed.
        if (body_text.len == 0 and scanned.description == null and scanned.tags.len == 0) return .{ .result = self.reject(.no_text), .links = scanned.links };
        // The tags the page's markup gives, and the hashtags in its text (`#Linux #Nature`).
        const page_tags: []const []const u8 = if (is_html) try htmltext.withHashtags(a, scanned.tags, body_text) else &.{};
        const text = if (is_html) try textWithTags(a, body_text, scanned.description, page_tags) else body_text;
        const extras: []const doc.Extra = if (is_html) try pageExtras(a, page_tags, scanned.facts) else &.{};
        const title: ?[]const u8 = if (is_html) try htmltext.titleOf(a, utf8) else null;

        const u = parseUrl(url).?;
        const d: doc.Document = .{
            .connector = self.conn.name,
            .source_id = url,
            .canonical_url = url,
            .source_dataset = u.host,
            .title = title,
            .text = text,
            .extra = extras,
            // What the page says about itself: who wrote it, when it was published and changed (ADR 0075).
            .author = if (is_html) scanned.author else null,
            .published_at = if (is_html) scanned.published_at else null,
            .modified_at = if (is_html) (scanned.modified_at orelse scanned.published_at) else null,
            // The source's language, else the page's own (`<html lang>`), else a guess from its text (a language other than English).
            .language = self.conn.language orelse (if (scanned.lang) |l| (if (files.validLanguageTag(l)) l else null) else null) orelse (if (is_html) langprefer.languageOfText(text) else null),
            .content_type = if (is_html) "text/html" else "text/plain",
            .rights = .{
                .attribution = try std.fmt.allocPrint(a, "Fetched from {s}", .{u.host}),
                .access_notes = "Page content belongs to its publisher; check its terms before reuse.",
                .redistribution = .unknown,
            },
        };
        self.sink.submit(d) catch |e| switch (e) {
            error.Rejected => return .{ .result = .skipped, .links = scanned.links }, // the pipeline counts it
            error.Stopped => return .{ .result = .stopped },
            error.OutOfMemory => return error.OutOfMemory,
        };
        _ = self.control.submitted.fetchAdd(1, .monotonic);
        _ = self.sh.stored.fetchAdd(1, .monotonic);
        if (scanned.images.len > 0) if (!try self.submitImages(a, url, u.host, title, scanned.images)) return .{ .result = .stopped };
        const io = self.conn.io;
        var save_at: ?[]const u8 = null;
        self.sh.mutex.lockUncancelable(io);
        self.sh.unsaved += 1;
        if (self.sh.unsaved >= save_every_pages) {
            self.sh.unsaved = 0;
            save_at = self.sh.last_done;
        }
        self.sh.mutex.unlock(io);
        // Restarting from the last finished address re-reads the unfinished ones: nothing is skipped.
        if (save_at) |safe_pos| self.sink.checkpoint(safe_pos) catch |e| switch (e) {
            error.Stopped => return .{ .result = .stopped },
            else => {}, // not fatal: the next page tries again
        };
        return .{ .result = .stored, .links = scanned.links, .feeds = scanned.feeds, .generator = scanned.generator, .edit_uri = scanned.edit_uri };
    }
};

fn isGzip(bytes: []const u8) bool {
    return bytes.len > 2 and bytes[0] == 0x1f and bytes[1] == 0x8b;
}

/// The decompressed bytes of a gzip file, or null if it is damaged or would
/// expand past `limit` (so a small file cannot become a huge one).
fn gunzip(a: Allocator, gz: []const u8, limit: usize) ?[]const u8 {
    const flate = std.compress.flate;
    var in: std.Io.Reader = .fixed(gz);
    const window = a.alloc(u8, flate.max_window_len) catch return null;
    var d = flate.Decompress.init(&in, .gzip, window);
    return d.reader.allocRemaining(a, .limited(limit)) catch null;
}

/// Collects the `<loc>` values of a sitemap or sitemap index.
const SitemapHandler = struct {
    arena: Allocator,
    gpa: Allocator = undefined,
    urls: std.ArrayList([]const u8),
    text: std.ArrayList(u8) = .empty,
    in_loc: bool = false,
    is_index: bool = false,
    const P = xml.Parser(SitemapHandler);

    fn local(name: []const u8) []const u8 {
        return if (std.mem.lastIndexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
    }

    pub fn startElement(self: *SitemapHandler, _: *P, name: []const u8, _: xml.Attrs) void {
        const n = local(name);
        if (std.mem.eql(u8, n, "sitemapindex")) self.is_index = true;
        if (std.mem.eql(u8, n, "loc")) {
            self.in_loc = true;
            self.text.clearRetainingCapacity();
        }
    }

    pub fn characters(self: *SitemapHandler, p: *P, bytes: []const u8) void {
        if (!self.in_loc) return;
        if (self.text.items.len + bytes.len > 4096) return; // too long to be a URL; dropped at the end
        self.text.appendSlice(self.gpa, bytes) catch p.stop();
    }

    pub fn endElement(self: *SitemapHandler, p: *P, name: []const u8) void {
        if (!std.mem.eql(u8, local(name), "loc")) return;
        self.in_loc = false;
        const v = std.mem.trim(u8, self.text.items, " \t\r\n");
        if (v.len == 0 or v.len >= 4096) return;
        if (self.urls.items.len >= max_sitemap_urls) return p.stop();
        const copy = self.arena.dupe(u8, v) catch return p.stop();
        self.urls.append(self.arena, copy) catch p.stop();
    }
};

/// Links to files that are not pages are not worth a request.
/// The first line of `text` that reads as a heading: 4 to 120 bytes with a few letters in it.
fn firstLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n\x0c");
    var looked: u32 = 0;
    while (lines.next()) |raw| : (looked += 1) {
        if (looked >= 5) break;
        const line = std.mem.trim(u8, raw, " \t#*_");
        if (line.len < 4 or line.len > 120) continue;
        var letters: u32 = 0;
        for (line) |c| if (std.ascii.isAlphabetic(c) or c >= 0x80) {
            letters += 1;
        };
        if (letters >= 4) return line;
    }
    return null;
}

const FileKind = union(enum) { pdf, office: officetext.Kind };

const FileText = struct { text: []const u8, title: ?[]const u8 = null, author: ?[]const u8 = null, language: ?[]const u8 = null };

/// The text of a fetched PDF or office file, or null when there is none to be had (damaged, encrypted, scanned).
/// Both readers want a file, so the body is written to a private temporary one and removed again.
fn fileText(a: Allocator, conn: *CrawlConnector, body: []const u8, file_kind: FileKind) error{OutOfMemory}!?FileText {
    const io = conn.io;
    var random: [16]u8 = undefined;
    io.random(&random);
    const temp = try std.fmt.allocPrint(a, "/tmp/dksearch-fetched-{x}", .{&random});
    const cwd = Io.Dir.cwd();
    var file = cwd.createFile(io, temp, .{ .exclusive = true, .read = true, .permissions = .fromMode(0o600) }) catch return null;
    defer cwd.deleteFile(io, temp) catch {};
    defer file.close(io);
    file.writeStreamingAll(io, body) catch return null;
    const most = conn.max_document_bytes;
    var out: FileText = switch (file_kind) {
        .pdf => blk: {
            const r = std.process.run(a, io, .{
                .argv = &.{ "pdftotext", "-enc", "UTF-8", "-layout", "-q", temp, "-" },
                .stdout_limit = .limited(most),
                .stderr_limit = .limited(64 * 1024),
                .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
            }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
            if (!r.term.success()) return null;
            break :blk .{ .text = std.mem.trim(u8, r.stdout, " \t\r\n\x0c") };
        },
        .office => |k| blk: {
            var archive: ziparchive.Archive = undefined;
            archive.open(a, io, file) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
            const got = officetext.extract(a, &archive, k, most) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
            break :blk .{ .text = got.text, .title = got.title, .author = got.author, .language = got.language };
        },
    };
    if (out.text.len == 0 or !std.unicode.utf8ValidateSlice(out.text)) return null;
    if (out.title) |t| if (!std.unicode.utf8ValidateSlice(t)) {
        out.title = null;
    };
    return out;
}

fn looksBinary(path: std.Uri.Component) bool {
    const text = componentText(path);
    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return false;
    if (std.mem.indexOfScalarPos(u8, text, dot, '/') != null) return false;
    const ext = text[dot + 1 ..];
    const skip = [_][]const u8{
        "jpg", "jpeg", "png",  "gif", "webp", "svg",   "ico", "bmp", "tif", "tiff", "pdf", "zip",  "gz",  "tgz",  "bz2",  "xz",
        "7z",  "rar",  "exe",  "dmg", "iso",  "msi",   "apk", "mp3", "mp4", "mkv",  "avi", "mov",  "wav", "ogg",  "flac", "webm",
        "css", "js",   "json", "xml", "woff", "woff2", "ttf", "eot", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "epub",
    };
    for (skip) |x| if (std.ascii.eqlIgnoreCase(ext, x)) return true;
    return false;
}

const ContentType = struct { media: []const u8, charset: ?[]const u8 };

/// "text/html; charset=UTF-8" -> media "text/html" (lower case), charset "UTF-8".
fn parseContentType(value: ?[]const u8) ContentType {
    const v = value orelse return .{ .media = "", .charset = null };
    var parts = std.mem.splitScalar(u8, v, ';');
    const media = std.mem.trim(u8, parts.first(), " \t");
    var charset: ?[]const u8 = null;
    while (parts.next()) |p| {
        const kv = std.mem.trim(u8, p, " \t");
        if (kv.len > 8 and std.ascii.eqlIgnoreCase(kv[0..8], "charset=")) {
            charset = std.mem.trim(u8, kv[8..], " \t\"'");
        }
    }
    return .{ .media = media, .charset = charset };
}

/// The body as UTF-8, or null when its declared encoding is not understood.
/// UTF-8 and ASCII pass through; ISO-8859-1 and Windows-1252 are widened
/// (Windows-1252's 0x80-0x9F block is read as Latin-1 controls); with no
/// declared charset, bytes that are not valid UTF-8 are taken as Latin-1.
fn toUtf8(a: Allocator, body_in: []const u8, charset: ?[]const u8) Allocator.Error!?[]const u8 {
    var body = body_in;
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) body = body[3..];
    const latin1 = [_][]const u8{ "iso-8859-1", "latin1", "windows-1252", "cp1252", "l1" };
    const utf8 = [_][]const u8{ "utf-8", "utf8", "us-ascii", "ascii" };
    var widen = false;
    if (charset) |cs| {
        var lowered: [32]u8 = undefined;
        if (cs.len > lowered.len) return null;
        const l = std.ascii.lowerString(&lowered, cs);
        for (latin1) |n| if (std.mem.eql(u8, l, n)) {
            widen = true;
        };
        if (!widen) {
            var ok = false;
            for (utf8) |n| if (std.mem.eql(u8, l, n)) {
                ok = true;
            };
            if (!ok) return null;
            if (!std.unicode.utf8ValidateSlice(body)) return null;
        }
    } else if (!std.unicode.utf8ValidateSlice(body)) {
        widen = true;
    }
    if (!widen) return body;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, body.len + body.len / 4);
    for (body) |b| {
        if (b < 0x80) {
            try out.append(a, b);
        } else {
            try out.append(a, 0xC0 | (b >> 6));
            try out.append(a, 0x80 | (b & 0x3F));
        }
    }
    return out.items;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const net = Io.net;

test {
    _ = hidden;
    _ = frontier;
    _ = feedlinks;
    _ = mediawiki;
}

test "validate requires a user agent and a seeds file, and checks ranges" {
    var d: config.Diagnostic = .{};
    const ok_opts = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "mysearch/1.0 (+https://example.org/about)" } },
        .{ .key = "seeds_file", .value = .{ .string = "seeds.txt" } },
    };
    try validate(.{ .name = "c", .kind = "crawl", .options = &ok_opts }, &d);

    try testing.expectError(error.InvalidValue, validate(.{ .name = "c", .kind = "crawl", .options = ok_opts[1..] }, &d));
    try testing.expectEqualStrings("source[c].user_agent", d.key());
    try testing.expectError(error.InvalidValue, validate(.{ .name = "c", .kind = "crawl", .options = ok_opts[0..1] }, &d));
    try testing.expectEqualStrings("source[c].seeds_file", d.key());

    const bad_ua = [_]config.Option{ .{ .key = "user_agent", .value = .{ .string = "bad\r\nHeader: x" } }, ok_opts[1] };
    try testing.expectError(error.InvalidValue, validate(.{ .name = "c", .kind = "crawl", .options = &bad_ua }, &d));
    const fast = ok_opts ++ [_]config.Option{.{ .key = "delay_ms", .value = .{ .integer = 5 } }};
    try testing.expectError(error.InvalidValue, validate(.{ .name = "c", .kind = "crawl", .options = &fast }, &d));
    const unknown = ok_opts ++ [_]config.Option{.{ .key = "follow", .value = .{ .boolean = true } }};
    try testing.expectError(error.UnknownKey, validate(.{ .name = "c", .kind = "crawl", .options = &unknown }, &d));
}

test "URL handling: sites, redirects, targets" {
    try testing.expect(parseUrl("ftp://x/") == null);
    try testing.expect(parseUrl("http://user:pw@x/") == null);
    try testing.expect(parseUrl("http:///nohost") == null);
    try testing.expect(parseUrl("https://Example.org/a?b=1").?.https);
    try testing.expect(sameSite("www.Example.org", "example.ORG"));
    try testing.expect(!sameSite("example.org", "evil.example.org"));
    try testing.expect(!sameSite("example.org", "example.org.evil.net"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/a?b=1", try targetOf(a, parseUrl("https://x.org/a?b=1#frag").?));
    try testing.expectEqualStrings("/", try targetOf(a, parseUrl("https://x.org").?));
    try testing.expectEqualStrings("https://x.org:8443", try originOf(a, parseUrl("https://X.org:8443/p").?));
    try testing.expectEqualStrings("https://x.org/new", (try resolveRedirect(a, "https://x.org/old/page", "/new#f")).?);
    try testing.expectEqualStrings("https://x.org/old/other", (try resolveRedirect(a, "https://x.org/old/page", "other")).?);
    try testing.expectEqualStrings("http://y.org/z", (try resolveRedirect(a, "https://x.org/p", "http://y.org/z")).?);
    try testing.expectEqualStrings("https://y.org/z", (try resolveRedirect(a, "https://x.org/p", "//y.org/z")).?);
    try testing.expect((try resolveRedirect(a, "https://x.org/p", "javascript:alert(1)")) == null);
}

test "content types and charsets" {
    const ct = parseContentType("Text/HTML; Charset=\"ISO-8859-1\"");
    try testing.expectEqualStrings("Text/HTML", ct.media);
    try testing.expectEqualStrings("ISO-8859-1", ct.charset.?);
    try testing.expectEqualStrings("", parseContentType(null).media);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("caf\u{e9}", (try toUtf8(a, "caf\xe9", "iso-8859-1")).?);
    try testing.expectEqualStrings("caf\u{e9}", (try toUtf8(a, "caf\xe9", null)).?);
    try testing.expectEqualStrings("caf\u{e9}", (try toUtf8(a, "\xEF\xBB\xBFcaf\u{e9}", "utf-8")).?);
    try testing.expect((try toUtf8(a, "caf\xe9", "utf-8")) == null);
    try testing.expect((try toUtf8(a, "x", "shift_jis")) == null);
}

const nettest = @import("nettest.zig");
const TestServer = nettest.TestServer;
const Route = nettest.Route;
const Collect = nettest.Collect;
const big_body = nettest.big_body;

const runner = @import("../runner.zig");
const memory = @import("../memory.zig");
const pipeline = @import("../pipeline.zig");
const state_sqlite = @import("../state_sqlite.zig");
const index_sqlite = @import("../index_sqlite.zig");

/// A connector for tests: fast delay, one seed file in `tmp`.
fn testConnector(tmp: *testing.TmpDir, seeds: []const u8, ua: []const u8) !CrawlConnector {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "seeds.txt", .data = seeds });
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(testing.io, "seeds.txt", &pbuf);
    const opts = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = ua } },
        .{ .key = "seeds_file", .value = .{ .string = pbuf[0..n] } },
    };
    var c = try CrawlConnector.init(testing.allocator, testing.io, .{ .name = "web", .kind = "crawl", .options = &opts });
    c.delay_ms = 0; // validation forbids this; tests only
    c.timeout_s = 5;
    c.workers = 1; // the test servers answer one request at a time and the tests rely on the order
    return c;
}

test "fetches seeds, obeys robots.txt, converts HTML, identifies itself" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .content_type = "text/plain", .body = "User-agent: *\nDisallow: /private\n" },
        .{ .path = "/a", .body = "<html><head><title>Page &amp; A</title></head><body><p>Hello <b>world</b></p><script>x()</script></body></html>" },
        .{ .path = "/private/b", .body = "<p>secret</p>" },
        .{ .path = "/plain", .content_type = "text/plain", .body = "just text\n" },
        .{ .path = "/latin", .content_type = "text/html; charset=iso-8859-1", .body = "<p>caf\xe9</p>" },
        .{ .path = "/pdf", .content_type = "application/pdf", .body = "%PDF" },
        .{ .path = "/gone", .status = 404, .body = "x" },
    });
    defer srv.stop();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [6][96]u8 = undefined;
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    for ([_][]const u8{ "/a", "/private/b", "/plain", "/latin", "/pdf", "/gone" }, 0..) |p, i| {
        try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    }
    try seeds.appendSlice(testing.allocator, "# a comment\n\nnot a url\n");
    var conn = try testConnector(&tmp, seeds.items, "dksearch-test/1.0 (+https://example.org/bot)");
    defer conn.deinit();

    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const out = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expect(!out.interrupted);

    try testing.expectEqual(@as(usize, 3), got.ids.items.len);
    try testing.expectEqualStrings("Page & A", got.titles.items[0]);
    try testing.expectEqualStrings("Hello world", got.texts.items[0]);
    try testing.expectEqualStrings("just text", got.texts.items[1]);
    try testing.expectEqualStrings("caf\u{e9}", got.texts.items[2]);
    try testing.expectEqual(@as(u64, 3), ctl.submitted.load(.monotonic));
    try testing.expectEqual(@as(u64, 3), ctl.rejected.load(.monotonic)); // robots, pdf, 404
    // ...and each is explained.
    const why = ctl.reasonCounts();
    try testing.expectEqual(@as(u64, 1), why[@backingInt(api.Reason.robots)]);
    try testing.expectEqual(@as(u64, 1), why[@backingInt(api.Reason.wrong_type)]);
    try testing.expectEqual(@as(u64, 1), why[@backingInt(api.Reason.http_status)]);

    try testing.expectEqual(@as(usize, 0), srv.count("/private/b")); // never requested
    try testing.expectEqual(@as(usize, 1), srv.count("/robots.txt")); // once per host
    for (srv.agents.items) |ag| try testing.expectEqualStrings("dksearch-test/1.0 (+https://example.org/bot)", ag);
}

test "an onion seed is crawled through the Tor proxy by name; with no proxy configured it is not contacted" {
    var proxy: hidden.FakeProxy = undefined;
    try proxy.start(.tor, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 70\r\n\r\n<html><head><title>Hidden</title></head><body>Onion page</body></html>");
    defer proxy.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var conn = try testConnector(&tmp, "http://abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion/\n", "dksearch-test/1.0 (+https://example.org/bot)");
    defer conn.deinit();
    conn.max_depth = 0;
    // No proxy: nothing is contacted, and the seed is refused.
    {
        var got: Collect = .{};
        defer got.deinit();
        var ctl: api.Control = .{};
        _ = try conn.connector().run(got.sink(), &ctl, null);
        try testing.expectEqual(@as(usize, 0), got.ids.items.len);
        try testing.expectEqual(@as(u64, 1), ctl.rejected.load(.monotonic));
        try testing.expectEqual(@as(usize, 0), proxy.connections);
    }
    conn.tor = proxy.address();
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expectEqualStrings("Hidden", got.titles.items[0]);
    try testing.expectEqualStrings("Onion page", got.texts.items[0]);
    try testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion", proxy.asked_host[0..proxy.asked_len]);
    try testing.expect(proxy.connections >= 2); // robots.txt and the page
}

test "a site on the ban list (given as a hash) is not contacted at all, seed or not" {
    var proxy: hidden.FakeProxy = undefined;
    try proxy.start(.tor, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 5\r\n\r\nhello");
    defer proxy.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var conn = try testConnector(&tmp, "http://abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion/\nhttp://www.abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion/page\n", "dksearch-test/1.0 (+https://example.org/bot)");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.tor = proxy.address();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash("abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion", &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var lists: domainlist.Lists = .{};
    _ = try lists.blocked.addText(ar.allocator(), &hex);
    domainlist.global = &lists;
    defer domainlist.global = null;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 0), got.ids.items.len);
    try testing.expectEqual(@as(usize, 0), proxy.connections); // not even robots.txt
    try testing.expectEqual(@as(u64, 2), ctl.reasonCounts()[@backingInt(api.Reason.banned)]);
}

test "recrawl on a schedule: pages not due are not asked, unchanged ones wait longer, changed ones sooner" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/a", .body = "<html><head><title>A</title></head><body>page a with an etag</body></html>", .etag = "\"v1\"" },
        .{ .path = "/b", .body = "<html><head><title>B</title></head><body>page b with no validator</body></html>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ub: [2][96]u8 = undefined;
    const seeds = try std.fmt.allocPrint(testing.allocator, "{s}\n{s}\n", .{ srv.url(&ub[0], "/a"), srv.url(&ub[1], "/b") });
    defer testing.allocator.free(seeds);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "seeds.txt", .data = seeds });
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(testing.io, "seeds.txt", &pbuf);
    const seeds_path = try testing.allocator.dupe(u8, pbuf[0..n]);
    defer testing.allocator.free(seeds_path);
    const vpath = try std.fmt.allocPrint(testing.allocator, "{s}.validators", .{seeds_path});
    defer testing.allocator.free(vpath);
    const opts = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "dksearch-test/1.0 (+https://example.org/bot)" } },
        .{ .key = "seeds_file", .value = .{ .string = seeds_path } },
        .{ .key = "validators_file", .value = .{ .string = vpath } },
        .{ .key = "recrawl_adaptive", .value = .{ .boolean = true } },
    };
    var conn = try CrawlConnector.init(testing.allocator, testing.io, .{ .name = "web", .kind = "crawl", .options = &opts });
    defer conn.deinit();
    conn.delay_ms = 0;
    conn.timeout_s = 5;
    conn.workers = 1;
    conn.max_depth = 0;
    const Step = struct {
        fn run(c: *CrawlConnector) !usize {
            var got: Collect = .{};
            defer got.deinit();
            var ctl: api.Control = .{};
            _ = try c.connector().run(got.sink(), &ctl, null);
            c.connector().committed(); // as the runner does once the documents are stored
            return got.ids.items.len;
        }
        /// Rewrites field `index` of every line of the file (tab separated) to `value`.
        fn setField(dir: std.Io.Dir, path_name: []const u8, index: usize, value: []const u8, only_url_part: ?[]const u8) !void {
            const text = try dir.readFileAlloc(testing.io, path_name, testing.allocator, .limited(1 << 16));
            defer testing.allocator.free(text);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const hit = if (only_url_part) |u| std.mem.indexOf(u8, line, u) != null else true;
                var f = std.mem.splitScalar(u8, line, '\t');
                var i: usize = 0;
                while (f.next()) |field| : (i += 1) {
                    if (i > 0) try out.append(testing.allocator, '\t');
                    try out.appendSlice(testing.allocator, if (hit and i == index) value else field);
                }
                try out.append(testing.allocator, '\n');
            }
            try dir.writeFile(testing.io, .{ .sub_path = path_name, .data = out.items });
        }
    };
    // First run: both pages fetched; each gets the first interval (a day) and a due time, /b without any validator.
    try testing.expectEqual(@as(usize, 2), try Step.run(&conn));
    const saved = try tmp.dir.readFileAlloc(testing.io, "seeds.txt.validators", testing.allocator, .limited(4096));
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.indexOf(u8, saved, "\t86400\t") != null);
    try testing.expect(std.mem.indexOf(u8, saved, "/b\t") != null);
    const requests_a = srv.count("/a");
    // Again at once: nothing is due, so nothing is requested at all.
    try testing.expectEqual(@as(usize, 0), try Step.run(&conn));
    try testing.expectEqual(requests_a, srv.count("/a"));
    // Both come due: /a is asked conditionally (304), /b fetched again with the same text; both intervals grow by a fifth.
    try Step.setField(tmp.dir, "seeds.txt.validators", 5, "1", null);
    _ = try Step.run(&conn);
    try testing.expectEqual(@as(usize, 1), srv.conditional);
    const grown = try tmp.dir.readFileAlloc(testing.io, "seeds.txt.validators", testing.allocator, .limited(4096));
    defer testing.allocator.free(grown);
    var count: usize = 0;
    var it = std.mem.splitSequence(u8, grown, "\t103680\t");
    while (it.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 3), count); // two entries with 103680 seconds (a day and a fifth)
    // /b's text is said to have been different last time, and it is due: the interval shortens.
    try Step.setField(tmp.dir, "seeds.txt.validators", 3, "1234", "/b");
    try Step.setField(tmp.dir, "seeds.txt.validators", 5, "1", "/b");
    _ = try Step.run(&conn);
    const shorter = try tmp.dir.readFileAlloc(testing.io, "seeds.txt.validators", testing.allocator, .limited(4096));
    defer testing.allocator.free(shorter);
    try testing.expect(std.mem.indexOf(u8, shorter, "\t82944\t") != null); // 103680 * 4 / 5
    // The interval is kept within its bounds.
    try testing.expectEqual(@as(u32, 21600), nextInterval(1000, true, false, 21600, 86400));
    try testing.expectEqual(@as(u32, 86400), nextInterval(86000, false, false, 21600, 86400));
    try testing.expectEqual(@as(u32, 86400), nextInterval(0, false, true, 3600, 864000));
}

test "a TOML seeds file gives its sections' sites; sections can be chosen and left out" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text =
        \\[[site]]
        \\url = "https://top.example/"
        \\[computers]
        \\title = "Computers"
        \\[[computers.site]]
        \\url = "https://c1.example/"
        \\name = "one"
        \\[[computers.site]]
        \\url = "https://c2.example/map.xml"
        \\sitemap = true
        \\[Adult]
        \\[[Adult.site]]
        \\url = "https://adult.example/"
        \\[misc]
        \\[[misc.site]]
        \\url = "not a url"
        \\[[misc.site]]
        \\url = "http://m1.example/"
    ;
    const all = try tomlSeeds(a, text, null, null);
    try testing.expectEqual(@as(usize, 5), all.len); // the bad address is dropped
    const without_adult = try tomlSeeds(a, text, null, "adult, other");
    try testing.expectEqual(@as(usize, 4), without_adult.len);
    for (without_adult) |sd| try testing.expect(std.mem.indexOf(u8, sd.url, "adult.example") == null);
    const only = try tomlSeeds(a, text, "Computers", null);
    try testing.expectEqual(@as(usize, 3), only.len); // the section's two and the top-level [[site]]
    try testing.expect(only[2].sitemap);
    try testing.expectEqualStrings("https://c2.example/map.xml", only[2].url);
    try testing.expectError(error.InvalidToml, tomlSeeds(a, "[[site]\nurl =", null, null));
}

test "a crawl reads its seeds from a TOML file" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/a", .body = "<html><head><title>Seed A</title></head><body>from the toml file</body></html>" },
        .{ .path = "/b", .body = "<html><head><title>Seed B</title></head><body>skipped section</body></html>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ub: [2][96]u8 = undefined;
    const toml_text = try std.fmt.allocPrint(testing.allocator, "[good]\n[[good.site]]\nurl = \"{s}\"\n[Adult]\n[[Adult.site]]\nurl = \"{s}\"\n", .{ srv.url(&ub[0], "/a"), srv.url(&ub[1], "/b") });
    defer testing.allocator.free(toml_text);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "links.toml", .data = toml_text });
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(testing.io, "links.toml", &pbuf);
    const opts = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "dksearch-test/1.0 (+https://example.org/bot)" } },
        .{ .key = "seeds_file", .value = .{ .string = pbuf[0..n] } },
        .{ .key = "seeds_skip", .value = .{ .string = "adult" } },
    };
    var conn = try CrawlConnector.init(testing.allocator, testing.io, .{ .name = "web", .kind = "crawl", .options = &opts });
    defer conn.deinit();
    conn.delay_ms = 0;
    conn.timeout_s = 5;
    conn.workers = 1;
    conn.max_depth = 0;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expectEqualStrings("Seed A", got.titles.items[0]);
    try testing.expectEqual(@as(usize, 0), srv.count("/b")); // the left-out section is never requested
}

test "the proxy options are checked, and routing follows the network of the name" {
    var d: config.Diagnostic = .{};
    const base = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "mysearch/1.0 (+https://example.org/about)" } },
        .{ .key = "seeds_file", .value = .{ .string = "seeds.txt" } },
    };
    const good = base ++ [_]config.Option{ .{ .key = "tor_socks", .value = .{ .string = "127.0.0.1:9050" } }, .{ .key = "i2p_proxy", .value = .{ .string = "127.0.0.1:4444" } }, .{ .key = "hidden_links", .value = .{ .boolean = true } } };
    try validate(.{ .name = "c", .kind = "crawl", .options = &good }, &d);
    const bad = base ++ [_]config.Option{.{ .key = "tor_socks", .value = .{ .string = "tor.example:9050" } }};
    try testing.expectError(error.InvalidValue, validate(.{ .name = "c", .kind = "crawl", .options = &bad }, &d));
    try testing.expectEqualStrings("source[c].tor_socks", d.key());
    var c = try CrawlConnector.init(testing.allocator, testing.io, .{ .name = "c", .kind = "crawl", .options = &good });
    defer c.deinit();
    try testing.expect(c.routeFor("example.org").? == .direct);
    try testing.expect(c.routeFor("abcdefghijklmnopqrstuvwxyz234567abcdefghijklmnopqrstuvwx.onion").? == .tor);
    try testing.expect(c.routeFor("x.onion") == null); // not a version 3 address: never contacted
    try testing.expect(c.routeFor("expyuzz4wqqyqhjn.onion") == null);
    try testing.expect(c.routeFor("x.i2p").? == .i2p);
    c.i2p = null;
    try testing.expect(c.routeFor("x.i2p") == null);
}

test "addresses in private ranges are recognised in both IP versions, including IPv4 mapped into IPv6" {
    const Ip = std.Io.net.IpAddress;
    const private = [_][]const u8{ "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "198.18.0.1", "192.0.2.5", "203.0.113.9", "::1", "::", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:192.168.0.1", "2001:db8::1" };
    for (private) |t| try testing.expect(addressIsPrivate(try Ip.parse(t, 80)));
    const public = [_][]const u8{ "8.8.8.8", "1.1.1.1", "93.184.216.34", "172.32.0.1", "172.15.0.1", "100.63.0.1", "100.128.0.1", "2606:4700:4700::1111", "2a00:1450:4001::1", "::ffff:8.8.8.8" };
    for (public) |t| try testing.expect(!addressIsPrivate(try Ip.parse(t, 80)));
    // A name that the system resolves to the loopback address is private whatever it is called.
    try testing.expect(resolvesToPrivate(testing.io, "localhost"));
}

test "pages at the depth limit are asked for conditionally on the next run, and a 304 is not stored again" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/a", .body = "<p>stable page</p>", .etag = "\"v1\"" },
        .{ .path = "/b", .body = "<p>no validator page</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [2][96]u8 = undefined;
    const seeds = try std.fmt.allocPrint(testing.allocator, "{s}\n{s}\n", .{ srv.url(&b[0], "/a"), srv.url(&b[1], "/b") });
    defer testing.allocator.free(seeds);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "seeds.txt", .data = seeds });
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(testing.io, "seeds.txt", &pbuf);
    const seeds_path = try testing.allocator.dupe(u8, pbuf[0..n]);
    defer testing.allocator.free(seeds_path);
    const vpath = try std.fmt.allocPrint(testing.allocator, "{s}.validators", .{seeds_path});
    defer testing.allocator.free(vpath);
    const opts = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "dksearch-test/1.0 (+https://example.org/bot)" } },
        .{ .key = "seeds_file", .value = .{ .string = seeds_path } },
        .{ .key = "validators_file", .value = .{ .string = vpath } },
    };
    var conn = try CrawlConnector.init(testing.allocator, testing.io, .{ .name = "web", .kind = "crawl", .options = &opts });
    defer conn.deinit();
    conn.delay_ms = 0;
    conn.timeout_s = 5;
    conn.workers = 1;
    conn.max_depth = 0; // the listed pages only: every one is at the limit

    var first: Collect = .{};
    defer first.deinit();
    var ctl1: api.Control = .{};
    _ = try conn.connector().run(first.sink(), &ctl1, null);
    try testing.expectEqual(@as(usize, 2), first.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.conditional);
    // Until the documents are stored, nothing learned about them counts.
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "seeds.txt.validators", .{}));
    conn.connector().committed();
    const saved = try tmp.dir.readFileAlloc(testing.io, "seeds.txt.validators", testing.allocator, .limited(4096));
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.indexOf(u8, saved, "/a\t\"v1\"\t") != null);
    try testing.expect(std.mem.indexOf(u8, saved, "/b\t") == null); // nothing to ask with

    // Again: /a is asked conditionally and answered 304 (not submitted); /b has no validator and is fetched in full.
    var second: Collect = .{};
    defer second.deinit();
    var ctl2: api.Control = .{};
    _ = try conn.connector().run(second.sink(), &ctl2, null);
    try testing.expectEqual(@as(usize, 1), srv.conditional);
    try testing.expectEqual(@as(usize, 1), second.ids.items.len);
    try testing.expectEqualStrings("no validator page", second.texts.items[0]);
    // The validators survive a run that did not change them.
    const again = try tmp.dir.readFileAlloc(testing.io, "seeds.txt.validators", testing.allocator, .limited(4096));
    defer testing.allocator.free(again);
    try testing.expect(std.mem.indexOf(u8, again, "/a\t\"v1\"\t") != null);
}

test "same-site redirects are followed, other sites are not, loops end" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404, .body = "" },
        .{ .path = "/old", .status = 301, .location = "/new", .body = "" },
        .{ .path = "/new", .body = "<p>moved here</p>" },
        .{ .path = "/away", .status = 302, .location = "http://elsewhere.invalid/x", .body = "" },
        .{ .path = "/loop", .status = 302, .location = "/loop", .body = "" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [3][96]u8 = undefined;
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    for ([_][]const u8{ "/old", "/away", "/loop" }, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();

    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expect(std.mem.endsWith(u8, got.ids.items[0], "/new")); // identified by the final URL
    try testing.expectEqual(@as(u64, 2), ctl.rejected.load(.monotonic));
    try testing.expectEqual(@as(usize, max_redirects + 1), srv.count("/loop")); // bounded
}

test "a robots.txt that cannot be read disallows the host; an unreachable site is Offline" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 503, .body = "" },
        .{ .path = "/a", .body = "<p>x</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    var conn = try testConnector(&tmp, srv.url(&b, "/a"), "t/1");
    defer conn.deinit();
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 0), got.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.count("/a"));

    // Nothing listens on a port we just released.
    var dead = try (try net.IpAddress.parseIp4("127.0.0.1", 0)).listen(testing.io, .{ .reuse_address = true });
    const port = dead.socket.address.getPort();
    dead.deinit(testing.io);
    var url_buf: [64]u8 = undefined;
    var conn2 = try testConnector(&tmp, try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port}), "t/1");
    defer conn2.deinit();
    var ctl2: api.Control = .{};
    try testing.expectError(error.Offline, conn2.connector().run(got.sink(), &ctl2, null));
}

test "oversized pages and stalled servers are refused within bounds" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/big", .body = big_body },
        .{ .path = "/slow", .body = "<p>late</p>", .stall_ms = 5000 },
        .{ .path = "/ok", .body = "<p>fine</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [3][96]u8 = undefined;
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    for ([_][]const u8{ "/big", "/ok", "/slow" }, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.max_page_bytes = 1000;
    conn.timeout_s = 1;

    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const t0 = Io.Timestamp.now(testing.io, .awake);
    _ = try conn.connector().run(got.sink(), &ctl, null);
    const took_ms = @divTrunc(t0.durationTo(Io.Timestamp.now(testing.io, .awake)).nanoseconds, std.time.ns_per_ms);
    try testing.expect(took_ms < 4000);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expectEqualStrings("fine", got.texts.items[0]);
    try testing.expectEqual(@as(u64, 2), ctl.rejected.load(.monotonic));
}

test "seeds on different hosts are crawled at the same time, and the resume position stays valid" {
    // Four servers that each need 500 ms for their page: in a row that is two seconds, at once about half a second.
    var srvs: [4]TestServer = undefined;
    var started: usize = 0;
    defer for (srvs[0..started]) |*sv| sv.stop();
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    var bufs: [4][96]u8 = undefined;
    for (&srvs, 0..) |*sv, i| {
        try sv.start(&.{
            .{ .path = "/robots.txt", .status = 404 },
            .{ .path = "/page", .body = "<p>page body</p>", .stall_ms = 500 },
        });
        started += 1;
        try seeds.print(testing.allocator, "{s}\n", .{sv.url(&bufs[i], "/page")});
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.workers = 4;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const t0 = Io.Timestamp.now(testing.io, .awake);
    const out = try conn.connector().run(got.sink(), &ctl, null);
    const took_ms = @divTrunc(t0.durationTo(Io.Timestamp.now(testing.io, .awake)).nanoseconds, std.time.ns_per_ms);
    try testing.expect(!out.interrupted);
    try testing.expectEqual(@as(usize, 4), got.ids.items.len);
    try testing.expect(took_ms < 1400); // not the two seconds of a crawl one page at a time

    // A run stopped part-way reports the last seed before which every seed is finished, never one that is not.
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    ctl2.cancel();
    const cut = try conn.connector().run(got2.sink(), &ctl2, null);
    try testing.expect(cut.interrupted);
    try testing.expect(cut.checkpoint == null);
}

test "a window is crawled breadth-first: every seed's first page before any seed's second" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/a", .body = "<p>seed a</p><a href=\"/a1\">x</a>" },
        .{ .path = "/a1", .body = "<p>a one</p>" },
        .{ .path = "/b", .body = "<p>seed b</p><a href=\"/b1\">x</a>" },
        .{ .path = "/b1", .body = "<p>b one</p>" },
        .{ .path = "/c", .body = "<p>seed c</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [3][96]u8 = undefined;
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    for ([_][]const u8{ "/a", "/b", "/c" }, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.max_depth = 1;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 5), got.texts.items.len);
    // The three seeds first, then what they link to: not seed a and its page before seed b.
    try testing.expect(std.mem.startsWith(u8, got.texts.items[0], "seed a"));
    try testing.expect(std.mem.startsWith(u8, got.texts.items[1], "seed b"));
    try testing.expect(std.mem.startsWith(u8, got.texts.items[2], "seed c"));
    try testing.expect(std.mem.startsWith(u8, got.texts.items[3], "a one"));
    try testing.expect(std.mem.startsWith(u8, got.texts.items[4], "b one"));
}

test "requests to one host are spaced by the delay" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .body = "User-agent: *\nAllow: /\n", .content_type = "text/plain" },
        .{ .path = "/1", .body = "<p>one</p>" },
        .{ .path = "/2", .body = "<p>two</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [2][96]u8 = undefined;
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    for ([_][]const u8{ "/1", "/2" }, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.delay_ms = 300;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    // robots.txt, /1, /2: consecutive requests at least ~300 ms apart.
    try testing.expectEqual(@as(usize, 3), srv.times.items.len);
    for (1..3) |i| {
        const gap_ms = @divTrunc(srv.times.items[i] - srv.times.items[i - 1], std.time.ns_per_ms);
        try testing.expect(gap_ms >= 250);
    }
}

test "cancelling stops the run and reports where to resume" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/1", .body = "<p>one</p>" },
        .{ .path = "/2", .body = "<p>two</p>" },
        .{ .path = "/3", .body = "<p>three</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [3][96]u8 = undefined;
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    for ([_][]const u8{ "/1", "/2", "/3" }, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.window = 1; // each seed is its own window, so the resume position moves after every seed

    // Cancel from inside the sink after the first page.
    const Stopper = struct {
        inner: *Collect,
        ctl: *api.Control,
        fn submit(ptr: *anyopaque, d: doc.Document) api.Sink.Error!void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            try Collect.submit(s.inner, d);
            s.ctl.cancel();
        }
    };
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    var st: Stopper = .{ .inner = &got, .ctl = &ctl };
    const out = try conn.connector().run(.{ .ptr = &st, .vtable = &.{ .submit = Stopper.submit } }, &ctl, null);
    try testing.expect(out.interrupted);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);

    // Resuming from the checkpoint continues after the first seed.
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    _ = try conn.connector().run(got2.sink(), &ctl2, out.checkpoint);
    try testing.expectEqual(@as(usize, 2), got2.ids.items.len);
    try testing.expect(std.mem.endsWith(u8, got2.ids.items[0], "/2"));
}

/// Runs a crawl of `seeds` against `srv` and returns what was stored.
fn crawlWith(srv: *TestServer, tmp: *testing.TmpDir, seeds_text: []const u8, depth: u32, pages: u32, got: *Collect, ctl: *api.Control) !void {
    var conn = try testConnector(tmp, seeds_text, "t/1");
    defer conn.deinit();
    conn.max_depth = depth;
    conn.max_pages = pages;
    _ = srv;
    _ = try conn.connector().run(got.sink(), ctl, null);
}

fn hasId(got: *const Collect, suffix: []const u8) bool {
    for (got.ids.items) |id| if (std.mem.endsWith(u8, id, suffix)) return true;
    return false;
}

const site_routes = [_]Route{
    .{ .path = "/robots.txt", .status = 404 },
    .{ .path = "/", .body = "<title>Home</title><p>home</p><a href=\"/a\">a</a> <a href=\"b.html\">b</a> <a href=\"http://elsewhere.invalid/x\">out</a> <a href=\"/pic.png\">pic</a> <a rel=\"nofollow\" href=\"/nofollow\">nf</a> <a href=\"/a#frag\">again</a> <a href=\"mailto:x@y\">mail</a>" },
    .{ .path = "/a", .body = "<p>page a</p><a href=\"/\">home</a><a href=\"/deep1\">d1</a>" },
    .{ .path = "/b.html", .body = "<p>page b</p>" },
    .{ .path = "/deep1", .body = "<p>deep one</p><a href=\"/deep2\">d2</a>" },
    .{ .path = "/deep2", .body = "<p>deep two</p><a href=\"/deep3\">d3</a>" },
    .{ .path = "/deep3", .body = "<p>deep three</p>" },
    .{ .path = "/nofollow", .body = "<p>should not be fetched</p>" },
    .{ .path = "/noindex", .body = "<meta name=\"robots\" content=\"noindex\"><p>hidden</p><a href=\"/visible\">v</a>" },
    .{ .path = "/visible", .body = "<p>visible</p>" },
};

test "links are followed on the same site, to the depth limit, each page once" {
    var srv: TestServer = undefined;
    try srv.start(&site_routes);
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    const seed = srv.url(&b, "/");

    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, seed, 2, 100, &got, &ctl);
    // Depth 2 from "/": a and b.html (1), deep1 (2); not deep2. No cycles, no
    // binaries, no nofollow, no other site, no mail links.
    try testing.expectEqual(@as(usize, 4), got.ids.items.len);
    try testing.expect(hasId(&got, "/a") and hasId(&got, "/b.html") and hasId(&got, "/deep1"));
    try testing.expectEqual(@as(usize, 1), srv.count("/a")); // linked twice, fetched once
    try testing.expectEqual(@as(usize, 1), srv.count("/")); // linked back to, fetched once
    try testing.expectEqual(@as(usize, 0), srv.count("/deep2"));
    try testing.expectEqual(@as(usize, 0), srv.count("/pic.png"));
    try testing.expectEqual(@as(usize, 0), srv.count("/nofollow"));
    try testing.expectEqual(@as(usize, 1), srv.count("/robots.txt"));
}

test "depth 0 fetches only the seeds; the page budget stops a run" {
    var srv: TestServer = undefined;
    try srv.start(&site_routes);
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    const seed = srv.url(&b, "/");

    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, seed, 0, 100, &got, &ctl);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);

    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    try crawlWith(&srv, &tmp, seed, 10, 3, &got2, &ctl2);
    try testing.expectEqual(@as(usize, 3), got2.ids.items.len); // "/", then two of its links
}

test "noindex pages are not stored but their links are followed" {
    var srv: TestServer = undefined;
    try srv.start(&site_routes);
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, srv.url(&b, "/noindex"), 3, 100, &got, &ctl);
    try testing.expect(!hasId(&got, "/noindex"));
    try testing.expect(hasId(&got, "/visible"));
}

test "robots.txt applies to followed links too" {
    var routes = site_routes;
    routes[0] = .{ .path = "/robots.txt", .content_type = "text/plain", .body = "User-agent: *\nDisallow: /deep\n" };
    var srv: TestServer = undefined;
    try srv.start(&routes);
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, srv.url(&b, "/"), 5, 100, &got, &ctl);
    try testing.expectEqual(@as(usize, 0), srv.count("/deep1"));
    try testing.expect(hasId(&got, "/a"));
}

test "a source that ignores robots.txt is never asked faster than once in five seconds" {
    const Case = struct { ignore: bool, delay: ?i64, want: u32 };
    for ([_]Case{
        .{ .ignore = false, .delay = null, .want = default_delay_ms },
        .{ .ignore = false, .delay = 100, .want = 100 },
        .{ .ignore = true, .delay = null, .want = ignored_robots_delay_ms },
        .{ .ignore = true, .delay = 100, .want = ignored_robots_delay_ms },
        .{ .ignore = true, .delay = 20_000, .want = 20_000 },
    }) |c| try testing.expectEqual(c.want, spacing(c.delay, c.ignore));
}

test "ignore_robots fetches what robots.txt disallows and still keeps its crawl delay" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .content_type = "text/plain", .body = "User-agent: *\nDisallow: /\nCrawl-delay: 1\n" },
        .{ .path = "/a", .body = "<p>first</p>" },
        .{ .path = "/b", .body = "<p>second</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [2][96]u8 = undefined;
    var seeds: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&seeds, "{s}\n{s}\n", .{ srv.url(&b[0], "/a"), srv.url(&b[1], "/b") });
    var conn = try testConnector(&tmp, text, "dksearch-test/1.0");
    defer conn.deinit();
    try testing.expect(!conn.ignore_robots); // off unless the source asks
    conn.ignore_robots = true;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const started = Io.Timestamp.now(testing.io, .awake);
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    try testing.expectEqual(@as(usize, 1), srv.count("/robots.txt"));
    try testing.expect(started.durationTo(Io.Timestamp.now(testing.io, .awake)).nanoseconds >= 900 * std.time.ns_per_ms);

    const opts = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "dksearch-test/1.0" } },
        .{ .key = "seeds_file", .value = .{ .string = "/nonexistent" } },
        .{ .key = "ignore_robots", .value = .{ .boolean = true } },
    };
    const source: config.Source = .{ .name = "web", .kind = "crawl", .options = &opts };
    var diag: config.Diagnostic = .{};
    try validate(source, &diag);
    var from_config = try CrawlConnector.init(testing.allocator, testing.io, source);
    defer from_config.deinit();
    try testing.expect(from_config.ignore_robots);
}

test "sitemaps and sitemap indexes list pages, only for their own site" {
    var srv: TestServer = undefined;
    var index_buf: [400]u8 = undefined;
    var map_buf: [600]u8 = undefined;
    try srv.open();
    const index = try std.fmt.bufPrint(&index_buf, "<?xml version=\"1.0\"?><sitemapindex xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\"><sitemap><loc>http://127.0.0.1:{d}/map1.xml</loc></sitemap><sitemap><loc>/map2.xml.gz</loc></sitemap></sitemapindex>", .{srv.port});
    const map = try std.fmt.bufPrint(&map_buf, "<?xml version=\"1.0\"?><urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\"><url><loc>http://127.0.0.1:{d}/p1</loc></url><url><loc>/p2</loc></url><url><loc>http://elsewhere.invalid/p3</loc></url></urlset>", .{srv.port});
    try srv.serve(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/index.xml", .content_type = "application/xml", .body = index },
        .{ .path = "/map1.xml", .content_type = "application/xml", .body = map },
        .{ .path = "/p1", .body = "<p>one</p><a href=\"/linked\">l</a>" },
        .{ .path = "/p2", .body = "<p>two</p>" },
        .{ .path = "/linked", .body = "<p>not wanted: sitemap pages follow no links</p>" },
        .{ .path = "/bad.xml", .content_type = "application/xml", .body = "<urlset><url><loc>http://x" },
    });
    defer srv.stop();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    var line: [140]u8 = undefined;
    const seed = try std.fmt.bufPrint(&line, "sitemap {s}\n", .{srv.url(&b, "/index.xml")});
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, seed, 3, 100, &got, &ctl);
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    try testing.expect(hasId(&got, "/p1") and hasId(&got, "/p2"));
    try testing.expectEqual(@as(usize, 0), srv.count("/linked"));
    try testing.expectEqual(@as(usize, 1), srv.count("/map2.xml.gz")); // asked for, not there
    try testing.expect(ctl.rejected.load(.monotonic) >= 1);

    // A malformed sitemap is skipped, not fatal.
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    const seed2 = try std.fmt.bufPrint(&line, "sitemap {s}\n", .{srv.url(&b, "/bad.xml")});
    try crawlWith(&srv, &tmp, seed2, 3, 100, &got2, &ctl2);
    try testing.expectEqual(@as(usize, 0), got2.ids.items.len);
}

test "private and local hosts are recognised" {
    for ([_][]const u8{ "localhost", "LOCALHOST.", "printer.local", "nas", "router.lan", "10.1.2.3", "127.0.0.1", "192.168.0.9", "172.16.5.5", "172.31.255.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "[::1]", "[fe80::1]", "2130706433", "0x7f.0.0.1", "127.1", "1.2.3", "service.internal", "a.localhost" }) |h| {
        errdefer std.debug.print("should be private: {s}\n", .{h});
        try testing.expect(isPrivateHost(h));
    }
    for ([_][]const u8{ "example.org", "www.example.co.uk", "8.8.8.8", "172.32.0.1", "172.15.0.1", "100.63.0.1", "93.184.216.34", "xn--bcher-kva.example", "a.b.c.d.example" }) |h| {
        errdefer std.debug.print("should be public: {s}\n", .{h});
        try testing.expect(!isPrivateHost(h));
    }
}

test "links to other sites are followed only when asked, and never to private addresses by default" {
    var other: TestServer = undefined;
    other.openAt("127.0.0.2") catch return error.SkipZigTest;
    try other.serve(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/x", .body = "<p>on the other site</p>" },
    });
    defer other.stop();

    var origin: TestServer = undefined;
    try origin.open();
    var link_buf: [128]u8 = undefined;
    var page_buf: [400]u8 = undefined;
    const link = other.urlAt(&link_buf, "127.0.0.2", "/x");
    const page = try std.fmt.bufPrint(&page_buf, "<p>start</p><a href=\"{s}\">elsewhere</a><a href=\"/mine\">mine</a>", .{link});
    try origin.serve(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/", .body = page },
        .{ .path = "/mine", .body = "<p>same site</p>" },
    });
    defer origin.stop();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    const seed = origin.url(&b, "/");

    // Default: the other site is left alone.
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&origin, &tmp, seed, 3, 100, &got, &ctl);
    try testing.expect(hasId(&got, "/mine") and !hasId(&got, "/x"));
    try testing.expectEqual(@as(usize, 0), other.count("/x"));

    // follow_external alone still refuses a private (here loopback) address.
    {
        var conn = try testConnector(&tmp, seed, "t/1");
        defer conn.deinit();
        conn.follow_external = true;
        var g: Collect = .{};
        defer g.deinit();
        var c: api.Control = .{};
        _ = try conn.connector().run(g.sink(), &c, null);
        try testing.expect(!hasId(&g, "/x"));
        try testing.expectEqual(@as(usize, 0), other.count("/x"));
    }

    // With both options it goes there, after asking that site's robots.txt.
    {
        var conn = try testConnector(&tmp, seed, "t/1");
        defer conn.deinit();
        conn.follow_external = true;
        conn.allow_private = true;
        var g: Collect = .{};
        defer g.deinit();
        var c: api.Control = .{};
        _ = try conn.connector().run(g.sink(), &c, null);
        try testing.expect(hasId(&g, "/x") and hasId(&g, "/mine"));
        try testing.expectEqual(@as(usize, 1), other.count("/robots.txt"));
    }

    // max_hosts bounds how many sites one run talks to.
    {
        var conn = try testConnector(&tmp, seed, "t/1");
        defer conn.deinit();
        conn.follow_external = true;
        conn.allow_private = true;
        conn.max_hosts = 1;
        var g: Collect = .{};
        defer g.deinit();
        var c: api.Control = .{};
        _ = try conn.connector().run(g.sink(), &c, null);
        try testing.expect(hasId(&g, "/mine") and !hasId(&g, "/x"));
    }
}

test "sites you list are never cut off by max_hosts; only discovered sites count" {
    var a_srv: TestServer = undefined;
    try a_srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/p", .body = "<p>on the first site</p>" },
    });
    defer a_srv.stop();
    var b_srv: TestServer = undefined;
    b_srv.openAt("127.0.0.2") catch return error.SkipZigTest;
    try b_srv.serve(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/q", .body = "<p>on the second site</p>" },
    });
    defer b_srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [96]u8 = undefined;
    var b2: [96]u8 = undefined;
    var seeds: [200]u8 = undefined;
    const text = try std.fmt.bufPrint(&seeds, "{s}\n{s}\n", .{ a_srv.url(&b1, "/p"), b_srv.urlAt(&b2, "127.0.0.2", "/q") });
    var conn = try testConnector(&tmp, text, "t/1");
    defer conn.deinit();
    conn.max_hosts = 1; // two different sites are listed, so both must be fetched
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    try testing.expectEqual(@as(u64, 0), ctl.rejected.load(.monotonic));
}

test "a redirect to another site needs follow_external too" {
    var other: TestServer = undefined;
    other.openAt("127.0.0.2") catch return error.SkipZigTest;
    try other.serve(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/landing", .body = "<p>landed</p>" },
    });
    defer other.stop();
    var origin: TestServer = undefined;
    try origin.open();
    var loc_buf: [128]u8 = undefined;
    try origin.serve(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/go", .status = 301, .location = other.urlAt(&loc_buf, "127.0.0.2", "/landing"), .body = "" },
    });
    defer origin.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    const seed = origin.url(&b, "/go");
    {
        var conn = try testConnector(&tmp, seed, "t/1");
        defer conn.deinit();
        var g: Collect = .{};
        defer g.deinit();
        var c: api.Control = .{};
        _ = try conn.connector().run(g.sink(), &c, null);
        try testing.expectEqual(@as(usize, 0), g.ids.items.len);
    }
    {
        var conn = try testConnector(&tmp, seed, "t/1");
        defer conn.deinit();
        conn.follow_external = true;
        conn.allow_private = true;
        var g: Collect = .{};
        defer g.deinit();
        var c: api.Control = .{};
        _ = try conn.connector().run(g.sink(), &c, null);
        try testing.expectEqual(@as(usize, 1), g.ids.items.len);
        try testing.expect(hasId(&g, "/landing"));
    }
}

test "gzip-compressed sitemaps are read, and a decompression bomb is refused" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .status = 404 },
        .{ .path = "/s.xml.gz", .content_type = "application/gzip", .body = @embedFile("testdata/crawl/sitemap.xml.gz") },
        .{ .path = "/bomb.xml.gz", .content_type = "application/gzip", .body = @embedFile("testdata/crawl/bomb.xml.gz") },
        .{ .path = "/gz1", .body = "<p>gz one</p>" },
        .{ .path = "/gz2", .body = "<p>gz two</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    var line: [140]u8 = undefined;

    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, try std.fmt.bufPrint(&line, "sitemap {s}\n", .{srv.url(&b, "/s.xml.gz")}), 0, 100, &got, &ctl);
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    try testing.expect(hasId(&got, "/gz1") and hasId(&got, "/gz2"));

    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    try crawlWith(&srv, &tmp, try std.fmt.bufPrint(&line, "sitemap {s}\n", .{srv.url(&b, "/bomb.xml.gz")}), 0, 100, &got2, &ctl2);
    try testing.expectEqual(@as(usize, 0), got2.ids.items.len);
    try testing.expect(ctl2.rejected.load(.monotonic) >= 1);
}

// ------------------------------------------------------------- politeness and the report

/// Crawls `paths` of the test server (depth 0) and returns the report file the run wrote.
fn reportFor(srv: *TestServer, tmp: *testing.TmpDir, paths: []const []const u8, got: *Collect, ctl: *api.Control) ![]u8 {
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    var b: [8][96]u8 = undefined;
    for (paths, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.backoff_ms = 20;
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    conn.report_file = try std.fmt.allocPrint(testing.allocator, "{s}/report.tsv", .{dir});
    _ = try conn.connector().run(got.sink(), ctl, null);
    return tmp.dir.readFileAlloc(testing.io, "report.tsv", testing.allocator, .limited(1 << 20));
}

test "Retry-After is read as seconds; anything else is left to the backoff" {
    try testing.expectEqual(@as(?u64, 5), parseRetryAfter("5"));
    try testing.expectEqual(@as(?u64, 120), parseRetryAfter(" 120 "));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 2026 07:28:00 GMT"));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter(null));
}

test "a site that refuses with 429 is slowed down for, asked again, and then answers; the report says so" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/a", .body = "<html><title>A</title><p>after the pause</p></html>", .refuse_first = 2, .retry_after = "0" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const report = try reportFor(&srv, &tmp, &.{"/a"}, &got, &ctl);
    defer testing.allocator.free(report);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expectEqual(@as(usize, 3), srv.count("/a")); // refused twice, answered the third time
    try testing.expect(std.mem.indexOf(u8, report, "# crawl report of web") != null);
    try testing.expect(std.mem.indexOf(u8, report, "127.0.0.1\t1\t1\t0\t0\t0\t0\t0\t0\t0\t2\t429\t0\trate limited (429/503): slowed down") != null);
}

test "a site that keeps refusing is given up on after three tries; one that asks to be left alone is not asked again" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/always", .body = "x", .refuse_first = 100, .retry_after = "0" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const report = try reportFor(&srv, &tmp, &.{"/always"}, &got, &ctl);
    defer testing.allocator.free(report);
    try testing.expectEqual(@as(usize, 0), got.ids.items.len);
    try testing.expectEqual(@as(usize, 3), srv.count("/always"));
    try testing.expect(std.mem.indexOf(u8, report, "rate limited (429)") != null);

    var srv2: TestServer = undefined;
    try srv2.start(&.{
        .{ .path = "/long", .body = "x", .refuse_first = 100, .retry_after = "9999" },
        .{ .path = "/next", .body = "<p>next</p>" },
    });
    defer srv2.stop();
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    const report2 = try reportFor(&srv2, &tmp2, &.{ "/long", "/next" }, &got2, &ctl2);
    defer testing.allocator.free(report2);
    try testing.expectEqual(@as(usize, 1), srv2.count("/long")); // asked once
    try testing.expectEqual(@as(usize, 0), srv2.count("/next")); // the site was given up for the run
    try testing.expectEqual(@as(usize, 0), got2.ids.items.len);
    try testing.expect(std.mem.indexOf(u8, report2, "asks to be left alone") != null);
}

test "a site that refuses over and over is given up on after a few refusals, not asked for every queued page" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/p1", .body = "x", .refuse_first = 1000, .retry_after = "0" },
        .{ .path = "/p2", .body = "x", .refuse_first = 1000, .retry_after = "0" },
        .{ .path = "/p3", .body = "x", .refuse_first = 1000, .retry_after = "0" },
        .{ .path = "/p4", .body = "x", .refuse_first = 1000, .retry_after = "0" },
        .{ .path = "/p5", .body = "x", .refuse_first = 1000, .retry_after = "0" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const report = try reportFor(&srv, &tmp, &.{ "/p1", "/p2", "/p3", "/p4", "/p5" }, &got, &ctl);
    defer testing.allocator.free(report);
    const total = srv.count("/p1") + srv.count("/p2") + srv.count("/p3") + srv.count("/p4") + srv.count("/p5");
    try testing.expect(total <= max_refusal_run); // three tries for the first page, three for the second, then given up
    try testing.expectEqual(@as(usize, 0), srv.count("/p5"));
    try testing.expectEqual(@as(usize, 0), got.ids.items.len);
}

test "max_pages_per_host: a site gets that many requests in a run and the rest of its pages are skipped" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/q1", .body = "<p>one</p>" },
        .{ .path = "/q2", .body = "<p>two</p>" },
        .{ .path = "/q3", .body = "<p>three</p>" },
        .{ .path = "/q4", .body = "<p>four</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    var b: [4][96]u8 = undefined;
    for ([_][]const u8{ "/q1", "/q2", "/q3", "/q4" }, 0..) |p, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], p)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.max_pages_per_host = 2;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.count("/q3") + srv.count("/q4"));
}

test "a site waiting out its delay does not hold up another site's page" {
    var slow: TestServer = undefined;
    try slow.start(&.{ .{ .path = "/robots.txt", .status = 404 }, .{ .path = "/a1", .body = "<p>a1</p>" }, .{ .path = "/a2", .body = "<p>a2</p>" }, .{ .path = "/a3", .body = "<p>a3</p>" } });
    defer slow.stop();
    var other: TestServer = undefined;
    try other.start(&.{ .{ .path = "/robots.txt", .status = 404 }, .{ .path = "/b1", .body = "<p>b1</p>" } });
    defer other.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    var b: [4][96]u8 = undefined;
    for ([_][]const u8{ "/a1", "/a2", "/a3" }, 0..) |path, i| try seeds.print(testing.allocator, "{s}\n", .{slow.url(&b[i], path)});
    try seeds.print(testing.allocator, "{s}\n", .{other.url(&b[3], "/b1")});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.delay_ms = 300;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 4), got.ids.items.len);
    // The other site's page did not wait behind the two delays of the first.
    try testing.expect(std.mem.endsWith(u8, got.ids.items[1], "/b1"));
}

test "pages a full site refuses do not use up max_pages, and running out before every seed is not finished" {
    var srv: TestServer = undefined;
    try srv.start(&.{ .{ .path = "/robots.txt", .status = 404 }, .{ .path = "/a1", .body = "<p>a1</p>" }, .{ .path = "/a2", .body = "<p>a2</p>" }, .{ .path = "/a3", .body = "<p>a3</p>" } });
    defer srv.stop();
    var other: TestServer = undefined;
    try other.start(&.{ .{ .path = "/robots.txt", .status = 404 }, .{ .path = "/b1", .body = "<p>b1</p>" }, .{ .path = "/b2", .body = "<p>b2</p>" } });
    defer other.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var seeds: std.ArrayList(u8) = .empty;
    defer seeds.deinit(testing.allocator);
    var b: [5][96]u8 = undefined;
    for ([_][]const u8{ "/a1", "/a2", "/a3" }, 0..) |path, i| try seeds.print(testing.allocator, "{s}\n", .{srv.url(&b[i], path)});
    for ([_][]const u8{ "/b1", "/b2" }, 3..) |path, i| try seeds.print(testing.allocator, "{s}\n", .{other.url(&b[i], path)});
    var conn = try testConnector(&tmp, seeds.items, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.window = 1;
    conn.max_pages_per_host = 1;
    conn.max_pages = 2;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const all = try conn.connector().run(got.sink(), &ctl, null);
    // a1 and b1: the two refused pages of the first site cost nothing.
    try testing.expectEqual(@as(usize, 2), got.ids.items.len);
    try testing.expectEqual(@as(usize, 1), other.count("/b1"));
    // b2 is refused by its site, so the last seed was reached.
    try testing.expect(!all.interrupted);

    conn.max_pages = 1;
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    const short = try conn.connector().run(got2.sink(), &ctl2, null);
    try testing.expect(short.interrupted);
    try testing.expect(short.checkpoint != null);
}

test "the report tells a blocked site (403), a robots.txt refusal and a good site apart" {
    var srv: TestServer = undefined;
    try srv.start(&.{.{ .path = "/blocked", .status = 403, .body = "Just a moment..." }});
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    const report = try reportFor(&srv, &tmp, &.{"/blocked"}, &got, &ctl);
    defer testing.allocator.free(report);
    try testing.expect(std.mem.indexOf(u8, report, "blocked by the site (403)") != null);

    var srv2: TestServer = undefined;
    try srv2.start(&.{ .{ .path = "/robots.txt", .content_type = "text/plain", .body = "User-agent: *\nDisallow: /\n" }, .{ .path = "/x", .body = "<p>x</p>" } });
    defer srv2.stop();
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    const report2 = try reportFor(&srv2, &tmp2, &.{"/x"}, &got2, &ctl2);
    defer testing.allocator.free(report2);
    try testing.expect(std.mem.indexOf(u8, report2, "robots.txt disallows it") != null);

    try testing.expectEqualStrings("ok", verdictOf(.{ .fetched = 5, .stored = 5 }));
    try testing.expectEqualStrings("unreachable or certificate error", verdictOf(.{ .network = 3 }));
}

test "the report file's name follows the validators file unless one is given" {
    var opts = [_]config.Option{
        .{ .key = "validators_file", .value = .{ .string = "/var/lib/x/curated.validators" } },
    };
    const p = try reportPathOf(testing.allocator, .{ .name = "w", .kind = "crawl", .options = &opts }).?;
    defer testing.allocator.free(p);
    try testing.expectEqualStrings("/var/lib/x/curated.validators.report.tsv", p);
    var opts2 = [_]config.Option{ .{ .key = "report_file", .value = .{ .string = "/tmp/r.tsv" } }, .{ .key = "validators_file", .value = .{ .string = "/v" } } };
    const p2 = try reportPathOf(testing.allocator, .{ .name = "w", .kind = "crawl", .options = &opts2 }).?;
    defer testing.allocator.free(p2);
    try testing.expectEqualStrings("/tmp/r.tsv", p2);
    try testing.expect(reportPathOf(testing.allocator, .{ .name = "w", .kind = "crawl", .options = &.{} }) == null);
}

// ------------------------------------------------------------- the frontier

test "links are tidied (one page, one address), traps are not followed, and the top of a site comes first" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/", .body = "<a href=\"/deep/a/b/c\">d</a><a href=\"/top?utm_source=news\">t1</a><a href=\"/top?fbclid=abc\">t2</a><a href=\"/mid/x\">m</a>" ++
            "<a href=\"/search?q=linux\">s</a><a href=\"/x/x/x\">loop</a><a href=\"/wiki?action=edit\">e</a><a href=\"/ok#frag\">ok</a>" },
        .{ .path = "/top", .body = "<p>top</p>" },
        .{ .path = "/mid/x", .body = "<p>mid</p>" },
        .{ .path = "/deep/a/b/c", .body = "<p>deep</p>" },
        .{ .path = "/ok", .body = "<p>ok</p>" },
        .{ .path = "/search", .body = "<p>no</p>" },
        .{ .path = "/x/x/x", .body = "<p>no</p>" },
        .{ .path = "/wiki", .body = "<p>no</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [96]u8 = undefined;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, srv.url(&b, "/"), 1, 50, &got, &ctl);
    // One request for /top (both tracking variants are the same address), none for the traps.
    try testing.expectEqual(@as(usize, 1), srv.count("/top"));
    try testing.expectEqual(@as(usize, 0), srv.count("/search"));
    try testing.expectEqual(@as(usize, 0), srv.count("/x/x/x"));
    try testing.expectEqual(@as(usize, 0), srv.count("/wiki?action=edit"));
    try testing.expectEqual(@as(usize, 1), srv.count("/ok")); // the fragment is not part of the address
    try testing.expectEqual(@as(usize, 1), srv.count("/deep/a/b/c"));
    // Near the top first: /ok and /top (one segment) before /mid/x (two) before /deep/a/b/c (four).
    var order: std.ArrayList([]const u8) = .empty;
    defer order.deinit(testing.allocator);
    for (srv.paths.items) |pth| if (!std.mem.eql(u8, pth, "/robots.txt") and !std.mem.eql(u8, pth, "/")) try order.append(testing.allocator, pth);
    try testing.expect(order.items.len == 4);
    try testing.expectEqualStrings("/deep/a/b/c", order.items[3]);
    try testing.expectEqualStrings("/mid/x", order.items[2]);
}

test "the sitemaps a robots.txt names are taken for a listed site when asked for, and not otherwise" {
    var srv: TestServer = undefined;
    try srv.open();
    defer srv.stop();
    var rb: [160]u8 = undefined;
    const robots_txt = try std.fmt.bufPrint(&rb, "User-agent: *\nAllow: /\nSitemap: http://127.0.0.1:{d}/sm.xml\n", .{srv.port});
    var sb: [400]u8 = undefined;
    const sitemap = try std.fmt.bufPrint(&sb, "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\"><url><loc>http://127.0.0.1:{d}/p1</loc></url><url><loc>http://127.0.0.1:{d}/p2?utm_source=x</loc></url><url><loc>http://127.0.0.1:{d}/search?q=trap</loc></url></urlset>", .{ srv.port, srv.port, srv.port });
    try srv.serve(&.{
        .{ .path = "/robots.txt", .content_type = "text/plain", .body = robots_txt },
        .{ .path = "/sm.xml", .content_type = "application/xml", .body = sitemap },
        .{ .path = "/", .body = "<p>home</p>" },
        .{ .path = "/p1", .body = "<p>one</p>" },
        .{ .path = "/p2", .body = "<p>two</p>" },
        .{ .path = "/search", .body = "<p>no</p>" },
    });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ub: [96]u8 = undefined;
    // Off by default: the home page only.
    var plain: Collect = .{};
    defer plain.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, srv.url(&ub, "/"), 1, 50, &plain, &ctl);
    try testing.expectEqual(@as(usize, 1), plain.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.count("/p1"));
    // On: the pages of the sitemap join the crawl (tidied, the trap left out).
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var conn = try testConnector(&tmp2, srv.url(&ub, "/"), "t/1");
    defer conn.deinit();
    conn.max_depth = 1;
    conn.max_pages = 50;
    conn.robots_sitemaps = true;
    var with: Collect = .{};
    defer with.deinit();
    var ctl2: api.Control = .{};
    _ = try conn.connector().run(with.sink(), &ctl2, null);
    try testing.expectEqual(@as(usize, 3), with.ids.items.len); // home, p1, p2
    try testing.expectEqual(@as(usize, 1), srv.count("/p1"));
    try testing.expectEqual(@as(usize, 1), srv.count("/p2"));
    try testing.expectEqual(@as(usize, 0), srv.count("/search"));
}

test "the feed a listed site's first page names brings in its newest entries, once, on its own site only; off by default" {
    var srv: TestServer = undefined;
    try srv.open();
    defer srv.stop();
    var fb: [600]u8 = undefined;
    const feed = try std.fmt.bufPrint(&fb, "<rss version=\"2.0\"><channel><title>B</title><item><link>http://127.0.0.1:{d}/new1</link></item><item><link>/new2?utm_source=rss</link></item><item><link>http://other.example/x</link></item></channel></rss>", .{srv.port});
    try srv.serve(&.{
        .{ .path = "/", .body = "<head><link rel=\"alternate\" type=\"application/rss+xml\" href=\"/feed.xml\"></head><body><p>home</p></body>" },
        .{ .path = "/feed.xml", .content_type = "application/rss+xml", .body = feed },
        .{ .path = "/new1", .body = "<p>one</p>" },
        .{ .path = "/new2", .body = "<p>two</p>" },
    });
    var ub: [96]u8 = undefined;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var plain: Collect = .{};
    defer plain.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, srv.url(&ub, "/"), 1, 50, &plain, &ctl);
    try testing.expectEqual(@as(usize, 1), plain.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.count("/feed.xml")); // not read unless asked
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var conn = try testConnector(&tmp2, srv.url(&ub, "/"), "t/1");
    defer conn.deinit();
    conn.max_depth = 1;
    conn.max_pages = 50;
    conn.use_feeds = true;
    var with: Collect = .{};
    defer with.deinit();
    var ctl2: api.Control = .{};
    _ = try conn.connector().run(with.sink(), &ctl2, null);
    try testing.expectEqual(@as(usize, 3), with.ids.items.len); // home, new1, new2
    try testing.expectEqual(@as(usize, 1), srv.count("/feed.xml"));
    try testing.expectEqual(@as(usize, 1), srv.count("/new1"));
    try testing.expectEqual(@as(usize, 1), srv.count("/new2"));
}

test "a MediaWiki's articles come from its API, 500 at a time, and join the crawl; off by default" {
    var srv: TestServer = undefined;
    try srv.open();
    defer srv.stop();
    var hb: [400]u8 = undefined;
    const home = try std.fmt.bufPrint(&hb, "<head><meta name=\"generator\" content=\"MediaWiki 1.43.0\"><link rel=\"EditURI\" href=\"//127.0.0.1:{d}/w/api.php?action=rsd\"></head><body><p>Main page</p></body>", .{srv.port});
    try srv.serve(&.{
        .{ .path = "/wiki/Main_Page", .body = home },
        .{ .path = "/w/api.php?action=query&meta=siteinfo&siprop=general&format=json", .content_type = "application/json", .body = "{\"query\":{\"general\":{\"articlepath\":\"/wiki/$1\"}}}" },
        .{ .path = "/w/api.php?action=query&list=allpages&aplimit=500&apnamespace=0&apfilterredir=nonredirects&format=json", .content_type = "application/json", .body = "{\"continue\":{\"apcontinue\":\"Gamma Ray\"},\"query\":{\"allpages\":[{\"title\":\"Alpha\"},{\"title\":\"Beta Page\"}]}}" },
        .{ .path = "/w/api.php?action=query&list=allpages&aplimit=500&apnamespace=0&apfilterredir=nonredirects&format=json&apcontinue=Gamma_Ray", .content_type = "application/json", .body = "{\"query\":{\"allpages\":[{\"title\":\"Gamma Ray\"},{\"title\":\"Special:Foo\"}]}}" },
        .{ .path = "/wiki/Alpha", .body = "<p>alpha</p>" },
        .{ .path = "/wiki/Beta_Page", .body = "<p>beta</p>" },
        .{ .path = "/wiki/Gamma_Ray", .body = "<p>gamma</p>" },
    });
    var ub: [96]u8 = undefined;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var plain: Collect = .{};
    defer plain.deinit();
    var ctl: api.Control = .{};
    try crawlWith(&srv, &tmp, srv.url(&ub, "/wiki/Main_Page"), 1, 50, &plain, &ctl);
    try testing.expectEqual(@as(usize, 1), plain.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.count("/wiki/Alpha"));
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var conn = try testConnector(&tmp2, srv.url(&ub, "/wiki/Main_Page"), "t/1");
    defer conn.deinit();
    conn.max_depth = 1;
    conn.max_pages = 50;
    conn.mediawiki = true;
    var with: Collect = .{};
    defer with.deinit();
    var ctl2: api.Control = .{};
    _ = try conn.connector().run(with.sink(), &ctl2, null);
    try testing.expectEqual(@as(usize, 4), with.ids.items.len); // the main page and the three articles (not the Special page)
    try testing.expectEqual(@as(usize, 1), srv.count("/wiki/Alpha"));
    try testing.expectEqual(@as(usize, 1), srv.count("/wiki/Beta_Page"));
    try testing.expectEqual(@as(usize, 1), srv.count("/wiki/Gamma_Ray"));
}

// ------------------------------------------------------------- rendering with an external program

/// A script that prints a page the way a rendering program would: the first line of its arguments after the flag, and the
/// address it was asked for.
fn renderScript(tmp: *testing.TmpDir, body: []const u8) ![]u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "render.sh", .data = body });
    var f = try tmp.dir.openFile(testing.io, "render.sh", .{});
    defer f.close(testing.io);
    try f.setPermissions(testing.io, .executable_file);
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    return std.fmt.allocPrint(testing.allocator, "{s}/render.sh", .{dir});
}

test "challenge pages are recognised and ordinary pages are not" {
    try testing.expect(looksLikeChallenge("<title>Just a moment...</title><script src=\"/cdn-cgi/challenge-platform/h/b\"></script>"));
    try testing.expect(looksLikeChallenge("<html>Verify you are human by completing the action below</html>"));
    try testing.expect(!looksLikeChallenge("<html><title>Kernel docs</title><p>The page about a moment in time.</p></html>"));
}

test "a page of a render host is read by the rendering program, other sites are fetched plainly, and a bot check is not worked around" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/app", .body = "<p>empty until scripts run</p>" },
        .{ .path = "/blocked", .body = "<p>plain fetch would work</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try renderScript(&tmp,
        \\#!/bin/sh
        \\for last; do :; done
        \\case "$last" in
        \\  */blocked) printf '<html><title>Just a moment...</title></html>' ;;
        \\  *) printf '<html><head><title>Rendered</title></head><body><p>made by scripts for %s with %s</p></body></html>' "$last" "$1" ;;
        \\esac
        \\
    );
    defer testing.allocator.free(script);
    var ub: [2][96]u8 = undefined;
    const seeds = try std.fmt.allocPrint(testing.allocator, "{s}\n{s}\n", .{ srv.url(&ub[0], "/app"), srv.url(&ub[1], "/blocked") });
    defer testing.allocator.free(seeds);
    var conn = try testConnector(&tmp, seeds, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.render_command = try testing.allocator.dupe(u8, script);
    conn.render_args = try testing.allocator.dupe(u8, "--flag-one");
    conn.render_hosts = try testing.allocator.dupe(u8, "127.0.0.1");
    conn.render_timeout_s = 10;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    try testing.expectEqual(@as(usize, 1), got.ids.items.len); // the bot check was skipped
    try testing.expectEqualStrings("Rendered", got.titles.items[0]);
    try testing.expect(std.mem.indexOf(u8, got.texts.items[0], "with --flag-one") != null);
    try testing.expectEqual(@as(usize, 0), srv.count("/app")); // read by the program, not by the crawler
    try testing.expectEqual(@as(usize, 0), srv.count("/blocked"));
    try testing.expectEqual(@as(u64, 1), ctl.reasonCounts()[@backingInt(api.Reason.http_status)]);
}

test "rendering is bounded: a program that is too slow is killed, the budget of rendered pages ends it, and it is off without a host list" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/a", .body = "<p>plain a</p>" },
        .{ .path = "/b", .body = "<p>plain b</p>" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const slow = try renderScript(&tmp, "#!/bin/sh\nsleep 30\n");
    defer testing.allocator.free(slow);
    var ub: [2][96]u8 = undefined;
    const seeds = try std.fmt.allocPrint(testing.allocator, "{s}\n{s}\n", .{ srv.url(&ub[0], "/a"), srv.url(&ub[1], "/b") });
    defer testing.allocator.free(seeds);
    var conn = try testConnector(&tmp, seeds, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.render_command = try testing.allocator.dupe(u8, slow);
    conn.render_hosts = try testing.allocator.dupe(u8, "127.0.0.1");
    conn.render_timeout_s = 1;
    conn.render_max_pages = 1;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    // The first page was given to the slow program and killed after a second (skipped: a network-type failure); the budget
    // of one rendered page was then spent, so the second page was fetched plainly.
    try testing.expectEqual(@as(usize, 1), got.ids.items.len);
    try testing.expectEqual(@as(usize, 0), srv.count("/a"));
    try testing.expectEqual(@as(usize, 1), srv.count("/b"));
    // Without render_hosts nothing is rendered.
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    var plain = try testConnector(&tmp2, seeds, "t/1");
    defer plain.deinit();
    plain.max_depth = 0;
    plain.render_command = try testing.allocator.dupe(u8, slow);
    var got2: Collect = .{};
    defer got2.deinit();
    var ctl2: api.Control = .{};
    _ = try plain.connector().run(got2.sink(), &ctl2, null);
    try testing.expectEqual(@as(usize, 2), got2.ids.items.len);
}

test "the rendering options are checked" {
    var d: config.Diagnostic = .{};
    const base = [_]config.Option{
        .{ .key = "user_agent", .value = .{ .string = "t/1 (+https://e.org)" } },
        .{ .key = "seeds_file", .value = .{ .string = "/s.txt" } },
    };
    var relative = base ++ [_]config.Option{.{ .key = "render_command", .value = .{ .string = "chromium" } }};
    try testing.expectError(error.InvalidValue, validate(.{ .name = "w", .kind = "crawl", .options = &relative }, &d));
    var orphan = base ++ [_]config.Option{.{ .key = "render_hosts", .value = .{ .string = "example.org" } }};
    try testing.expectError(error.InvalidValue, validate(.{ .name = "w", .kind = "crawl", .options = &orphan }, &d));
    var good = base ++ [_]config.Option{ .{ .key = "render_command", .value = .{ .string = "/usr/bin/chromium" } }, .{ .key = "render_hosts", .value = .{ .string = "example.org" } }, .{ .key = "render_timeout_seconds", .value = .{ .integer = 20 } } };
    try validate(.{ .name = "w", .kind = "crawl", .options = &good }, &d);
    var slow = base ++ [_]config.Option{.{ .key = "render_timeout_seconds", .value = .{ .integer = 1 } }};
    try testing.expectError(error.InvalidValue, validate(.{ .name = "w", .kind = "crawl", .options = &slow }, &d));
}

test "a page's tags (metas, rel=tag, data-tags, JSON-LD) and hashtags are in its text and are its tags; a picture keeps its own" {
    var srv: TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/tagged", .body = "<html lang=en><head><title>Gallery</title><meta name=keywords content=\"Digital Art, artwork\"><meta name=description content=\"Pictures of night streets\"><script type=\"application/ld+json\">{\"keywords\":\"anime\"}</script></head><body><p>Night streets #Nature #DigitalArt</p><a rel=tag href=/t/s>stars</a><a rel=tag href=/t/h>hotel</a><article data-tags=\"blue_eyes long_hair\"><img src=/p.png alt=pic width=300 data-tags=\"nurse eyepatch\"></article></body></html>" },
        .{ .path = "/plain", .body = "<p>just words</p>" },
    });
    defer srv.stop();
    var ub: [2][96]u8 = undefined;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const seeds = try std.fmt.allocPrint(testing.allocator, "{s}\n{s}\n", .{ srv.url(&ub[0], "/tagged"), srv.url(&ub[1], "/plain") });
    defer testing.allocator.free(seeds);
    var conn = try testConnector(&tmp, seeds, "t/1");
    defer conn.deinit();
    conn.max_depth = 0;
    conn.index_images = true;
    conn.max_images_per_page = 5;
    var got: Collect = .{};
    defer got.deinit();
    var ctl: api.Control = .{};
    _ = try conn.connector().run(got.sink(), &ctl, null);
    // The page, the picture, and the plain page.
    try testing.expectEqual(@as(usize, 3), got.ids.items.len);
    const page = for (got.ids.items, 0..) |id, k| {
        if (std.mem.endsWith(u8, id, "/tagged")) break k;
    } else return error.TestUnexpectedResult;
    const text = got.texts.items[page];
    try testing.expect(std.mem.indexOf(u8, text, "Night streets #Nature #DigitalArt") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Description: Pictures of night streets") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Tags: digital art, artwork, anime") != null);
    for ([_][]const u8{ "stars", "hotel", "blue eyes", "long hair", "nature", "digitalart", "digital art" }) |t| {
        try testing.expect(std.mem.indexOf(u8, got.tags.items[page], t) != null);
    }
    // The picture's tags are on the picture's document; the plain page has none, and no "Tags:" line.
    const pic = for (got.ids.items, 0..) |id, k| {
        if (std.mem.endsWith(u8, id, "/p.png")) break k;
    } else return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, got.tags.items[pic], "image") != null and std.mem.indexOf(u8, got.tags.items[pic], "eyepatch") != null);
    try testing.expect(std.mem.indexOf(u8, got.texts.items[pic], "Tags: nurse, eyepatch") != null);
    const plain = for (got.ids.items, 0..) |id, k| {
        if (std.mem.endsWith(u8, id, "/plain")) break k;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("just words", got.texts.items[plain]);
    try testing.expectEqualStrings("", got.tags.items[plain]);
}

test "distinctSites counts the sites among the pages taken next, so a tail of one big site is told from a wide one" {
    const T = CrawlConnector.Task;
    var one: [100]T = undefined;
    for (&one) |*t| t.* = .{ .url = "https://big.example/x", .depth = 1, .seed = 0, .site = "big.example" };
    try testing.expectEqual(@as(usize, 1), CrawlConnector.distinctSites(&one));
    var wide: [10]T = undefined;
    const hosts = [_][]const u8{ "a.example", "b.example", "c.example" };
    for (&wide, 0..) |*t, i| t.* = .{ .url = "https://x/", .depth = 1, .seed = 0, .site = hosts[i % 3] };
    try testing.expectEqual(@as(usize, 3), CrawlConnector.distinctSites(&wide));
    try testing.expectEqual(@as(usize, 0), CrawlConnector.distinctSites(&.{}));
}

test "a link with a line break in it is not an address" {
    try testing.expect(parseUrl("http://example.org/a\r\nHost: other") == null);
    try testing.expect(parseUrl("http://example.org/a\n") == null);
    try testing.expect(parseUrl("http://example.org/a") != null);
}

test "office files and PDFs found by a crawl are read when asked for" {
    var srv: nettest.TestServer = undefined;
    try srv.start(&.{
        .{ .path = "/robots.txt", .content_type = "text/plain", .body = "User-agent: *\nAllow: /\n" },
        .{ .path = "/a", .body = "<p>index <a href=\"/minutes.docx\">minutes</a> <a href=\"/bad.docx\">bad</a></p>" },
        .{ .path = "/minutes.docx", .content_type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .body = @embedFile("../testdata/office/sample.docx") },
        .{ .path = "/bad.docx", .content_type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .body = "not a zip" },
    });
    defer srv.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ub: [96]u8 = undefined;
    for ([_]bool{ false, true }) |office| {
        var conn = try testConnector(&tmp, srv.url(&ub, "/a"), "dksearch-test/1.0 (+https://example.org/bot)");
        defer conn.deinit();
        conn.max_depth = 1;
        conn.office = office;
        var got: Collect = .{};
        defer got.deinit();
        var ctl: api.Control = .{};
        _ = try conn.connector().run(got.sink(), &ctl, null);
        try testing.expectEqual(@as(usize, if (office) 2 else 1), got.ids.items.len);
        if (office) try testing.expect(got.texts.items[1].len > 0);
    }
}

test "a fetched PDF is read with pdftotext, and a damaged one is left out" {
    if (!files.pdftotextWorks(testing.allocator, testing.io)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var conn = try testConnector(&tmp, "http://127.0.0.1:1/", "dksearch-test/1.0 (+https://example.org/bot)");
    defer conn.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // The smallest PDF with a line of text; pdftotext rebuilds the table of offsets it leaves out.
    const stream = "BT /F1 12 Tf 20 100 Td (Parking permits) Tj ET";
    const pdf = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>endobj\n" ++
        std.fmt.comptimePrint("4 0 obj<</Length {d}>>stream\n{s}\nendstream endobj\n", .{ stream.len, stream }) ++
        "5 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF\n";
    const got = (try fileText(a, &conn, pdf, .pdf)).?;
    try testing.expectEqualStrings("Parking permits", got.text);
    try testing.expect((try fileText(a, &conn, "%PDF-1.4 nothing", .pdf)) == null);
}

test "a PDF without a title is named by its first real line" {
    try testing.expectEqualStrings("A Juror's Handbook", firstLine("\x0c  3\n\n   A Juror's Handbook   \nPage one.").?);
    try testing.expect(firstLine("1\n2\n3\n4\n5\nToo late to count") == null);
}
