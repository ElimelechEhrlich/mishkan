-- =====================================================================
-- 0062 - Muse, stage 3: debts, shopping, entities and domains, item data,
-- tracker entries, prerequisites.
-- - Each action is what the app does: the same rows, or the same database
--   function (pay_debt_month, skip_debt_month, create_shopping_run,
--   merge_staples, unmerge_staple, order_shopping_departments,
--   move_item_data, delete_entity, delete_domain), as the token's parent.
-- - Plain row changes go through one checked path (muse_rule): only the
--   columns the app sets, and the row must be one the parent may see before
--   and after (the app's can_see_* rules; household rows by household).
-- - Deleting an entity or a domain needs confirm: true; without it the answer
--   says what would be deleted and what would move to "להשלמה".
-- - ID numbers are never read or written through Muse.
-- - The new tables join the history, so these actions can be undone.
-- Run once, after 0061.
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
    ('reminder_snoozes', array['item_id', 'member_id'], array[]::text[]),
    ('entities', array['id'], array[]::text[]),
    ('domains', array['id'], array[]::text[]),
    ('entity_lists', array['id'], array[]::text[]),
    ('entity_list_values', array['id'], array[]::text[]),
    ('shopping_departments', array['id'], array[]::text[]),
    ('shopping_item_departments', array['household_id', 'title_key'], array[]::text[]),
    ('shopping_staples', array['id'], array['times', 'last_added_at']),
    ('shopping_staple_apart', array['household_id', 'pair_key'], array[]::text[]),
    ('shopping_staple_merges', array['id'], array[]::text[])
$$;

-- A list value has no household of its own: it is its list's.
create or replace function public.activity_capture() returns trigger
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
     order by l.id desc limit 1),
    (select el.household_id from public.entity_lists el where el.id = (v_row ->> 'list_id')::uuid),
    (select l.household_id from public.activity_log l
     where l.txid = txid_current() and l.tbl = 'entity_lists'
       and l.row_key = jsonb_build_object('id', v_row -> 'list_id')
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
  raise warning 'activity_capture % on %: %', tg_op, tg_table_name, sqlerrm;
  return null;
end;
$$;

create trigger "A_activity" after insert or update or delete on public.entities
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.domains
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.entity_lists
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.entity_list_values
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.shopping_departments
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.shopping_item_departments
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.shopping_staples
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.shopping_staple_apart
  for each row execute function public.activity_capture();
create trigger "A_activity" after insert or update or delete on public.shopping_staple_merges
  for each row execute function public.activity_capture();


-- An entity or domain the parent may see, also when it was deleted since (by its last state
-- in the history), so the history and undo of a deletion follow the same rule.
create function public.muse_entity_seen_ever(p_household uuid, p_member uuid, p_entity uuid)
returns boolean
language sql stable security definer set search_path = '' as $$
  select case
    when exists (select 1 from public.entities e where e.id = p_entity) then
      public.muse_entity_seen(p_household, p_member, p_entity)
    else coalesce((
      select (x ->> 'household_id')::uuid = p_household
             and ((x ->> 'kind') <> 'personal' or (x ->> 'member_id')::uuid = p_member)
      from (select coalesce(l.before, l.after) as x from public.activity_log l
            where l.household_id = p_household and l.tbl = 'entities'
              and l.row_key = jsonb_build_object('id', p_entity)
            order by l.id desc limit 1) last), false)
  end
$$;

create function public.muse_domain_entity_ever(p_household uuid, p_domain uuid) returns uuid
language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select d.entity_id from public.domains d where d.id = p_domain and d.household_id = p_household),
    (select (coalesce(l.before, l.after) ->> 'entity_id')::uuid from public.activity_log l
     where l.household_id = p_household and l.tbl = 'domains'
       and l.row_key = jsonb_build_object('id', p_domain)
     order by l.id desc limit 1))
$$;

create or replace function public.muse_json_item_seen(p_household uuid, p_member uuid, p_item jsonb)
returns boolean
language sql stable security definer set search_path = '' as $$
  select (p_item ->> 'household_id')::uuid = p_household
    and case
          when p_item ->> 'domain_id' is null then
            p_item ->> 'entity_id' is null
            or public.muse_entity_seen_ever(p_household, p_member, (p_item ->> 'entity_id')::uuid)
          else
            coalesce(public.muse_entity_seen_ever(p_household, p_member,
                       public.muse_domain_entity_ever(p_household, (p_item ->> 'domain_id')::uuid)), false)
        end
$$;

