# 0122: Drawings are edited in a container, through a shared folder

Date: 2026-12-27

## Context

The owner wants to edit SVG in the browser and keep Inkscape's features. A small in-page editor would damage
Inkscape drawings; Inkscape itself runs in a browser in LinuxServer's container, which has no interface to hand it a
file.

## Decision

- A folder shared with the container. dksearch writes a copy there and reads it back as a new file.
- Owner and admins only: the folder is open to whoever uses the container.
- What comes back is untrusted: fixed name, no links followed, size bound, kind checked.
- dksearch does not run or pull the container.

## Consequences

Bringing a copy back is a button, not automatic. Tried on 2026-12-28 with `lscr.io/linuxserver/inkscape` (Inkscape 1.4.2): the desktop opens in the browser, and a
copy saved there by Inkscape came back. The shared folder must exist before the container starts, or Docker makes it
owned by root; the settings page makes it.
