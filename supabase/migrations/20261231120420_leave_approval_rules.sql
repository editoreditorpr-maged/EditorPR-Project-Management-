-- Leave requests: enforce the approval steps in the database, not only in the page.
-- Before this, any active user could change or delete any existing leave request, including approving their own.
-- Keep in step with canReviewLeave / canArchiveLeave / leaveClick in index.html.

create function pb_private.shares_dept(a text, b text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1
    from jsonb_array_elements_text(case when jsonb_typeof(pb_private.acct(a)->'departments') = 'array'
                                        then pb_private.acct(a)->'departments' else '[]'::jsonb end) x
    join jsonb_array_elements_text(case when jsonb_typeof(pb_private.acct(b)->'departments') = 'array'
                                        then pb_private.acct(b)->'departments' else '[]'::jsonb end) y on x = y)
$$;

create function pb_private.may_write_leave(old jsonb, new jsonb, me text, grand boolean, admin boolean)
returns boolean language plpgsql stable set search_path = '' as $$
declare
  is_sup boolean := coalesce((pb_private.acct(me)->>'supervisor')::boolean, false);
  is_hr boolean := coalesce((pb_private.acct(me)->>'hr')::boolean, false);
  owner_ text := old->>'user';
  st_old text := old->>'status';
  st_new text := new->>'status';
  changed text[];
  may_review boolean;
begin
  -- The page never deletes a request; it cancels or archives it.
  if new is null then return grand; end if;

  -- New request: for yourself, not yet approved. A supervisor's own request goes straight to HR.
  if old is null then
    return coalesce(new->>'user' = me
      and (st_new = 'pending' or (st_new = 'sup-approved' and is_sup))
      and not exists (select 1 from jsonb_object_keys(new) k
                      where k not in ('user', 'type', 'from', 'to', 'reason', 'status', 'created')), false);
  end if;

  changed := array(
    select k from (select jsonb_object_keys(new) k union select jsonb_object_keys(old)) s
    where (new->k) is distinct from (old->k));

  -- Archive a closed request, or restore it: the requester or an admin.
  if changed <@ array['archived', 'archivedAt'] then
    return coalesce((owner_ = me or admin)
      and ((new->>'archived') = 'false' or st_old not in ('pending', 'sup-approved')), false);
  end if;

  -- Cancel your own open request.
  if changed = array['status'] and st_new = 'cancelled' then
    return coalesce(owner_ = me and st_old in ('pending', 'sup-approved'), false);
  end if;

  -- Review: supervisor of a shared department first, then HR. Nobody reviews their own request except the grand admin.
  may_review := coalesce(grand or (owner_ <> me and (
    (st_old = 'pending' and is_sup and pb_private.shares_dept(me, owner_))
    or (st_old = 'sup-approved' and is_hr))), false);
  if not may_review then return false; end if;
  if st_old = 'pending' and st_new = 'sup-approved' then
    return coalesce(changed <@ array['status', 'supBy', 'supAt'] and new->>'supBy' = me, false);
  end if;
  if (st_old = 'sup-approved' and st_new = 'approved')
     or (st_old in ('pending', 'sup-approved') and st_new = 'rejected') then
    return coalesce(changed <@ array['status', 'reviewedBy', 'reviewedAt'] and new->>'reviewedBy' = me, false);
  end if;
  return false;
end $$;

revoke all on function pb_private.shares_dept(text, text) from public, anon;
revoke all on function pb_private.may_write_leave(jsonb, jsonb, text, boolean, boolean) from public, anon;
grant execute on function pb_private.shares_dept(text, text) to authenticated;
grant execute on function pb_private.may_write_leave(jsonb, jsonb, text, boolean, boolean) to authenticated;

-- Same as before except for the leaves and leaveAttempts rules.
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