-- ---------------------------------------------------------------------
-- Who may see a row that is not an item (for writes and for the history), as the
-- parent acting now (writes) or as the given parent (history).
-- ---------------------------------------------------------------------
create function public.muse_row_seen(p_household uuid, p_member uuid, p_tbl text, p_row jsonb)
returns boolean
language sql stable security definer set search_path = '' as $$
  select case
    when p_row is null then true
    when p_tbl in ('debt_details', 'debt_payments', 'item_data', 'tracker_entries', 'prerequisites',
                   'item_reminders', 'item_repeats', 'occurrences', 'google_choices',
                   'calendar_items', 'completions', 'attachments', 'reminder_snoozes') then
      exists (select 1 from public.muse_items(p_household, p_member) s
              where s.id = (p_row ->> 'item_id')::uuid)
    when p_tbl = 'entities' then
      (p_row ->> 'household_id')::uuid = p_household
      and ((p_row ->> 'kind') <> 'personal' or (p_row ->> 'member_id')::uuid = p_member)
    when p_tbl in ('domains', 'entity_lists') then
      public.muse_entity_seen_ever(p_household, p_member, (p_row ->> 'entity_id')::uuid)
    when p_tbl = 'entity_list_values' then
      coalesce((select public.muse_entity_seen_ever(p_household, p_member, l.entity_id)
                from public.entity_lists l where l.id = (p_row ->> 'list_id')::uuid),
               (select public.muse_entity_seen_ever(p_household, p_member,
                         (coalesce(l.before, l.after) ->> 'entity_id')::uuid)
                from public.activity_log l
                where l.household_id = p_household and l.tbl = 'entity_lists'
                  and l.row_key = jsonb_build_object('id', p_row -> 'list_id')
                order by l.id desc limit 1), false)
    when p_tbl in ('shopping_departments', 'shopping_item_departments', 'shopping_staples',
                   'shopping_staple_apart', 'shopping_staple_merges') then
      (p_row ->> 'household_id')::uuid = p_household
    else false
  end
$$;

-- ---------------------------------------------------------------------
-- Plain row changes, one checked path.
-- ---------------------------------------------------------------------
create function public.muse_rules()
returns table (action text, tbl text, op text, key text, parent text, cols text[])
language sql immutable set search_path = '' as $$
  values
    ('update_debt', 'debt_details', 'update', 'item_id', null,
     array['amount', 'counterparty', 'direction', 'important', 'monthly_amount', 'monthly_day',
           'plan_starts', 'repay_total']),
    ('add_debt_payment', 'debt_payments', 'insert', 'id', 'item_id',
     array['amount', 'paid_on', 'for_month', 'skipped', 'note']),
    ('delete_debt_payment', 'debt_payments', 'delete', 'id', null, array[]::text[]),
    ('add_item_data', 'item_data', 'insert', 'id', 'item_id', array['label', 'value']),
    ('update_item_data', 'item_data', 'update', 'id', null, array['label', 'value']),
    ('delete_item_data', 'item_data', 'delete', 'id', null, array[]::text[]),
    ('add_tracker_entry', 'tracker_entries', 'insert', 'id', 'item_id', array['on_date', 'value', 'note']),
    ('update_tracker_entry', 'tracker_entries', 'update', 'id', null, array['on_date', 'value', 'note']),
    ('delete_tracker_entry', 'tracker_entries', 'delete', 'id', null, array[]::text[]),
    ('add_condition', 'prerequisites', 'insert', 'id', 'item_id', array['description']),
    ('add_dependency', 'prerequisites', 'insert', 'id', 'item_id', array['depends_on_item_id']),
    ('set_condition_met', 'prerequisites', 'update', 'id', null, array['is_met']),
    ('delete_prerequisite', 'prerequisites', 'delete', 'id', null, array[]::text[]),
    ('add_department', 'shopping_departments', 'insert', 'id', null, array['name']),
    ('rename_department', 'shopping_departments', 'update', 'id', null, array['name']),
    ('delete_department', 'shopping_departments', 'delete', 'id', null, array[]::text[]),
    ('rename_staple', 'shopping_staples', 'update', 'id', null, array['title']),
    ('delete_staple', 'shopping_staples', 'delete', 'id', null, array[]::text[]),
    ('create_entity', 'entities', 'insert', 'id', null,
     array['kind', 'name', 'sort_order', 'notes', 'birth_date', 'born_after_sunset', 'wedding_date',
           'wedding_after_sunset', 'avatar_emoji', 'position']),
    ('update_entity', 'entities', 'update', 'id', null,
     array['name', 'sort_order', 'notes', 'birth_date', 'born_after_sunset', 'wedding_date',
           'wedding_after_sunset', 'avatar_emoji', 'position']),
    ('create_domain', 'domains', 'insert', 'id', 'entity_id', array['name', 'icon', 'role', 'sort_order']),
    ('update_domain', 'domains', 'update', 'id', null, array['name', 'icon', 'sort_order']),
    ('create_list', 'entity_lists', 'insert', 'id', 'entity_id', array['title', 'sort_order']),
    ('delete_list', 'entity_lists', 'delete', 'id', null, array[]::text[]),
    ('add_list_value', 'entity_list_values', 'insert', 'id', 'list_id', array['value']),
    ('delete_list_value', 'entity_list_values', 'delete', 'id', null, array[]::text[])
