-- =====================================================================
-- 0059 - Muse: a read-only connection for a parent's personal agent
-- - A parent makes a personal token in the settings. It is shown once; only
--   its SHA-256 is kept. It belongs to the parent and to the household, it
--   reads only, it ends on a date, and it can be revoked.
-- - Everything Muse asks goes through one function, muse_call, as the
--   calendar feed does (0043): the edge function `muse` passes it the token
--   with the anon key, and the function finds the parent from the token
--   alone. No service role key is used anywhere.
-- - Muse sees what the parent sees in the app: shared spaces and the
--   parent's own personal space, never the other parent's. Hidden steps,
--   attachments, push, Google, the chat and every secret stay out.
-- - Nothing of the family's data is written; the token's own row keeps
--   when it was last used and a count for the per-minute limit.
-- Run once in the Supabase SQL editor, after 0058.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

create table public.muse_tokens (
  id                uuid primary key default gen_random_uuid(),
  household_id      uuid not null references public.households (id) on delete cascade,
  member_id         uuid not null references public.members (id) on delete cascade,
  name              text not null check (length(btrim(name)) between 1 and 60),
  -- Only 'read' is made today; any other scope is refused by muse_call.
  scope             text not null default 'read' check (scope ~ '^[a-z_]{1,20}$'),
  token_hash        text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  created_at        timestamptz not null default now(),
  expires_at        timestamptz not null,
  last_used_at      timestamptz,
  revoked_at        timestamptz,
  -- The per-minute limit: when the current minute started and how many calls it had.
  window_started_at timestamptz,
  window_calls      integer not null default 0
);

create index muse_tokens_member on public.muse_tokens (member_id);

-- No one reads or changes the table directly; the parent uses the functions below.
alter table public.muse_tokens enable row level security;
revoke all on public.muse_tokens from public, anon, authenticated;

-- How long a token lives, in days, and how many live tokens a parent may hold.
create function public.muse_token_limits() returns jsonb
language sql immutable set search_path = '' as $$
  select jsonb_build_object('min_days', 1, 'max_days', 365, 'max_live', 5, 'per_minute', 60)
$$;

-- Makes a token for the signed-in parent. The token itself is returned here and nowhere else.
create function public.create_muse_token(p_name text, p_days integer)
returns table (id uuid, token text, expires_at timestamptz)
language plpgsql security definer set search_path = '' as $$
declare
  v_member    uuid := public.current_member_id();
  v_household uuid := public.current_household_id();
  v_limits    jsonb := public.muse_token_limits();
  v_name      text := btrim(coalesce(p_name, ''));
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
  if p_days is null or p_days < (v_limits ->> 'min_days')::integer
     or p_days > (v_limits ->> 'max_days')::integer then
    raise exception 'days must be between 1 and 365' using errcode = '22023';
  end if;
  if (select count(*) from public.muse_tokens t
      where t.member_id = v_member and t.revoked_at is null and t.expires_at > now())
     >= (v_limits ->> 'max_live')::integer then
    raise exception 'too many live tokens' using errcode = '22023';
  end if;

  -- 32 random bytes, written as 64 hex letters after a short mark.
  v_token := 'mishkan_' || encode(extensions.gen_random_bytes(32), 'hex');
  v_expires := now() + make_interval(days => p_days);
  insert into public.muse_tokens (household_id, member_id, name, token_hash, expires_at)
  values (v_household, v_member, v_name,
          encode(sha256(convert_to(v_token, 'UTF8')), 'hex'), v_expires)
  returning muse_tokens.id into v_id;

  return query select v_id, v_token, v_expires;
end;
$$;

