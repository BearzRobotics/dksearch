# 0101. Downloads beside imports, and imports that give way

- Status: Accepted
- Date: 2026-12-27

## Context

One job ran at a time, so a queue of large ZIM downloads kept anything from being imported for hours, and a restart forgot the queue.

## Decision

A download touches no data file, so it has its own place and runs beside whatever else does. Imports, checks, backups and the rest still run one at a time.

The dashboard sets the priority of imports started by the server: equal, giving way (the default) or only what is left over. It is the processor priority of the importing thread, so an idle machine still gives an import all it has. It can also import each ZIM file as soon as it is downloaded.

What downloads and what waits is written to `queue.json` in the data directory and taken up again at the start. Cancelling forgets what waited behind the cancelled job; stopping the server does not.

## Not done

The priority does not reach the graphics card or Ollama, so making vectors and answering questions still share them. Vectors are best made when nothing else is using the machine.