$$;

create function public.muse_rule_row(p_tbl text, p_key text, p_id text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_row jsonb;
begin
  execute format('select to_jsonb(t) from public.%I t where t.%I::text = %L', p_tbl, p_key, p_id)
  into v_row;
  return v_row;
end;
$$;

create function public.muse_rule(p_action text, p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r record;
  v_fields jsonb := coalesce(p_params -> 'fields', '{}'::jsonb);
  v_id text;
  v_old jsonb;
  v_new jsonb;
  v_cols text[];
  v_household uuid := public.current_household_id();
  v_member uuid := public.current_member_id();
  v_key text;
begin
  select * into r from public.muse_rules() x where x.action = p_action;
  perform public.muse_only(p_params, array['id', 'item_id', 'entity_id', 'list_id', 'fields']);
  if jsonb_typeof(v_fields) <> 'object' then
    raise exception 'fields must be an object' using errcode = '22023';
  end if;
  for v_key in select jsonb_object_keys(v_fields) loop
    if not v_key = any (r.cols) then
      raise exception 'field cannot be set: %', left(v_key, 40) using errcode = '22023';
    end if;
  end loop;

  if r.op = 'insert' then
    v_new := v_fields;
    if r.parent is not null then
      v_new := v_new || jsonb_build_object(r.parent, public.muse_uuid(p_params, r.parent));
      if v_new ->> r.parent is null then
        raise exception '% is required', r.parent using errcode = '22023';
      end if;
    end if;
    if r.tbl = 'entities' then
      v_new := v_new || jsonb_build_object('household_id', v_household);
    end if;
    if r.tbl = 'prerequisites' and v_new ? 'depends_on_item_id'
       and not public.can_see_item((v_new ->> 'depends_on_item_id')::uuid) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'depends_on_item_id'));
    end if;
    -- The place it goes must be one the parent sees (an item, an entity, a list).
    if not public.muse_row_seen(v_household, v_member, r.tbl,
                                v_new || jsonb_build_object('household_id', v_household)) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    select array_agg(k) into v_cols from jsonb_object_keys(v_new) k;
    begin
      execute format('insert into public.%I (%s) select %s from jsonb_populate_record(null::public.%I, %L) returning to_jsonb(%I.*)',
                     r.tbl,
                     (select string_agg(quote_ident(c), ', ') from unnest(v_cols) c),
                     (select string_agg(quote_ident(c), ', ') from unnest(v_cols) c),
                     r.tbl, v_new, r.tbl)
      into v_new;
    exception when invalid_text_representation or datetime_field_overflow or invalid_datetime_format
              or numeric_value_out_of_range then
      raise exception 'a field has the wrong type' using errcode = '22023';
    end;
  else
    v_id := coalesce(p_params ->> r.key, p_params ->> 'id');
    if v_id is null or v_id !~* '^[0-9a-f-]{36}$' then
      raise exception '% is required', case when r.key = 'id' then 'id' else r.key end
        using errcode = '22023';
    end if;
    v_old := public.muse_rule_row(r.tbl, r.key, v_id);
    if v_old is null or not public.muse_row_seen(v_household, v_member, r.tbl, v_old) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    if r.op = 'delete' then
      execute format('delete from public.%I t where t.%I::text = %L', r.tbl, r.key, v_id);
      return jsonb_build_object('deleted', v_id, 'table', r.tbl);
    end if;
    if r.tbl = 'shopping_staples' and v_fields ? 'title' then
      v_fields := v_fields || jsonb_build_object('title_key', public.staple_key(v_fields ->> 'title'));
    end if;
    begin
      execute format('update public.%I t set %s from jsonb_populate_record(null::public.%I, %L) x where t.%I::text = %L',
                     r.tbl,
                     (select string_agg(format('%I = x.%I', k, k), ', ') from jsonb_object_keys(v_fields) k),
                     r.tbl, v_old || v_fields, r.key, v_id);
    exception when invalid_text_representation or datetime_field_overflow or invalid_datetime_format
              or numeric_value_out_of_range then
      raise exception 'a field has the wrong type' using errcode = '22023';
    end;
    v_new := public.muse_rule_row(r.tbl, r.key, v_id);
  end if;

  if not public.muse_row_seen(v_household, v_member, r.tbl, v_new) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return jsonb_build_object('row', v_new - 'id_number' - 'avatar_path', 'table', r.tbl);
