//! The settings of the configuration file outside the sources that the admin panel can change,
//! as data (like `optioninfo.zig` for sources): where each lives, what it means and what range it
//! has. The panel builds its Settings page from this table and turns the posted form into
//! `sourceedit.Setting` changes; the configuration loader still validates the result.
//!
//! Settings are read when the server starts: a saved change applies after a restart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sourceedit = @import("sourceedit.zig");

pub const Type = enum { text, number, flag, choice };

pub const Field = struct {
    table: []const u8,
    key: []const u8,
    label: []const u8,
    type: Type,
    help: []const u8,
    /// The value that applies when the setting is not in the file.
    default: []const u8 = "",
    choices: []const []const u8 = &.{},
    min: i64 = 0,
    max: i64 = 0,
    placeholder: []const u8 = "",
};

pub const groups = [_]struct { title: []const u8, note: []const u8, fields: []const Field }{
    .{
        .title = "Pictures",
        .note = "The gallery of the search page (the Images button). Thumbnails are off unless you turn them on.",
        .fields = &.{
            .{ .table = "images", .key = "remote", .label = "Show pictures found on web pages", .type = .flag, .default = "false", .help = "Show the pictures the crawler recorded, fetched when someone looks at them (nothing stored unless thumbnails are on)." },
            .{ .table = "images", .key = "thumbnails", .label = "Keep thumbnails", .type = .flag, .default = "false", .help = "Keep a small JPEG copy of each picture the gallery shows, so the gallery loads fast and never sends large originals. Only the small copy is kept: for pictures of the web the original is fetched, shrunk and dropped." },
            .{ .table = "images", .key = "thumbnail_dir", .label = "Thumbnail folder", .type = .text, .placeholder = "/mnt/scratch/thumbs", .help = "An absolute folder with room for them (default: thumbs in the data directory)." },
            .{ .table = "images", .key = "thumbnail_cache_mb", .label = "Thumbnail cache size (MiB)", .type = .number, .min = 16, .max = 1048576, .default = "1024", .help = "The most the folder may hold; when it is full the oldest thumbnails are deleted. About 12 KB each: 1024 MiB holds roughly 70,000." },
            .{ .table = "images", .key = "thumbnail_px", .label = "Thumbnail size (pixels)", .type = .number, .min = 64, .max = 1024, .default = "320", .help = "The longer side of a thumbnail." },
            .{ .table = "images", .key = "thumbnail_quality", .label = "Thumbnail quality", .type = .number, .min = 30, .max = 95, .default = "75", .help = "JPEG quality: higher is sharper and bigger." },
        },
    },
    .{
        .title = "Search",
        .note = "How searches are read and limited. These apply to the public page and the API.",
        .fields = &.{
            .{ .table = "search", .key = "fuzzy", .label = "Typo tolerance", .type = .choice, .choices = &.{ "auto", "always", "off" }, .default = "auto", .help = "auto: a search with fewer than three results is repeated with words one typo away. always: allow typos in every search. off: exact words only." },
            .{ .table = "search", .key = "common_word_percent", .label = "Ignore very common words (%)", .type = .number, .min = 0, .max = 90, .default = "15", .help = "A word in more than this share of all documents (like \"in\" or \"to\") is not required when the query has other words, so \"how to program in c\" is searched as \"how program c\" and answers in a fraction of a second. The page says which words were left out; put words in quotes to require them. 0 requires every word." },
            .{ .table = "search", .key = "word_forms", .label = "Find other forms of a word", .type = .flag, .default = "false", .help = "Experimental. A plain word of five or more letters is also searched as the forms of it that the index has, so \"program\" also finds \"programming\" and \"programs\". On the author's test queries this made the ranking worse (pages that repeat one word in many forms outrank pages that match all the words), so it is off. Quoted phrases, words with a minus and short words stay exact." },
            .{ .table = "search", .key = "title_weight", .label = "Ranking: title weight", .type = .number, .min = 1, .max = 1000, .default = "10", .help = "How much a word in the title counts compared with the same word in the text (see body weight). 10 to 1 favours documents whose title matches." },
            .{ .table = "search", .key = "body_weight", .label = "Ranking: text weight", .type = .number, .min = 1, .max = 1000, .default = "1", .help = "The weight of a word found in the text. Raise it, or lower the title weight, if titles dominate too much." },
            .{ .table = "search", .key = "recency_boost", .label = "Ranking: newer first (%)", .type = .number, .min = 0, .max = 1000, .default = "0", .help = "Newer documents rank up to this many percent higher. 0 turns it off. A document's date is when it was modified or published, else when it was indexed." },
            .{ .table = "search", .key = "tag_boost", .label = "Ranking: tagged pages (%)", .type = .number, .min = 0, .max = 1000, .default = "0", .help = "A page whose own tags (keywords, hashtags, data-tags) include a word of the search ranks up to this many percent higher. 0 turns it off. A hashtag in the search (#nature) always ranks pages with that tag first. Tune it with `dksearch eval`." },
            .{ .table = "search", .key = "recency_half_life_days", .label = "Ranking: half-life (days)", .type = .number, .min = 1, .max = 36500, .default = "365", .help = "The newer-first boost halves for every this many days of age." },
            .{ .table = "search", .key = "spelling_file", .label = "Spelling word list", .type = .text, .placeholder = "/path/to/words.txt", .help = "One word a line, the everyday ones first. When set, the search and chat boxes offer spellings for words not in the list, with a tick box to turn that off in the browser. Empty: off." },
            .{ .table = "search", .key = "dictionaries", .label = "Dictionaries", .type = .text, .placeholder = "tag:dictionary", .help = "A search filter that picks your dictionaries: tag:dictionary for folders of that name in a source with Tag by folder, or source:NAME. The chat then has a Dictionary mode that quotes their entries. Empty: off." },
            .{ .table = "search", .key = "stop_words_file", .label = "Stop words file", .type = .text, .placeholder = "/path/to/stopwords.txt", .help = "One word per line (or several, separated by spaces or commas); those words are left out of searches unless nothing else is left. Applied when the query is read, so no rebuild is needed. Empty: off." },
            .{ .table = "search", .key = "synonyms_file", .label = "Synonyms file", .type = .text, .placeholder = "/path/to/synonyms.txt", .help = "One group per line, members separated by commas (car, auto, automobile): a word of a search then also matches the others. Empty: off." },
            .{ .table = "search", .key = "translate_url", .label = "Translation link", .type = .text, .placeholder = "https://translate.google.com/translate?sl=auto&tl=en&u={url}", .default = "", .help = "Adds a Translate link to web results. {url} is replaced by the page's address, which the service then learns when a visitor clicks. tl=en is the language translated into. Empty: no link. Applies at the next start." },
            .{ .table = "search", .key = "default_collection", .label = "Default collection", .type = .text, .default = "", .help = "A collection (see the Access page) the search page searches when the visitor has not ticked any source; the page offers a link to search everything. Empty: everything. The API is not affected. Applies at the next start." },
            .{ .table = "search", .key = "peer_cache_seconds", .label = "Peer answer cache (seconds)", .type = .number, .min = 0, .max = 3600, .default = "30", .help = "How long a peer's good answer is reused when the same question is asked again, so repeating or paging a search does not ask the peers again. 0 turns it off. Applies at the next start." },
            .{ .table = "search", .key = "trusted_first", .label = "Trusted sources first", .type = .flag, .default = "false", .help = "Results of sources whose boost (see the sources' settings) is at least the value below come before all the others, each group in its own order of relevance; the long tail comes after. A request can choose with trusted=1 or trusted=0. Applies at the next start." },
            .{ .table = "search", .key = "trusted_min_boost", .label = "Trusted from boost (percent)", .type = .number, .min = 101, .max = 10000, .default = "150", .help = "A source counts as trusted when its boost is at least this many percent." },
            .{ .table = "search", .key = "per_domain", .label = "Most results per domain", .type = .number, .min = 0, .max = 50, .default = "3", .help = "At most this many results from one domain in a search (the best ones), so one site cannot fill the page. 0: no limit. A request can ask for its own with per_domain=N. Applies at the next start." },
            .{ .table = "search", .key = "retrieve_cache_mb", .label = "Retrieval cache (MiB)", .type = .number, .min = 0, .max = 65536, .default = "128", .help = "Memory for the passages of recently retrieved documents, so asking again about the same documents is fast. 0 turns it off. Applies at the next start." },
            .{ .table = "search", .key = "chunk_index_min_kb", .label = "Passage index: smallest document (KiB)", .type = .number, .min = 0, .max = 1048576, .default = "64", .help = "Documents with at least this much text also get their passages indexed, so retrieval can find a passage inside a very large document (a book). 0 turns it off. Applies to documents imported or rebuilt from now on." },
            .{ .table = "search", .key = "query_syntax", .label = "Query syntax", .type = .choice, .choices = &.{ "advanced", "simple" }, .default = "advanced", .help = "advanced: quotes, OR, NOT, filters such as ext:pdf, re:/pattern/. simple: every word is plain text." },
            .{ .table = "search", .key = "query_timeout_ms", .label = "Longest search (ms)", .type = .number, .min = 0, .max = 60000, .default = "5000", .help = "A search that runs longer is stopped with a message. 0 means no limit. Very common words on a very large index need this." },
            .{ .table = "search", .key = "regex", .label = "Regular expressions", .type = .flag, .default = "true", .help = "Offer re:/pattern/ searches on the public page and API." },
            .{ .table = "search", .key = "regex_max_pattern", .label = "Regex: longest pattern (bytes)", .type = .number, .min = 1, .max = 2000, .default = "200", .help = "" },
            .{ .table = "search", .key = "regex_max_candidates", .label = "Regex: documents checked", .type = .number, .min = 1, .max = 10000, .default = "200", .help = "How many documents a regex search reads, chosen by its words." },
            .{ .table = "search", .key = "regex_budget_ms", .label = "Regex: time budget (ms)", .type = .number, .min = 10, .max = 60000, .default = "500", .help = "" },
            .{ .table = "search", .key = "regex_max_steps", .label = "Regex: steps per document", .type = .number, .min = 1000, .max = 10000000, .default = "100000", .help = "Matching steps allowed on one document before it is given up on." },
            .{ .table = "search", .key = "regex_concurrency", .label = "Regex: searches at once", .type = .number, .min = 1, .max = 64, .default = "2", .help = "" },
        },
    },
    .{
        .title = "Name and look",
        .note = "What visitors see on the search, chat, help and admin pages. Files are read when the server starts.",
        .fields = &.{
            .{ .table = "branding", .key = "name", .label = "Name", .type = .text, .default = "dksearch", .help = "What your search engine is called." },
            .{ .table = "branding", .key = "footer", .label = "Footer line", .type = .text, .help = "Plain text at the foot of the pages." },
            .{ .table = "branding", .key = "logo", .label = "Logo file", .type = .text, .placeholder = "/etc/dksearch/logo.svg", .help = "A picture on this machine (png, svg, ico, jpg, gif, webp; at most 1 MiB), shown in place of the name." },
            .{ .table = "branding", .key = "favicon", .label = "Tab icon file", .type = .text, .placeholder = "/etc/dksearch/favicon.ico", .help = "The small picture on the browser tab." },
            .{ .table = "branding", .key = "theme", .label = "Theme", .type = .choice, .choices = &.{ "auto", "light", "dark", "sepia", "contrast" }, .default = "auto", .help = "auto follows the visitor's light or dark setting." },
            .{ .table = "branding", .key = "accent", .label = "Accent colour", .type = .text, .placeholder = "#1a5fb4", .help = "Links and buttons, as #rgb or #rrggbb." },
            .{ .table = "branding", .key = "background", .label = "Background colour", .type = .text, .placeholder = "#ffffff", .help = "" },
            .{ .table = "branding", .key = "text", .label = "Text colour", .type = .text, .placeholder = "#1b1f23", .help = "" },
            .{ .table = "branding", .key = "css_file", .label = "Extra style file", .type = .text, .placeholder = "/etc/dksearch/extra.css", .help = "Your own CSS, applied after the built-in rules." },
        },
    },
    .{
        .title = "Public server",
        .note = "The search page and API. Changing the address or port moves the server; make sure you can still reach it.",
        .fields = &.{
            .{ .table = "server", .key = "address", .label = "Address", .type = .text, .placeholder = "127.0.0.1", .help = "The network address to listen on. 127.0.0.1 is this machine only." },
            .{ .table = "server", .key = "port", .label = "Port", .type = .number, .min = 1, .max = 65535, .help = "" },
            .{ .table = "server", .key = "max_connections", .label = "Most connections", .type = .number, .min = 1, .max = 65535, .default = "256", .help = "Extra connections are closed at once." },
            .{ .table = "server", .key = "request_timeout_ms", .label = "Time to send a request (ms)", .type = .number, .min = 100, .max = 600000, .default = "10000", .help = "Also how long an idle connection is kept." },
            .{ .table = "server", .key = "write_timeout_ms", .label = "Time to receive a response (ms)", .type = .number, .min = 100, .max = 600000, .default = "10000", .help = "" },
            .{ .table = "server", .key = "access_log", .label = "Access log", .type = .text, .placeholder = "stderr", .help = "stderr or a file path: one line per request (time, method, route label, status, time). Never queries or client details. Empty: no log." },
        },
    },
    .{
        .title = "What the chat reads",
        .note = "Applies at the next start. Search still covers everything.",
        .fields = &.{
            .{ .table = "answers", .key = "check_passages", .label = "Check passages before answering", .type = .flag, .default = "false", .help = "The model first drops passages that only share a word with the question. Better answers, one more wait." },
            .{ .table = "answers", .key = "library_folder", .label = "Folder for attached files you keep", .type = .text, .help = "An administrator's Add to my library copies an attached file here. Give a files source this folder, so that it is indexed." },
            .{ .table = "answers", .key = "leave_out", .label = "Sources to leave out of answers", .type = .text, .placeholder = "anime-*; xkcd-*", .default = "", .help = "Source names separated by ; (a * at the end matches the rest). A person can still pick one of them under Answer from." },
        },
    },
    .{
        .title = "Translation on this server",
        .note = "Translates a document on its page with the answer model, so nothing leaves this machine. Needs answers to be turned on (AI models page). Applies at the next start.",
        .fields = &.{
            .{ .table = "answers", .key = "translate", .label = "Offer translation", .type = .flag, .default = "false", .help = "Adds a Translate link to document pages. Machine translation can be wrong, legal terms especially." },
            .{ .table = "answers", .key = "translate_language", .label = "Translate into", .type = .text, .placeholder = "English", .default = "English", .help = "The language's name." },
        },
    },
    .{
        .title = "Saved chats",
        .note = "Applies at the next start. Needs answers to be turned on, and an owner password to sign in with.",
        .fields = &.{
            .{ .table = "answers", .key = "save_chats", .label = "Keep my chats", .type = .flag, .default = "false", .help = "Saves the signed-in owner's conversations on this server, to reopen, rename or delete from the chat page. Visitors' questions are never saved." },
        },
    },
    .{
        .title = "Visitors and sign-in",
        .note = "Which collections visitors may search is set on the Access page. Applies at the next start.",
        .fields = &.{
            .{ .table = "access", .key = "owner_login_days", .label = "Owner stays signed in (days)", .type = .number, .help = "", .min = 1, .max = 365, .default = "30" },
            .{ .table = "access", .key = "cookie_secure", .label = "Secure sign-in cookie", .type = .flag, .help = "Turn on when a proxy serves the site over HTTPS.", .default = "false" },
            .{ .table = "access", .key = "anonymous_costly_per_minute", .label = "Visitor requests that use a model, a peer or the web, per minute", .type = .number, .help = "All visitors together. 0: no limit.", .min = 0, .max = 100000, .default = "60" },
        },
    },
    .{
        .title = "Answer limits",
        .note = "For the chat and written answers (the model is chosen on the AI models page). Applies at the next start.",
        .fields = &.{
            .{ .table = "answers", .key = "passages", .label = "Passages given to the model", .type = .number, .help = "", .min = 1, .max = 12, .default = "6" },
            .{ .table = "answers", .key = "max_chars", .label = "Most characters of passages", .type = .number, .help = "", .min = 1000, .max = 100000, .default = "12000" },
            .{ .table = "answers", .key = "timeout_seconds", .label = "Longest wait for an answer (seconds)", .type = .number, .help = "Fuller answers get three times this.", .min = 5, .max = 3600, .default = "120" },
            .{ .table = "answers", .key = "max_per_minute", .label = "Most answers a minute", .type = .number, .help = "All visitors together.", .min = 1, .max = 1000, .default = "10" },
        },
    },
    .{
        .title = "Search by meaning",
        .note = "Tuning for [embeddings]; the model is chosen on the AI models page, and these need one. Applies at the next start.",
        .fields = &.{
            .{ .table = "embeddings", .key = "max_chars", .label = "Characters of each document embedded", .type = .number, .help = "Its title and the start of its text.", .min = 100, .max = 20000, .default = "2000" },
            .{ .table = "embeddings", .key = "batch", .label = "Documents per request", .type = .number, .help = "", .min = 1, .max = 256, .default = "16" },
            .{ .table = "embeddings", .key = "timeout_ms", .label = "Longest wait for vectors (ms)", .type = .number, .help = "", .min = 100, .max = 300000, .default = "30000" },
            .{ .table = "embeddings", .key = "index_mb", .label = "Memory for the vector index (MiB)", .type = .number, .help = "0 turns the index off.", .min = 0, .max = 1048576, .default = "2048" },
            .{ .table = "embeddings", .key = "lazy", .label = "Make missing vectors as searches need them", .type = .flag, .help = "", .default = "false" },
            .{ .table = "embeddings", .key = "lazy_max", .label = "Most made for one search", .type = .number, .help = "", .min = 1, .max = 100, .default = "20" },
            .{ .table = "embeddings", .key = "lazy_timeout_ms", .label = "Longest wait for them (ms)", .type = .number, .help = "", .min = 200, .max = 60000, .default = "8000" },
        },
    },
    .{
        .title = "Other search engines",
        .note = "Offered when this server finds little. Which engines are listed is written in the configuration file. Applies at the next start.",
        .fields = &.{
            .{ .table = "fallback", .key = "enabled", .label = "Offer other engines", .type = .flag, .help = "", .default = "false" },
            .{ .table = "fallback", .key = "min_results", .label = "When there are fewer results than", .type = .number, .help = "", .min = 0, .max = 100, .default = "3" },
            .{ .table = "fallback", .key = "auto", .label = "Ask them without being told to", .type = .flag, .help = "Sends the query to them.", .default = "false" },
            .{ .table = "fallback", .key = "max_per_minute", .label = "Most requests a minute", .type = .number, .help = "", .min = 1, .max = 10000, .default = "30" },
        },
    },
    .{
        .title = "Administration",
        .note = "This panel. Turning actions off makes it read-only, and then it cannot change anything, including this page.",
        .fields = &.{
            .{ .table = "admin", .key = "session_idle_minutes", .label = "Sign out after idle (minutes)", .type = .number, .min = 1, .max = 10080, .default = "30", .help = "" },
            .{ .table = "admin", .key = "session_max_hours", .label = "Longest session (hours)", .type = .number, .min = 1, .max = 720, .default = "8", .help = "" },
            .{ .table = "admin", .key = "cookie_secure", .label = "Secure cookie", .type = .flag, .default = "false", .help = "Turn on when a proxy serves this panel over HTTPS." },
            .{ .table = "admin", .key = "backup_dir", .label = "Backup folder", .type = .text, .placeholder = "/var/backups/dksearch", .help = "Where the Maintenance page may write backups. Empty: backups from here are off." },
            .{ .table = "admin", .key = "backup_every", .label = "Back up by itself", .type = .choice, .choices = &.{ "off", "daily", "weekly" }, .default = "off", .help = "The server makes a backup when the last finished one is this old. Old backups are never deleted: watch the room they take." },
            .{ .table = "admin", .key = "backup_vectors", .label = "Back up meaning vectors", .type = .flag, .default = "true", .help = "They take days to make again." },
            .{ .table = "admin", .key = "backup_settings", .label = "Back up settings and accounts", .type = .flag, .default = "true", .help = "The configuration file, seeds files, accounts, credentials, saved chats and projects. Only your user can read the folder they go into." },
            .{ .table = "admin", .key = "download_dir", .label = "Legal downloads folder", .type = .text, .placeholder = "/var/lib/dksearch/downloads", .help = "Where the Legal downloads page may put what it fetches. Empty: downloads from here are off." },
        },
    },
};

