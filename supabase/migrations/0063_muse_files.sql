-- =====================================================================
-- 0063 - Muse, stage 4: attachments and entity pictures
-- - Files stay where the app keeps them (item-attachments, entity-avatars),
--   at the paths the app makes ({household}/{item or entity}/{uuid}{ext}),
--   with the app's rules: any type and size for an attachment (as the app,
--   up to the project's upload limit), a JPEG for a picture.
-- - A separate edge function, muse-files, does the Storage part with the
--   service role key on the server: short signed URLs to download and to
--   upload, checking the file after upload, deleting files. It asks this
--   database first, through muse_files_call (service role only), which checks
--   the token, the scope, the limits and the visibility, as muse_call does.
-- - Paths are made here, never by the caller, and never answered to it.
-- - Deleting keeps the file 30 days (muse_files), so undo brings it back;
--   uploads not completed within 30 minutes are discarded after 3 hours.
-- Run once, after 0062.
-- =====================================================================

-- Uploads opened by Muse, until completed or discarded.
create table public.muse_uploads (
  id            uuid primary key default gen_random_uuid(),
  token_id      uuid not null references public.muse_tokens (id) on delete cascade,
  household_id  uuid not null references public.households (id) on delete cascade,
  kind          text not null check (kind in ('attachment', 'picture')),
  target_id     uuid not null,
  bucket        text not null,
  path          text not null unique,
  file_name     text not null,
  content_type  text not null,
  declared_size bigint not null,
  created_at    timestamptz not null default now(),
  completed_at  timestamptz,
  discarded_at  timestamptz,
  attachment_id uuid
);
alter table public.muse_uploads enable row level security;
revoke all on public.muse_uploads from public, anon, authenticated;

-- Files Muse uploaded or let go: a file no longer used is removed 30 days after.
create table public.muse_files (
  bucket      text not null,
  path        text not null,
  released_at timestamptz,
  primary key (bucket, path)
);
alter table public.muse_files enable row level security;
revoke all on public.muse_files from public, anon, authenticated;

-- The project's upload limit (Supabase), the only size rule the app has.
create function public.muse_file_limit() returns bigint
language sql immutable set search_path = '' as $$ select 52428800::bigint $$;

-- A file name as kept: its last part only (no folders), no control characters, at most 200 characters.
create function public.muse_file_name(p_name text) returns text
language sql immutable set search_path = '' as $$
  select nullif(left(btrim(regexp_replace(regexp_replace(coalesce(p_name, ''), '^.*[/\\]', ''),
                                          '[[:cntrl:]]', '', 'g')), 200), '')
$$;

-- The extension the app gives a stored file: from the name, lower case, letters and digits.
create function public.muse_file_ext(p_name text) returns text
language sql immutable set search_path = '' as $$
  select case when strpos(p_name, '.') = 0 then ''
              else regexp_replace(lower(substring(p_name from '(\.[^.]*)$')), '[^.a-z0-9]', '', 'g') end
$$;