end;
$$;

-- ---------------------------------------------------------------------
-- Debts.
-- ---------------------------------------------------------------------
-- As the app: an item of kind debt named after the other side, and its details.
create function public.muse_create_debt(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_domain uuid := public.muse_uuid(p_params, 'domain_id');
  v_entity uuid := public.muse_uuid(p_params, 'entity_id');
  v_name text := btrim(coalesce(public.muse_text(p_params, 'counterparty', 200), ''));
  v_direction text := public.muse_choice(p_params, 'direction',
    array(select unnest(enum_range(null::public.debt_direction))::text));
  v_id uuid;
begin
  perform public.muse_only(p_params, array['domain_id', 'entity_id', 'counterparty', 'amount',
                                           'direction', 'force']);
  if v_name = '' or v_direction is null or jsonb_typeof(p_params -> 'amount') <> 'number' then
    raise exception 'counterparty, amount and direction are required' using errcode = '22023';
  end if;
  if v_domain is not null and not public.can_see_domain(v_domain) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'domain_id'));
  end if;
  if v_entity is not null and not public.can_see_entity(v_entity) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'entity_id'));
  end if;
  if not coalesce((p_params ->> 'force')::boolean, false) and exists (
       select 1 from public.items i
       where i.household_id = public.current_household_id() and i.kind = 'debt'
         and i.status = 'open' and public.staple_key(i.title) = public.staple_key(v_name)
         and public.can_see_item(i.id)) then
    perform public.muse_fail(409, jsonb_build_object('error', 'duplicate_item',
      'existing', (select public.muse_summary(i, p_today) from public.items i
                   where i.household_id = public.current_household_id() and i.kind = 'debt'
                     and i.status = 'open' and public.staple_key(i.title) = public.staple_key(v_name)
                     and public.can_see_item(i.id) limit 1)));
  end if;
  insert into public.items (title, kind, domain_id, entity_id)
  values (v_name, 'debt', v_domain, v_entity) returning id into v_id;
  insert into public.debt_details (item_id, amount, counterparty, direction)
  values (v_id, (p_params ->> 'amount')::numeric, v_name, v_direction::public.debt_direction);
  if not public.can_see_item(v_id) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  return public.muse_answer_debt(v_id, p_today);
end;
$$;

create function public.muse_answer_debt(p_item uuid, p_today date) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'item', public.muse_written(p_item, p_today),
    'debt', (select to_jsonb(d) - 'item_id' from public.debt_details d where d.item_id = p_item),
    'payments', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'amount', p.amount,
                                   'paid_on', p.paid_on, 'for_month', p.for_month,
                                   'skipped', p.skipped, 'note', p.note)
                                 order by p.paid_on desc nulls last, p.created_at desc)
                          from public.debt_payments p where p.item_id = p_item), '[]'::jsonb))
$$;

