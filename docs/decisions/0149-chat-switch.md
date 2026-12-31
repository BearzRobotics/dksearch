# 0149: A switch for the chat, and dinit service files

Date: 2026-12-31. Status: accepted.

## Context

The model that writes answers takes gigabytes of memory and much processor time on a machine that
has other work. `[answers] enabled` turns it off only with a restart, which cancels a running import.

## Decision

- The AI models page turns the chat off and on while the server runs. Off, no request reaches the
  model and Ollama is asked to unload it.
- The same form sets how long the model stays in memory after a request (`keep_alive`), 1 to 1440
  minutes. Zero is not offered: a question can make two calls and would load the model twice.
- Both live in `data_dir/chat.json`, not the configuration file, since they are changed while
  running. A file that cannot be understood leaves the chat off.
- `docs/deploy/dinit/` has service files beside the systemd units.

## Consequences

- Only the answering model is unloaded. An embedding model, if used, leaves memory on Ollama's own
  timer.
- The dinit files are written from dinit's manual and have not been run.
