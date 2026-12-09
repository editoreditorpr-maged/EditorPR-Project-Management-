# Editor PR Project Board

A task board and leave-approval app for Editor PR & Communications staff. It is a static web app, with no build step, backed by Supabase.

## Files
- `index.html`: the board. It covers tasks, sub-tasks, comments, attachments, activity history, leave requests, and the admin panel.
- `setup.html`: a one-time page that creates the grand admin account `maged`. It also handles admin password recovery.
- `sb-common.js`: the backend adapter. It gives the page a Firestore-style API (`window.PB`) on top of Supabase.
- `sb-config.js`: the Supabase project URL and anon key. The anon key is public by design; database security decides what each user can do.
- `supabase/migrations/`: the database schema, security rules, functions and storage bucket.

## Run locally
Serve the folder over http, then open http://localhost:8000/. The page needs internet access, because the Supabase library loads from a CDN.

```powershell
python -m http.server 8000 --bind 127.0.0.1
```

## First-time setup
1. Apply the migrations in `supabase/migrations/` to the Supabase project, in order.
2. Open `setup.html` and create the `maged` admin password.
3. Sign in on the board. Create every other user from the admin panel.

## Forgotten admin password
1. In the Supabase SQL editor, run `select pb_private.arm_admin_recovery();`.
2. Within 30 minutes, open `setup.html`. It lets you set a new admin password once, then closes again.
