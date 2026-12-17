-- =====================================================================
-- 0060 - Muse, stage 1 of full access: write scope, item actions, history, undo
-- - A token may now be 'full' (made only when the parent picks it). A 'read'
--   token stays read-only; a write with it gets 403.
-- - History for the whole app: every change to items and to what hangs on
--   them is kept with the row before and after (activity_log), whoever made
--   it: the app, the assistant, Muse, or the server. Kept for a year.
-- - Muse writes as the token's parent: muse_call sets the parent's identity
--   for the transaction, so every trigger, rule and Google sync of the app
--   applies, and visibility is checked with the app's own can_see_* rules.
-- - Every write needs a client_request_id (a repeat returns the first answer),
--   may carry expected_updated_at (409 if the item changed), and is counted
--   (30 writes a minute per token).
-- - Undo: a whole action (one transaction) goes back to how it was, only if
--   everything it touched is still as it left it; otherwise 409 and nothing
--   changes. An undo is an action too, and can be undone (redo).
-- Run once, after 0059.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Tokens: the 'full' scope and the write limit.
-- ---------------------------------------------------------------------
alter table public.muse_tokens
  add column write_window_started_at timestamptz,
  add column write_calls integer not null default 0;
alter table public.muse_tokens
  add constraint muse_tokens_scope_known check (scope in ('read', 'full'));

drop function public.create_muse_token(text, integer);

create function public.create_muse_token(p_name text, p_days integer, p_scope text default 'read')
returns table (id uuid, token text, expires_at timestamptz)
language plpgsql security definer set search_path = '' as $$
declare
  v_member    uuid := public.current_member_id();
  v_household uuid := public.current_household_id();
  v_limits    jsonb := public.muse_token_limits();
  v_name      text := btrim(coalesce(p_name, ''));
  v_scope     text := coalesce(p_scope, 'read');
  v_token     text;
  v_id        uuid;
  v_expires   timestamptz;
begin
  if v_member is null or v_household is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;
  if length(v_name) < 1 or length(v_name) > 60 then
    raise exception 'name must be 1 to 60 characters' using errcode = '22023';
  end if;
  if v_scope not in ('read', 'full') then
    raise exception 'scope must be read or full' using errcode = '22023';
  end if;
  if p_days is null or p_days < (v_limits ->> 'min_days')::integer
     or p_days > (v_limits ->> 'max_days')::integer then
    raise exception 'days must be between 1 and 365' using errcode = '22023';
  end if;
  if (select count(*) from public.muse_tokens t
      where t.member_id = v_member and t.revoked_at is null and t.expires_at > now())
     >= (v_limits ->> 'max_live')::integer then
    raise exception 'too many live tokens' using errcode = '22023';
  end if;

  v_token := 'mishkan_' || encode(extensions.gen_random_bytes(32), 'hex');
  v_expires := now() + make_interval(days => p_days);
  insert into public.muse_tokens (household_id, member_id, name, scope, token_hash, expires_at)
  values (v_household, v_member, v_name, v_scope,
          encode(sha256(convert_to(v_token, 'UTF8')), 'hex'), v_expires)
  returning muse_tokens.id into v_id;

  return query select v_id, v_token, v_expires;
end;
$$;

-- ---------------------------------------------------------------------
-- History: one row per changed row. One action of a parent is one
-- transaction (txid); the history shows and undoes whole transactions.
-- ---------------------------------------------------------------------
create table public.activity_log (
  id           bigint generated always as identity primary key,
  household_id uuid not null,
  at           timestamptz not null default now(),
  txid         bigint not null default txid_current(),
  member_id    uuid,
  -- app, assistant, muse or system (the server, with no parent).
  source       text not null,
  token_id     uuid,
  request_id   text,
  -- The Muse action, when Muse made it.
  action       text,
  -- When this transaction undid another one: that one's txid.
  undo_of      bigint,
  tbl          text not null,
  op           char(1) not null check (op in ('I', 'U', 'D')),
  row_key      jsonb not null,
  item_id      uuid,
  before       jsonb,
  after        jsonb
);

create index activity_log_txid on public.activity_log (txid);
create index activity_log_item on public.activity_log (item_id, id);
create index activity_log_household_at on public.activity_log (household_id, at desc);

alter table public.activity_log enable row level security;
revoke all on public.activity_log from public, anon, authenticated;

-- What a request is made of, once per Muse write (idempotency).
create table public.muse_requests (
  token_id          uuid not null references public.muse_tokens (id) on delete cascade,
  client_request_id text not null,
  action            text not null,
  answer            jsonb not null,
  at                timestamptz not null default now(),
  primary key (token_id, client_request_id)
);
alter table public.muse_requests enable row level security;
revoke all on public.muse_requests from public, anon, authenticated;

-- The tables kept in the history, their keys, and the columns that move by themselves
-- (not compared when undoing).
create function public.activity_tables() returns table (tbl text, keys text[], volatile text[])
language sql immutable set search_path = '' as $$
  values
    ('items', array['id'], array['reminder_sent_at']),
    ('item_reminders', array['id'], array['due_at', 'sent_for', 'sent_at']),
    ('item_repeats', array['item_id'], array['updated_at', 'missed_from']),
    ('occurrences', array['id'], array[]::text[]),
    ('debt_details', array['item_id'], array[]::text[]),
    ('debt_payments', array['id'], array[]::text[]),
    ('item_data', array['id'], array[]::text[]),
    ('tracker_entries', array['id'], array[]::text[]),
    ('prerequisites', array['id'], array[]::text[]),
    ('google_choices', array['item_id'], array['chosen_at']),
    ('calendar_items', array['member_id', 'item_id'], array[]::text[]),
    ('completions', array['id'], array[]::text[]),
    ('attachments', array['id'], array[]::text[])
$$;

