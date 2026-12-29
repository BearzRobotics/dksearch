# 0131: A page of templates, and templates people add

Date: 2026-12-29

## Context

The owner wants one page with every template, a search box, several chosen at once, and room for their own.

## Decision

- `/templates` lists dksearch's templates, the server's and the person's; ticked ones are copied into a project.
- Added templates are plain files under `data_dir/templates/system` and `templates/users/NAME`; only the kinds a
  project takes. The owner, or an account that manages any part of the server, changes the shared ones.

## Consequences

An added document is copied as it is: nothing of the project is filled into it. Shared templates do not count against
an account's space.
