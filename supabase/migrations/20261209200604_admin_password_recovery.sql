-- Admin password recovery.
-- Arm it with database access only (Supabase SQL editor, or Claude via the Supabase connection):
--     select pb_private.arm_admin_recovery();      -- opens a 30-minute, one-use window
-- Then open setup.html: it switches to "Reset admin password" while the window is open.

create function pb_private.arm_admin_recovery(p_minutes int default 30) returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare v_until timestamptz;
begin
  if not exists (select 1 from public.pb_docs d where d.col = 'accounts' and lower(d.id) = 'maged') then
    raise exception 'There is no admin account yet. Use setup.html to create it.' using errcode = 'P0002';
  end if;
  if p_minutes is null or p_minutes < 1 or p_minutes > 120 then
    raise exception 'Choose between 1 and 120 minutes.' using errcode = '22023';
  end if;
  v_until := now() + make_interval(mins => p_minutes);
  insert into public.pb_docs (col, id, data, updated_at)
  values ('meta', 'recovery', jsonb_build_object('until', v_until, 'armedAt', now()), now())
  on conflict (col, id) do update set data = excluded.data, updated_at = now();
  return v_until;
end $$;

create function pb_private.disarm_admin_recovery() returns void
language sql security definer set search_path = '' as $$
  delete from public.pb_docs where col = 'meta' and id = 'recovery'
$$;

-- Database owner only: no API role may arm or disarm recovery.
revoke all on function pb_private.arm_admin_recovery(int) from public, anon, authenticated;
revoke all on function pb_private.disarm_admin_recovery() from public, anon, authenticated;

create function public.pb_recovery_open() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.pb_docs d
    where d.col = 'meta' and d.id = 'recovery' and (d.data->>'until')::timestamptz > now())
$$;

-- Sets a new admin password while recovery is armed; one use, then the window closes.
create function public.pb_recover_admin(p_user text, p_hash text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_user text; v_email text; v_uid uuid; v_acct jsonb; r jsonb;
begin
  perform pg_advisory_xact_lock(424243);
  if not public.pb_recovery_open() then
    raise exception 'Admin recovery is not open.' using errcode = '42501', hint = 'recovery-closed';
  end if;
  if lower(coalesce(p_user, '')) <> 'maged' then raise exception 'Recovery resets the grand admin only.' using errcode = '22023'; end if;
  if length(coalesce(p_hash, '')) < 6 then raise exception 'Password too short.' using errcode = '22023'; end if;

  select d.id, d.data into v_user, v_acct from public.pb_docs d where d.col = 'accounts' and lower(d.id) = 'maged' limit 1;
  if v_user is null then raise exception 'There is no admin account.' using errcode = 'P0002'; end if;

  select d.data->>'email' into v_email from public.pb_docs d where d.col = 'logins' and d.id = v_user;
  if v_email is not null then select u.id into v_uid from auth.users u where u.email = v_email; end if;

  if v_uid is not null then
    update auth.users set encrypted_password = extensions.crypt(p_hash, extensions.gen_salt('bf')),
      banned_until = null, updated_at = now()
    where id = v_uid;
    -- Sign out every existing session of the admin.
    delete from auth.sessions where user_id = v_uid;
  else
    -- The sign-in itself is gone: make a new one and point the account at it.
    r := pb_private.new_auth_user(v_user, p_hash);
    v_uid := (r->>'uid')::uuid;
    delete from public.pb_docs where col = 'uids' and data->>'user' = v_user;
    insert into public.pb_docs (col, id, data) values ('uids', v_uid::text, jsonb_build_object('user', v_user))
      on conflict (col, id) do update set data = excluded.data, updated_at = now();
    insert into public.pb_docs (col, id, data) values ('logins', v_user, jsonb_build_object('email', r->>'email'))
      on conflict (col, id) do update set data = excluded.data, updated_at = now();
  end if;

  update public.pb_docs
    set data = data || jsonb_build_object('uid', v_uid::text, 'locked', false, 'mustChange', false), updated_at = now()
    where col = 'accounts' and id = v_user;
  delete from public.pb_docs where col = 'meta' and id = 'recovery';
end $$;

revoke all on function public.pb_recovery_open() from public;
revoke all on function public.pb_recover_admin(text, text) from public;
grant execute on function public.pb_recovery_open() to anon, authenticated;
grant execute on function public.pb_recover_admin(text, text) to anon, authenticated;