create function public.activity_strip(p_tbl text, p_row jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case when p_row is null then null
              else p_row - coalesce((select t.volatile from public.activity_tables() t
                                     where t.tbl = p_tbl), array[]::text[]) end
$$;

-- Who is acting, from where: Muse says so itself; an edge function (the assistant)
-- calls with the Deno client; the app with the web client; the server with no parent.
create function public.activity_source() returns text
language sql stable set search_path = '' as $$
  select coalesce(
    nullif(current_setting('mishkan.source', true), ''),
    case
      when public.current_member_id() is null then 'system'
      when coalesce(nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-client-info', '')
           like 'supabase-js-deno%' then 'assistant'
      else 'app'
    end)
$$;

create function public.activity_capture() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_row       jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  v_before    jsonb := case when tg_op = 'INSERT' then null else to_jsonb(old) end;
  v_after     jsonb := case when tg_op = 'DELETE' then null else to_jsonb(new) end;
  v_keys      text[];
  v_key       jsonb := '{}'::jsonb;
  v_k         text;
  v_item      uuid;
  v_household uuid;
begin
  if tg_op = 'UPDATE'
     and public.activity_strip(tg_table_name, v_before) = public.activity_strip(tg_table_name, v_after) then
    return null;
  end if;
  select t.keys into v_keys from public.activity_tables() t where t.tbl = tg_table_name;
  foreach v_k in array v_keys loop
    v_key := v_key || jsonb_build_object(v_k, v_row -> v_k);
  end loop;
  v_item := case when tg_table_name = 'items' then (v_row ->> 'id')::uuid
                 else (v_row ->> 'item_id')::uuid end;
  v_household := coalesce(
    (v_row ->> 'household_id')::uuid,
    (select i.household_id from public.items i where i.id = v_item),
    (select l.household_id from public.activity_log l
     where l.txid = txid_current() and l.tbl = 'items' and l.item_id = v_item
     order by l.id desc limit 1));
  if v_household is null then
    return null;
  end if;
  insert into public.activity_log (household_id, member_id, source, token_id, request_id, action,
                                   undo_of, tbl, op, row_key, item_id, before, after)
  values (v_household, public.current_member_id(), public.activity_source(),
          nullif(current_setting('mishkan.token', true), '')::uuid,
          nullif(current_setting('mishkan.request', true), ''),
          nullif(current_setting('mishkan.action', true), ''),
          nullif(current_setting('mishkan.undo_of', true), '')::bigint,
          tg_table_name, left(tg_op, 1), v_key, v_item, v_before, v_after);
  return null;
exception when others then
  -- Keeping history must never stop the app from saving; the miss shows in the logs.
  raise warning 'activity_capture % on %: %', tg_op, tg_table_name, sqlerrm;
  return null;
end;
$$;

-- Named to run before the foreign keys' cascades ("RI_..."), so a deleted item is kept
-- before what hangs on it.
create trigger "A_activity" after insert or update or delete on public.items
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.item_reminders
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.item_repeats
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.occurrences
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.debt_details
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.debt_payments
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.item_data
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.tracker_entries
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.prerequisites
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.google_choices
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.calendar_items
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.completions
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.attachments
  for each row execute function public.activity_capture();

-- A year of history; older rows go when Muse next writes.
create function public.activity_trim() returns void
language sql security definer set search_path = '' as $$
  delete from public.activity_log where at < now() - interval '1 year';
  delete from public.muse_requests where at < now() - interval '30 days';
$$;

-- ---------------------------------------------------------------------
-- Visibility of an item as it was (for history and deleted items): the rule of muse_items.
-- ---------------------------------------------------------------------
create function public.muse_json_item_seen(p_household uuid, p_member uuid, p_item jsonb)
returns boolean
language sql stable security definer set search_path = '' as $$
  select (p_item ->> 'household_id')::uuid = p_household
    and case
          when p_item ->> 'domain_id' is null then
            p_item ->> 'entity_id' is null
            or public.muse_entity_seen(p_household, p_member, (p_item ->> 'entity_id')::uuid)
          else
            coalesce((select public.muse_entity_seen(p_household, p_member, d.entity_id)
                      from public.domains d
                      where d.id = (p_item ->> 'domain_id')::uuid
                        and d.household_id = p_household), false)
        end
$$;

-- When an item last changed: its newest history row, or when it was made.
create function public.muse_item_version(p_item uuid) returns timestamptz
language sql stable security definer set search_path = '' as $$
  select greatest(
    (select i.created_at from public.items i where i.id = p_item),
    (select max(l.at) from public.activity_log l where l.item_id = p_item and l.tbl = 'items'))
$$;

-- ---------------------------------------------------------------------
-- Errors of a Muse write: raised with errcode P0001 and a message 'muse:<status>:<json>'.
-- ---------------------------------------------------------------------
create function public.muse_fail(p_status integer, p_body jsonb) returns void
language plpgsql immutable set search_path = '' as $$
begin
  raise exception using errcode = 'P0001',
    message = 'muse:' || p_status || ':' || p_body::text;
end;
$$;

-- The item, if the acting parent may see it; else 404 (the same whether it exists or not).
create function public.muse_find(p_id uuid) returns public.items
language plpgsql stable security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  if p_id is not null and public.can_see_item(p_id) then
    select * into v_item from public.items i where i.id = p_id;
  end if;
  if v_item.id is null then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return v_item;
end;
$$;

create function public.muse_check_version(p_item uuid, p_params jsonb) returns void
language plpgsql stable security definer set search_path = '' as $$
declare
  v_expected timestamptz;
  v_now      timestamptz := public.muse_item_version(p_item);
begin
  if p_params ? 'expected_updated_at' and p_params -> 'expected_updated_at' <> 'null'::jsonb then
    begin
      v_expected := (p_params ->> 'expected_updated_at')::timestamptz;
    exception when others then
      raise exception 'expected_updated_at must be a timestamp' using errcode = '22023';
    end;
    if v_now > v_expected then
      perform public.muse_fail(409, jsonb_build_object(
        'error', 'conflict', 'message', 'the item changed since expected_updated_at',
        'updated_at', v_now));
    end if;
  end if;
end;
$$;

-- The item as Muse sees it after a write: the summary, with when it last changed.
create function public.muse_written(p_id uuid, p_today date) returns jsonb
language sql stable security definer set search_path = '' as $$
  select public.muse_summary(i, p_today) || jsonb_build_object(
           'updated_at', public.muse_item_version(i.id),
           'notes', i.notes, 'details', i.details, 'quantity', i.quantity, 'answer', i.answer,
           'is_value', i.is_value, 'in_main', i.in_main, 'place_kind', i.place_kind,
           'place', i.place, 'meeting_url', i.meeting_url, 'with_whom', i.with_whom,
           'duration_minutes', i.duration_minutes, 'tracker_unit', i.tracker_unit,
           'tracker_summary', i.tracker_summary, 'shopping_category', i.shopping_category)
  from public.items i where i.id = p_id
$$;

-- The fields Muse may set on an item, as the app sets them.
create function public.muse_item_fields() returns text[]
language sql immutable set search_path = '' as $$
  select array['title', 'notes', 'details', 'quantity', 'answer', 'is_value', 'time_mode',
               'due_date', 'due_time', 'starts_at', 'duration_minutes', 'place_kind', 'place',
               'meeting_url', 'with_whom', 'domain_id', 'entity_id', 'parent_id',
               'shopping_category', 'tracker_unit', 'tracker_summary', 'in_main']
$$;

-- Applies the given fields (null clears) to an item row; unknown fields are refused.
create function public.muse_set_fields(p_item public.items, p_fields jsonb) returns public.items
language plpgsql stable set search_path = '' as $$
declare
  v_key text;
begin
  if p_fields is null or jsonb_typeof(p_fields) <> 'object' then
    raise exception 'fields must be an object' using errcode = '22023';
  end if;
  for v_key in select jsonb_object_keys(p_fields) loop
    if not v_key = any (public.muse_item_fields()) then
      raise exception 'field cannot be set: %', left(v_key, 40) using errcode = '22023';
    end if;
  end loop;
  begin
    return jsonb_populate_record(p_item, p_fields);
  exception when others then
    raise exception 'a field has the wrong type' using errcode = '22023';
  end;
end;
$$;

-- ---------------------------------------------------------------------
-- Item actions.
-- ---------------------------------------------------------------------
create function public.muse_create_item(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_fields jsonb := coalesce(p_params -> 'fields', '{}'::jsonb);
  v_kind   text := coalesce(p_params ->> 'kind', 'task');
  v_row    public.items;
  v_id     uuid;
  v_same   public.items;
begin
  perform public.muse_only(p_params, array['kind', 'fields', 'force']);
  if v_kind not in ('task', 'goal', 'issue', 'note', 'question', 'tracker', 'appointment') then
    raise exception 'kind cannot be made here: %', left(v_kind, 20) using errcode = '22023';
  end if;
  if coalesce(btrim(v_fields ->> 'title'), '') = '' then
    raise exception 'fields.title is required' using errcode = '22023';
  end if;
  v_row := public.muse_set_fields(
    jsonb_populate_record(null::public.items, jsonb_build_object('kind', v_kind)), v_fields);
  v_row.title := btrim(v_row.title);

  -- The places it goes must be ones the parent sees.
  if v_row.domain_id is not null and not public.can_see_domain(v_row.domain_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'domain_id'));
  end if;
  if v_row.entity_id is not null and not public.can_see_entity(v_row.entity_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'entity_id'));
  end if;
  if v_row.parent_id is not null and not public.can_see_item(v_row.parent_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'parent_id'));
  end if;

  -- The same name open already, of the same kind: 409 unless forced.
  if not coalesce((p_params ->> 'force')::boolean, false) then
    select i.* into v_same from public.items i
    where i.household_id = public.current_household_id()
      and i.status = 'open' and i.hidden = false and i.kind::text = v_kind
      and public.staple_key(i.title) = public.staple_key(v_row.title)
      and public.can_see_item(i.id)
    order by i.created_at desc limit 1;
    if v_same.id is not null then
      perform public.muse_fail(409, jsonb_build_object(
        'error', 'duplicate_item', 'existing', public.muse_summary(v_same, p_today)));
    end if;
  end if;

  if v_kind = 'appointment' then
    -- As the app makes one: through create_appointments.
    if v_row.starts_at is null then
      raise exception 'fields.starts_at is required for an appointment' using errcode = '22023';
    end if;
    perform public.create_appointments(v_row.title, v_row.domain_id, array[v_row.starts_at],
                                       coalesce(v_row.place_kind, 'in_person'), v_row.place,
                                       v_row.meeting_url, v_row.with_whom, v_row.entity_id);
    select l.item_id into v_id from public.activity_log l
    where l.txid = txid_current() and l.tbl = 'items' and l.op = 'I'
    order by l.id desc limit 1;
    update public.items set
      notes = v_row.notes, details = v_row.details,
      duration_minutes = coalesce(v_row.duration_minutes, duration_minutes),
      in_main = coalesce(v_row.in_main, in_main)
    where id = v_id;
  else
    insert into public.items (title, kind, notes, details, quantity, answer, is_value, time_mode,
                              due_date, due_time, starts_at, duration_minutes, place_kind, place,
                              meeting_url, with_whom, domain_id, entity_id, parent_id,
                              shopping_category, tracker_unit, tracker_summary, in_main)
    values (v_row.title, v_row.kind, v_row.notes, v_row.details, v_row.quantity, v_row.answer,
            coalesce(v_row.is_value, false), v_row.time_mode, v_row.due_date, v_row.due_time,
            v_row.starts_at, v_row.duration_minutes, v_row.place_kind, v_row.place,
            v_row.meeting_url, v_row.with_whom, v_row.domain_id, v_row.entity_id, v_row.parent_id,
            v_row.shopping_category, v_row.tracker_unit, coalesce(v_row.tracker_summary, 'sum'),
            coalesce(v_row.in_main, false))
    returning id into v_id;
  end if;

  if not public.can_see_item(v_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return jsonb_build_object('item', public.muse_written(v_id, p_today));
end;
$$;

create function public.muse_update_item(p_params jsonb, p_today date, p_move boolean)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_new  public.items;
  v_fields jsonb := p_params -> 'fields';
  v_key text;
begin
  perform public.muse_only(p_params, array['id', 'fields', 'expected_updated_at']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'id'));
  perform public.muse_check_version(v_item.id, p_params);
  if p_move then
    for v_key in select jsonb_object_keys(coalesce(v_fields, '{}'::jsonb)) loop
      if v_key not in ('domain_id', 'entity_id', 'parent_id', 'in_main') then
        raise exception 'move_item sets only domain_id, entity_id, parent_id and in_main'
          using errcode = '22023';
      end if;
    end loop;
  end if;
  v_new := public.muse_set_fields(v_item, v_fields);
  if v_new.domain_id is distinct from v_item.domain_id and v_new.domain_id is not null
     and not public.can_see_domain(v_new.domain_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'domain_id'));
  end if;
  if v_new.entity_id is distinct from v_item.entity_id and v_new.entity_id is not null
     and not public.can_see_entity(v_new.entity_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'entity_id'));
  end if;
  if v_new.parent_id is distinct from v_item.parent_id and v_new.parent_id is not null
     and not public.can_see_item(v_new.parent_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'parent_id'));
  end if;
  if v_new.title is null or btrim(v_new.title) = '' then
    raise exception 'title cannot be empty' using errcode = '22023';
  end if;

  update public.items set
    title = btrim(v_new.title), notes = v_new.notes, details = v_new.details,
    quantity = v_new.quantity, answer = v_new.answer, is_value = v_new.is_value,
    time_mode = v_new.time_mode, due_date = v_new.due_date, due_time = v_new.due_time,
    starts_at = v_new.starts_at, duration_minutes = v_new.duration_minutes,
    place_kind = v_new.place_kind, place = v_new.place, meeting_url = v_new.meeting_url,
    with_whom = v_new.with_whom, domain_id = v_new.domain_id, entity_id = v_new.entity_id,
    parent_id = v_new.parent_id, shopping_category = v_new.shopping_category,
    tracker_unit = v_new.tracker_unit, tracker_summary = v_new.tracker_summary,
    in_main = v_new.in_main
  where id = v_item.id;

  if not public.can_see_item(v_item.id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return jsonb_build_object('item', public.muse_written(v_item.id, p_today));
end;
$$;

-- Done, as the app's "בוצע": a debt pays its month, a repeating item marks its
-- occurrence (or closes when it has no date), anything else is done.
create function public.muse_complete_item(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_occurrence uuid;
begin
  perform public.muse_only(p_params, array['id', 'expected_updated_at']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'id'));
  perform public.muse_check_version(v_item.id, p_params);
  if v_item.status = 'done' then
    perform public.muse_fail(409, jsonb_build_object('error', 'conflict', 'message', 'already done'));
  end if;
  if v_item.kind = 'debt' and v_item.due_date is not null then
    v_occurrence := public.pay_debt_month(v_item.id);
  elsif v_item.time_mode = 'recurring'
        and v_item.kind in ('task', 'appointment', 'tracker', 'missing_item') then
    if v_item.due_date is not null then
      v_occurrence := public.mark_occurrence(v_item.id, 'done');
    else
      perform public.close_item(v_item.id);
    end if;
  else
    update public.items set status = 'done' where id = v_item.id;
  end if;
  return jsonb_build_object('item', public.muse_written(v_item.id, p_today),
                            'occurrence_id', v_occurrence);
end;
$$;

create function public.muse_reopen_item(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['id', 'expected_updated_at']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'id'));
  perform public.muse_check_version(v_item.id, p_params);
  if v_item.status = 'open' then
    perform public.muse_fail(409, jsonb_build_object('error', 'conflict', 'message', 'already open'));
  end if;
  update public.items set status = 'open' where id = v_item.id;
  return jsonb_build_object('item', public.muse_written(v_item.id, p_today));