fn paramName(arena: Allocator, f: Field) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "s_{s}_{s}", .{ f.table, f.key });
}

fn isNumber(s: []const u8) bool {
    if (s.len == 0 or s.len > 18) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The changes the posted form asks for (`s_TABLE_KEY` for each field, in `params` with `get`):
/// a field left empty, or at its default, is removed from the file so the default applies; a
/// check box that is absent is "off". A number that is not a number is passed on as text, so
/// that saving refuses it by name.
pub fn changes(arena: Allocator, params: anytype) Allocator.Error![]const sourceedit.Setting {
    var out: std.ArrayList(sourceedit.Setting) = .empty;
    for (groups) |g| for (g.fields) |f| {
        const name = try paramName(arena, f);
        const posted = params.get(name);
        const raw = std.mem.trim(u8, posted orelse "", " \t\r\n");
        switch (f.type) {
            .flag => {
                const on = posted != null;
                const default_on = std.mem.eql(u8, f.default, "true");
                if (on == default_on) {
                    try out.append(arena, .{ .table = f.table, .key = f.key });
                } else try out.append(arena, .{ .table = f.table, .key = f.key, .value = .{ .boolean = on } });
            },
            .number => {
                if (raw.len == 0 or std.mem.eql(u8, raw, f.default)) {
                    try out.append(arena, .{ .table = f.table, .key = f.key });
                } else if (isNumber(raw)) {
                    try out.append(arena, .{ .table = f.table, .key = f.key, .value = .{ .integer = std.fmt.parseInt(i64, raw, 10) catch 0 } });
                } else try out.append(arena, .{ .table = f.table, .key = f.key, .value = .{ .string = raw } });
            },
            .text, .choice => {
                if (raw.len == 0 or (f.default.len > 0 and std.mem.eql(u8, raw, f.default))) {
                    try out.append(arena, .{ .table = f.table, .key = f.key });
                } else try out.append(arena, .{ .table = f.table, .key = f.key, .value = .{ .string = raw } });
            },
        }
    };
    return out.items;
}

const testing = std.testing;

const FakeParams = struct {
    pairs: []const [2][]const u8,
    pub fn get(self: FakeParams, name: []const u8) ?[]const u8 {
        for (self.pairs) |p| if (std.mem.eql(u8, p[0], name)) return p[1];
        return null;
    }
};

test "the table is well formed" {
    var seen: usize = 0;
    for (groups) |g| for (g.fields, 0..) |f, i| {
        seen += 1;
        for (g.fields[0..i]) |p| try testing.expect(!std.mem.eql(u8, p.key, f.key) or !std.mem.eql(u8, p.table, f.table));
        if (f.type == .number) try testing.expect(f.max > f.min);
        if (f.type == .choice) try testing.expect(f.choices.len >= 2);
    };
    try testing.expect(seen >= 15);
}

test "posted settings become changes: defaults are removed, flags are on or off, bad numbers are passed on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try changes(a, FakeParams{
        .pairs = &.{
            .{ "s_search_fuzzy", "off" },
            .{ "s_search_query_syntax", "advanced" }, // the default
            .{ "s_search_query_timeout_ms", "8000" },
            .{ "s_search_regex_budget_ms", "soon" },
            .{ "s_search_regex", "1" }, // on, which is the default
            .{ "s_admin_cookie_secure", "1" },
            .{ "s_server_address", " 0.0.0.0 " },
        },
    });
    var checked: usize = 0;
    for (got) |c| {
        if (std.mem.eql(u8, c.key, "fuzzy")) {
            try testing.expectEqualStrings("off", c.value.?.string);
            checked += 1;
        }
        if (std.mem.eql(u8, c.key, "query_syntax")) {
            try testing.expect(c.value == null);
            checked += 1;
        }
        if (std.mem.eql(u8, c.key, "query_timeout_ms")) {
            try testing.expectEqual(@as(i64, 8000), c.value.?.integer);
            checked += 1;
        }
        if (std.mem.eql(u8, c.key, "regex_budget_ms")) {
            try testing.expectEqualStrings("soon", c.value.?.string);
            checked += 1;
        }
        if (std.mem.eql(u8, c.key, "regex")) {
            try testing.expect(c.value == null);
            checked += 1;
        }
        if (std.mem.eql(u8, c.table, "admin") and std.mem.eql(u8, c.key, "cookie_secure")) {
            try testing.expect(c.value.?.boolean);
            checked += 1;
        }
        if (std.mem.eql(u8, c.key, "address")) {
            try testing.expectEqualStrings("0.0.0.0", c.value.?.string);
            checked += 1;
        }
        if (std.mem.eql(u8, c.key, "port")) try testing.expect(c.value == null); // left empty
    }
    try testing.expectEqual(@as(usize, 7), checked);
}