-- The signed-in parent's tokens, newest first, without their hash.
create function public.my_muse_tokens()
returns table (id uuid, name text, scope text, created_at timestamptz,
               expires_at timestamptz, last_used_at timestamptz, revoked_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select t.id, t.name, t.scope, t.created_at, t.expires_at, t.last_used_at, t.revoked_at
  from public.muse_tokens t
  where t.member_id = public.current_member_id()
  order by t.created_at desc, t.id
  limit 50
$$;

-- Revokes one of the signed-in parent's tokens; at once and for good.
create function public.revoke_muse_token(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.muse_tokens t set revoked_at = now()
  where t.id = p_id and t.member_id = public.current_member_id() and t.revoked_at is null;
  if not found then
    raise exception 'token not found' using errcode = '22023';
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- What a parent may see, without a session: the same rule as items_all (0040).
-- An item with a domain is seen when its domain's entity is; one without a domain
-- when it has no entity or its entity is seen. A personal entity is seen by its owner.
-- Hidden steps (left by a conversion) are left out, as the app leaves them out.
-- ---------------------------------------------------------------------
create function public.muse_entity_seen(p_household uuid, p_member uuid, p_entity uuid)
returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.entities e
    where e.id = p_entity
      and e.household_id = p_household
      and (e.kind <> 'personal' or e.member_id = p_member)
  )
$$;

create function public.muse_items(p_household uuid, p_member uuid)
returns setof public.items
language sql stable security definer set search_path = '' as $$
  select i.*
  from public.items i
  left join public.domains d on d.id = i.domain_id
  where i.household_id = p_household
    and i.hidden = false
    and case
          when i.domain_id is null then
            i.entity_id is null or public.muse_entity_seen(p_household, p_member, i.entity_id)
          else
            d.household_id = p_household
            and public.muse_entity_seen(p_household, p_member, d.entity_id)
        end
$$;

-- The short form of an item, for lists.
create function public.muse_summary(i public.items, p_today date) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', i.id,
    'title', i.title,
    'kind', i.kind,
    'status', i.status,
    'time_mode', i.time_mode,
    'urgent', coalesce(i.status = 'open' and i.time_mode = 'urgent', false),
    'due_date', i.due_date,
    'due_time', to_char(i.due_time, 'HH24:MI'),
    'starts_at', i.starts_at,
    'overdue', coalesce(i.status = 'open' and i.kind not in ('appointment', 'issue')
                        and i.due_date < p_today, false),
    'is_complete', i.is_complete,
    'parent_id', i.parent_id,
    'entity_id', e.id,
    'entity_name', e.name,
    'domain_id', d.id,
    'domain_name', d.name,
    'completed_at', i.completed_at)
  from (select 1) one
  left join public.domains d on d.id = i.domain_id
  left join public.entities e on e.id = coalesce(d.entity_id, i.entity_id)
$$;

-- What the Today screen counts, for one parent and one day: the rule of agenda_rows (0045),
-- with every item and step taken only from what the parent may see.
create function public.muse_agenda(p_household uuid, p_member uuid, p_day date)
returns table (item_id uuid, late boolean, urgent boolean, on_day boolean)
language sql stable security definer set search_path = '' as $$
  with seen as (
    select * from public.muse_items(p_household, p_member)
  ),
  rows as (
    select i.id, i.kind,
           case when i.kind = 'issue' then null else i.due_date end as own_due,
           (i.kind <> 'issue' and i.time_mode = 'urgent') as own_urgent
    from seen i
    where i.status = 'open'
      and i.is_complete
      and not (i.kind = 'appointment'
               and i.due_date < (now() at time zone 'Asia/Jerusalem')::date)
      and (i.kind in ('issue', 'appointment')
           or (i.kind = 'debt' and i.due_date is not null)
           or (i.kind in ('task', 'goal')
               and i.time_mode not in ('waiting', 'someday')))
      and not exists (
        select 1 from seen p
        where p.id = i.parent_id
          and p.kind in ('goal', 'issue')
          and p.status = 'open'
          and p.is_complete
          and (p.kind = 'issue' or p.time_mode not in ('waiting', 'someday'))
      )
  ),
  dated as (
    select r.*,
           case when r.kind = 'goal' then coalesce(st.first_due, r.own_due)
                else least(r.own_due, st.first_due) end as due,
           (r.kind = 'goal' and r.own_due is not null) as has_target,
           (r.own_urgent or exists (
              select 1 from seen s
              where r.kind in ('goal', 'issue')
                and s.parent_id = r.id
                and s.kind = 'task'
                and s.status = 'open'
                and s.time_mode = 'urgent')) as is_urgent
    from rows r
    cross join lateral (
      select min(s.due_date) as first_due from seen s
      where r.kind in ('goal', 'issue')
        and s.parent_id = r.id
        and s.kind = 'task'
        and s.status = 'open'
    ) st
  ),
  judged as (
    select d.*,
           (coalesce(d.due < p_day, false)
            or coalesce(d.has_target and d.own_due < p_day, false)) as is_late,
           coalesce(d.has_target and d.own_due = p_day, false) as target_day
    from dated d
  )
  select j.id, j.is_late, j.is_urgent and not j.is_late,
         not j.is_late and (j.due = p_day or j.target_day)
  from judged j
  where j.is_late or j.is_urgent or j.due = p_day or j.target_day