end;
$$;

create function public.muse_delete_item(p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['id', 'expected_updated_at']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'id'));
  perform public.muse_check_version(v_item.id, p_params);
  delete from public.items where id = v_item.id;
  return jsonb_build_object('deleted', v_item.id, 'history_id', txid_current()::text,
                            'restore_until', now() + interval '1 year');
end;
$$;

create function public.muse_duplicate_item(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_id uuid;
begin
  perform public.muse_only(p_params, array['id']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'id'));
  v_id := public.duplicate_item(v_item.id);
  return jsonb_build_object('item', public.muse_written(v_id, p_today));
end;
$$;

create function public.muse_convert_item(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_kind text;
begin
  perform public.muse_only(p_params, array['id', 'kind', 'detach_steps', 'category', 'amount',
                                           'counterparty', 'direction', 'starts_at',
                                           'expected_updated_at']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'id'));
  perform public.muse_check_version(v_item.id, p_params);
  v_kind := public.muse_choice(p_params, 'kind',
    array(select unnest(enum_range(null::public.item_kind))::text));
  if v_kind is null then
    raise exception 'kind is required' using errcode = '22023';
  end if;
  begin
    perform public.convert_item(
      v_item.id, v_kind::public.item_kind,
      coalesce((p_params ->> 'detach_steps')::boolean, false),
      (p_params ->> 'category')::public.shopping_category,
      (p_params ->> 'amount')::numeric,
      p_params ->> 'counterparty',
      (p_params ->> 'direction')::public.debt_direction,
      (p_params ->> 'starts_at')::timestamptz);
  exception when invalid_text_representation or invalid_datetime_format
            or datetime_field_overflow then
    raise exception 'a parameter has the wrong type' using errcode = '22023';
  end;
  return jsonb_build_object('item', public.muse_written(v_item.id, p_today));
