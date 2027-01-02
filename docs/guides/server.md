# Running from the command line

Everything the administration pages do is in one TOML file and a handful of commands. The manual,
`docs/manpages/dksearch.1.md`, lists every setting; `dksearch help COMMAND` describes each command.

# A FIRST SERVER

    dksearch init                                  # writes dksearch.toml
    dksearch check-config dksearch.toml            # says what is wrong, and where
    dksearch owner-password --config dksearch.toml # your sign-in on the search page
    dksearch import --config dksearch.toml notes   # one source; --all for every one
    dksearch serve  --config dksearch.toml         # search on http://127.0.0.1:8080/

A small configuration:

    [storage]
    data_dir = "data"

    [server]
    address = "127.0.0.1"
    port = 8080

    [admin]                # leave the table out for no administration pages
    address = "127.0.0.1"
    port = 8081
    actions = true         # without it the pages only show

    [[source]]
    name = "notes"
    kind = "files"
    path = "/home/me/notes"
    schedule = "daily"

For the administration pages also run `dksearch admin-password --config dksearch.toml`.

Paths are best written in full: a relative `data_dir` is taken from the folder the command is run in.

# CHANGING THINGS

Edit the file, check it, restart `serve`. The administration pages write the same file (keeping
comments, and the previous version as `dksearch.toml.bak`), so either way of working is fine. *Reload*
on the Settings page takes in changes to sources without a restart. Options that name a program to run
(`render_command`, `render_args`, `whisper_command`) can be added or changed only in the file.

# DAY TO DAY

| To | Run |
|---|---|
| import one source, or all | `dksearch import --config F NAME`, `--all`; `--prune` also removes what is gone |
| try a source without storing anything | `dksearch test-source --config F NAME` |
| make vectors after an import | `dksearch embed --config F` |
| take a source's documents out | `dksearch remove --config F NAME` |
| back up (records, text, vectors, settings), and restore into an empty data directory | `dksearch backup --config F DIR`, `dksearch restore` |
| check for damage, rebuild the search index | `dksearch check --config F`, `dksearch rebuild --config F` |
| give a program access | `dksearch api-key add NAME --config F ...` |

One program writes to a data directory at a time: while `serve` is importing, a command-line import
waits its turn by stopping with a message, and the other way round. An import that is stopped keeps
what it has read and goes on from there next time.

**Stopping an import.** On the administration's *Jobs* page: *Stop this one* (the next waiting one
starts), *Remove* (from the queue) or *Stop all*. An import started on the command line is listed there
too, with *Stop it*. On the command line, Ctrl+C or `kill` does the same.

# A LONG CRAWL OUTSIDE THE SERVER

A crawl that runs for days can be run as its own process instead of from the administration pages:

    dksearch import --config F web

On a machine you log out of, give it a service of its own (or use `nohup`):

    systemd-run --user --unit=crawl-web --working-directory=/srv/dksearch \
        /usr/local/bin/dksearch import --config F web
    journalctl --user -u crawl-web        # its messages
    systemctl --user stop crawl-web       # stop it cleanly

What this gets you:

- Restarting or stopping the server does not interrupt it, so it does not repeat the part it was on.
- Search keeps working while it runs, and what it has stored can be found.
- It is listed on the *Jobs* page, where it can be stopped.

What it does not get you: it does **not** run beside another import. It holds the data directory's one
writer, so until it ends, scheduled imports and ones started in the administration pages cannot run,
and it cannot start while the server is importing. A second data directory would avoid that, but it is
a separate index, which the first server does not search.

A crawl that is stopped keeps what it stored and continues from its last finished group of seeds
(`window` seeds, 100 unless set) the next time. Give a `systemd-run` service no `Restart=`: run it again
yourself, or let the server's schedule do it.

# AS A SERVICE

    # ~/.config/systemd/user/dksearch.service
    [Service]
    WorkingDirectory=/srv/dksearch
    ExecStart=/usr/local/bin/dksearch serve --config /srv/dksearch/dksearch.toml
    Restart=on-failure

    [Install]
    WantedBy=default.target

    systemctl --user enable --now dksearch
    loginctl enable-linger "$USER"      # so that it runs while you are signed out

`docs/deploy/` has fuller examples, including a public server and imports on a timer.

# WEB CRAWLS

A crawl starts from a seeds file and needs a `user_agent` that says who you are.

    [[source]]
    name = "web"
    kind = "crawl"
    user_agent = "mysearch/1.0 (+https://example.org/about)"
    seeds_file = "/srv/dksearch/links.toml"
    max_depth = 2
    max_pages = 1000
    # follow_external = true            # leave the listed sites
    # seeds_sections = "computers, law" # only these sections of a TOML file
    # seeds_skip = "games"              # or all but these
    # watch_seeds = true                # import again when the file changes

**A plain seeds file** has one address a line; `sitemap ADDRESS` reads a sitemap, and `#` starts a
comment.

    https://example.org/
    sitemap https://example.net/sitemap.xml

**A TOML seeds file** (a name ending in `.toml`) can group sites into sections:

    [[site]]
    url = "https://top.example/"

    [computers]
    title = "Computers"                  # other keys are ignored

    [[computers.site]]
    url = "https://c1.example/"
    name = "One"

    [[computers.site]]
    url = "https://c2.example/map.xml"
    sitemap = true

Sites outside any section are always taken. Section names are compared without regard to case. An
entry whose `url` is not an http or https address is skipped. The file may be up to 4 MiB.

After a crawl the report file (`report_file`) has a line for each site: pages fetched, stored and
skipped, and why.