create function public.muse_debt_month(p_params jsonb, p_today date, p_skip boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['item_id']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  if v_item.kind <> 'debt' then
    raise exception 'the item is not a debt' using errcode = '22023';
  end if;
  if p_skip then
    perform public.skip_debt_month(v_item.id);
  else
    perform public.pay_debt_month(v_item.id);
  end if;
  return public.muse_answer_debt(v_item.id, p_today);
end;
$$;

-- Closes or reopens a debt as a whole (the app's "סגירה" / "פתיחה מחדש").
create function public.muse_close_debt(p_params jsonb, p_today date, p_close boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_item public.items;
begin
  perform public.muse_only(p_params, array['item_id']);
  v_item := public.muse_find(public.muse_uuid(p_params, 'item_id'));
  if v_item.kind <> 'debt' then
    raise exception 'the item is not a debt' using errcode = '22023';
  end if;
  update public.items set status = case when p_close then 'done' else 'open' end::public.item_status
  where id = v_item.id;
  return public.muse_answer_debt(v_item.id, p_today);
end;
$$;

-- ---------------------------------------------------------------------
-- Shopping.
-- ---------------------------------------------------------------------
-- As the app: one missing item per line, in a shopping domain, with its category.
create function public.muse_add_shopping(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_domain uuid := public.muse_uuid(p_params, 'domain_id');
  v_category text := public.muse_choice(p_params, 'category',
    array(select unnest(enum_range(null::public.shopping_category))::text));
  v_one jsonb;
  v_id uuid;
  v_ids uuid[] := '{}';
begin
  perform public.muse_only(p_params, array['domain_id', 'category', 'items']);
  if v_domain is null or v_category is null then
    raise exception 'domain_id and category are required' using errcode = '22023';
  end if;
  if not public.can_see_domain(v_domain) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'domain_id'));
  end if;
  if jsonb_typeof(p_params -> 'items') <> 'array'
     or jsonb_array_length(p_params -> 'items') not between 1 and 50 then
    raise exception 'items must be a list of 1 to 50' using errcode = '22023';
  end if;
  for v_one in select * from jsonb_array_elements(p_params -> 'items') loop
    if coalesce(btrim(v_one ->> 'title'), '') = '' then
      raise exception 'every item needs a title' using errcode = '22023';
    end if;
    insert into public.items (title, kind, domain_id, shopping_category, quantity, details)
    values (btrim(v_one ->> 'title'), 'missing_item', v_domain,
            v_category::public.shopping_category, nullif(btrim(v_one ->> 'quantity'), ''),
            left(nullif(btrim(v_one ->> 'details'), ''), 60))
    returning id into v_id;
    v_ids := v_ids || v_id;
  end loop;
  return jsonb_build_object('items', (select jsonb_agg(public.muse_written(x, p_today))
                                      from unnest(v_ids) x));
end;
$$;

-- The department chosen for a name (null: let the app guess again).
create function public.muse_choose_department(p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_title text := public.muse_text(p_params, 'title', 200);
  v_department uuid := public.muse_uuid(p_params, 'department_id');
begin
  perform public.muse_only(p_params, array['title', 'department_id']);
  if coalesce(btrim(v_title), '') = '' then
    raise exception 'title is required' using errcode = '22023';
  end if;
  if v_department is null then
    delete from public.shopping_item_departments
    where household_id = public.current_household_id() and title_key = public.staple_key(v_title);
  else
    if not exists (select 1 from public.shopping_departments d
                   where d.id = v_department and d.household_id = public.current_household_id()) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found', 'field', 'department_id'));
    end if;
    insert into public.shopping_item_departments (title_key, department_id)
    values (public.staple_key(v_title), v_department)
    on conflict (household_id, title_key) do update set department_id = excluded.department_id;
  end if;
  return jsonb_build_object('title_key', public.staple_key(v_title), 'department_id', v_department);
end;
$$;

create function public.muse_order_departments(p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_ids uuid[];
begin
  perform public.muse_only(p_params, array['ids']);
  begin
    v_ids := array(select (x #>> '{}')::uuid from jsonb_array_elements(p_params -> 'ids') x);
  exception when others then
    raise exception 'ids must be a list of department ids' using errcode = '22023';
  end;
  if exists (select 1 from unnest(v_ids) x where not exists (
               select 1 from public.shopping_departments d
               where d.id = x and d.household_id = public.current_household_id())) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  perform public.order_shopping_departments(v_ids);
  return public.muse_list_departments(public.current_household_id(), public.current_member_id(), '{}'::jsonb);
end;
$$;

create function public.muse_staples(p_action text, p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_household uuid := public.current_household_id();
begin
  if p_action = 'merge_staples' then
    perform public.muse_only(p_params, array['keep_id', 'drop_id']);
    if (select count(*) from public.shopping_staples s
        where s.household_id = v_household
          and s.id in (public.muse_uuid(p_params, 'keep_id'), public.muse_uuid(p_params, 'drop_id'))) <> 2 then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    perform public.merge_staples(public.muse_uuid(p_params, 'keep_id'),
                                 public.muse_uuid(p_params, 'drop_id'), 'manual');
  elsif p_action = 'unmerge_staple' then
    perform public.muse_only(p_params, array['merge_id']);
    if not exists (select 1 from public.shopping_staple_merges m
                   where m.id = public.muse_uuid(p_params, 'merge_id') and m.household_id = v_household) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    perform public.unmerge_staple(public.muse_uuid(p_params, 'merge_id'));
  elsif p_action = 'mark_staples_apart' then
    perform public.muse_only(p_params, array['pair_key']);
    if coalesce(public.muse_text(p_params, 'pair_key', 400), '') = '' then
      raise exception 'pair_key is required' using errcode = '22023';
    end if;
    insert into public.shopping_staple_apart (pair_key) values (p_params ->> 'pair_key')
    on conflict do nothing;
  end if;
  return public.muse_list_staples(v_household, public.current_member_id(), '{}'::jsonb);
end;
$$;

create function public.muse_shopping_run(p_params jsonb, p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_category text := public.muse_choice(p_params, 'category',
    array(select unnest(enum_range(null::public.shopping_category))::text));
  v_id uuid;
begin
  perform public.muse_only(p_params, array['category', 'private']);
  if v_category is null then
    raise exception 'category is required' using errcode = '22023';
  end if;
  v_id := public.create_shopping_run(v_category::public.shopping_category,
                                     coalesce((p_params ->> 'private')::boolean, false));
  return jsonb_build_object('run', public.muse_written(v_id, p_today));
end;
$$;

-- ---------------------------------------------------------------------
-- Entities, domains, item data order.
-- ---------------------------------------------------------------------
-- What deleting would do: the domains and lists deleted, the items moved to "להשלמה".
create function public.muse_delete_place(p_params jsonb, p_kind text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid;
  v_preview jsonb;
begin
  perform public.muse_only(p_params, array['id', 'confirm']);
  v_id := public.muse_uuid(p_params, 'id');
  if p_kind = 'entity' then
    if v_id is null or not public.can_see_entity(v_id) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    v_preview := jsonb_build_object(
      'entity', (select e.name from public.entities e where e.id = v_id),
      'domains_deleted', (select count(*) from public.domains d where d.entity_id = v_id),
      'lists_deleted', (select count(*) from public.entity_lists l where l.entity_id = v_id),
      'items_to_complete', (select count(*) from public.items i join public.domains d on d.id = i.domain_id
                            where d.entity_id = v_id and i.parent_id is null),
      'items_without_domain_unlinked', (select count(*) from public.items i
                                        where i.entity_id = v_id and i.domain_id is null));
  else
    if v_id is null or not public.can_see_domain(v_id) then
      perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
    end if;
    v_preview := jsonb_build_object(
      'domain', (select d.name from public.domains d where d.id = v_id),
      'items_to_complete', (select count(*) from public.items i
                            where i.domain_id = v_id and i.parent_id is null));
  end if;
  if not coalesce((p_params ->> 'confirm')::boolean, false) then
    perform public.muse_fail(400, jsonb_build_object('error', 'confirm_required',
      'message', 'send confirm: true to delete; this is what it would do',
      'would', v_preview));
  end if;
  if p_kind = 'entity' then
    perform public.delete_entity(v_id);
  else
    perform public.delete_domain(v_id);
  end if;
  return jsonb_build_object('deleted', v_id, 'did', v_preview);
end;
$$;

create function public.muse_move_data(p_params jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_row jsonb;
begin
  perform public.muse_only(p_params, array['id', 'step']);
  v_row := public.muse_rule_row('item_data', 'id', p_params ->> 'id');
  if v_row is null or not public.can_see_item((v_row ->> 'item_id')::uuid) then
    perform public.muse_fail(404, jsonb_build_object('error', 'not_found'));
  end if;
  if (p_params ->> 'step') not in ('-1', '1') then
    raise exception 'step must be -1 or 1' using errcode = '22023';
  end if;
  perform public.move_item_data((v_row ->> 'id')::uuid, (p_params ->> 'step')::integer);
  return jsonb_build_object('data', (select jsonb_agg(jsonb_build_object('id', d.id, 'label', d.label,
                                       'value', d.value, 'position', d.position) order by d.position)
                                     from public.item_data d where d.item_id = (v_row ->> 'item_id')::uuid));
end;
$$;

-- ---------------------------------------------------------------------
-- New reads.
-- ---------------------------------------------------------------------
create function public.muse_list_departments(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.muse_only(p_params, array[]::text[]);
  return jsonb_build_object('departments', coalesce((
    select jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'position', d.position)
                     order by d.position nulls last, d.name, d.id)
    from public.shopping_departments d where d.household_id = p_household), '[]'::jsonb));
end;
$$;

create function public.muse_list_staples(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.muse_only(p_params, array[]::text[]);
  return jsonb_build_object(
    'staples', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'title', s.title,
                                            'times', s.times, 'last_added_at', s.last_added_at)
                                          order by s.times desc nulls last, s.title)
                         from public.shopping_staples s where s.household_id = p_household), '[]'::jsonb),
    'merges', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'kept_id', m.kept_id,
                                           'kept_title', m.kept_title, 'merged_title', m.merged_title,
                                           'merged_at', m.merged_at) order by m.merged_at desc)
                        from public.shopping_staple_merges m where m.household_id = p_household), '[]'::jsonb));
end;
$$;

-- One entity's profile as the app shows it (no ID number, no picture path), with its lists.
create function public.muse_get_entity(p_household uuid, p_member uuid, p_params jsonb)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_id uuid;
begin
  perform public.muse_only(p_params, array['id']);
  v_id := public.muse_uuid(p_params, 'id');
  if v_id is null or not public.muse_entity_seen(p_household, p_member, v_id) then
    return null;
  end if;
  return (select jsonb_build_object(
      'id', e.id, 'name', e.name, 'kind', e.kind, 'mine', e.member_id is not distinct from p_member,
      'notes', e.notes, 'birth_date', e.birth_date, 'born_after_sunset', e.born_after_sunset,
      'wedding_date', e.wedding_date, 'wedding_after_sunset', e.wedding_after_sunset,
      'avatar_emoji', e.avatar_emoji, 'has_photo', e.avatar_path is not null,
      'position', e.position, 'sort_order', e.sort_order,
      'domains', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'name', d.name, 'icon', d.icon,
                                              'role', d.role, 'sort_order', d.sort_order)
                                            order by d.sort_order, d.name)
                           from public.domains d where d.entity_id = e.id), '[]'::jsonb),
      'lists', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'title', l.title,
                            'values', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'value', v.value)
                                                                 order by v.created_at)
                                                from public.entity_list_values v where v.list_id = l.id), '[]'::jsonb))
                          order by l.sort_order, l.created_at)
                         from public.entity_lists l where l.entity_id = e.id), '[]'::jsonb))
    from public.entities e where e.id = v_id);
