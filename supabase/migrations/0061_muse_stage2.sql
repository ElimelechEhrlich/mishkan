-- =====================================================================
-- 0061 - Muse, stage 2: reminders, snooze, repeats and occurrences, Google
-- Calendar choice, the calendar feed, appointment series.
-- - Everything goes through what the app already does: item_reminders rows,
--   reminder_snoozes, save_repeat / stop_repeat / resume_repeat,
--   mark_occurrence / move_occurrence / unmark_occurrence, google_choices,
--   calendar_items, create_repeating_appointment. No rule is added to them,
--   and Google Calendar sync is untouched: the database queues what changed,
--   as for the app, and the minute job sends it.
-- - get_item now shows the reminders in full (with recipients and when they
--   ring next), this parent's snooze, the repeat, the current occurrence and
--   the last ones, the Google Calendar state and the calendar feed.
-- - reminder_snoozes joins the history, so a snooze can be undone.
-- Run once, after 0060.
-- =====================================================================

create or replace function public.activity_tables() returns table (tbl text, keys text[], volatile text[])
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
    ('attachments', array['id'], array[]::text[]),
    ('reminder_snoozes', array['item_id', 'member_id'], array[]::text[])
$$;

create trigger "A_activity" after insert or update or delete on public.reminder_snoozes
  for each row execute function public.activity_capture();

-- ---------------------------------------------------------------------
-- Reading what hangs on an item, for get_item.
-- ---------------------------------------------------------------------
-- The day and hour reminders count from, as lib/reminders.ts reminderDay / reminderHour.
create function public.muse_reminder_day(i public.items) returns date
language sql stable set search_path = '' as $$
  select case
    when i.kind = 'appointment' then case when i.starts_at is null then null else i.due_date end
    when (i.kind in ('task', 'goal') and i.time_mode in ('scheduled', 'recurring'))
      or (i.kind in ('tracker', 'missing_item') and i.time_mode = 'recurring') then i.due_date
  end
$$;

create function public.muse_reminder_hour(i public.items) returns time
language sql stable set search_path = '' as $$
  select case
    when public.muse_reminder_day(i) is null then null
    when i.kind = 'appointment' then (i.starts_at at time zone 'Asia/Jerusalem')::time
    else i.due_time
  end
$$;

-- The occurrence that is due now: its day and hour, and the day it had in the series
-- (before a move).
create function public.muse_current_occurrence(p_item uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when r.item_id is null or i.time_mode is distinct from 'recurring' or i.due_date is null
              then null
              else jsonb_build_object(
                'on_date', i.due_date,
                'at_time', to_char(public.muse_reminder_hour(i), 'HH24:MI'),
                'original_date', coalesce(r.planned_date, i.due_date),
                'original_time', to_char(coalesce(r.planned_time,
                                                  case when r.planned_date is null
                                                       then public.muse_reminder_hour(i) end), 'HH24:MI'),
                'moved', r.planned_date is not null) end
  from public.items i
  left join public.item_repeats r on r.item_id = i.id
  where i.id = p_item
$$;

create function public.muse_item_extra(p_item uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'reminders', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', r.id, 'rule', r.rule, 'at', r.at, 'minutes_before', r.minutes_before,
               'days_before', r.days_before, 'at_time', to_char(r.at_time, 'HH24:MI'),
               'every', r.every, 'unit', r.unit, 'until', r.until,
               'member_ids', r.member_ids, 'next_at', r.due_at, 'last_sent_at', r.sent_at)
             order by r.created_at, r.id)
      from public.item_reminders r where r.item_id = p_item), '[]'::jsonb),
    'snoozed_until', (select s.remind_at from public.reminder_snoozes s
                      where s.item_id = p_item and s.member_id = public.current_member_id()),
    'repeat', (select jsonb_build_object(
                 'every', r.every, 'unit', r.unit, 'starts_on', r.starts_on,
                 'times', (select jsonb_agg(to_char(t, 'HH24:MI')) from unnest(r.times) t),
                 'weekdays', to_jsonb(r.weekdays), 'from_kind', r.from_kind,
                 'end_kind', r.end_kind, 'end_count', r.end_count, 'end_until', r.end_until,
                 'stopped_on', r.stopped_on, 'tracker_closes', r.tracker_closes,
                 'hebrew', r.hebrew)
               from public.item_repeats r where r.item_id = p_item),
    'current_occurrence', public.muse_current_occurrence(p_item),
    'occurrences', coalesce((
      select jsonb_agg(jsonb_build_object('id', o.id, 'on_date', o.on_date,
                                          'at_time', to_char(o.at_time, 'HH24:MI'),
                                          'status', o.status, 'done_at', o.done_at)
                       order by o.on_date desc, o.at_time desc nulls last)
      from (select * from public.occurrences o where o.item_id = p_item
            order by o.on_date desc, o.at_time desc nulls last limit 20) o), '[]'::jsonb),
    'google', (
      select jsonb_build_object(
        'connected', exists (select 1 from public.google_links g where g.household_id = i.household_id),
        'choice', c.included,
        'in_calendar', not public.item_is_personal(i.id)
                       and case when i.kind = 'appointment' then c.included is distinct from false
                                else c.included is true end,
        'personal', public.item_is_personal(i.id),
        'synced', exists (select 1 from public.google_events e
                          where e.item_id = i.id and e.event_id is not null and not coalesce(e.dismissed, false)),
        'events', coalesce((select jsonb_agg(jsonb_build_object('event_id', e.event_id, 'key', e.key,
                                                                'dismissed', e.dismissed,
                                                                'updated_at', e.updated_at)
                                             order by e.key)
                            from public.google_events e where e.item_id = i.id), '[]'::jsonb))
      from public.items i left join public.google_choices c on c.item_id = i.id
      where i.id = p_item),
    'in_calendar_feed', exists (select 1 from public.calendar_items ci
                                where ci.item_id = p_item and ci.member_id = public.current_member_id()))