end;
$$;

-- ---------------------------------------------------------------------
-- History, as Muse may see it.
-- ---------------------------------------------------------------------
-- A changed row, in safe words: which fields changed, with values for the plain ones.
create function public.activity_changes(p_tbl text, p_before jsonb, p_after jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(k,
           case when k in ('notes', 'details', 'answer', 'note', 'value', 'label')
                then jsonb_build_object('changed', true)
                else jsonb_build_object('before', p_before -> k, 'after', p_after -> k) end), '{}'::jsonb)
  from (select distinct k from (
          select jsonb_object_keys(coalesce(p_before, '{}'::jsonb)) k
          union select jsonb_object_keys(coalesce(p_after, '{}'::jsonb))) keys) ks
  where (p_before -> k) is distinct from (p_after -> k)
    and k not in ('household_id', 'created_by', 'created_at', 'is_complete', 'reminder_sent_at',
                  'due_at', 'sent_for', 'sent_at', 'updated_at', 'previous_domain_label',
                  'auto_key', 'series_id', 'review_by', 'completed_by', 'chosen_by', 'chosen_at')
$$;

-- Why an action cannot be undone by this parent's Muse, or null when it can.
create function public.muse_undo_refusal(p_household uuid, p_member uuid, p_txid bigint)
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
                 where l.txid = p_txid and l.tbl = 'attachments' and l.op = 'D') then
      'a deleted attachment''s file may be gone'
  end
$$;