end;
$$;

-- ---------------------------------------------------------------------
-- The door: new writes and reads.
-- ---------------------------------------------------------------------
alter function public.muse_write_one(public.muse_tokens, text, jsonb, date) rename to muse_write_one_stage2;

create function public.muse_write_one(p_token public.muse_tokens, p_action text, p_params jsonb,
                                      p_today date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_body jsonb;
  v_msg text;
  v_status integer;
begin
  if not (p_action = any (array(select r.action from public.muse_rules() r))
          or p_action = any (array['create_debt', 'pay_debt_month', 'skip_debt_month', 'close_debt',
                                   'reopen_debt', 'add_shopping_items', 'choose_department',
                                   'order_departments', 'merge_staples', 'unmerge_staple',
                                   'mark_staples_apart', 'create_shopping_run', 'delete_entity',
                                   'delete_domain', 'move_item_data'])) then
    return public.muse_write_one_stage2(p_token, p_action, p_params, p_today);
  end if;
  perform set_config('mishkan.action', p_action, true);
  begin
    v_body := case
      when p_action = any (array(select r.action from public.muse_rules() r)) then
        public.muse_rule(p_action, p_params)
      when p_action = 'create_debt' then public.muse_create_debt(p_params, p_today)
      when p_action = 'pay_debt_month' then public.muse_debt_month(p_params, p_today, false)
      when p_action = 'skip_debt_month' then public.muse_debt_month(p_params, p_today, true)
      when p_action = 'close_debt' then public.muse_close_debt(p_params, p_today, true)
      when p_action = 'reopen_debt' then public.muse_close_debt(p_params, p_today, false)
      when p_action = 'add_shopping_items' then public.muse_add_shopping(p_params, p_today)
      when p_action = 'choose_department' then public.muse_choose_department(p_params)
      when p_action = 'order_departments' then public.muse_order_departments(p_params)
      when p_action in ('merge_staples', 'unmerge_staple', 'mark_staples_apart') then
        public.muse_staples(p_action, p_params)
      when p_action = 'create_shopping_run' then public.muse_shopping_run(p_params, p_today)
      when p_action = 'delete_entity' then public.muse_delete_place(p_params, 'entity')
      when p_action = 'delete_domain' then public.muse_delete_place(p_params, 'domain')
      when p_action = 'move_item_data' then public.muse_move_data(p_params)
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
         or invalid_text_representation or datetime_field_overflow or invalid_datetime_format
         or numeric_value_out_of_range or restrict_violation then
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
               'create_appointment_series',
               'update_debt', 'add_debt_payment', 'delete_debt_payment', 'add_item_data',
               'update_item_data', 'delete_item_data', 'add_tracker_entry', 'update_tracker_entry',
               'delete_tracker_entry', 'add_condition', 'add_dependency', 'set_condition_met',
               'delete_prerequisite', 'add_department', 'rename_department', 'delete_department',
               'rename_staple', 'delete_staple', 'create_entity', 'update_entity', 'create_domain',
               'update_domain', 'create_list', 'delete_list', 'add_list_value', 'delete_list_value',
               'create_debt', 'pay_debt_month', 'skip_debt_month', 'close_debt', 'reopen_debt',
               'add_shopping_items', 'choose_department', 'order_departments', 'merge_staples',
               'unmerge_staple', 'mark_staples_apart', 'create_shopping_run', 'delete_entity',
               'delete_domain', 'move_item_data', 'batch']
