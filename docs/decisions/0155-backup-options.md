# 0155: What a backup holds, and backups made by the server

Date: 2027-01-02. Status: accepted. Adds to 0009.

## Context

A backup held the records, the text and the vectors. A new machine also needs the configuration, the seeds files, the accounts, the chats and the projects, and a backup nobody remembers to make is no backup. The owner is short of disk space.

## Decision

- A backup also copies the settings, into `settings/`, readable by its owner only. Vectors and settings can each be left out.
- The server can make one daily or weekly. It is off unless asked for.
- Before starting, the interface compares the size of the databases with the free space and does not start what cannot fit.
- `complete` is written last; only such a folder counts as the last backup.
- Old backups are never deleted by the program.

## Consequences

Scheduled backups fill the disk until old ones are removed by hand; the free-space check stops them before that harms the server. Restore puts back the databases only.
