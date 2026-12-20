# 0090: Checking the configuration through the API, and reload

Status: accepted; asked for by the owner

## Decision

- `POST /api/v1/admin/config/check` (and **Check the file** on Settings) runs the checks of `check-config`, connector options included, on the posted text or on the file.
- `POST /api/v1/admin/config/reload` (**Reload**) takes the file into use, whole or not at all. An invalid file is reported with the key and reason and nothing changes.
- Only `[[source]]` tables can change while running: the job manager, scheduler, search and administration already read them from one replaceable store. Sources whose folders or archives are opened at start (`serve_originals`, kind `zim`) count as settings.
- Any other difference needs a restart: dksearch checks the file, then starts again with the same command line. It refuses while an import runs, or when it cannot restart itself, and changes nothing.
- Both need `[admin] actions = true`.

## Consequences

Files the configuration names (ban lists, keys, secrets) are not compared: restart after changing one. Making more settings live would mean giving each service a way to replace its state; nothing has needed it yet.