$$;

-- get_item also shows the item's data, tracker entries, prerequisites and debt payments.
create or replace function public.muse_item_extra(p_item uuid) returns jsonb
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
                                where ci.item_id = p_item and ci.member_id = public.current_member_id()),
    'data', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'label', d.label, 'value', d.value,
                                         'position', d.position) order by d.position, d.created_at)
                      from public.item_data d where d.item_id = p_item), '[]'::jsonb),
    'tracker_entries', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'on_date', t.on_date,
                                                    'value', t.value, 'note', t.note)
                                                  order by t.on_date desc, t.created_at desc)
                                 from (select * from public.tracker_entries t where t.item_id = p_item
                                       order by t.on_date desc, t.created_at desc limit 60) t), '[]'::jsonb),
    'prerequisites', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'description', p.description,
                                                  'depends_on_item_id', p.depends_on_item_id, 'is_met', p.is_met)
                                                order by p.created_at)
                               from public.prerequisites p where p.item_id = p_item), '[]'::jsonb),
    'payments', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'amount', p.amount,
                                             'paid_on', p.paid_on, 'for_month', p.for_month,
                                             'skipped', p.skipped, 'note', p.note)
                                           order by p.paid_on desc nulls last, p.created_at desc)
                          from public.debt_payments p where p.item_id = p_item), '[]'::jsonb))