$$;

-- ---------------------------------------------------------------------
-- Reading the parameters. A wrong one stops the call with 22023 and a message
-- that names only the parameter.
-- ---------------------------------------------------------------------
create function public.muse_only(p_params jsonb, p_allowed text[]) returns void
language plpgsql immutable set search_path = '' as $$
declare
  v_key text;
begin
  for v_key in select jsonb_object_keys(p_params) loop
    if not v_key = any (p_allowed) then
      raise exception 'unknown parameter: %', left(v_key, 40) using errcode = '22023';
    end if;
  end loop;
end;
$$;

create function public.muse_int(p_params jsonb, p_key text, p_default integer,
                                p_min integer, p_max integer) returns integer
language plpgsql immutable set search_path = '' as $$
declare
  v_value jsonb := p_params -> p_key;
begin
  if v_value is null or v_value = 'null'::jsonb then
    return p_default;
  end if;
  if jsonb_typeof(v_value) <> 'number' or (v_value #>> '{}') !~ '^[0-9]{1,6}$'
     or (v_value #>> '{}')::integer not between p_min and p_max then
    raise exception '% must be a whole number from % to %', p_key, p_min, p_max
      using errcode = '22023';
  end if;
  return (v_value #>> '{}')::integer;
end;
$$;

create function public.muse_text(p_params jsonb, p_key text, p_max integer) returns text
language plpgsql immutable set search_path = '' as $$
declare
  v_value jsonb := p_params -> p_key;
begin
  if v_value is null or v_value = 'null'::jsonb then
    return null;
  end if;
  if jsonb_typeof(v_value) <> 'string' or length(v_value #>> '{}') > p_max then
    raise exception '% must be text of up to % characters', p_key, p_max
      using errcode = '22023';
  end if;
  return v_value #>> '{}';
end;
$$;

create function public.muse_uuid(p_params jsonb, p_key text) returns uuid
language plpgsql immutable set search_path = '' as $$
declare
  v_text text := public.muse_text(p_params, p_key, 36);
begin
  if v_text is null then
    return null;
  end if;
  if v_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception '% must be an id', p_key using errcode = '22023';
  end if;
  return v_text::uuid;
end;
$$;

create function public.muse_date(p_params jsonb, p_key text) returns date
language plpgsql immutable set search_path = '' as $$
declare
  v_text text := public.muse_text(p_params, p_key, 10);
begin
  if v_text is null then
    return null;
  end if;
  if v_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise exception '% must be a date (YYYY-MM-DD)', p_key using errcode = '22023';
  end if;
  begin
    return v_text::date;
  exception when others then
    raise exception '% must be a date (YYYY-MM-DD)', p_key using errcode = '22023';
  end;
end;
$$;

create function public.muse_choice(p_params jsonb, p_key text, p_choices text[]) returns text
language plpgsql immutable set search_path = '' as $$
declare
  v_text text := public.muse_text(p_params, p_key, 40);
begin
  if v_text is not null and not v_text = any (p_choices) then
    raise exception '% must be one of: %', p_key, array_to_string(p_choices, ', ')
      using errcode = '22023';
  end if;
  return v_text;
end;
$$;

-- ---------------------------------------------------------------------
-- The read actions. Each takes the household and parent of the token.
-- ---------------------------------------------------------------------
create function public.muse_overview(p_household uuid, p_member uuid, p_params jsonb,
                                     p_today date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_shown integer;
  v_today jsonb;
  v_overdue jsonb;
  v_week jsonb;
begin
  perform public.muse_only(p_params, array['limit']);
  -- How many items each list shows; the counts are always whole.
  v_shown := public.muse_int(p_params, 'limit', 20, 0, 50);

  -- Today, as the Today screen shows it: what is due today, and what is urgent.
  select jsonb_build_object(
           'count', count(*),
           'due_today_count', count(*) filter (where a.on_day),
           'urgent_count', count(*) filter (where a.urgent),
           'items', coalesce((jsonb_agg(public.muse_summary(i, p_today)
                                        order by a.urgent desc, i.due_time nulls last, i.title, i.id)
                              filter (where a.n <= v_shown)), '[]'::jsonb))
  into v_today
  from (select b.*, row_number() over (order by b.urgent desc, s.due_time nulls last, s.title, s.id) n
        from public.muse_agenda(p_household, p_member, p_today) b
        join public.muse_items(p_household, p_member) s on s.id = b.item_id
        where not b.late) a
  join public.muse_items(p_household, p_member) i on i.id = a.item_id;

  select jsonb_build_object(
           'count', count(*),
           'items', coalesce((jsonb_agg(public.muse_summary(i, p_today)
                                        order by i.due_date nulls last, i.title, i.id)
                              filter (where a.n <= v_shown)), '[]'::jsonb))
  into v_overdue
  from (select b.*, row_number() over (order by s.due_date nulls last, s.title, s.id) n
        from public.muse_agenda(p_household, p_member, p_today) b
        join public.muse_items(p_household, p_member) s on s.id = b.item_id
        where b.late) a
  join public.muse_items(p_household, p_member) i on i.id = a.item_id;

  -- The seven days after today, each item on the day it comes.
  select jsonb_build_object(
           'count', count(*),
           'items', coalesce((jsonb_agg(public.muse_summary(i, p_today)
                                          || jsonb_build_object('day', a.day)
                                        order by a.day, i.due_time nulls last, i.title, i.id)
                              filter (where a.n <= v_shown)), '[]'::jsonb))
  into v_week
  from (select days.day, h.item_id,
               row_number() over (order by days.day, s.due_time nulls last, s.title, s.id) n
        from (select d::date as day
              from generate_series(p_today + 1, p_today + 7, interval '1 day') d) days
        cross join lateral public.muse_agenda(p_household, p_member, days.day) h
        join public.muse_items(p_household, p_member) s on s.id = h.item_id
        where h.on_day) a
  join public.muse_items(p_household, p_member) i on i.id = a.item_id;

  return jsonb_build_object(
    'today', v_today,
    'overdue', v_overdue,
    'next_7_days', v_week,
    -- What waits to be completed (no domain or no time yet), as the app lists it.
    'awaiting_completion_count', (
      select count(*) from public.muse_items(p_household, p_member) i
      where i.status = 'open' and not i.is_complete
        and not (i.parent_id is not null and i.domain_id is null)),
    'shopping_open_count', (
      select count(*) from public.muse_items(p_household, p_member) i
      where i.kind = 'missing_item' and i.status = 'open'));
end;
$$;

create function public.muse_list_items(p_household uuid, p_member uuid, p_params jsonb,
                                       p_today date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_kind    text;
  v_status  text;
  v_entity  uuid;
  v_domain  uuid;
  v_from    date;
  v_to      date;
  v_limit   integer;
  v_offset  integer;
  v_rows    jsonb;
  v_count   integer;
begin
  perform public.muse_only(p_params, array['kind', 'status', 'entity_id', 'domain_id',
                                           'date_from', 'date_to', 'limit', 'offset']);
  v_kind := public.muse_choice(p_params, 'kind',
    array(select unnest(enum_range(null::public.item_kind))::text));
  v_status := coalesce(public.muse_choice(p_params, 'status', array['open', 'done', 'any']), 'open');
  v_entity := public.muse_uuid(p_params, 'entity_id');
  v_domain := public.muse_uuid(p_params, 'domain_id');
  v_from := public.muse_date(p_params, 'date_from');
  v_to := public.muse_date(p_params, 'date_to');
  v_limit := public.muse_int(p_params, 'limit', 50, 1, 100);
  v_offset := public.muse_int(p_params, 'offset', 0, 0, 10000);

  select coalesce(jsonb_agg(public.muse_summary(s.i, p_today) order by s.n), '[]'::jsonb),
         count(*)
  into v_rows, v_count
  from (
    select i, row_number() over (
             order by (i.status = 'open') desc,
                      coalesce(i.status = 'open' and i.time_mode = 'urgent', false) desc,
                      i.due_date nulls last, i.due_time nulls last,
                      i.completed_at desc nulls last, i.created_at, i.id) as n
    from public.muse_items(p_household, p_member) i
    left join public.domains d on d.id = i.domain_id
    where (v_kind is null or i.kind::text = v_kind)
      and (v_status = 'any' or i.status::text = v_status)
      and (v_entity is null or coalesce(d.entity_id, i.entity_id) = v_entity)
      and (v_domain is null or i.domain_id = v_domain)
      and (v_from is null or i.due_date >= v_from)
      and (v_to is null or i.due_date <= v_to)
    order by n
    limit v_limit + 1 offset v_offset
  ) s;

  return jsonb_build_object(
    'items', case when v_count > v_limit then v_rows - v_limit else v_rows end,
    'limit', v_limit,
    'offset', v_offset,
    'has_more', v_count > v_limit);
end;
$$;

create function public.muse_search_items(p_household uuid, p_member uuid, p_params jsonb,
                                         p_today date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_text    text;
  v_like    text;
  v_limit   integer;
  v_rows    jsonb;
  v_count   integer;
begin
  perform public.muse_only(p_params, array['text', 'limit']);
  v_text := btrim(coalesce(public.muse_text(p_params, 'text', 100), ''));
  if length(v_text) < 2 then
    raise exception 'text must be 2 to 100 characters' using errcode = '22023';
  end if;
  v_limit := public.muse_int(p_params, 'limit', 20, 1, 50);
  v_like := '%' || replace(replace(replace(v_text, '\', '\\'), '%', '\%'), '_', '\_') || '%';

  select coalesce(jsonb_agg(public.muse_summary(s.i, p_today) order by s.n), '[]'::jsonb),
         count(*)
  into v_rows, v_count
  from (
    select i, row_number() over (
             order by (i.status = 'open') desc, (i.title ilike v_like) desc,
                      i.due_date nulls last, i.created_at desc, i.id) as n
    from public.muse_items(p_household, p_member) i
    where i.title ilike v_like or i.notes ilike v_like
       or i.details ilike v_like or i.answer ilike v_like
    order by n
    limit v_limit + 1
  ) s;

  return jsonb_build_object(
    'items', case when v_count > v_limit then v_rows - v_limit else v_rows end,
    'limit', v_limit,
    'has_more', v_count > v_limit);
end;
$$;

create function public.muse_get_item(p_household uuid, p_member uuid, p_params jsonb,
                                     p_today date) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_id   uuid;
  v_item public.items;
begin
  perform public.muse_only(p_params, array['id']);
  v_id := public.muse_uuid(p_params, 'id');
  if v_id is null then
    raise exception 'id is required' using errcode = '22023';
  end if;
  select * into v_item from public.muse_items(p_household, p_member) i where i.id = v_id;
  if not found then
    return null;
  end if;

  return public.muse_summary(v_item, p_today) || jsonb_build_object(
    'notes', v_item.notes,
    'details', v_item.details,
    'quantity', v_item.quantity,
    'answer', v_item.answer,
    'is_value', v_item.is_value,
    'shopping_category', v_item.shopping_category,
    'place_kind', v_item.place_kind,
    'place', v_item.place,
    'with_whom', v_item.with_whom,
    'duration_minutes', v_item.duration_minutes,
    'tracker_unit', v_item.tracker_unit,
    'created_at', v_item.created_at,
    'parent', (select public.muse_summary(p, p_today)
               from public.muse_items(p_household, p_member) p where p.id = v_item.parent_id),
    'children', coalesce((
      select jsonb_agg(public.muse_summary(c, p_today)
                       order by c.status, c.due_date nulls last, c.created_at, c.id)
      from (select * from public.muse_items(p_household, p_member) c
            where c.parent_id = v_item.id
            order by c.status, c.due_date nulls last, c.created_at, c.id
            limit 100) c), '[]'::jsonb),
    'reminders', coalesce((
      select jsonb_agg(jsonb_build_object(
               'rule', r.rule, 'at', r.at, 'minutes_before', r.minutes_before,
               'days_before', r.days_before, 'at_time', to_char(r.at_time, 'HH24:MI'),
               'every', r.every, 'unit', r.unit, 'until', r.until, 'next_at', r.due_at)
             order by r.created_at, r.id)
      from public.item_reminders r where r.item_id = v_item.id), '[]'::jsonb),
    'debt', (select jsonb_build_object(
               'amount', dd.amount, 'counterparty', dd.counterparty, 'direction', dd.direction,
               'important', dd.important, 'monthly_amount', dd.monthly_amount,
               'monthly_day', dd.monthly_day)
             from public.debt_details dd where dd.item_id = v_item.id));
end;
$$;

create function public.muse_list_entities(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.muse_only(p_params, array[]::text[]);
  return jsonb_build_object('entities', coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', e.id,
             'name', e.name,
             'kind', e.kind,
             'mine', e.member_id is not distinct from p_member,
             'domains', coalesce((
               select jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'role', d.role)
                                order by d.sort_order, d.name, d.id)
               from public.domains d
               where d.entity_id = e.id and d.household_id = p_household), '[]'::jsonb))
           order by e.sort_order, e.position nulls last, e.name, e.id)
    from public.entities e
    where public.muse_entity_seen(p_household, p_member, e.id)), '[]'::jsonb));
end;
$$;

create function public.muse_shopping_list(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_category text;
  v_limit    integer;
  v_rows     jsonb;
  v_count    integer;
begin
  perform public.muse_only(p_params, array['category', 'limit']);
  v_category := public.muse_choice(p_params, 'category',
    array(select unnest(enum_range(null::public.shopping_category))::text));
  v_limit := public.muse_int(p_params, 'limit', 200, 1, 300);

  select coalesce(jsonb_agg(s.row order by s.n), '[]'::jsonb), count(*)
  into v_rows, v_count
  from (
    select jsonb_build_object(
             'id', i.id,
             'title', i.title,
             'quantity', i.quantity,
             'details', i.details,
             'category', i.shopping_category,
             -- The department chosen for this name; null lets the app guess by the name.
             'department', sd.name,
             'department_position', sd.position,
             'entity_name', e.name,
             'domain_name', d.name,
             'in_run', i.run_id is not null,
             'created_at', i.created_at) as row,
           row_number() over (
             order by i.shopping_category nulls last, sd.position nulls last,
                      lower(i.title), i.created_at, i.id) as n
    from public.muse_items(p_household, p_member) i
    left join public.domains d on d.id = i.domain_id
    left join public.entities e on e.id = coalesce(d.entity_id, i.entity_id)
    left join public.shopping_item_departments sid
      on sid.household_id = p_household and sid.title_key = public.staple_key(i.title)
    left join public.shopping_departments sd
      on sd.id = sid.department_id and sd.household_id = p_household
    where i.kind = 'missing_item' and i.status = 'open'
      and (v_category is null or i.shopping_category::text = v_category)
    order by n
    limit v_limit + 1
  ) s;

  return jsonb_build_object(
    'items', case when v_count > v_limit then v_rows - v_limit else v_rows end,
    'limit', v_limit,
    'has_more', v_count > v_limit);
end;
$$;

-- ---------------------------------------------------------------------
-- The one door. Returns {status, body}: the edge function sends the body with the status.
-- ---------------------------------------------------------------------
create function public.muse_call(p_token text, p_action text, p_params jsonb)
returns jsonb
language plpgsql security definer
set search_path = '' set timezone = 'Asia/Jerusalem' as $$
declare
  v_token   public.muse_tokens;
  v_limits  jsonb := public.muse_token_limits();
  v_params  jsonb := coalesce(p_params, '{}'::jsonb);
  v_today   date := (now() at time zone 'Asia/Jerusalem')::date;
  v_data    jsonb;
  v_actions text[] := array['overview', 'list_items', 'search_items', 'get_item',
                            'list_entities', 'shopping_list'];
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
  if v_token.scope <> 'read' then
    return jsonb_build_object('status', 403, 'body', jsonb_build_object('error', 'insufficient_scope'));
  end if;

  -- At most so many calls in a minute, per token.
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
  if p_action is null or not p_action = any (v_actions) then
    return jsonb_build_object('status', 400, 'body', jsonb_build_object(
      'error', 'unknown_action', 'message', 'this connection only reads',
      'actions', to_jsonb(v_actions)));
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
      when 'list_entities' then
        public.muse_list_entities(v_token.household_id, v_token.member_id, v_params)
      when 'shopping_list' then
        public.muse_shopping_list(v_token.household_id, v_token.member_id, v_params)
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

-- Who may call what. Supabase lets anon and authenticated run every new function by
-- default, so each one is closed first and opened only where it is meant to be.
revoke all on function public.muse_token_limits() from public, anon, authenticated;
revoke all on function public.create_muse_token(text, integer) from public, anon, authenticated;
revoke all on function public.my_muse_tokens() from public, anon, authenticated;
revoke all on function public.revoke_muse_token(uuid) from public, anon, authenticated;
revoke all on function public.muse_entity_seen(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.muse_items(uuid, uuid) from public, anon, authenticated;
revoke all on function public.muse_summary(public.items, date) from public, anon, authenticated;
revoke all on function public.muse_agenda(uuid, uuid, date) from public, anon, authenticated;
revoke all on function public.muse_only(jsonb, text[]) from public, anon, authenticated;
revoke all on function public.muse_int(jsonb, text, integer, integer, integer)
  from public, anon, authenticated;
revoke all on function public.muse_text(jsonb, text, integer) from public, anon, authenticated;
revoke all on function public.muse_uuid(jsonb, text) from public, anon, authenticated;
revoke all on function public.muse_date(jsonb, text) from public, anon, authenticated;
revoke all on function public.muse_choice(jsonb, text, text[]) from public, anon, authenticated;
revoke all on function public.muse_overview(uuid, uuid, jsonb, date) from public, anon, authenticated;
revoke all on function public.muse_list_items(uuid, uuid, jsonb, date)
  from public, anon, authenticated;
revoke all on function public.muse_search_items(uuid, uuid, jsonb, date)
  from public, anon, authenticated;
revoke all on function public.muse_get_item(uuid, uuid, jsonb, date) from public, anon, authenticated;
revoke all on function public.muse_list_entities(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.muse_shopping_list(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.muse_call(text, text, jsonb) from public, anon, authenticated;

grant execute on function public.create_muse_token(text, integer) to authenticated;
grant execute on function public.my_muse_tokens() to authenticated;
grant execute on function public.revoke_muse_token(uuid) to authenticated;
-- The edge function calls with the anon key; the token is the only key to the data.
grant execute on function public.muse_call(text, text, jsonb) to anon;
