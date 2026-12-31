# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Editor PR Project Board: a task board and leave-approval app for Editor PR & Communications staff. It is a static site (plain ES5-style JavaScript, no framework, no `package.json`) backed by Supabase. There is no build step, linter or test suite.

## Commands

Serve the folder over HTTP, then open http://localhost:8000/ (internet is required, because supabase-js and JSZip load from CDNs):

```
python -m http.server 8000 --bind 127.0.0.1
```

`sb-config.js` points at one hosted Supabase project and there is no separate dev configuration, so a locally served page reads and writes that project's data.

Apply the files in `supabase/migrations/` in filename order. `setup.html` creates the grand admin once on an empty database. To recover a forgotten admin password, run `select pb_private.arm_admin_recovery();` in the Supabase SQL editor, then open `setup.html` within 30 minutes (one use).

## Architecture

Script order matters: supabase-js, then `sb-config.js` (`window.PB_SUPABASE`), then `sb-common.js` (`window.PB`), then the page's inline script. `index.html` and `setup.html` both load this chain and pin the same supabase-js version.

### Data layer: Firestore API over one Postgres table

The app was written for Firestore and later moved to Supabase. `sb-common.js` keeps the Firestore-style API (`PB.db.doc/collection/batch/onSnapshot`), so page code should go through `PB`, not call Supabase directly.

- All documents live in `public.pb_docs (col, id, data jsonb)`. A new field or collection needs no table change, but a new collection does need a rule in `pb_private.may_write`, which denies by default.
- Reads use row-level security (`pb_read`). `logins` and `meta` are never readable by clients; every other collection is readable by any active user.
- Clients cannot write to the table directly. Every write is a list of ops sent to the `pb_write` RPC, which runs them in one transaction and checks each with `may_write`. `update` is a shallow merge, so nested values such as a task's `subtasks` array are replaced whole.
- Queries support a single `==` filter only. Sorting and all other filtering happen in the page.
- `onSnapshot` re-reads the whole query, debounced, whenever anything in its collection changes; it does not apply diffs.

Collections: `tasks` (sub-tasks and attachment metadata embedded), `comments` and `activity` (linked by `taskId`, subscribed only while a card's thread or history is open), `leaves`, `leaveAttempts`, `accounts` (keyed by username; roles, departments, leave quotas), `uids` (auth uid to username), `logins` (username to generated auth email), `meta`.

### Accounts and sign-in

Users sign in with a username. `pb_login_email` maps it to a synthetic email for Supabase Auth, and the page SHA-256 hashes the password first, so the hash is what Supabase treats as the password. Creating, resetting or deleting a user must keep `accounts`, `uids` and `logins` in step, which is done with one batch. Deleting a `logins` document as grand admin also deletes the auth user, inside `pb_write`.

### Roles

- Grand admin: `maged`, hardcoded. The only one who can create, lock or delete users, reset passwords, and change roles, departments and leave quotas. The database enforces this: `accounts`, `uids` and `logins` are writable by the grand admin only, except that users clear their own `mustChange` flag.
- Sub admins: `amr` (hardcoded) or an account with `admin: true`.
- `supervisor`, `hr` and `ahr` (assistant HR, view only) flags on the account. Supervisors are scoped by shared `departments`.

The hardcoded names exist in several places that must change together: `ADMIN_USER` and `SUB_ADMIN_NAMES` in `index.html`, the username field in `setup.html`, and the SQL functions (`is_grand`, `is_admin`, `pb_write`, `pb_setup`, and the recovery functions).

Role checks in `index.html` (`canDelete`, `canReviewLeave`, `canSeeLeave`, `deptVisible`) only control the interface; what the database allows is decided by `may_write`. Leave requests are enforced in both places: `pb_private.may_write_leave` mirrors `canReviewLeave`, `canArchiveLeave` and the submit form, including the exact fields each step may change, so a new leave field or step needs a migration as well as a page change. Task permissions are enforced in the page only. A rule that must really hold belongs in a migration.

### The page (`index.html`)

One inline script holds all state in module-level variables. `startListeners()` fills them from snapshots, and `render()` rebuilds the HTML strings from scratch. Consequences:

- Escape every user-supplied value with `esc()` when building HTML (`xe()` for the Word XML).
- Buttons inside rendered content use delegated listeners keyed on `data-act`, not per-element handlers.
- "Delete" on a board card archives it. Permanent deletion is `purgeTask`, from the archive tab, which also removes the task's comments and activity.
- Moving a repeating task to Done creates the next occurrence in the page (`setStatus` calls `spawnNext`).

Domain rules: leave goes `pending`, then `sup-approved` (supervisor), then `approved` (HR), and the grand admin can act at either step. The weekend is Friday and Saturday, so balances count neither, and calendar weeks start on Saturday. Dates are local `YYYY-MM-DD` strings (`isoLocal`), while timestamps are epoch milliseconds.

The logo images are base64 on very long lines, so cut line length when searching or printing `index.html` (for example `grep -n … index.html | cut -c1-200`).