$$;

alter function public.muse_get_item(uuid, uuid, jsonb, date) rename to muse_get_item_base;

-- get_item, with what hangs on the item. Read as the token's parent (for their snooze
-- and calendar feed), without writing anything.
create function public.muse_get_item(p_household uuid, p_member uuid, p_params jsonb, p_today date)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_base jsonb := public.muse_get_item_base(p_household, p_member, p_params, p_today);
  v_user uuid;
begin
  if v_base is null then
    return null;
  end if;
  select m.user_id into v_user from public.members m where m.id = p_member;
  perform set_config('request.jwt.claim.sub', coalesce(v_user::text, ''), true);
  perform set_config('request.jwt.claims',
                     jsonb_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  return (v_base - 'reminders') || public.muse_item_extra((v_base ->> 'id')::uuid);
end;
$$;

-- ---------------------------------------------------------------------
-- Reminders and snooze.
-- ---------------------------------------------------------------------
create function public.muse_reminder_fields() returns text[]
language sql immutable set search_path = '' as $$
  select array['rule', 'at', 'minutes_before', 'days_before', 'at_time', 'every', 'unit', 'until',
               'member_ids']
$$;

-- A reminder row from the given fields over a base; recipients must be of this household.
create function public.muse_reminder_row(p_base public.item_reminders, p_fields jsonb)
returns public.item_reminders
language plpgsql stable security definer set search_path = '' as $$
declare
  v_key text;
  v_row public.item_reminders;
begin
  if p_fields is null or jsonb_typeof(p_fields) <> 'object' then
    raise exception 'reminder must be an object' using errcode = '22023';
  end if;
  for v_key in select jsonb_object_keys(p_fields) loop
    if not v_key = any (public.muse_reminder_fields()) then
      raise exception 'reminder field cannot be set: %', left(v_key, 40) using errcode = '22023';
    end if;
  end loop;
  begin
    v_row := jsonb_populate_record(p_base, p_fields);
  exception when others then
    raise exception 'a reminder field has the wrong type' using errcode = '22023';
  end;
  if v_row.member_ids is not null and exists (
       select 1 from unnest(v_row.member_ids) m
       where not exists (select 1 from public.members x
                         where x.id = m and x.household_id = public.current_household_id())) then
    raise exception 'member_ids must be members of this household (see list_members)'
      using errcode = '22023';
  end if;
  return v_row;
end;
$$;

-- What the app fills in for a new reminder of this rule (lib/reminders.ts newDraft); the
-- rule itself defaults to the first the app offers (defaultDraft).
create function public.muse_reminder_default(i public.items, p_rule text) returns public.item_reminders
language plpgsql stable set search_path = '' as $$
declare
  v_day  date := public.muse_reminder_day(i);
  v_hour time := public.muse_reminder_hour(i);
  v_now  timestamp := now() at time zone 'Asia/Jerusalem';
  v_rule text := coalesce(p_rule,
                          case when v_day is null then 'at' when v_hour is not null then 'before'
                               else 'day' end);
  v_row  public.item_reminders;
begin
  v_row.item_id := i.id;
  v_row.rule := v_rule::public.reminder_rule;
  if v_rule = 'before' then
    v_row.minutes_before := 0;
  elsif v_rule = 'day' then
    v_row.days_before := 0;
    v_row.at_time := time '09:00';
  elsif v_rule = 'at' then
    v_row.at := case when v_day is null
                     then (date_trunc('hour', v_now) + interval '1 hour') at time zone 'Asia/Jerusalem'
                     else (v_day + coalesce(v_hour, time '09:00')) at time zone 'Asia/Jerusalem' end;
  elsif v_rule = 'repeat' then
    v_row.at := ((case when v_now::time < time '09:00' then v_now::date else v_now::date + 1 end)
                 + time '09:00') at time zone 'Asia/Jerusalem';
    v_row.every := 1;
    v_row.unit := 'day';
  end if;
  return v_row;
end;
$$;

create function public.muse_answer_reminders(p_item uuid, p_today date) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('item', public.muse_written(p_item, p_today))
         || (public.muse_item_extra(p_item) - 'occurrences')
$$;

create function public.muse_add_reminder(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_fields jsonb := coalesce(p_params -> 'reminder', '{}'::jsonb);
  v_row public.item_reminders;
begin
  perform public.muse_only(p_params, array['item_id', 'reminder']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  if v_fields ? 'rule' and not (v_fields ->> 'rule') = any (array['at', 'before', 'day', 'repeat']) then
    raise exception 'reminder.rule must be at, before, day or repeat' using errcode = '22023';
  end if;
  v_row := public.muse_reminder_row(public.muse_reminder_default(v_item, v_fields ->> 'rule'),
                                    v_fields - 'rule');
  insert into public.item_reminders (item_id, rule, at, minutes_before, days_before, at_time,
                                     every, unit, until, member_ids)
  values (v_item.id, v_row.rule, v_row.at, v_row.minutes_before, v_row.days_before, v_row.at_time,
          v_row.every, v_row.unit, v_row.until, v_row.member_ids)
  returning * into v_row;
  return public.muse_answer_reminders(v_item.id, p_today) || jsonb_build_object('reminder_id', v_row.id);
end;
$$;

-- The reminder, if its item is one the parent may see; else 404.
create function public.muse_find_reminder(p_id uuid) returns public.item_reminders
language plpgsql stable security definer set search_path = '' as $$
declare
  v_row public.item_reminders;
begin
  select * into v_row from public.item_reminders r where r.id = p_id;
  if v_row.id is null or not public.can_see_item(v_row.item_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return v_row;
end;
$$;

create function public.muse_update_reminder(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_row public.item_reminders;
begin
  perform public.muse_only(p_params, array['id', 'reminder']);
  v_row := public.muse_find_reminder(public.muse_uuid(p_params, 'id'));
  v_row := public.muse_reminder_row(v_row, p_params -> 'reminder');
  update public.item_reminders set
    rule = v_row.rule, at = v_row.at, minutes_before = v_row.minutes_before,
    days_before = v_row.days_before, at_time = v_row.at_time, every = v_row.every,
    unit = v_row.unit, until = v_row.until, member_ids = v_row.member_ids
  where id = v_row.id;
  return public.muse_answer_reminders(v_row.item_id, p_today);
end;
$$;

create function public.muse_delete_reminder(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_row public.item_reminders;
begin
  perform public.muse_only(p_params, array['id']);
  v_row := public.muse_find_reminder(public.muse_uuid(p_params, 'id'));
  delete from public.item_reminders where id = v_row.id;
  return public.muse_answer_reminders(v_row.item_id, p_today);
end;
$$;

-- "הזכר שוב": for this parent alone, as the app's snooze; the item's own date stays.
create function public.muse_snooze(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_until timestamptz;
  v_choice text;
  v_now timestamp := now() at time zone 'Asia/Jerusalem';
begin
  perform public.muse_only(p_params, array['item_id', 'choice', 'until']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  v_choice := public.muse_choice(p_params, 'choice',
                                 array['minutes10', 'minutes30', 'hour1', 'hours3', 'tomorrow']);
  if v_choice is not null then
    v_until := case v_choice
      when 'minutes10' then now() + interval '10 minutes'
      when 'minutes30' then now() + interval '30 minutes'
      when 'hour1' then now() + interval '1 hour'
      when 'hours3' then now() + interval '3 hours'
      else ((v_now::date + 1) + time '09:00') at time zone 'Asia/Jerusalem' end;
  elsif p_params ? 'until' then
    begin
      v_until := (p_params ->> 'until')::timestamptz;
    exception when others then
      raise exception 'until must be a timestamp' using errcode = '22023';
    end;
    if v_until <= now() or v_until > now() + interval '30 days' then
      raise exception 'until must be within the next 30 days' using errcode = '22023';
    end if;
  else
    raise exception 'choice or until is required' using errcode = '22023';
  end if;
  insert into public.reminder_snoozes (item_id, member_id, remind_at)
  values (v_item.id, public.current_member_id(), v_until)
  on conflict (item_id, member_id) do update set remind_at = excluded.remind_at;
  return public.muse_answer_reminders(v_item.id, p_today);
end;
$$;

create function public.muse_cancel_snooze(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['item_id']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  delete from public.reminder_snoozes
  where item_id = v_item.id and member_id = public.current_member_id();
  return public.muse_answer_reminders(v_item.id, p_today);
end;
$$;

-- ---------------------------------------------------------------------
-- Repeats and occurrences: the app's functions, on the occurrence due now.
-- ---------------------------------------------------------------------
create function public.muse_answer_repeat(p_item uuid, p_today date) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('item', public.muse_written(p_item, p_today))
         || jsonb_build_object('repeat', public.muse_item_extra(p_item) -> 'repeat',
                               'current_occurrence', public.muse_current_occurrence(p_item),
                               'occurrences', public.muse_item_extra(p_item) -> 'occurrences')
$$;

create function public.muse_times(p_params jsonb, p_key text) returns time[]
language plpgsql immutable set search_path = '' as $$
begin
  if p_params -> p_key is null or p_params -> p_key = 'null'::jsonb then
    return '{}'::time[];
  end if;
  if jsonb_typeof(p_params -> p_key) <> 'array' then
    raise exception '% must be a list of HH:MM', p_key using errcode = '22023';
  end if;
  begin
    return array(select (x #>> '{}')::time from jsonb_array_elements(p_params -> p_key) x);
  exception when others then
    raise exception '% must be a list of HH:MM', p_key using errcode = '22023';
  end;
end;
$$;

create function public.muse_set_repeat(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_unit text;
  v_end text;
begin
  perform public.muse_only(p_params, array['item_id', 'every', 'unit', 'starts_on', 'times',
                                           'weekdays', 'from_kind', 'end_kind', 'end_count',
                                           'end_until', 'tracker_closes']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  v_unit := public.muse_choice(p_params, 'unit', array['day', 'week', 'month', 'year']);
  v_end := coalesce(public.muse_choice(p_params, 'end_kind', array['never', 'count', 'until']), 'never');
  if v_unit is null then
    raise exception 'unit is required' using errcode = '22023';
  end if;
  -- As the app: another rhythm lets go of a Hebrew date kept before.
  perform public.clear_hebrew_repeat(v_item.id);
  perform public.save_repeat(
    v_item.id,
    public.muse_int(p_params, 'every', 1, 1, 365),
    v_unit::public.repeat_unit,
    coalesce(public.muse_date(p_params, 'starts_on'), p_today),
    public.muse_times(p_params, 'times'),
    coalesce(array(select (x #>> '{}')::smallint
                   from jsonb_array_elements(coalesce(p_params -> 'weekdays', '[]'::jsonb)) x),
             '{}'::smallint[]),
    coalesce(public.muse_choice(p_params, 'from_kind', array['schedule', 'completion']), 'schedule'),
    v_end::public.repeat_end,
    case when v_end = 'count' then public.muse_int(p_params, 'end_count', null, 1, 10000) end,
    case when v_end = 'until' then public.muse_date(p_params, 'end_until') end,
    coalesce((p_params ->> 'tracker_closes')::boolean, false));
  return public.muse_answer_repeat(v_item.id, p_today);
end;
$$;

create function public.muse_stop_repeat(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['item_id']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  perform public.stop_repeat(v_item.id);
  return public.muse_answer_repeat(v_item.id, p_today);
end;
$$;

create function public.muse_resume_repeat(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_end text;
begin
  perform public.muse_only(p_params, array['item_id', 'end_kind', 'end_count', 'end_until']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  v_end := coalesce(public.muse_choice(p_params, 'end_kind', array['never', 'count', 'until']), 'never');
  perform public.resume_repeat(
    v_item.id, v_end::public.repeat_end,
    case when v_end = 'count' then public.muse_int(p_params, 'end_count', null, 1, 10000) end,
    case when v_end = 'until' then public.muse_date(p_params, 'end_until') end);
  return public.muse_answer_repeat(v_item.id, p_today);
end;
$$;

-- The occurrence named by its day in the series must be the one due now: the model acts on
-- that one (as the app). Otherwise 409 with the one that is.
create function public.muse_due_occurrence(p_params jsonb) returns public.items
language plpgsql stable security definer set search_path = '' as $$
declare
  v_item public.items;
  v_on date;
  v_now jsonb;
begin
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  v_on := public.muse_date(p_params, 'on_date');
  if v_on is null then
    raise exception 'on_date (the day in the series) is required' using errcode = '22023';
  end if;
  v_now := public.muse_current_occurrence(v_item.id);
  if v_now is null then
    perform public.muse_fail(409, jsonb_build_object('error', 'conflict',
      'message', 'the item has no occurrence due'));
  end if;
  if (v_now ->> 'original_date')::date <> v_on then
    perform public.muse_fail(409, jsonb_build_object('error', 'not_current_occurrence',
      'message', 'only the occurrence due now can be marked, skipped or moved',
      'current_occurrence', v_now));
  end if;
  return v_item;
end;
$$;

create function public.muse_mark(p_params jsonb, p_today date, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_id uuid;
begin
  perform public.muse_only(p_params, array['item_id', 'on_date']);
  v_item := public.muse_due_occurrence(p_params);
  v_id := public.mark_occurrence(v_item.id, p_status::public.occurrence_status);
  return public.muse_answer_repeat(v_item.id, p_today) || jsonb_build_object('occurrence_id', v_id);
end;
$$;

create function public.muse_move_occurrence(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_to date;
  v_time time;
begin
  perform public.muse_only(p_params, array['item_id', 'on_date', 'to_date', 'to_time']);
  v_item := public.muse_due_occurrence(p_params);
  v_to := public.muse_date(p_params, 'to_date');
  if v_to is null then
    raise exception 'to_date is required' using errcode = '22023';
  end if;
  begin
    v_time := (p_params ->> 'to_time')::time;
  exception when others then
    raise exception 'to_time must be HH:MM' using errcode = '22023';
  end;
  perform public.move_occurrence(v_item.id, v_to, v_time);
  return public.muse_answer_repeat(v_item.id, p_today);
end;
$$;

-- Takes back a done or skipped occurrence, by its day (the app's "בטל").
create function public.muse_unmark(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_on date;
  v_occ uuid;
begin
  perform public.muse_only(p_params, array['item_id', 'on_date']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  v_on := public.muse_date(p_params, 'on_date');
  select o.id into v_occ from public.occurrences o
  where o.item_id = v_item.id and o.on_date = v_on and o.status in ('done', 'skipped')
  order by o.at_time desc nulls last limit 1;
  if v_occ is null then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found',
      'message', 'no done or skipped occurrence on that day'));
  end if;
  perform public.unmark_occurrence(v_occ);
  return public.muse_answer_repeat(v_item.id, p_today);
end;
$$;

-- Takes back the last move of the occurrence due now: the history puts the item and its
-- repeat back as they were before the move, only if nothing changed since.
create function public.muse_unmove(p_token public.muse_tokens, p_params jsonb, p_today date)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_txid bigint;
begin
  perform public.muse_only(p_params, array['item_id']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  select l.txid into v_txid from public.activity_log l
  where l.item_id = v_item.id and l.tbl = 'item_repeats' and l.op = 'U'
    and l.before ->> 'planned_date' is null and l.after ->> 'planned_date' is not null
    and not exists (select 1 from public.activity_log u where u.undo_of = l.txid)
  order by l.id desc limit 1;
  if v_txid is null then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found',
      'message', 'no move to take back'));
  end if;
  perform public.muse_undo(p_token.household_id, p_token.member_id, v_txid);
  return public.muse_answer_repeat(v_item.id, p_today);
end;
$$;

-- ---------------------------------------------------------------------
-- Google Calendar and the calendar feed: the app's switches, nothing more.
-- ---------------------------------------------------------------------
-- As GoogleRow: an appointment is in unless taken out; another item goes in when marked, and
-- needs a reminder for that: one at its hour is added when it has an hour, the app's first
-- reminder (on the day at 09:00) when it has only a day; without either the parent chooses
-- one first (add_reminder), so this answers 409.
create function public.muse_set_google(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
  v_on boolean;
  v_default public.item_reminders;
begin
  perform public.muse_only(p_params, array['item_id', 'on']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  if jsonb_typeof(p_params -> 'on') <> 'boolean' then
    raise exception 'on must be true or false' using errcode = '22023';
  end if;
  v_on := (p_params ->> 'on')::boolean;
  if not exists (select 1 from public.google_links g where g.household_id = v_item.household_id) then
    perform public.muse_fail(409, jsonb_build_object('error', 'google_not_connected'));
  end if;
  if public.item_is_personal(v_item.id) then
    perform public.muse_fail(409, jsonb_build_object('error', 'personal_not_synced',
      'message', 'nothing in a personal space goes to Google Calendar'));
  end if;
  if v_item.kind = 'appointment' then
    if v_on then
      delete from public.google_choices where item_id = v_item.id;
    else
      insert into public.google_choices (item_id, included, chosen_at)
      values (v_item.id, false, now())
      on conflict (item_id) do update set included = false, chosen_at = now();
    end if;
  elsif not v_on then
    delete from public.google_choices where item_id = v_item.id;
  else
    if not exists (select 1 from public.item_reminders r where r.item_id = v_item.id) then
      if public.muse_reminder_hour(v_item) is not null then
        v_default := public.muse_reminder_default(v_item, 'before');
      elsif public.muse_reminder_day(v_item) is not null then
        v_default := public.muse_reminder_default(v_item, 'day');
      else
        perform public.muse_fail(409, jsonb_build_object('error', 'needs_reminder',
          'message', 'add a reminder first (add_reminder): an item without a day or hour goes to Google Calendar at its reminders'));
      end if;
      insert into public.item_reminders (item_id, rule, at, minutes_before, days_before, at_time,
                                         every, unit, until, member_ids)
      values (v_item.id, v_default.rule, v_default.at, v_default.minutes_before,
              v_default.days_before, v_default.at_time, v_default.every, v_default.unit,
              v_default.until, null);
    end if;
    insert into public.google_choices (item_id, included, chosen_at)
    values (v_item.id, true, now())
    on conflict (item_id) do update set included = true, chosen_at = now();
  end if;
  return public.muse_answer_reminders(v_item.id, p_today);
end;
$$;

-- The parent's own calendar feed (the link added to their calendar app), as CalendarRow.
create function public.muse_set_calendar_feed(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['item_id', 'on']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  if jsonb_typeof(p_params -> 'on') <> 'boolean' then
    raise exception 'on must be true or false' using errcode = '22023';
  end if;
  if (p_params ->> 'on')::boolean then
    insert into public.calendar_items (member_id, item_id, household_id)
    values (public.current_member_id(), v_item.id, v_item.household_id)
    on conflict do nothing;
  else
    delete from public.calendar_items
    where item_id = v_item.id and member_id = public.current_member_id();
  end if;
  return public.muse_answer_reminders(v_item.id, p_today);
end;
$$;

-- ---------------------------------------------------------------------
-- Appointment series, as the app makes one.
-- ---------------------------------------------------------------------
create function public.muse_create_series(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_fields jsonb := coalesce(p_params -> 'fields', '{}'::jsonb);
  v_row public.items;
  v_id uuid;
  v_unit text;
begin
  perform public.muse_only(p_params, array['fields', 'every', 'unit', 'count']);
  v_row := public.muse_set_fields(
    jsonb_populate_record(null::public.items, '{"kind":"appointment"}'::jsonb), v_fields);
  if coalesce(btrim(v_row.title), '') = '' or v_row.starts_at is null then
    raise exception 'fields.title and fields.starts_at are required' using errcode = '22023';
  end if;
  if v_row.domain_id is not null and not public.can_see_domain(v_row.domain_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'domain_id'));
  end if;
  if v_row.entity_id is not null and not public.can_see_entity(v_row.entity_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'entity_id'));
  end if;
  v_unit := public.muse_choice(p_params, 'unit', array['day', 'week', 'month', 'year']);
  if v_unit is null then
    raise exception 'unit is required' using errcode = '22023';
  end if;
  v_id := public.create_repeating_appointment(
    btrim(v_row.title), v_row.domain_id, v_row.starts_at, coalesce(v_row.place_kind, 'in_person'),
    v_row.place, v_row.meeting_url, v_row.with_whom, v_row.entity_id,
    public.muse_int(p_params, 'every', 1, 1, 365), v_unit::public.repeat_unit,
    public.muse_int(p_params, 'count', null, 2, 500));
  if not public.can_see_item(v_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return public.muse_answer_repeat(v_id, p_today);
end;
$$;

-- ---------------------------------------------------------------------
-- The new actions join the door.
-- ---------------------------------------------------------------------
alter function public.muse_write_one(public.muse_tokens, text, jsonb, date) rename to muse_write_one_base;

create function public.muse_write_one(p_token public.muse_tokens, p_action text, p_params jsonb,
                                      p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_body jsonb;
  v_msg text;
  v_status integer;
begin
  if not p_action = any (array['add_reminder', 'update_reminder', 'delete_reminder', 'snooze_reminder',
                               'cancel_snooze', 'set_repeat', 'stop_repeat', 'resume_repeat',
                               'complete_occurrence', 'skip_occurrence', 'move_occurrence',
                               'unmark_occurrence', 'unmove_occurrence', 'set_google_calendar',
                               'set_calendar_feed', 'create_appointment_series']) then
    return public.muse_write_one_base(p_token, p_action, p_params, p_today);
  end if;
  perform set_config('mishkan.action', p_action, true);
  begin
    v_body := case p_action
      when 'add_reminder' then public.muse_add_reminder(p_params, p_today)
      when 'update_reminder' then public.muse_update_reminder(p_params, p_today)
      when 'delete_reminder' then public.muse_delete_reminder(p_params, p_today)
      when 'snooze_reminder' then public.muse_snooze(p_params, p_today)
      when 'cancel_snooze' then public.muse_cancel_snooze(p_params, p_today)
      when 'set_repeat' then public.muse_set_repeat(p_params, p_today)
      when 'stop_repeat' then public.muse_stop_repeat(p_params, p_today)
      when 'resume_repeat' then public.muse_resume_repeat(p_params, p_today)
      when 'complete_occurrence' then public.muse_mark(p_params, p_today, 'done')
      when 'skip_occurrence' then public.muse_mark(p_params, p_today, 'skipped')
      when 'move_occurrence' then public.muse_move_occurrence(p_params, p_today)
      when 'unmark_occurrence' then public.muse_unmark(p_params, p_today)
      when 'unmove_occurrence' then public.muse_unmove(p_token, p_params, p_today)
      when 'set_google_calendar' then public.muse_set_google(p_params, p_today)
      when 'set_calendar_feed' then public.muse_set_calendar_feed(p_params, p_today)
      when 'create_appointment_series' then public.muse_create_series(p_params, p_today)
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

create or replace function public.muse_write_actions() returns text[]
language sql immutable set search_path = '' as $$
  select array['create_item', 'update_item', 'move_item', 'complete_item', 'reopen_item',
               'delete_item', 'restore_item', 'duplicate_item', 'convert_item', 'undo_action',
               'add_reminder', 'update_reminder', 'delete_reminder', 'snooze_reminder',
               'cancel_snooze', 'set_repeat', 'stop_repeat', 'resume_repeat',
               'complete_occurrence', 'skip_occurrence', 'move_occurrence', 'unmark_occurrence',
               'unmove_occurrence', 'set_google_calendar', 'set_calendar_feed',
               'create_appointment_series', 'batch']
$$;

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
