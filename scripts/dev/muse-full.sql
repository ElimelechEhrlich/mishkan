-- Stage 1 of Muse full access (0060): run on a local copy that has 0059, 0060 and the data of
-- muse-privacy.sql (parents A and B, a second household). Every line should read as noted.
\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
create temp table ids as
select (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') a,
       (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000b') b;
create temp table dm as
select (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='home' and e.household_id = (select household_id from public.members where id = ids.a) and d.role='regular' order by d.sort_order limit 1) dh,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='personal' and e.member_id = ids.a and d.role='regular' order by d.sort_order limit 1) da,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='personal' and e.member_id = ids.b and d.role='regular' order by d.sort_order limit 1) db;
create temp table bi as select id from public.items where title = 'SECRET_B today';
create temp table tok (who text, token text);
grant all on tok, ids, dm, bi to anon, authenticated;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false);
insert into tok select 'Afull', token from public.create_muse_token('full A', 5, 'full');
insert into tok select 'Aread', token from public.create_muse_token('read A', 5);
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000b',false);
insert into tok select 'Bfull', token from public.create_muse_token('full B', 5, 'full');
do $$ begin perform public.create_muse_token('x', 5, 'admin'); raise notice 'FAIL scope'; exception when invalid_parameter_value then raise notice 'unknown scope refused: ok'; end $$;
reset role;
select 'scopes', string_agg(scope, ',' order by name) from public.muse_tokens where name in ('full A','read A','full B');
set role anon;
create function pg_temp.c(p_who text, p_action text, p_params jsonb default '{}') returns jsonb language sql as $f$
  select public.muse_call((select token from tok where who = p_who), p_action, p_params) $f$;