$$;

-- The history also shows entities, domains, lists and shopping settings the parent may see.
create or replace function public.muse_list_history(p_household uuid, p_member uuid, p_params jsonb)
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
        or (l.tbl <> 'items' and l.item_id is null
            and public.muse_row_seen(p_household, p_member, l.tbl, l.before)
            and public.muse_row_seen(p_household, p_member, l.tbl, l.after))
        or (l.tbl <> 'items' and l.item_id is not null and (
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
                            'list_deleted_items', 'list_departments', 'list_staples', 'get_entity'];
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
      when 'list_departments' then
        public.muse_list_departments(v_token.household_id, v_token.member_id, v_params)
      when 'list_staples' then
        public.muse_list_staples(v_token.household_id, v_token.member_id, v_params)
      when 'get_entity' then
        public.muse_get_entity(v_token.household_id, v_token.member_id, v_params)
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

-- Undo puts rows back in the order they hang on each other: entities, then domains and
-- lists, then items (parents before steps), then what hangs on items; and removes in reverse.
create or replace function public.muse_undo(p_household uuid, p_member uuid, p_txid bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_reason text := public.muse_undo_refusal(p_household, p_member, p_txid);
  r record;
  r2 record;
  v_same text;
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
         case when f.tbl = 'entities' then 0
              when f.tbl in ('domains', 'entity_lists', 'shopping_departments') then 1
              when f.tbl = 'entity_list_values' then 2
              when f.tbl = 'items' and coalesce(f.before, l.after) ->> 'parent_id' is null then 3
              when f.tbl = 'items' then 4 else 5 end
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
        -- An entity put back seeds its default domains and lists again; those of this action
        -- come back from the history instead.
        if r.tbl = 'entities' then
          for r2 in select distinct l.tbl, l.row_key from public.activity_log l
                    where l.txid = txid_current() and l.op = 'I'
                      and l.tbl in ('domains', 'entity_lists', 'entity_list_values')
                      and l.after ->> 'entity_id' = r.row_key ->> 'id'
                      and not exists (select 1 from pg_temp.muse_undo_rows u
                                      where u.tbl = l.tbl and u.row_key = l.row_key) loop
            v_now := public.activity_current(r2.tbl, r2.row_key);
            if v_now is not null then
              -- The same default as one of this action's rows (a domain of the same role, a list of
              -- the same title) takes that row's id, so it is put back in place; others go.
              select u.row_key ->> 'id' into v_same from pg_temp.muse_undo_rows u
              where u.tbl = r2.tbl and u.target is not null
                and u.target ->> 'entity_id' = r.row_key ->> 'id'
                and public.activity_current(u.tbl, u.row_key) is null
                and ((r2.tbl = 'domains' and u.target ->> 'role' = v_now ->> 'role'
                      and coalesce(v_now ->> 'role', 'regular') <> 'regular')
                     or (r2.tbl = 'entity_lists' and u.target ->> 'title' = v_now ->> 'title'))
              limit 1;
              if v_same is not null then
                execute format('update public.%I set id = %L where id = %L',
                               r2.tbl, v_same, r2.row_key ->> 'id');
              else
                perform public.activity_put(r2.tbl, r2.row_key, null);
              end if;
              v_same := null;
            end if;
          end loop;
        end if;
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

-- Closed to everyone; muse_call opens the way.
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
revoke all on function public.muse_call(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.muse_call(text, text, jsonb) to anon;
