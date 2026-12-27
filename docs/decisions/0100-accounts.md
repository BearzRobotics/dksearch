# 0100. Accounts for other people, with their own chats

- Status: Accepted
- Date: 2026-12-26

## Context

The owner wants friends and family to use the chat without their conversations mixing with the owner's, and wants to decide what each may see and how much may be kept.

## Decision

The administrator makes accounts on the Users page of the administration interface. Registration at `/register` is off unless the administrator turns it on, with or without approval of each account; a new account sees only the sources chosen for new accounts (none by default), and at most five are made a minute. The shortest password is the administrator's setting (8 unless changed), also for the owner. An account has a name, a password (Argon2 hash only), the sources it may see, the most saved chats, the most questions in one chat, and whether safe search applies. They are in `users.json` in the data directory, mode 600.

Sign-in is the owner's login page with a name added, and works as the owner's does (ADR 0054): a cookie with an expiry and an HMAC keyed by the password hash. Disabling, deleting or changing the password ends it. Wrong passwords are limited to five a minute for a name and thirty a minute in all.

An account's sources are a scope, the same that API keys use, so search, documents, pictures and answers are all limited by it. Its chats are in `chats/users/NAME/`, and are saved whether or not `save_chats` is set. At a limit nothing is thrown away: the person is told to start a new chat or delete one. Deleting an account deletes its chats; so does making a new account under a name that had one.

Limiting an account's sources means little while visitors who are not logged in see everything, so the Users page can require a login.

## Rights

An account can be refused the chat or fuller answers. It can be given parts of the administration interface: imports and downloads; safe search; the accounts of ordinary users; or everything. Each route names what it needs and a route that names nothing is for administrators, so a new page is closed until someone opens it. Rights are read again on every request.

Sources, settings, access keys, models and maintenance are not offered in parts: a source can name any folder on the server, which amounts to reading any file the server can. Someone who looks after accounts gives no more sources than their own, and cannot change or delete an account that can sign in to the administration pages. They can set an ordinary user's password, and so could read that user's chats.

## Not done

Changing one's own password. Two-factor and organisation sign-in (on the roadmap, with clearance). Limits on questions per day. Chats saved before a source was taken from an account keep the passages they quoted. Whoever runs the server can read the chat files.