create function public.muse_list_history(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_item   uuid;
  v_entity uuid;
  v_by     uuid;
  v_source text;
  v_action text;
  v_from   date;
  v_to     date;
  v_limit  integer;
  v_offset integer;
  v_rows   jsonb;
  v_count  integer;
begin
  perform public.muse_only(p_params, array['item_id', 'entity_id', 'member_id', 'source', 'action',
                                           'date_from', 'date_to', 'limit', 'offset']);
  v_item := public.muse_uuid(p_params, 'item_id');
  v_entity := public.muse_uuid(p_params, 'entity_id');
  v_by := public.muse_uuid(p_params, 'member_id');
  v_source := public.muse_choice(p_params, 'source', array['app', 'assistant', 'muse', 'system']);
  v_action := public.muse_text(p_params, 'action', 40);
  v_from := public.muse_date(p_params, 'date_from');
  v_to := public.muse_date(p_params, 'date_to');
  v_limit := public.muse_int(p_params, 'limit', 30, 1, 100);
  v_offset := public.muse_int(p_params, 'offset', 0, 0, 10000);

  with seen as (
    -- Rows the parent may see: of items they see (as they were before and after).
    select l.*, coalesce(l.after, l.before) as state
    from public.activity_log l
    where l.household_id = p_household
      and (v_from is null or l.at >= (v_from::timestamp at time zone 'Asia/Jerusalem'))
      and (v_to is null or l.at < ((v_to + 1)::timestamp at time zone 'Asia/Jerusalem'))
      and (
        (l.tbl = 'items'
         and coalesce(public.muse_json_item_seen(p_household, p_member, l.before), true)
         and coalesce(public.muse_json_item_seen(p_household, p_member, l.after), true))
        or (l.tbl <> 'items' and (
              exists (select 1 from public.muse_items(p_household, p_member) s
                      where s.id = l.item_id)
              or coalesce((select public.muse_json_item_seen(p_household, p_member,
                                                             coalesce(d.before, d.after))
                           from public.activity_log d
                           where d.item_id = l.item_id and d.tbl = 'items'
                             and d.household_id = p_household
                           order by d.id desc limit 1), false))))
  ),
  groups as (
    select s.txid, min(s.at) as at, min(s.member_id::text)::uuid as member_id,
           min(s.source) as source, min(s.action) as muse_action, min(s.undo_of) as undo_of,
           jsonb_agg(jsonb_build_object(
             'table', s.tbl, 'op', s.op, 'item_id', s.item_id,
             'title', coalesce(s.after ->> 'title', s.before ->> 'title'),
             'changes', public.activity_changes(s.tbl, s.before, s.after)) order by s.id) as rows,
           bool_or(s.tbl = 'items' and s.op = 'I') as made,
           bool_or(s.tbl = 'items' and s.op = 'D') as gone,
           bool_or(s.tbl = 'items' and s.op = 'U'
                   and s.before ->> 'status' = 'open' and s.after ->> 'status' = 'done') as done,
           bool_or(s.tbl = 'items' and s.op = 'U'
                   and s.before ->> 'status' = 'done' and s.after ->> 'status' = 'open') as reopened,
           bool_or(s.tbl = 'occurrences') as occurrence,
           array_agg(distinct s.item_id) as items
    from seen s
    group by s.txid
  ),
  named as (
    select g.*,
           coalesce(g.muse_action,
             case when g.undo_of is not null then 'undo'
                  when g.made then 'create' when g.gone then 'delete'
                  when g.done then 'complete' when g.reopened then 'reopen'
                  when g.occurrence then 'occurrence' else 'update' end) as action_name
    from groups g
    where (v_item is null or v_item = any (g.items))
      and (v_by is null or g.member_id = v_by)
      and (v_source is null or g.source = v_source)
      and (v_entity is null or exists (
            select 1 from public.activity_log l
            left join public.domains d on d.id = coalesce((l.after ->> 'domain_id'), (l.before ->> 'domain_id'))::uuid
            where l.txid = g.txid and l.tbl = 'items'
              and coalesce(d.entity_id, coalesce(l.after ->> 'entity_id', l.before ->> 'entity_id')::uuid) = v_entity))
  ),
  picked as (
    select n.*, row_number() over (order by n.at desc, n.txid desc) as k
    from named n
    where v_action is null or n.action_name = v_action
    order by n.at desc, n.txid desc
    limit v_limit + 1 offset v_offset
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'history_id', p.txid::text,
           'at', p.at,
           'member_id', p.member_id,
           'member_name', (select m.name from public.members m where m.id = p.member_id),
           'source', p.source,
           'action', p.action_name,
           'undo_of', p.undo_of::text,
           'rows', p.rows,
           'undoable', public.muse_undo_refusal(p_household, p_member, p.txid) is null,
           'not_undoable_reason', public.muse_undo_refusal(p_household, p_member, p.txid))
         order by p.k), '[]'::jsonb), count(*)
  into v_rows, v_count
  from picked p;

  return jsonb_build_object(
    'entries', case when v_count > v_limit then v_rows - v_limit else v_rows end,
    'limit', v_limit, 'offset', v_offset, 'has_more', v_count > v_limit,
    'history_since', (select min(l.at) from public.activity_log l where l.household_id = p_household));
end;
$$;

