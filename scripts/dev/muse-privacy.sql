-- Privacy and token checks for the Muse connector (0059). Not for production.
-- Run on a fresh local database built from every migration (see CURRENT_CONTEXT.md, local SQL
-- checks), after giving it Supabase's default grants and running 0059:
--   alter default privileges in schema public grant all on tables to anon, authenticated;
--   alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
-- Every line should read t / ok, and no line FAIL. A test token below is made in the test
-- database only and is never printed.
\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
-- Users: A and B share household 1; C is alone in household 2.
insert into auth.users values ('00000000-0000-0000-0000-00000000000a'),
  ('00000000-0000-0000-0000-00000000000b'), ('00000000-0000-0000-0000-00000000000c');
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false);
select public.create_household('בית בדיקה', 'אבא') is not null;
reset role;
select invite_code as code from public.households limit 1 \gset
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000b',false);
set role authenticated;
select public.join_household(:'code', 'אמא') is not null;
reset role;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000c',false);
set role authenticated;
select public.create_household('בית אחר', 'שכן') is not null;
reset role;

create temp table ids as
select
  (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') a,
  (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000b') b,
  (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000c') c,
  (select household_id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') h1,
  (select household_id from public.members where user_id = '00000000-0000-0000-0000-00000000000c') h2;
\echo entities
select e.kind, count(*) from public.entities e group by 1 order by 1;

-- Personal entities and their domains.
create temp table pe as
select (select e.id from public.entities e, ids where e.kind='personal' and e.member_id = ids.a) pa,
       (select e.id from public.entities e, ids where e.kind='personal' and e.member_id = ids.b) pb,
       (select e.id from public.entities e, ids where e.kind='home' and e.household_id = ids.h1) home1,
       (select e.id from public.entities e, ids where e.household_id = ids.h2 limit 1) any2;
select 'pe', pa is not null, pb is not null, home1 is not null, any2 is not null from pe;
create temp table dm as
select (select d.id from public.domains d, pe where d.entity_id = pe.pa and d.role='regular' limit 1) da,
       (select d.id from public.domains d, pe where d.entity_id = pe.pb and d.role='regular' limit 1) db,
       (select d.id from public.domains d, pe where d.entity_id = pe.home1 and d.role='regular' limit 1) dh,
       (select d.id from public.domains d, pe where d.entity_id = pe.home1 and d.role='shopping' limit 1) sh,
       (select d.id from public.domains d, pe where d.entity_id = pe.pb and d.role='shopping' limit 1) sb,
       (select d.id from public.domains d, pe where d.entity_id = pe.any2 limit 1) d2;
select 'dm', da is not null, db is not null, dh is not null, sh is not null, sb is not null, d2 is not null from dm;

-- Items, inserted as the server.
create temp table today as select (now() at time zone 'Asia/Jerusalem')::date d;
create function pg_temp.mk(p_title text, p_kind text, p_domain uuid, p_mode text, p_off integer,
                           p_entity uuid default null, p_parent uuid default null,
                           p_hidden boolean default false, p_household uuid default null,
                           p_category text default null)
returns uuid language sql as $$
  insert into public.items (household_id, title, kind, domain_id, time_mode, due_date, entity_id,
                            parent_id, hidden, created_by, shopping_category)
  select coalesce(p_household, ids.h1), p_title, p_kind::public.item_kind, p_domain,
         p_mode::public.item_time_mode, (select d from today) + p_off, p_entity, p_parent, p_hidden,
         case when p_household is null then ids.a else ids.c end,
         p_category::public.shopping_category
  from ids
  returning id
$$;
select count(*) from (
  select pg_temp.mk('Shared today', 'task', dh, 'scheduled', 0) from dm union all
  select pg_temp.mk('Shared late', 'task', dh, 'scheduled', -3) from dm union all
  select pg_temp.mk('Shared in 3 days', 'task', dh, 'scheduled', 3) from dm union all
  select pg_temp.mk('Shared in 9 days', 'task', dh, 'scheduled', 9) from dm union all
  select pg_temp.mk('Shared urgent', 'task', dh, 'urgent', null) from dm union all
  select pg_temp.mk('Shared 100% done_x', 'note', dh, null, null) from dm union all
  select pg_temp.mk('A private today', 'task', da, 'scheduled', 0) from dm union all
  select pg_temp.mk('SECRET_B today', 'task', db, 'scheduled', 0) from dm union all
  select pg_temp.mk('SECRET_B late', 'task', db, 'scheduled', -2) from dm union all
  select pg_temp.mk('SECRET_B week', 'task', db, 'scheduled', 2) from dm union all
  select pg_temp.mk('SECRET_B milk', 'missing_item', sb, null, null, p_category => 'food') from dm union all
  select pg_temp.mk('Shared milk', 'missing_item', sh, null, null, p_category => 'food') from dm union all
  select pg_temp.mk('Shared bread', 'missing_item', sh, null, null, p_category => 'food') from dm union all
  select pg_temp.mk('Loose for both', 'task', null, null, null) union all
  select pg_temp.mk('SECRET_B loose', 'task', null, null, null, p_entity => pb) from pe union all
  select pg_temp.mk('A loose', 'task', null, null, null, p_entity => pa) from pe union all
  select pg_temp.mk('OTHER_HOUSE task', 'task', d2, 'scheduled', 0, p_household => h2) from dm, ids
) x;
-- A shared goal with two steps, one hidden.
select pg_temp.mk('Shared goal', 'goal', dh, 'anytime', null) from dm;
select pg_temp.mk('Shared step', 'task', null, 'anytime', null,
                  p_parent => (select id from public.items where title = 'Shared goal'));
select pg_temp.mk('Hidden step', 'task', null, 'anytime', null,
                  p_parent => (select id from public.items where title = 'Shared goal'), p_hidden => true);
update public.items set notes = 'SECRET_B note' where title = 'SECRET_B today';
insert into public.item_reminders (item_id, rule, at)
select id, 'at', now() + interval '1 day' from public.items where title = 'Shared today';
-- A department chosen for milk.
insert into public.shopping_item_departments (household_id, title_key, department_id)
select ids.h1, 'shared milk', (select id from public.shopping_departments sd where sd.household_id = ids.h1 order by position limit 1) from ids;
\echo items
select title, is_complete, hidden from public.items order by title;

-- Tokens, made the app's way.
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false);
create temp table tok (who text, id uuid, token text);
grant all on tok to authenticated, anon;
insert into tok select 'A', t.id, t.token from public.create_muse_token('Muse', 30) t;
insert into tok select 'A2', t.id, t.token from public.create_muse_token('Second', 30) t;
\echo token shape
select token ~ '^mishkan_[0-9a-f]{64}$', length(token) from tok;
\echo list returns no hash
select string_agg(p.parameter_name, ',' order by p.ordinal_position) from information_schema.routines r
  join information_schema.parameters p using (specific_schema, specific_name)
  where r.routine_name = 'my_muse_tokens' and p.parameter_mode = 'OUT';
select count(*) from public.my_muse_tokens();
\echo A cannot read the table
do $$ begin perform * from public.muse_tokens; raise notice 'READ TABLE: FAIL'; exception when insufficient_privilege then raise notice 'read table refused: ok'; end $$;
do $$ begin insert into public.muse_tokens (household_id, member_id, name, token_hash, expires_at) values (gen_random_uuid(), gen_random_uuid(), 'x', repeat('a',64), now()); raise notice 'INSERT: FAIL'; exception when insufficient_privilege then raise notice 'insert refused: ok'; end $$;
do $$ begin perform public.muse_call('x','overview','{}'); raise notice 'AUTH CALL: FAIL'; exception when insufficient_privilege then raise notice 'authenticated cannot call muse_call: ok'; end $$;
do $$ begin perform public.muse_items(gen_random_uuid(), gen_random_uuid()); raise notice 'HELPER: FAIL'; exception when insufficient_privilege then raise notice 'helper closed: ok'; end $$;
\echo bad inputs to create
do $$ begin perform public.create_muse_token('', 30); raise notice 'FAIL'; exception when invalid_parameter_value then raise notice 'empty name refused: ok'; end $$;
do $$ begin perform public.create_muse_token('x', 0); raise notice 'FAIL'; exception when invalid_parameter_value then raise notice 'zero days refused: ok'; end $$;
do $$ begin perform public.create_muse_token('x', 366); raise notice 'FAIL'; exception when invalid_parameter_value then raise notice '366 days refused: ok'; end $$;
\echo B
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000b',false);
insert into tok select 'B', t.id, t.token from public.create_muse_token('Muse B', 30) t;
select 'B sees own only', count(*) from public.my_muse_tokens();
do $$ begin perform public.revoke_muse_token((select id from tok where who='A')); raise notice 'B REVOKED A: FAIL'; exception when invalid_parameter_value then raise notice 'B cannot revoke A token: ok'; end $$;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000c',false);
insert into tok select 'C', t.id, t.token from public.create_muse_token('Muse C', 30) t;
reset role;

-- The calls, as the edge function makes them.
create temp table it as select title, id from public.items;
select md5(string_agg(t::text, '' order by t.id)) as items_before from public.items t \gset
grant select on ids, pe, dm, today, it to anon;
set role anon;
create function pg_temp.call(p_who text, p_action text, p_params jsonb default '{}')
returns jsonb language sql as $$
  select public.muse_call((select token from tok where who = p_who), p_action, p_params)
$$;
do $$ begin perform public.muse_items(gen_random_uuid(), gen_random_uuid()); raise notice 'ANON HELPER: FAIL'; exception when insufficient_privilege then raise notice 'anon helper closed: ok'; end $$;
do $$ begin perform * from public.muse_tokens; raise notice 'ANON TABLE: FAIL'; exception when insufficient_privilege then raise notice 'anon table closed: ok'; end $$;
do $$ begin perform public.create_muse_token('x', 3); raise notice 'ANON CREATE: FAIL'; exception when insufficient_privilege then raise notice 'anon create closed: ok'; end $$;
\echo ---- overview A
select jsonb_pretty(pg_temp.call('A', 'overview'));
\echo ---- secrets of B in anything A gets
select 'A overview has B', pg_temp.call('A','overview')::text like '%SECRET_B%';
select 'A list has B', pg_temp.call('A','list_items', '{"status":"any","limit":100}')::text like '%SECRET_B%';
select 'A search has B', pg_temp.call('A','search_items', '{"text":"SECRET"}')::text like '%SECRET_B%';
select 'A shopping has B', pg_temp.call('A','shopping_list')::text like '%SECRET_B%';
select 'A entities has B personal', pg_temp.call('A','list_entities')::text like '%' || (select pb from pe) || '%';
select 'A other house', pg_temp.call('A','list_items', '{"status":"any","limit":100}')::text like '%OTHER_HOUSE%';
select 'A hidden step', pg_temp.call('A','list_items', '{"status":"any","limit":100}')::text like '%Hidden step%';
select 'A get B item', pg_temp.call('A','get_item', jsonb_build_object('id', (select id from it where title='SECRET_B today')));
select 'A get other house', pg_temp.call('A','get_item', jsonb_build_object('id', (select id from it where title='OTHER_HOUSE task')));
\echo ---- B sees its own, not A private
select 'B overview has B', pg_temp.call('B','overview')::text like '%SECRET_B%';
select 'B list has A private', pg_temp.call('B','list_items', '{"status":"any","limit":100}')::text like '%A private%' or pg_temp.call('B','list_items', '{"status":"any","limit":100}')::text like '%A loose%';
select 'B overview counts', (pg_temp.call('B','overview') #> '{body,data,today}') - 'items'::text, pg_temp.call('B','overview') #> '{body,data,overdue,count}', pg_temp.call('B','overview') #> '{body,data,next_7_days,count}';
select 'B search note', jsonb_array_length(pg_temp.call('B','search_items','{"text":"secret_b note"}') #> '{body,data,items}');
\echo ---- C
select 'C list', pg_temp.call('C','list_items', '{"status":"any"}') #> '{body,data,items}';
\echo ---- incomplete
select 'A list titles', (select string_agg(x->>'title', ' | ') from jsonb_array_elements(pg_temp.call('A','list_items','{"status":"any","limit":100}') #> '{body,data,items}') x);
select 'B list titles', (select string_agg(x->>'title', ' | ') from jsonb_array_elements(pg_temp.call('B','list_items','{"status":"any","limit":100}') #> '{body,data,items}') x);
\echo ---- get_item full
select jsonb_pretty(pg_temp.call('A','get_item', jsonb_build_object('id', (select id from it where title='Shared goal'))) -> 'body');
select jsonb_pretty(pg_temp.call('A','get_item', jsonb_build_object('id', (select id from it where title='Shared today'))) #> '{body,data,reminders}');
\echo ---- shopping
select jsonb_pretty(pg_temp.call('A','shopping_list') #> '{body,data}');
\echo ---- entities
select jsonb_array_length(pg_temp.call('A','list_entities') #> '{body,data,entities}'), jsonb_array_length(pg_temp.call('B','list_entities') #> '{body,data,entities}');
\echo ---- limits and paging
select 'limit 2', jsonb_array_length(pg_temp.call('A','list_items','{"limit":2}') #> '{body,data,items}'), pg_temp.call('A','list_items','{"limit":2}') #> '{body,data,has_more}';
select 'page 2 differs', (pg_temp.call('A','list_items','{"limit":2}') #> '{body,data,items,0,id}') <> (pg_temp.call('A','list_items','{"limit":2,"offset":2}') #> '{body,data,items,0,id}');
select 'limit 101', pg_temp.call('A','list_items','{"limit":101}') -> 'status', pg_temp.call('A','list_items','{"limit":101}') #>> '{body,message}';
select 'limit text', pg_temp.call('A','list_items','{"limit":"5"}') -> 'status';
select 'unknown param', pg_temp.call('A','list_items','{"household_id":"5470accf-890a-4677-9923-b2a114c4aa1e"}') -> 'body';
select 'member_id param', pg_temp.call('A','overview','{"member_id":"x"}') -> 'status';
select 'bad date', pg_temp.call('A','list_items','{"date_from":"2026-02-31"}') -> 'body';
select 'bad kind', pg_temp.call('A','list_items','{"kind":"secret"}') -> 'status';
select 'bad id', pg_temp.call('A','get_item','{"id":"x"}') -> 'body';
select 'short search', pg_temp.call('A','search_items','{"text":"a"}') -> 'status';
select 'like chars', jsonb_array_length(pg_temp.call('A','search_items','{"text":"100%"}') #> '{body,data,items}'), jsonb_array_length(pg_temp.call('A','search_items','{"text":"%%"}') #> '{body,data,items}');
select 'params array', pg_temp.call('A','overview','[]') -> 'status';
select 'date range', (select string_agg(x->>'title', ' | ') from jsonb_array_elements(pg_temp.call('A','list_items', jsonb_build_object('date_from', (select d from today), 'date_to', (select d+7 from today))) #> '{body,data,items}') x);
select 'by kind', jsonb_array_length(pg_temp.call('A','list_items','{"kind":"missing_item"}') #> '{body,data,items}');
select 'by entity B personal from A', jsonb_array_length(pg_temp.call('A','list_items', jsonb_build_object('entity_id', (select pb from pe), 'status','any')) #> '{body,data,items}');
select 'by domain B from A', jsonb_array_length(pg_temp.call('A','list_items', jsonb_build_object('domain_id', (select db from dm), 'status','any')) #> '{body,data,items}');
\echo ---- writes refused
select 'write action', pg_temp.call('A','add_item','{"title":"x"}') -> 'status', pg_temp.call('A','complete_item','{}') #>> '{body,error}';
\echo ---- tokens
select 'no token', public.muse_call(null, 'overview', '{}') -> 'status';
select 'wrong token', public.muse_call('mishkan_' || repeat('0', 64), 'overview', '{}') -> 'status';
select 'garbage token', public.muse_call('Bearer x', 'overview', '{}') -> 'status';
reset role;
alter table public.muse_tokens drop constraint if exists muse_tokens_scope_known;
update public.muse_tokens set scope = 'admin' where id = (select id from tok where who = 'A2');
set role anon;
select 'wrong scope', pg_temp.call('A2','overview') -> 'status', pg_temp.call('A2','overview') #>> '{body,error}';
reset role;
update public.muse_tokens set scope = 'read', expires_at = now() - interval '1 second' where id = (select id from tok where who = 'A2');
set role anon;
select 'expired', pg_temp.call('A2','overview') -> 'status', pg_temp.call('A2','overview') #>> '{body,error}';
reset role;
select 'last used set', last_used_at is not null, window_calls > 0 from public.muse_tokens where id = (select id from tok where who='A');
-- Revoke A's token the app's way.
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false);
select public.revoke_muse_token((select id from tok where who='A'));
select 'revoked listed', revoked_at is not null from public.my_muse_tokens() where id = (select id from tok where who='A');
do $$ begin perform public.revoke_muse_token((select id from tok where who='A')); raise notice 'FAIL'; exception when invalid_parameter_value then raise notice 'second revoke refused: ok'; end $$;
reset role;
set role anon;
select 'after revoke', pg_temp.call('A','overview') -> 'status';
\echo ---- rate limit
reset role;
update public.muse_tokens set window_started_at = now(), window_calls = 60 where id = (select id from tok where who = 'B');
set role anon;
select 'rate limited', pg_temp.call('B','overview') -> 'status', (pg_temp.call('B','overview') #>> '{body,retry_after}')::int between 1 and 60;
reset role;
update public.muse_tokens set window_started_at = now() - interval '61 seconds' where id = (select id from tok where who = 'B');
set role anon;
select 'new minute', pg_temp.call('B','overview') -> 'status';
\echo ---- live token limit
reset role;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000c',false);
select count(*) from public.create_muse_token('2', 1) a, public.create_muse_token('3', 1) b, public.create_muse_token('4', 1) c, public.create_muse_token('5', 1) d;
do $$ begin perform public.create_muse_token('6', 1); raise notice 'FAIL'; exception when invalid_parameter_value then raise notice 'sixth live token refused: ok'; end $$;
reset role;
\echo ---- family data untouched
select 'items unchanged by every call', md5(string_agg(t::text, '' order by t.id)) = :'items_before' from public.items t;
