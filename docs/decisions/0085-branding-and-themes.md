# 0085: The owner's name, logo and theme

Status: accepted

## Context

Someone running their own instance may want it to carry their name, logo and colours.

## Decision

A `[branding]` table: name, logo, favicon, footer, one of five themes, three colours, and an extra stylesheet. The
files are read once at start and served from fixed addresses (`/assets/logo`, `/assets/favicon`,
`/assets/brand.css`); no request names a file. No JavaScript, and the content security policy is unchanged; logo and
favicon are served sandboxed because an SVG can carry script. Colours are checked, since they are written into the
stylesheet. There is no theme picker for visitors.

## Consequences

Changes need a restart. The Settings page of the administration interface edits them too, and refuses a file the
server could not start with. (Posted forms have their own limits, larger than a request target's: that page has more
fields than a query string may.)
