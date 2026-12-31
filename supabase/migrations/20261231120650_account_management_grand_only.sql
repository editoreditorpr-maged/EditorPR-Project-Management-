-- Accounts and sign-ins: only the grand admin manages them, as the admin panel already shows.
-- Before this, a sub admin could call the API directly to rewrite uids/logins, or create a look-alike
-- username (MAGED), and act as the grand admin.

create or replace function pb_private.may_write(top text, p_col text, p_id text, old jsonb, new jsonb,
                                     me text, grand boolean, admin boolean, active boolean)
returns boolean language plpgsql stable set search_path = '' as $$
declare
  changed text[];
begin
  if me is null or not active then return false; end if;
  if top in ('tasks', 'comments', 'activity') then return true; end if;
  if p_col = 'leaves' then return pb_private.may_write_leave(old, new, me, grand, admin); end if;
  -- Refused attempts are a log for HR: add your own, never change them.
  if p_col = 'leaveAttempts' then
    if new is null then return grand; end if;
    return coalesce(old is null and new->>'user' = me, false);
  end if;
  -- uids decides who a session is, and logins where a username signs in: grand admin only.
  if p_col in ('logins', 'uids') then return grand; end if;
  if p_col = 'accounts' then
    if grand then return true; end if;
    if old is null or new is null then return false; end if;
    changed := array(
      select k from (select jsonb_object_keys(new) k union select jsonb_object_keys(old)) s
      where (new->k) is distinct from (old->k));
    -- Everyone else may only clear their own "must change password" flag.
    return coalesce(p_id = me and changed <@ array['mustChange'] and (new->>'mustChange') = 'false', false);
  end if;
  return false;
end $$;

-- Grand admin: create a sign-in, or reset the password of an existing one (keeps the same uid and email).
create or replace function public.pb_create_login(p_user text, p_hash text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_email text; v_uid uuid;
begin
  if not pb_private.active() or not pb_private.is_grand() then
    raise exception 'Missing or insufficient permissions.' using errcode = '42501';
  end if;
  if p_user is null or p_user !~ '^[A-Za-z0-9_.-]{3,32}$' then raise exception 'Invalid username.' using errcode = '22023'; end if;
  if length(coalesce(p_hash, '')) < 6 then raise exception 'Password too short.' using errcode = '22023'; end if;
  -- Admin names are matched without case, so a second spelling of an existing name is refused.
  if exists (select 1 from public.pb_docs d where d.col = 'accounts' and lower(d.id) = lower(p_user) and d.id <> p_user) then
    raise exception 'That username is taken.' using errcode = '22023';
  end if;
  select d.data->>'email' into v_email from public.pb_docs d where d.col = 'logins' and d.id = p_user;
  if v_email is not null then select u.id into v_uid from auth.users u where u.email = v_email; end if;
  if v_uid is not null then
    update auth.users set encrypted_password = extensions.crypt(p_hash, extensions.gen_salt('bf')), updated_at = now()
    where id = v_uid;
    return jsonb_build_object('uid', v_uid, 'email', v_email);
  end if;
  return pb_private.new_auth_user(p_user, p_hash);
end $$;
