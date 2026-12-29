# 0133: The chant and score tools are subcommands

Date: 2026-12-29

## Context

0130 shipped them as Python scripts in `contrib/`. The project is Zig, and the owner asked for subcommands.

## Decision

`dksearch chant2musicxml` and `dksearch score` replace them, with their tests in the normal build. Engraving is still
done by Gregorio, LuaLaTeX, MuseScore and `pdftocairo`.

## Consequences

This replaces the two scripts named in 0130. The programs they run are needed only for these commands.