create function pg_temp.st(j jsonb) returns text language sql as $f$ select (j ->> 'status') || coalesce(' ' || (j #>> '{body,error}'), '') $f$;
create temp table r (k text, v jsonb);
grant all on r to authenticated, postgres;

\echo ---- scope and request id
select 'read token write', pg_temp.st(pg_temp.c('Aread', 'create_item', '{"client_request_id":"r1","fields":{"title":"x"}}'));
select 'no request id', pg_temp.st(pg_temp.c('Afull', 'create_item', '{"fields":{"title":"x"}}'));
select 'members', pg_temp.c('Afull','list_members') #> '{body,data,members}' @> '[{"mine":true}]';

\echo ---- create
insert into r select 'c1', pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c1','kind','task','fields',jsonb_build_object('title','Muse test task','domain_id',(select dh from dm),'time_mode','scheduled','due_date','2030-01-01')));
select 'create', pg_temp.st(v), v #>> '{body,data,item,title}', v #>> '{body,data,item,due_date}', v #>> '{body,data,item,is_complete}' from r where k='c1';
select 'replay same', pg_temp.st(x), x #>> '{body,replayed}', (x #>> '{body,data,item,id}') = (select v #>> '{body,data,item,id}' from r where k='c1') from (select pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c1','kind','task','fields',jsonb_build_object('title','Muse test task','domain_id',(select dh from dm))))) t(x);
select 'duplicate', pg_temp.st(pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c2','fields',jsonb_build_object('title','muse  TEST task','domain_id',(select dh from dm)))));
select 'forced', pg_temp.st(pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c3','force',true,'fields',jsonb_build_object('title','muse  TEST task','domain_id',(select dh from dm)))));
select 'into B personal', pg_temp.st(pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c4','fields',jsonb_build_object('title','sneaky','domain_id',(select db from dm)))));
select 'bad field', pg_temp.st(pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c5','fields',jsonb_build_object('title','x','household_id','00000000-0000-0000-0000-000000000000'))));
select 'app rule', pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c6','fields',jsonb_build_object('title','step','parent_id',(select v #>> '{body,data,item,id}' from r where k='c1')))) #>> '{body,message}';
insert into r select 'ap', pg_temp.c('Afull', 'create_item', jsonb_build_object('client_request_id','c7','kind','appointment','fields',jsonb_build_object('title','Muse test dentist','domain_id',(select dh from dm),'starts_at','2030-01-02T10:00:00+02:00','place','clinic')));
select 'appointment', pg_temp.st(v), v #>> '{body,data,item,kind}', v #>> '{body,data,item,due_date}', v #>> '{body,data,item,place}' from r where k='ap';

\echo ---- update, conflict, clear, move
insert into r select 'id', to_jsonb(v #>> '{body,data,item,id}') from r where k='c1';
insert into r select 'u1', pg_temp.c('Afull', 'update_item', jsonb_build_object('client_request_id','u1','id',(select v #>> '{}' from r where k='id'),'fields',jsonb_build_object('title','Muse test task edited','due_time','09:30')));
select 'update', pg_temp.st(v), v #>> '{body,data,item,title}', v #>> '{body,data,item,due_time}' from r where k='u1';
select 'stale expected', pg_temp.st(pg_temp.c('Afull', 'update_item', jsonb_build_object('client_request_id','u2','id',(select v #>> '{}' from r where k='id'),'expected_updated_at','2000-01-01T00:00:00Z','fields',jsonb_build_object('title','zzz'))));
select 'fresh expected', pg_temp.st(pg_temp.c('Afull', 'update_item', jsonb_build_object('client_request_id','u3','id',(select v #>> '{}' from r where k='id'),'expected_updated_at',(select v #>> '{body,data,item,updated_at}' from r where k='u1'),'fields',jsonb_build_object('notes','a note'))));
select 'clear date', pg_temp.st(x), x #>> '{body,data,item,due_date}', x #>> '{body,data,item,due_time}' from (select pg_temp.c('Afull', 'update_item', jsonb_build_object('client_request_id','u4','id',(select v #>> '{}' from r where k='id'),'fields',jsonb_build_object('due_date',null,'time_mode','anytime')))) t(x);
select 'move to A personal', pg_temp.st(x), x #>> '{body,data,item,entity_name}' from (select pg_temp.c('Afull', 'move_item', jsonb_build_object('client_request_id','m1','id',(select v #>> '{}' from r where k='id'),'fields',jsonb_build_object('domain_id',(select da from dm))))) t(x);
select 'B cannot see it now', pg_temp.st(pg_temp.c('Bfull','get_item', jsonb_build_object('id',(select v #>> '{}' from r where k='id'))));
select 'B cannot edit it', pg_temp.st(pg_temp.c('Bfull','update_item', jsonb_build_object('client_request_id','b1','id',(select v #>> '{}' from r where k='id'),'fields',jsonb_build_object('title','hijack'))));
select 'A cannot edit B item', pg_temp.st(pg_temp.c('Afull','update_item', jsonb_build_object('client_request_id','b2','id',(select id from bi),'fields',jsonb_build_object('title','hijack'))));
select 'move back', pg_temp.st(pg_temp.c('Afull', 'move_item', jsonb_build_object('client_request_id','m2','id',(select v #>> '{}' from r where k='id'),'fields',jsonb_build_object('domain_id',(select dh from dm)))));
select 'move refuses title', pg_temp.st(pg_temp.c('Afull', 'move_item', jsonb_build_object('client_request_id','m3','id',(select v #>> '{}' from r where k='id'),'fields',jsonb_build_object('title','x'))));

\echo ---- complete, reopen, duplicate, convert
select 'complete', pg_temp.st(x), x #>> '{body,data,item,status}' from (select pg_temp.c('Afull','complete_item', jsonb_build_object('client_request_id','k1','id',(select v #>> '{}' from r where k='id')))) t(x);
select 'complete again', pg_temp.st(pg_temp.c('Afull','complete_item', jsonb_build_object('client_request_id','k2','id',(select v #>> '{}' from r where k='id'))));
select 'reopen', pg_temp.st(x), x #>> '{body,data,item,status}' from (select pg_temp.c('Afull','reopen_item', jsonb_build_object('client_request_id','k3','id',(select v #>> '{}' from r where k='id')))) t(x);
select 'duplicate_item', pg_temp.st(x), x #>> '{body,data,item,title}' from (select pg_temp.c('Afull','duplicate_item', jsonb_build_object('client_request_id','d1','id',(select v #>> '{}' from r where k='id')))) t(x);
select 'convert to goal', pg_temp.st(x), x #>> '{body,data,item,kind}' from (select pg_temp.c('Afull','convert_item', jsonb_build_object('client_request_id','v1','id',(select v #>> '{}' from r where k='id'),'kind','goal'))) t(x);

\echo ---- history and undo
select 'history of item', string_agg(e ->> 'action' || ':' || (e ->> 'source') || ':' || (e ->> 'undoable'), ' ' order by ord) from jsonb_array_elements((pg_temp.c('Afull','list_history', jsonb_build_object('item_id',(select v #>> '{}' from r where k='id'))) #> '{body,data,entries}')) with ordinality x(e, ord);
insert into r select 'h_convert', pg_temp.c('Afull','list_history', jsonb_build_object('item_id',(select v #>> '{}' from r where k='id'),'limit',1)) #> '{body,data,entries,0,history_id}';
select 'undo convert', pg_temp.st(pg_temp.c('Afull','undo_action', jsonb_build_object('client_request_id','x1','history_id',(select v #>> '{}' from r where k='h_convert')))), (pg_temp.c('Afull','get_item', jsonb_build_object('id',(select v #>> '{}' from r where k='id'))) #>> '{body,data,kind}');
select 'B undo of A action', pg_temp.st(pg_temp.c('Bfull','undo_action', jsonb_build_object('client_request_id','x2','history_id',(select v #>> '{}' from r where k='h_convert'))));
insert into r select 'h_undo', pg_temp.c('Afull','list_history', jsonb_build_object('item_id',(select v #>> '{}' from r where k='id'),'limit',1)) #> '{body,data,entries,0}';
select 'undo entry', (select v ->> 'action' from r where k='h_undo'), (select v ->> 'undo_of' from r where k='h_undo') = (select v #>> '{}' from r where k='h_convert');
select 'redo', pg_temp.st(pg_temp.c('Afull','undo_action', jsonb_build_object('client_request_id','x3','history_id',(select v ->> 'history_id' from r where k='h_undo')))), (pg_temp.c('Afull','get_item', jsonb_build_object('id',(select v #>> '{}' from r where k='id'))) #>> '{body,data,kind}');
-- undo the title edit after another change: conflict
select 'undo after change', pg_temp.st(x), x #> '{body,changed,0,changes}' from (select pg_temp.c('Afull','undo_action', jsonb_build_object('client_request_id','x4','history_id',(select e ->> 'history_id' from jsonb_array_elements(pg_temp.c('Afull','list_history', jsonb_build_object('item_id',(select v #>> '{}' from r where k='id'),'limit',100)) #> '{body,data,entries}') e where e ->> 'action' = 'update_item' order by (e ->> 'at') limit 1)))) t(x);
select 'undo last', pg_temp.st(pg_temp.c('Afull','undo_action', '{"client_request_id":"x5","last":true}')), (pg_temp.c('Afull','get_item', jsonb_build_object('id',(select v #>> '{}' from r where k='id'))) #>> '{body,data,kind}');

\echo ---- delete and restore (with a reminder)
reset role;
insert into public.item_reminders (item_id, rule, at) select (v #>> '{}')::uuid, 'at', '2030-01-01 08:00+02' from r where k='id';
select 'reminders before', count(*) from public.item_reminders where item_id = (select (v #>> '{}')::uuid from r where k='id');
set role anon;
select 'delete', pg_temp.st(pg_temp.c('Afull','delete_item', jsonb_build_object('client_request_id','e1','id',(select v #>> '{}' from r where k='id'))));
select 'gone', pg_temp.st(pg_temp.c('Afull','get_item', jsonb_build_object('id',(select v #>> '{}' from r where k='id'))));
select 'listed deleted', pg_temp.c('Afull','list_deleted_items') #> '{body,data,items}' @> jsonb_build_array(jsonb_build_object('id',(select v #>> '{}' from r where k='id'),'restorable',true));
select 'B sees deleted (shared)', (select string_agg(e ->> 'title', ',') from jsonb_array_elements(pg_temp.c('Bfull','list_deleted_items') #> '{body,data,items}') e);
select 'restore', pg_temp.st(x), x #>> '{body,data,item,title}' from (select pg_temp.c('Afull','restore_item', jsonb_build_object('client_request_id','e2','id',(select v #>> '{}' from r where k='id')))) t(x);
reset role;
select 'reminders after', count(*) from public.item_reminders where item_id = (select (v #>> '{}')::uuid from r where k='id');
set role anon;

\echo ---- batch with a failure
select 'batch', pg_temp.st(x), x #>> '{body,data,succeeded}', x #>> '{body,data,failed}', (select string_agg(e ->> 'status', ',') from jsonb_array_elements(x #> '{body,data,results}') e)
from (select pg_temp.c('Afull','batch', jsonb_build_object('client_request_id','bt1','actions', jsonb_build_array(
  jsonb_build_object('action','create_item','params',jsonb_build_object('force',true,'fields',jsonb_build_object('title','Muse batch 1','domain_id',(select dh from dm)))),
  jsonb_build_object('action','create_item','params',jsonb_build_object('fields',jsonb_build_object('title','Muse batch 2','domain_id',(select db from dm)))),
  jsonb_build_object('action','update_item','params',jsonb_build_object('id','00000000-0000-0000-0000-000000000000','fields',jsonb_build_object('title','x'))))))) t(x);
select 'batch kept the good one', pg_temp.c('Afull','search_items','{"text":"Muse batch"}') #> '{body,data,items}' @> '[{"title":"Muse batch 1"}]', not (pg_temp.c('Afull','search_items','{"text":"Muse batch"}')::text like '%Muse batch 2%');
select 'too big batch', pg_temp.st(pg_temp.c('Afull','batch', jsonb_build_object('client_request_id','bt2','actions', (select jsonb_agg(jsonb_build_object('action','reopen_item')) from generate_series(1,51)))));

\echo ---- history of an app action, by source
reset role;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false) is not null;
update public.items set title = 'Muse test task via app' where id = (select (v #>> '{}')::uuid from r where k='id');
reset role;
set role anon;
select 'app source', (pg_temp.c('Afull','list_history', jsonb_build_object('item_id',(select v #>> '{}' from r where k='id'),'limit',1)) #>> '{body,data,entries,0,source}');
select 'undo app action', pg_temp.st(pg_temp.c('Afull','undo_action', jsonb_build_object('client_request_id','x6','history_id', pg_temp.c('Afull','list_history', jsonb_build_object('item_id',(select v #>> '{}' from r where k='id'),'limit',1)) #>> '{body,data,entries,0,history_id}')));
select 'title back', (pg_temp.c('Afull','get_item', jsonb_build_object('id',(select v #>> '{}' from r where k='id'))) #>> '{body,data,title}');
select 'B history hides A personal', pg_temp.c('Bfull','list_history', '{"limit":100}')::text like '%A private%';

\echo ---- write rate limit
reset role;
update public.muse_tokens set write_window_started_at = now(), write_calls = 30 where name = 'full A';
set role anon;
select 'write limited', pg_temp.st(pg_temp.c('Afull','reopen_item', '{"client_request_id":"z1","id":"00000000-0000-0000-0000-000000000000"}'));
select 'reads still fine', pg_temp.st(pg_temp.c('Afull','overview'));
reset role;
select 'log rows', count(*), count(distinct source) from public.activity_log;
