-- Project Board: document store with the same collection/doc layout the page used with Firestore.
create table public.pb_docs (
  col text not null,
  id text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (col, id)
);
comment on table public.pb_docs is 'Project Board documents. col = collection path (e.g. tasks, accounts), id = document id. Written only through public.pb_write.';
create index pb_docs_task_idx on public.pb_docs ((data->>'taskId')) where col in ('comments', 'activity');

alter table public.pb_docs enable row level security;
revoke all on public.pb_docs from anon, authenticated;
grant select on public.pb_docs to authenticated;

-- Private helpers (not exposed through the API).
create schema if not exists pb_private;
revoke all on schema pb_private from public;
grant usage on schema pb_private to authenticated;

create function pb_private.me() returns text
language sql stable security definer set search_path = '' as $$
  select d.data->>'user' from public.pb_docs d where d.col = 'uids' and d.id = (select auth.uid())::text
$$;

create function pb_private.acct(u text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select d.data from public.pb_docs d where d.col = 'accounts' and d.id = u
$$;

-- Grand admin and built-in sub admin; keep in step with ADMIN_USER / SUB_ADMIN_NAMES in index.html.
create function pb_private.is_grand() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(lower(pb_private.me()) = 'maged', false)
$$;

create function pb_private.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(
    pb_private.is_grand()
    or lower(pb_private.me()) = 'amr'
    or coalesce((pb_private.acct(pb_private.me())->>'admin')::boolean, false),
  false)
$$;

-- Signed in, known, and not locked (the grand admin can never be locked out).
create function pb_private.active() returns boolean
language sql stable security definer set search_path = '' as $$
  select pb_private.me() is not null and (
    pb_private.is_grand()
    or pb_private.acct(pb_private.me()) is null
    or not coalesce((pb_private.acct(pb_private.me())->>'locked')::boolean, false)
  )
$$;

revoke all on all functions in schema pb_private from public, anon;
grant execute on all functions in schema pb_private to authenticated;

-- Reads: active members see board data; anyone signed in sees their own uid mapping and account (so a locked user is told why).
create policy pb_read on public.pb_docs for select to authenticated using (
  col not in ('logins', 'meta') and (
    (select pb_private.active())
    or (col = 'uids' and id = (select auth.uid())::text)
    or (col = 'accounts' and id = (select pb_private.me()))
  )
);

-- Write rules (same as the Firestore rules). top = first path segment.
create function pb_private.may_write(top text, p_col text, p_id text, old jsonb, new jsonb,
                                     me text, grand boolean, admin boolean, active boolean)
returns boolean language plpgsql stable set search_path = '' as $$
declare
  changed text[];
begin
  if me is null or not active then return false; end if;
  if top in ('tasks', 'comments', 'activity') then return true; end if;
  if top in ('leaves', 'leaveAttempts') and p_col = top then
    if old is null then return new is not null and new->>'user' = me; end if;
    return true;
  end if;
  if top in ('logins', 'uids') and p_col = top then return admin; end if;
  if top = 'accounts' and p_col = 'accounts' then
    if new is null then return grand; end if;
    if grand then return true; end if;
    if old is null then
      -- Sub admins create plain accounts only; roles and departments are the grand admin's.
      return admin
        and not exists (select 1 from jsonb_object_keys(new) k
                        where k not in ('uid', 'created', 'createdBy', 'mustChange', 'departments'))
        and coalesce(jsonb_array_length(case when jsonb_typeof(new->'departments') = 'array' then new->'departments' end), 0) = 0;
    end if;
    changed := array(
      select k from (select jsonb_object_keys(new) k union select jsonb_object_keys(old)) s
      where (new->k) is distinct from (old->k));
    if admin and changed <@ array['uid', 'mustChange'] then return true; end if;
    if p_id = me and changed <@ array['mustChange'] and (new->>'mustChange') = 'false' then return true; end if;
    return false;
  end if;
  return false;
end $$;
revoke all on function pb_private.may_write(text, text, text, jsonb, jsonb, text, boolean, boolean, boolean) from public, anon;
grant execute on function pb_private.may_write(text, text, text, jsonb, jsonb, text, boolean, boolean, boolean) to authenticated;

-- All writes: a list of {op: set|update|delete, path: 'col/id', data} applied in order, in one transaction.
create function public.pb_write(ops jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare
  o jsonb; parts text[]; n int; v_col text; v_id text; v_top text; v_op text;
  v_old jsonb; v_new jsonb;
  v_me text := pb_private.me();
  v_grand boolean := pb_private.is_grand();
  v_admin boolean := pb_private.is_admin();
  v_active boolean := pb_private.active();
begin
  if auth.uid() is null then raise exception 'Not signed in.' using errcode = '42501'; end if;
  if jsonb_typeof(ops) is distinct from 'array' then raise exception 'ops must be an array' using errcode = '22023'; end if;
  for o in select value from jsonb_array_elements(ops) loop
    v_op := o->>'op';
    parts := string_to_array(o->>'path', '/');
    n := coalesce(array_length(parts, 1), 0);
    if n = 0 or n % 2 <> 0 or exists (select 1 from unnest(parts) p where p = '') then
      raise exception 'Invalid document path: %', o->>'path' using errcode = '22023';
    end if;
    v_col := array_to_string(parts[1:n-1], '/');
    v_id := parts[n];
    v_top := parts[1];
    select d.data into v_old from public.pb_docs d where d.col = v_col and d.id = v_id for update;
    if v_op = 'set' then
      v_new := o->'data';
    elsif v_op = 'update' then
      if v_old is null then raise exception 'No document to update: %', o->>'path' using errcode = 'P0002'; end if;
      v_new := v_old || coalesce(o->'data', '{}'::jsonb);
    elsif v_op = 'delete' then
      v_new := null;
    else
      raise exception 'Unknown operation: %', v_op using errcode = '22023';
    end if;
    if v_op <> 'delete' and jsonb_typeof(v_new) is distinct from 'object' then
      raise exception 'Document data must be an object.' using errcode = '22023';
    end if;
    if not pb_private.may_write(v_top, v_col, v_id, v_old, v_new, v_me, v_grand, v_admin, v_active) then
      raise exception 'Missing or insufficient permissions.' using errcode = '42501';
    end if;
    if v_new is null then
      if v_old is not null then
        delete from public.pb_docs where col = v_col and id = v_id;
        -- Deleting a user's login (grand admin only) also removes the sign-in itself.
        if v_top = 'logins' and v_grand and lower(v_id) <> 'maged' and v_old ? 'email' then
          delete from auth.users where email = v_old->>'email';
        end if;
      end if;
    else
      insert into public.pb_docs (col, id, data, updated_at) values (v_col, v_id, v_new, now())
      on conflict (col, id) do update set data = excluded.data, updated_at = now();
    end if;
  end loop;
end $$;

-- Creates a confirmed email/password sign-in for a username (no email is sent).
create function pb_private.new_auth_user(p_user text, p_hash text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := gen_random_uuid();
  v_local text;
  v_email text;
begin
  v_local := trim(both '-' from lower(regexp_replace(p_user, '[^A-Za-z0-9]+', '-', 'g')));
  if v_local = '' then v_local := 'user'; end if;
  v_email := v_local || '.' || encode(extensions.gen_random_bytes(3), 'hex') || '@projectboard.example.com';
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change,
    email_change_token_current, phone_change, phone_change_token, reauthentication_token,
    is_sso_user, is_anonymous)
  values ('00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated', v_email,
    extensions.crypt(p_hash, extensions.gen_salt('bf')), now(),
    '{"provider":"email","providers":["email"]}'::jsonb, jsonb_build_object('username', p_user), now(), now(),
    '', '', '', '', '', '', '', '', false, false);
  insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (v_uid::text, v_uid,
    jsonb_build_object('sub', v_uid::text, 'email', v_email, 'email_verified', true),
    'email', now(), now(), now());
  return jsonb_build_object('uid', v_uid, 'email', v_email);
end $$;
revoke all on function pb_private.new_auth_user(text, text) from public, anon, authenticated;

-- Admins: create a sign-in, or reset the password of an existing one (keeps the same uid and email).
create function public.pb_create_login(p_user text, p_hash text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_email text; v_uid uuid;
begin
  if not pb_private.active() or not pb_private.is_admin() then
    raise exception 'Missing or insufficient permissions.' using errcode = '42501';
  end if;
  if p_user !~ '^[A-Za-z0-9_.-]{3,32}$' then raise exception 'Invalid username.' using errcode = '22023'; end if;
  if length(coalesce(p_hash, '')) < 6 then raise exception 'Password too short.' using errcode = '22023'; end if;
  select d.data->>'email' into v_email from public.pb_docs d where d.col = 'logins' and d.id = p_user;
  if v_email is not null then select u.id into v_uid from auth.users u where u.email = v_email; end if;
  if v_uid is not null then
    if not pb_private.is_grand() and (lower(p_user) in ('maged', 'amr')
        or coalesce((pb_private.acct(p_user)->>'admin')::boolean, false)) then
      raise exception 'Only the grand admin can reset an admin password.' using errcode = '42501';
    end if;
    update auth.users set encrypted_password = extensions.crypt(p_hash, extensions.gen_salt('bf')), updated_at = now()
    where id = v_uid;
    return jsonb_build_object('uid', v_uid, 'email', v_email);
  end if;
  return pb_private.new_auth_user(p_user, p_hash);
end $$;

-- Before sign-in: username -> sign-in address.
create function public.pb_login_email(p_user text) returns text
language sql stable security definer set search_path = '' as $$
  select d.data->>'email' from public.pb_docs d where d.col = 'logins' and d.id = p_user
$$;

create function public.pb_is_setup() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.pb_docs d where d.col = 'meta' and d.id = 'setup')
$$;

-- One-time setup (setup.html): creates the grand admin while the board has no accounts.
create function public.pb_setup(p_user text, p_hash text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  r jsonb; v_now bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  perform pg_advisory_xact_lock(424242);
  if exists (select 1 from public.pb_docs d where d.col = 'meta' and d.id = 'setup') then
    raise exception 'The board is already set up.' using errcode = 'P0001', hint = 'already-setup';
  end if;
  if lower(coalesce(p_user, '')) <> 'maged' then raise exception 'Setup creates the grand admin only.' using errcode = '22023'; end if;
  if length(coalesce(p_hash, '')) < 6 then raise exception 'Password too short.' using errcode = '22023'; end if;
  r := pb_private.new_auth_user(p_user, p_hash);
  insert into public.pb_docs (col, id, data) values
    ('meta', 'setup', jsonb_build_object('by', r->>'uid', 'user', p_user, 'at', v_now)),
    ('accounts', p_user, jsonb_build_object('uid', r->>'uid', 'created', v_now, 'createdBy', 'setup', 'mustChange', false, 'departments', '[]'::jsonb)),
    ('uids', r->>'uid', jsonb_build_object('user', p_user)),
    ('logins', p_user, jsonb_build_object('email', r->>'email'));
end $$;

revoke all on function public.pb_write(jsonb) from public, anon;
revoke all on function public.pb_create_login(text, text) from public, anon;
revoke all on function public.pb_login_email(text) from public;
revoke all on function public.pb_is_setup() from public;
revoke all on function public.pb_setup(text, text) from public;
grant execute on function public.pb_write(jsonb) to authenticated;
grant execute on function public.pb_create_login(text, text) to authenticated;
grant execute on function public.pb_login_email(text) to anon, authenticated;
grant execute on function public.pb_is_setup() to anon, authenticated;
grant execute on function public.pb_setup(text, text) to anon, authenticated;

-- Live updates.
alter publication supabase_realtime add table public.pb_docs;

-- Attachments: private bucket, 5 MB per file, active members only.
insert into storage.buckets (id, name, public, file_size_limit)
values ('attachments', 'attachments', false, 5242880)
on conflict (id) do nothing;

create policy pb_attachments_read on storage.objects for select to authenticated
  using (bucket_id = 'attachments' and (select pb_private.active()));
create policy pb_attachments_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'attachments' and (select pb_private.active()));