create function public.muse_object(p_bucket text, p_path text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('size', (o.metadata ->> 'size')::bigint,
                            'content_type', o.metadata ->> 'mimetype', 'owner', o.owner)
  from storage.objects o where o.bucket_id = p_bucket and o.name = p_path
$$;

-- ---------------------------------------------------------------------
-- Writes (through muse_write: full scope, request id, write limit, history).
-- ---------------------------------------------------------------------
create function public.muse_open_upload(p_token public.muse_tokens, p_kind text, p_params jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_target uuid;
  v_name text;
  v_type text := coalesce(public.muse_text(p_params, 'content_type', 100), 'application/octet-stream');
  v_size bigint;
  v_household uuid := public.current_household_id();
  v_path text;
  v_id uuid;
begin
  if p_kind = 'attachment' then
    perform public.muse_only(p_params, array['item_id', 'file_name', 'content_type', 'size']);
    v_target := (public.muse_find(public.muse_uuid(p_params, 'item_id'))).id;
  else
    perform public.muse_only(p_params, array['entity_id', 'file_name', 'content_type', 'size']);
    v_target := public.muse_uuid(p_params, 'entity_id');
    if v_target is null or not public.can_see_entity(v_target) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    -- The app keeps every picture as a JPEG.
    if v_type <> 'image/jpeg' then
      raise exception 'a picture is a JPEG (content_type image/jpeg)' using errcode = '22023';
    end if;
  end if;
  v_name := public.muse_file_name(coalesce(public.muse_text(p_params, 'file_name', 400),
                                           case when p_kind = 'picture' then 'picture.jpg' end));
  if v_name is null then
    raise exception 'file_name is required' using errcode = '22023';
  end if;
  if v_type !~ '^[a-z0-9.+-]+/[a-z0-9.+-]+$' then
    raise exception 'content_type must be a type such as application/pdf' using errcode = '22023';
  end if;
  if jsonb_typeof(p_params -> 'size') is distinct from 'number' then
    raise exception 'size (in bytes) is required' using errcode = '22023';
  end if;
  v_size := (p_params ->> 'size')::bigint;
  if v_size < 1 then
    raise exception 'size must be at least 1 byte' using errcode = '22023';
  end if;
  if v_size > public.muse_file_limit() then
    perform public.muse_fail(413, jsonb_build_object('error', 'file_too_large',
      'max_bytes', public.muse_file_limit()));
  end if;
  v_path := v_household || '/' || v_target || '/' || gen_random_uuid()
            || case when p_kind = 'picture' then '.jpg' else public.muse_file_ext(v_name) end;
  insert into public.muse_uploads (token_id, household_id, kind, target_id, bucket, path, file_name,
                                   content_type, declared_size)
  values (p_token.id, v_household, p_kind, v_target,
          case when p_kind = 'picture' then 'entity-avatars' else 'item-attachments' end,
          v_path, v_name, v_type, v_size)
  returning id into v_id;
  return jsonb_build_object('upload_id', v_id, 'complete_within_minutes', 30);
end;
$$;

-- The upload of this token, still open and in time, with its file in Storage as declared.
create function public.muse_check_upload(p_token public.muse_tokens, p_kind text, p_params jsonb)
returns public.muse_uploads
language plpgsql security definer set search_path = '' as $$
declare
  v_up public.muse_uploads;
  v_obj jsonb;
begin
  perform public.muse_only(p_params, array['upload_id']);
  select * into v_up from public.muse_uploads u
  where u.id = public.muse_uuid(p_params, 'upload_id') and u.token_id = p_token.id and u.kind = p_kind;
  if v_up.id is null then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  if v_up.completed_at is not null or v_up.discarded_at is not null then
    perform public.muse_fail(409, jsonb_build_object('error', 'conflict', 'message', 'the upload is already closed'));
  end if;
  if v_up.created_at < now() - interval '30 minutes' then
    perform public.muse_fail(409, jsonb_build_object('error', 'upload_expired',
      'message', 'not completed within 30 minutes; open a new upload'));
  end if;
  v_obj := public.muse_object(v_up.bucket, v_up.path);
  if v_obj is null then
    perform public.muse_fail(409, jsonb_build_object('error', 'upload_missing',
      'message', 'no file was uploaded yet'));
  end if;
  if (v_obj ->> 'size')::bigint is distinct from v_up.declared_size
     or (v_obj ->> 'size')::bigint > public.muse_file_limit() then
    perform public.muse_fail(400, jsonb_build_object('error', 'rejected',
      'message', 'the uploaded file is not the size declared'));
  end if;
  if (v_obj ->> 'content_type') is distinct from v_up.content_type then
    perform public.muse_fail(400, jsonb_build_object('error', 'rejected',
      'message', 'the uploaded file is not the type declared'));
  end if;
  return v_up;
end;
$$;

create function public.muse_attachment_row(p_id uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', a.id, 'item_id', a.item_id, 'file_name', a.file_name,
    'content_type', o.metadata ->> 'mimetype', 'size', (o.metadata ->> 'size')::bigint,
    'uploaded_at', a.created_at,
    'uploaded_by', coalesce(
      (select l.member_id from public.activity_log l
       where l.tbl = 'attachments' and l.op = 'I' and l.row_key = jsonb_build_object('id', a.id)
       order by l.id limit 1),
      (select m.id from public.members m where m.user_id = o.owner)))
  from public.attachments a
  left join storage.objects o on o.bucket_id = 'item-attachments' and o.name = a.storage_path
  where a.id = p_id
$$;

create function public.muse_complete_attachment(p_token public.muse_tokens, p_params jsonb, p_today date)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_up public.muse_uploads := public.muse_check_upload(p_token, 'attachment', p_params);
  v_id uuid;
begin
  if not public.can_see_item(v_up.target_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  -- As the app: the row that shows the file on the item.
  insert into public.attachments (item_id, storage_path, file_name)
  values (v_up.target_id, v_up.path, v_up.file_name)
  returning id into v_id;
  update public.muse_uploads set completed_at = now(), attachment_id = v_id where id = v_up.id;
  insert into public.muse_files (bucket, path) values (v_up.bucket, v_up.path) on conflict do nothing;
  return jsonb_build_object('attachment', public.muse_attachment_row(v_id),
                            'item', public.muse_written(v_up.target_id, p_today));
end;
$$;

-- As the app: the picture replaces an emoji or an older picture; the older file is let go.
create function public.muse_complete_picture(p_token public.muse_tokens, p_params jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_up public.muse_uploads := public.muse_check_upload(p_token, 'picture', p_params);
  v_old text;
begin
  if not public.can_see_entity(v_up.target_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  select e.avatar_path into v_old from public.entities e where e.id = v_up.target_id;
  update public.entities set avatar_path = v_up.path, avatar_emoji = null where id = v_up.target_id;
  update public.muse_uploads set completed_at = now() where id = v_up.id;
  insert into public.muse_files (bucket, path) values (v_up.bucket, v_up.path) on conflict do nothing;
  if v_old is not null then
    insert into public.muse_files (bucket, path, released_at) values ('entity-avatars', v_old, now())
    on conflict (bucket, path) do update set released_at = now();
  end if;
  return jsonb_build_object('entity_id', v_up.target_id, 'has_photo', true);
end;
$$;

create function public.muse_delete_attachment(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_row public.attachments;
begin
  perform public.muse_only(p_params, array['id']);
  select * into v_row from public.attachments a where a.id = public.muse_uuid(p_params, 'id');
  if v_row.id is null or not public.can_see_item(v_row.item_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  delete from public.attachments where id = v_row.id;
  insert into public.muse_files (bucket, path, released_at) values ('item-attachments', v_row.storage_path, now())
  on conflict (bucket, path) do update set released_at = now();
  return jsonb_build_object('deleted', v_row.id, 'restore_until', now() + interval '30 days',
                            'item', public.muse_written(v_row.item_id, p_today));
end;
$$;

-- As the app's "remove picture": the letter shows again.
create function public.muse_delete_picture(p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid;
  v_old text;
begin
  perform public.muse_only(p_params, array['entity_id']);
  v_id := public.muse_uuid(p_params, 'entity_id');
  if v_id is null or not public.can_see_entity(v_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  select e.avatar_path into v_old from public.entities e where e.id = v_id;
  if v_old is null then
    perform public.muse_fail(409, jsonb_build_object('error', 'conflict', 'message', 'there is no picture'));
  end if;
  update public.entities set avatar_path = null, avatar_emoji = null where id = v_id;
  insert into public.muse_files (bucket, path, released_at) values ('entity-avatars', v_old, now())
  on conflict (bucket, path) do update set released_at = now();
  return jsonb_build_object('entity_id', v_id, 'has_photo', false, 'restore_until', now() + interval '30 days');
end;
$$;

alter function public.muse_write_one(public.muse_tokens, text, jsonb, date) rename to muse_write_one_stage3;

create function public.muse_write_one(p_token public.muse_tokens, p_action text, p_params jsonb,
                                      p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_body jsonb;
  v_msg text;
  v_status integer;
begin
  if not p_action = any (public.muse_file_writes()) then
    return public.muse_write_one_stage3(p_token, p_action, p_params, p_today);
  end if;
  perform set_config('mishkan.action', p_action, true);
  begin
    v_body := case p_action
      when 'create_attachment_upload' then public.muse_open_upload(p_token, 'attachment', p_params)
      when 'complete_attachment_upload' then public.muse_complete_attachment(p_token, p_params, p_today)
      when 'create_picture_upload' then public.muse_open_upload(p_token, 'picture', p_params)
      when 'complete_picture_upload' then public.muse_complete_picture(p_token, p_params)
      when 'delete_attachment' then public.muse_delete_attachment(p_params, p_today)
      when 'delete_entity_picture' then public.muse_delete_picture(p_params)
    end;
    v_status := 200;
  exception
    when invalid_parameter_value or numeric_value_out_of_range or invalid_text_representation then
      v_status := 400;
      v_body := jsonb_build_object('error', 'invalid_params', 'message', left(sqlerrm, 200));
    when raise_exception then
      v_msg := sqlerrm;
      if v_msg like 'muse:%' then
        v_status := split_part(v_msg, ':', 2)::integer;
        v_body := substr(v_msg, length('muse:' || v_status || ':') + 1)::jsonb;
      else
        v_status := 400;
        v_body := jsonb_build_object('error', 'rejected', 'message', left(v_msg, 200));
      end if;
    when check_violation or not_null_violation or foreign_key_violation or unique_violation then
      v_status := 400;
      v_body := jsonb_build_object('error', 'rejected', 'message', left(sqlerrm, 200));
  end;
  perform set_config('mishkan.action', '', true);
  return jsonb_build_object('status', v_status, 'body', v_body);
end;
$$;

create function public.muse_file_writes() returns text[]
language sql immutable set search_path = '' as $$
  select array['create_attachment_upload', 'complete_attachment_upload', 'create_picture_upload',
               'complete_picture_upload', 'delete_attachment', 'delete_entity_picture']
$$;

-- ---------------------------------------------------------------------
-- The door of muse-files (service role only): the token's checks of muse_call, then the
-- file reads (with where the file is, for the edge function only) or the writes.
-- ---------------------------------------------------------------------
create function public.muse_files_call(p_token text, p_action text, p_params jsonb)
returns jsonb
language plpgsql security definer
set search_path = '' set timezone = 'Asia/Jerusalem' as $$
declare
  v_token  public.muse_tokens;
  v_limits jsonb := public.muse_token_limits();
  v_params jsonb := coalesce(p_params, '{}'::jsonb);
  v_today  date := (now() at time zone 'Asia/Jerusalem')::date;
  v_answer jsonb;
  v_row    public.attachments;
  v_up     public.muse_uploads;
  v_user   uuid;
  v_path   text;
begin
  if p_token is null or p_token !~ '^mishkan_[0-9a-f]{64}$' then
    return jsonb_build_object('status', 401, 'body', jsonb_build_object('error', 'invalid_token'));
  end if;
  select * into v_token from public.muse_tokens t
  where t.token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex')
  for update;
  if not found or v_token.revoked_at is not null
     or not exists (select 1 from public.members m
                    where m.id = v_token.member_id and m.household_id = v_token.household_id) then
    return jsonb_build_object('status', 401, 'body', jsonb_build_object('error', 'invalid_token'));
  end if;
  if v_token.expires_at <= now() then
    return jsonb_build_object('status', 401, 'body', jsonb_build_object('error', 'token_expired'));
  end if;
  if v_token.scope not in ('read', 'full') then
    return jsonb_build_object('status', 403, 'body', jsonb_build_object('error', 'insufficient_scope'));
  end if;
  -- The internal lookup after a checked call is not counted again.
  if p_action <> 'upload_target' then
    if v_token.window_started_at is null or v_token.window_started_at <= now() - interval '1 minute' then
      update public.muse_tokens set window_started_at = now(), window_calls = 1, last_used_at = now()
      where id = v_token.id;
    elsif v_token.window_calls >= (v_limits ->> 'per_minute')::integer then
      return jsonb_build_object('status', 429, 'body', jsonb_build_object(
        'error', 'rate_limited',
        'retry_after', greatest(1, ceil(extract(epoch from
          v_token.window_started_at + interval '1 minute' - now()))::integer)));
    else
      update public.muse_tokens set window_calls = window_calls + 1, last_used_at = now()
      where id = v_token.id;
    end if;
  end if;
  if jsonb_typeof(v_params) <> 'object' then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'invalid_params', 'message', 'params must be an object'));
  end if;

  if p_action = any (public.muse_file_writes()) then
    begin
      v_answer := public.muse_write(v_token, p_action, v_params, v_today);
    exception when invalid_parameter_value then
      return jsonb_build_object('status', 400, 'body', jsonb_build_object(
        'error', 'invalid_params', 'message', left(sqlerrm, 200)));
    end;
    if (v_answer ->> 'status') = '200' then
      v_answer := jsonb_build_object('status', 200, 'body', jsonb_build_object(
        'action', p_action, 'timezone', 'Asia/Jerusalem', 'generated_at', now(),
        'today', v_today, 'replayed', coalesce((v_answer #>> '{body,replayed}')::boolean, false),
        'history_id', v_answer #>> '{body,history_id}',
        'data', (v_answer -> 'body') - 'replayed' - 'history_id'));
    end if;
    return v_answer;
  end if;

  -- Reads, as the token's parent.
  select m.user_id into v_user from public.members m where m.id = v_token.member_id;
  perform set_config('request.jwt.claim.sub', v_user::text, true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  begin
    if p_action = 'get_attachment_url' then
      perform public.muse_only(v_params, array['id']);
      select * into v_row from public.attachments a where a.id = public.muse_uuid(v_params, 'id');
      if v_row.id is null or not public.can_see_item(v_row.item_id)
         or public.muse_object('item-attachments', v_row.storage_path) is null then
        return jsonb_build_object('status', 404, 'body', jsonb_build_object('error', 'not_found'));
      end if;
      return jsonb_build_object('status', 200,
        'internal', jsonb_build_object('bucket', 'item-attachments', 'path', v_row.storage_path),
        'body', jsonb_build_object('action', p_action, 'generated_at', now(),
                                   'data', public.muse_attachment_row(v_row.id)));
    elsif p_action = 'get_entity_picture_url' then
      perform public.muse_only(v_params, array['entity_id']);
      select e.avatar_path into v_path from public.entities e
      where e.id = public.muse_uuid(v_params, 'entity_id')
        and public.can_see_entity(e.id);
      if v_path is null or public.muse_object('entity-avatars', v_path) is null then
        return jsonb_build_object('status', 404, 'body', jsonb_build_object('error', 'not_found'));
      end if;
      return jsonb_build_object('status', 200,
        'internal', jsonb_build_object('bucket', 'entity-avatars', 'path', v_path),
        'body', jsonb_build_object('action', p_action, 'generated_at', now(),
          'data', jsonb_build_object('entity_id', public.muse_uuid(v_params, 'entity_id'),
                                     'content_type', public.muse_object('entity-avatars', v_path) ->> 'content_type',
                                     'size', (public.muse_object('entity-avatars', v_path) ->> 'size')::bigint)));
    elsif p_action = 'upload_target' then
      -- Where this token's open upload goes: for the edge function, after create or before complete.
      select * into v_up from public.muse_uploads u
      where u.id = public.muse_uuid(v_params, 'upload_id') and u.token_id = v_token.id
        and u.completed_at is null and u.discarded_at is null;
      if v_up.id is null then
        return jsonb_build_object('status', 404, 'body', jsonb_build_object('error', 'not_found'));
      end if;
      return jsonb_build_object('status', 200,
        'internal', jsonb_build_object('bucket', v_up.bucket, 'path', v_up.path, 'kind', v_up.kind,
                                       'content_type', v_up.content_type),
        'body', jsonb_build_object('upload_id', v_up.id));
    end if;
  exception when invalid_parameter_value then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'invalid_params', 'message', left(sqlerrm, 200)));
  end;
  return jsonb_build_object('status', 400, 'body', jsonb_build_object(
    'error', 'unknown_action',
    'actions', to_jsonb(array['get_attachment_url', 'get_entity_picture_url'] || public.muse_file_writes())));
end;
$$;

-- Files to remove now (service role only): uploads never completed (after 3 hours, when their
-- signed upload URL, good for 2 hours, can no longer add a file), and files
-- no longer used by any item or entity for 30 days. A file used again is kept.
create function public.muse_files_purge() returns table (bucket text, path text)
language plpgsql security definer set search_path = '' as $$
begin
  -- In use again (an undo): kept.
  update public.muse_files f set released_at = null
  where f.released_at is not null and (
    exists (select 1 from public.attachments a where f.bucket = 'item-attachments' and a.storage_path = f.path)
    or exists (select 1 from public.entities e where f.bucket = 'entity-avatars' and e.avatar_path = f.path));
  -- No longer in use (an upload undone): its 30 days start now.
  update public.muse_files f set released_at = now()
  where f.released_at is null
    and not exists (select 1 from public.attachments a where f.bucket = 'item-attachments' and a.storage_path = f.path)
    and not exists (select 1 from public.entities e where f.bucket = 'entity-avatars' and e.avatar_path = f.path)
    and not exists (select 1 from public.muse_uploads u where u.path = f.path and u.completed_at is null);
  return query
  with gone_uploads as (
    update public.muse_uploads u set discarded_at = now()
    where u.completed_at is null and u.discarded_at is null and u.created_at < now() - interval '3 hours'
    returning u.bucket, u.path
  ),
  gone_files as (
    delete from public.muse_files f
    where f.released_at < now() - interval '30 days'
    returning f.bucket, f.path
  )
  select g.bucket, g.path from gone_uploads g
  union all select g.bucket, g.path from gone_files g
  limit 200;
end;
$$;

-- ---------------------------------------------------------------------
-- History: an attachment deleted can be undone while its file is still kept; paths never show.
-- ---------------------------------------------------------------------
create or replace function public.muse_undo_refusal(p_household uuid, p_member uuid, p_txid bigint)
returns text
language sql stable security definer set search_path = '' as $$
  select case
    when not exists (select 1 from public.activity_log l
                     where l.txid = p_txid and l.household_id = p_household) then 'not_found'
    when exists (select 1 from public.activity_log l
                 where l.txid = p_txid and l.member_id is distinct from p_member) then
      'made by someone else or by the server'
    when exists (select 1 from public.activity_log l
                 where l.txid = p_txid and l.at < now() - interval '1 year') then 'too old'
    when exists (
      select 1 from public.activity_log l
      where l.txid = p_txid and l.tbl = 'items'
        and not (coalesce(public.muse_json_item_seen(p_household, p_member, l.before), true)
                 and coalesce(public.muse_json_item_seen(p_household, p_member, l.after), true))) then
      'touches what this parent cannot see'
    when exists (select 1 from public.activity_log l
                 where l.txid = p_txid and l.tbl = 'attachments' and l.op = 'D'
                   and public.muse_object('item-attachments', l.before ->> 'storage_path') is null) then
      'a deleted attachment''s file is gone'
    when exists (select 1 from public.activity_log l
                 where l.txid = p_txid and l.tbl = 'entities' and l.op = 'U'
                   and l.before ->> 'avatar_path' is not null
                   and l.before ->> 'avatar_path' is distinct from l.after ->> 'avatar_path'
                   and public.muse_object('entity-avatars', l.before ->> 'avatar_path') is null) then
      'the earlier picture''s file is gone'
  end
$$;

create or replace function public.activity_changes(p_tbl text, p_before jsonb, p_after jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(k,
           case when k in ('notes', 'details', 'answer', 'note', 'value', 'label',
                           'storage_path', 'avatar_path')
                then jsonb_build_object('changed', true)
                else jsonb_build_object('before', p_before -> k, 'after', p_after -> k) end), '{}'::jsonb)
  from (select distinct k from (
          select jsonb_object_keys(coalesce(p_before, '{}'::jsonb)) k
          union select jsonb_object_keys(coalesce(p_after, '{}'::jsonb))) keys) ks
  where (p_before -> k) is distinct from (p_after -> k)
    and k not in ('household_id', 'created_by', 'created_at', 'is_complete', 'reminder_sent_at',
                  'due_at', 'sent_for', 'sent_at', 'updated_at', 'previous_domain_label',
                  'auto_key', 'series_id', 'review_by', 'completed_by', 'chosen_by', 'chosen_at',
                  'id_number')
$$;

-- get_item also lists the item's attachments (without where they are kept).
alter function public.muse_get_item(uuid, uuid, jsonb, date) rename to muse_get_item_stage3;

create function public.muse_get_item(p_household uuid, p_member uuid, p_params jsonb, p_today date)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item jsonb := public.muse_get_item_stage3(p_household, p_member, p_params, p_today);
begin
  if v_item is null then
    return null;
  end if;
  return v_item || jsonb_build_object('attachments', coalesce((
    select jsonb_agg(public.muse_attachment_row(a.id) order by a.created_at, a.id)
    from public.attachments a where a.item_id = (v_item ->> 'id')::uuid), '[]'::jsonb));
end;
$$;

revoke all on function public.muse_get_item(uuid, uuid, jsonb, date) from public, anon, authenticated;
revoke all on function public.muse_get_item_stage3(uuid, uuid, jsonb, date) from public, anon, authenticated;

-- Closed to everyone; muse_call (anon) and muse_files_call (service role, held only by the
-- muse-files edge function) open the way.
do $grants$
declare
  f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p
           where p.pronamespace = 'public'::regnamespace
             and (p.proname like 'muse\_%' or p.proname like 'activity\_%')
             and p.proname <> 'muse_call' loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end
$grants$;
grant execute on function public.muse_files_call(text, text, jsonb) to service_role;
grant execute on function public.muse_files_purge() to service_role;

-- Every hour the edge function removes uploads never completed and files let go 30 days ago
-- (it needs no token for that: it only does what muse_files_purge says).
do $cron$
begin
  if exists (select 1 from pg_namespace where nspname = 'cron')
     and exists (select 1 from pg_namespace where nspname = 'net') then
    perform cron.schedule('muse-files-purge', '17 * * * *', $job$
      select net.http_post(
        url := 'https://klvcksqvhchbuuvjphyu.supabase.co/functions/v1/muse-files',
        headers := '{"Content-Type": "application/json"}'::jsonb,
        body := '{"action": "purge"}'::jsonb,
        timeout_milliseconds := 30000);
    $job$);
  end if;
end
$cron$;