-- Items deleted (and not back), that this parent may see and restore.
create function public.muse_list_deleted(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_limit integer;
begin
  perform public.muse_only(p_params, array['limit']);
  v_limit := public.muse_int(p_params, 'limit', 30, 1, 100);
  return jsonb_build_object('items', coalesce((
    select jsonb_agg(y.row order by y.at desc)
    from (select x.* from (
      select distinct on (l.item_id) l.at, jsonb_build_object(
               'id', l.item_id, 'title', l.before ->> 'title', 'kind', l.before ->> 'kind',
               'deleted_at', l.at, 'history_id', l.txid::text,
               'restorable', public.muse_undo_refusal(p_household, p_member, l.txid) is null) as row
      from public.activity_log l
      where l.household_id = p_household and l.tbl = 'items' and l.op = 'D'
        and not exists (select 1 from public.items i where i.id = l.item_id)
        and public.muse_json_item_seen(p_household, p_member, l.before)
      order by l.item_id, l.id desc
    ) x
    order by x.at desc
    limit v_limit) y), '[]'::jsonb));
end;
$$;

-- ---------------------------------------------------------------------
-- Undo: every row the action touched goes back to how it was before it, in one go,
-- only when each is still as the action left it. Checked at the end; if anything is
-- not exactly as before, nothing is kept.
-- ---------------------------------------------------------------------
create function public.activity_columns(p_tbl text) returns text[]
language sql stable set search_path = '' as $$
  select array_agg(a.attname::text order by a.attnum)
  from pg_attribute a
  where a.attrelid = ('public.' || quote_ident(p_tbl))::regclass
    and a.attnum > 0 and not a.attisdropped and a.attgenerated = ''
$$;

create function public.activity_current(p_tbl text, p_key jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_where text;
  v_row jsonb;
begin
  select string_agg(format('t.%I::text = %L', k, p_key ->> k), ' and ')
  into v_where from jsonb_object_keys(p_key) k;
  execute format('select to_jsonb(t) from public.%I t where %s', p_tbl, v_where) into v_row;
  return v_row;
end;
$$;

create function public.activity_put(p_tbl text, p_key jsonb, p_row jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_cols text[] := public.activity_columns(p_tbl);
  v_where text;
  v_sets text;
begin
  select string_agg(format('t.%I::text = %L', k, p_key ->> k), ' and ')
  into v_where from jsonb_object_keys(p_key) k;
  if p_row is null then
    execute format('delete from public.%I t where %s', p_tbl, v_where);
  elsif public.activity_current(p_tbl, p_key) is null then
    execute format('insert into public.%I (%s) select %s from jsonb_populate_record(null::public.%I, %L)',
                   p_tbl,
                   (select string_agg(quote_ident(c), ', ') from unnest(v_cols) c),
                   (select string_agg(quote_ident(c), ', ') from unnest(v_cols) c),
                   p_tbl, p_row);
  else
    select string_agg(format('%I = r.%I', c, c), ', ') into v_sets
    from unnest(v_cols) c where not c = any (array(select jsonb_object_keys(p_key)));
    execute format('update public.%I t set %s from jsonb_populate_record(null::public.%I, %L) r where %s',
                   p_tbl, v_sets, p_tbl, p_row, v_where);
  end if;
end;
$$;

create function public.muse_undo(p_household uuid, p_member uuid, p_txid bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_reason text := public.muse_undo_refusal(p_household, p_member, p_txid);
  r record;
  v_now jsonb;
  v_changed jsonb := '[]'::jsonb;
  v_pass integer;
begin
  if v_reason = 'not_found' then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  elsif v_reason is not null then
    perform public.muse_fail(403, jsonb_build_object('error', 'not_undoable', 'reason', v_reason));
  end if;

  create temp table if not exists pg_temp.muse_undo_rows (
    tbl text, row_key jsonb, item_id uuid, target jsonb, expected jsonb, parent_first integer
  ) on commit drop;
  truncate pg_temp.muse_undo_rows;
  insert into pg_temp.muse_undo_rows
  select f.tbl, f.row_key, f.item_id, f.before, l.after,
         case when f.tbl = 'items' and coalesce(f.before, l.after) ->> 'parent_id' is null then 0
              when f.tbl = 'items' then 1 else 2 end
  from (select distinct on (tbl, row_key) tbl, row_key, item_id, before, id
        from public.activity_log where txid = p_txid order by tbl, row_key, id) f
  join (select distinct on (tbl, row_key) tbl, row_key, after
        from public.activity_log where txid = p_txid order by tbl, row_key, id desc) l
    using (tbl, row_key);

  -- Still as the action left it?
  for r in select * from pg_temp.muse_undo_rows loop
    v_now := public.activity_current(r.tbl, r.row_key);
    if public.activity_strip(r.tbl, v_now) is distinct from public.activity_strip(r.tbl, r.expected) then
      v_changed := v_changed || jsonb_build_object(
        'table', r.tbl, 'item_id', r.item_id,
        'changes', case when v_now is null then jsonb_build_object('row', 'deleted since')
                        when r.expected is null then jsonb_build_object('row', 'made again since')
                        else public.activity_changes(r.tbl, public.activity_strip(r.tbl, r.expected),
                                                     public.activity_strip(r.tbl, v_now)) end);
    end if;
  end loop;
  if jsonb_array_length(v_changed) > 0 then
    perform public.muse_fail(409, jsonb_build_object(
      'error', 'conflict', 'message', 'changed again since that action', 'changed', v_changed));
  end if;

  perform set_config('mishkan.undo_of', p_txid::text, true);
  -- Remove what the action made (what hangs on items first), then put back what it changed
  -- or removed (items first, parents before steps). Twice, so what the app's triggers do
  -- on the way is put right again.
  for v_pass in 1..2 loop
    for r in select * from pg_temp.muse_undo_rows where target is null order by parent_first desc loop
      if public.activity_current(r.tbl, r.row_key) is not null then
        perform public.activity_put(r.tbl, r.row_key, null);
      end if;
    end loop;
    for r in select * from pg_temp.muse_undo_rows where target is not null order by parent_first loop
      if public.activity_strip(r.tbl, public.activity_current(r.tbl, r.row_key))
         is distinct from public.activity_strip(r.tbl, r.target) then
        perform public.activity_put(r.tbl, r.row_key, r.target);
      end if;
    end loop;
    -- Rows the app's triggers made on the way, on these items, that were not there before.
    for r in select distinct l.tbl, l.row_key from public.activity_log l
             where l.txid = txid_current() and l.op = 'I'
               and l.item_id in (select u.item_id from pg_temp.muse_undo_rows u)
               and not exists (select 1 from pg_temp.muse_undo_rows u
                               where u.tbl = l.tbl and u.row_key = l.row_key) loop
      if public.activity_current(r.tbl, r.row_key) is not null then
        perform public.activity_put(r.tbl, r.row_key, null);
      end if;
    end loop;
  end loop;

  -- Exactly as before, or nothing.
  for r in select * from pg_temp.muse_undo_rows loop
    if public.activity_strip(r.tbl, public.activity_current(r.tbl, r.row_key))
       is distinct from public.activity_strip(r.tbl, r.target) then
      perform public.muse_fail(409, jsonb_build_object(
        'error', 'conflict', 'message', 'could not put it back exactly; nothing was changed',
        'table', r.tbl, 'item_id', r.item_id));
    end if;
  end loop;
  perform set_config('mishkan.undo_of', '', true);

  return jsonb_build_object('undone', p_txid::text, 'history_id', txid_current()::text,
    'items', (select jsonb_agg(distinct u.item_id) from pg_temp.muse_undo_rows u));
end;
$$;

create function public.muse_undo_action(p_token public.muse_tokens, p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_txid bigint;
  v_id text;
begin
  perform public.muse_only(p_params, array['history_id', 'last']);
  v_id := public.muse_text(p_params, 'history_id', 20);
  if v_id is not null then
    if v_id !~ '^[0-9]{1,19}$' then
      raise exception 'history_id must be a history id' using errcode = '22023';
    end if;
    v_txid := v_id::bigint;
  elsif coalesce((p_params ->> 'last')::boolean, false) then
    -- The last thing this parent's Muse did that is not an undo, and was not undone.
    select l.txid into v_txid from public.activity_log l
    where l.household_id = p_token.household_id and l.source = 'muse'
      and l.member_id = p_token.member_id and l.undo_of is null
      and not exists (select 1 from public.activity_log u
                      where u.undo_of = l.txid and u.household_id = p_token.household_id)
    order by l.id desc limit 1;
    if v_txid is null then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
  else
    raise exception 'history_id or last: true is required' using errcode = '22023';
  end if;
  return public.muse_undo(p_token.household_id, p_token.member_id, v_txid);
end;
$$;

create function public.muse_restore_item(p_token public.muse_tokens, p_params jsonb, p_today date)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid;
  v_txid bigint;
  v_answer jsonb;
begin
  perform public.muse_only(p_params, array['id']);
  v_id := public.muse_uuid(p_params, 'id');
  select l.txid into v_txid from public.activity_log l
  where l.household_id = p_token.household_id and l.tbl = 'items' and l.op = 'D'
    and l.item_id = v_id
    and public.muse_json_item_seen(p_token.household_id, p_token.member_id, l.before)
  order by l.id desc limit 1;
  if v_txid is null or exists (select 1 from public.items i where i.id = v_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  v_answer := public.muse_undo(p_token.household_id, p_token.member_id, v_txid);
  return v_answer || jsonb_build_object('item', public.muse_written(v_id, p_today));
end;
$$;

create function public.muse_list_members(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.muse_only(p_params, array[]::text[]);
  return jsonb_build_object('members', coalesce((
    select jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'role', m.role,
                                        'has_login', m.user_id is not null,
                                        'mine', m.id = p_member)
                     order by m.created_at, m.id)
    from public.members m where m.household_id = p_household), '[]'::jsonb));
end;
$$;

-- ---------------------------------------------------------------------
-- One write: as the token's parent, in its own subtransaction.
-- Returns {status, body}.
-- ---------------------------------------------------------------------
create function public.muse_write_one(p_token public.muse_tokens, p_action text, p_params jsonb,
                                      p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_body jsonb;
  v_msg text;
  v_status integer;
begin
  perform set_config('mishkan.action', p_action, true);
  begin
    v_body := case p_action
      when 'create_item' then public.muse_create_item(p_params, p_today)
      when 'update_item' then public.muse_update_item(p_params, p_today, false)
      when 'move_item' then public.muse_update_item(p_params, p_today, true)
      when 'complete_item' then public.muse_complete_item(p_params, p_today)
      when 'reopen_item' then public.muse_reopen_item(p_params, p_today)
      when 'delete_item' then public.muse_delete_item(p_params)
      when 'restore_item' then public.muse_restore_item(p_token, p_params, p_today)
      when 'duplicate_item' then public.muse_duplicate_item(p_params, p_today)
      when 'convert_item' then public.muse_convert_item(p_params, p_today)
      when 'undo_action' then public.muse_undo_action(p_token, p_params)
    end;
    v_status := 200;
  exception
    when invalid_parameter_value then
      v_status := 400;
      v_body := jsonb_build_object('error', 'invalid_params', 'message', left(sqlerrm, 200));
    when raise_exception then
      v_msg := sqlerrm;
      if v_msg like 'muse:%' then
        v_status := split_part(v_msg, ':', 2)::integer;
        v_body := substr(v_msg, length('muse:' || v_status || ':') + 1)::jsonb;
      else
        -- A rule of the app refused it (for example a step under a note).
        v_status := 400;
        v_body := jsonb_build_object('error', 'rejected', 'message', left(v_msg, 200));
      end if;
    when check_violation or not_null_violation or foreign_key_violation or unique_violation
         or invalid_text_representation or datetime_field_overflow or invalid_datetime_format then
      v_status := 400;
      v_body := jsonb_build_object('error', 'rejected', 'message', left(sqlerrm, 200));
  end;
  perform set_config('mishkan.action', '', true);
  return jsonb_build_object('status', v_status, 'body', v_body);
end;
$$;

-- Acts as the token's parent for the rest of the transaction.
create function public.muse_become(p_token public.muse_tokens, p_request text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := (select m.user_id from public.members m where m.id = p_token.member_id);
begin
  if v_user is null then
    perform public.muse_fail(401, jsonb_build_object('error', 'invalid_token'));
  end if;
  perform set_config('request.jwt.claim.sub', v_user::text, true);
  perform set_config('request.jwt.claims',
                     jsonb_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  perform set_config('mishkan.source', 'muse', true);
  perform set_config('mishkan.token', p_token.id::text, true);
  perform set_config('mishkan.request', coalesce(p_request, ''), true);
end;
$$;

create function public.muse_write(p_token public.muse_tokens, p_action text, p_params jsonb,
                                  p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_request text := p_params ->> 'client_request_id';
  v_params jsonb := p_params - 'client_request_id';
  v_seen public.muse_requests;
  v_answer jsonb;
  v_items jsonb;
  v_results jsonb := '[]'::jsonb;
  v_one jsonb;
  v_i integer := 0;
  v_ok integer := 0;
begin
  if p_token.scope <> 'full' then
    return jsonb_build_object('status', 403, 'body', jsonb_build_object(
      'error', 'insufficient_scope', 'message', 'this token only reads'));
  end if;
  if v_request is null or jsonb_typeof(p_params -> 'client_request_id') <> 'string'
     or length(v_request) not between 1 and 100 then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'invalid_params', 'message', 'client_request_id (1 to 100 characters) is required'));
  end if;

  -- The same request again: its first answer, without doing it again.
  select * into v_seen from public.muse_requests r
  where r.token_id = p_token.id and r.client_request_id = v_request;
  if found then
    return v_seen.answer || jsonb_build_object('body', (v_seen.answer -> 'body')
                                               || jsonb_build_object('replayed', true));
  end if;

  -- At most 30 writes a minute.
  if p_token.write_window_started_at is null
     or p_token.write_window_started_at <= now() - interval '1 minute' then
    update public.muse_tokens set write_window_started_at = now(), write_calls = 1
    where id = p_token.id;
  elsif p_token.write_calls >= 30 then
    return jsonb_build_object('status', 429, 'body', jsonb_build_object(
      'error', 'rate_limited',
      'retry_after', greatest(1, ceil(extract(epoch from
        p_token.write_window_started_at + interval '1 minute' - now()))::integer)));
  else
    update public.muse_tokens set write_calls = write_calls + 1 where id = p_token.id;
  end if;

  perform public.muse_become(p_token, v_request);
  perform public.activity_trim();

  if p_action = 'batch' then
    perform public.muse_only(v_params, array['actions']);
    v_items := v_params -> 'actions';
    if jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) not between 1 and 50 then
      raise exception 'actions must be a list of 1 to 50' using errcode = '22023';
    end if;
    for v_one in select * from jsonb_array_elements(v_items) loop
      if jsonb_typeof(v_one) <> 'object' or (v_one ->> 'action') is null
         or not (v_one ->> 'action') = any (public.muse_write_actions())
         or (v_one ->> 'action') = 'batch' then
        v_answer := jsonb_build_object('status', 400, 'body', jsonb_build_object(
          'error', 'unknown_action'));
      else
        v_answer := public.muse_write_one(p_token, v_one ->> 'action',
                                          coalesce(v_one -> 'params', '{}'::jsonb), p_today);
      end if;
      v_results := v_results || jsonb_build_object('index', v_i, 'action', v_one ->> 'action')
                   || v_answer;
      v_ok := v_ok + case when (v_answer ->> 'status') = '200' then 1 else 0 end;
      v_i := v_i + 1;
    end loop;
    v_answer := jsonb_build_object('status', 200, 'body', jsonb_build_object(
      'results', v_results, 'succeeded', v_ok, 'failed', v_i - v_ok));
  else
    v_answer := public.muse_write_one(p_token, p_action, v_params, p_today);
  end if;

  if (v_answer ->> 'status') = '200' then
    v_answer := jsonb_build_object('status', 200, 'body',
      (v_answer -> 'body') || jsonb_build_object('history_id',
        coalesce(v_answer #>> '{body,history_id}', txid_current()::text)));
    insert into public.muse_requests (token_id, client_request_id, action, answer)
    values (p_token.id, v_request, p_action, v_answer);
  end if;
  return v_answer;
end;
$$;

create function public.muse_write_actions() returns text[]
language sql immutable set search_path = '' as $$
  select array['create_item', 'update_item', 'move_item', 'complete_item', 'reopen_item',
               'delete_item', 'restore_item', 'duplicate_item', 'convert_item', 'undo_action',
               'batch']
$$;

-- ---------------------------------------------------------------------
-- The one door, now with writes and the new reads.
-- ---------------------------------------------------------------------
create or replace function public.muse_call(p_token text, p_action text, p_params jsonb)
returns jsonb
language plpgsql security definer
set search_path = '' set timezone = 'Asia/Jerusalem' as $$
declare
  v_token   public.muse_tokens;
  v_limits  jsonb := public.muse_token_limits();
  v_params  jsonb := coalesce(p_params, '{}'::jsonb);
  v_today   date := (now() at time zone 'Asia/Jerusalem')::date;
  v_data    jsonb;
  v_answer  jsonb;
  v_actions text[] := array['overview', 'list_items', 'search_items', 'get_item',
                            'list_entities', 'shopping_list', 'list_members', 'list_history',
                            'list_deleted_items'];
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

  if jsonb_typeof(v_params) <> 'object' then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'invalid_params', 'message', 'params must be an object'));
  end if;

  if p_action = any (public.muse_write_actions()) then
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

  if p_action is null or not p_action = any (v_actions) then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'unknown_action',
      'actions', to_jsonb(v_actions || public.muse_write_actions())));
  end if;

  begin
    v_data := case p_action
      when 'overview' then
        public.muse_overview(v_token.household_id, v_token.member_id, v_params, v_today)
      when 'list_items' then
        public.muse_list_items(v_token.household_id, v_token.member_id, v_params, v_today)
      when 'search_items' then
        public.muse_search_items(v_token.household_id, v_token.member_id, v_params, v_today)
      when 'get_item' then
        public.muse_get_item(v_token.household_id, v_token.member_id, v_params, v_today)
          || coalesce(jsonb_build_object('updated_at',
               public.muse_item_version(public.muse_uuid(v_params, 'id'))), '{}'::jsonb)
      when 'list_entities' then
        public.muse_list_entities(v_token.household_id, v_token.member_id, v_params)
      when 'shopping_list' then
        public.muse_shopping_list(v_token.household_id, v_token.member_id, v_params)
      when 'list_members' then
        public.muse_list_members(v_token.household_id, v_token.member_id, v_params)
      when 'list_history' then
        public.muse_list_history(v_token.household_id, v_token.member_id, v_params)
      when 'list_deleted_items' then
        public.muse_list_deleted(v_token.household_id, v_token.member_id, v_params)
    end;
  exception when invalid_parameter_value then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'invalid_params', 'message', left(sqlerrm, 200)));
  end;

  if v_data is null then
    return jsonb_build_object('status', 404, 'body', jsonb_build_object('error', 'not_found'));
  end if;
  return jsonb_build_object('status', 200, 'body', jsonb_build_object(
    'action', p_action,
    'timezone', 'Asia/Jerusalem',
    'generated_at', now(),
    'today', v_today,
    'data', v_data));
end;
$$;

-- Closed to everyone; muse_call (and the app's token functions) open the way.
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
revoke all on function public.create_muse_token(text, integer, text) from public, anon, authenticated;
grant execute on function public.create_muse_token(text, integer, text) to authenticated;
revoke all on function public.muse_call(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.muse_call(text, text, jsonb) to anon;
