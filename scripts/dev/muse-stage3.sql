\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
create temp table ids as
select (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') a,
       (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000b') b,
       (select household_id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') h;
create temp table dm as
select (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='home' and e.household_id = ids.h and d.role='regular' order by d.sort_order limit 1) dh,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='home' and e.household_id = ids.h and d.role='shopping' limit 1) sh,
       (select e.id from public.entities e, ids where e.kind='personal' and e.member_id = ids.b) pb,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='personal' and e.member_id = ids.b and d.role='regular' limit 1) db,
       (select id from public.shopping_departments d, ids where d.household_id = ids.h order by position limit 1) dep;
create temp table tok (who text, token text);
create temp table r (k text, v jsonb);
grant all on tok, ids, dm, r to anon, authenticated;
update public.muse_tokens set revoked_at = now() where revoked_at is null;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false) is not null;
insert into tok select 'A', token from public.create_muse_token('s3 A', 5, 'full');
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000b',false) is not null;
insert into tok select 'B', token from public.create_muse_token('s3 B', 5, 'full');
reset role;
create function pg_temp.reset() returns void language sql as $f$ update public.muse_tokens set write_calls = 0, window_calls = 0 $f$;
set role anon;
create function pg_temp.c(p_who text, p_action text, p_params jsonb default '{}') returns jsonb language sql as $f$
  select public.muse_call((select token from tok where who = p_who), p_action, p_params) $f$;
create function pg_temp.st(j jsonb) returns text language sql as $f$ select (j ->> 'status') || coalesce(' ' || (j #>> '{body,error}'), '') $f$;
create function pg_temp.id(k text) returns text language sql as $f$ select v #>> '{}' from r where r.k = $1 $f$;

\echo ---- debts
insert into r select 'debt', pg_temp.c('A','create_debt', jsonb_build_object('client_request_id','d1','domain_id',(select dh from dm),'counterparty','S3 Bank','amount',1200,'direction',(select (enum_range(null::public.debt_direction))[1]::text))) #> '{body,data,item,id}';
select 'create debt', pg_temp.id('debt') is not null;
select 'same debt again', pg_temp.st(pg_temp.c('A','create_debt', jsonb_build_object('client_request_id','d2','domain_id',(select dh from dm),'counterparty','s3 bank','amount',5,'direction',(select (enum_range(null::public.debt_direction))[1]::text))));
select 'update debt', pg_temp.st(x), x #>> '{body,data,row,amount}', x #>> '{body,data,row,monthly_amount}' from (select pg_temp.c('A','update_debt', jsonb_build_object('client_request_id','d3','item_id',pg_temp.id('debt'),'fields',jsonb_build_object('amount',1000,'monthly_amount',100,'monthly_day',5,'plan_starts','2026-12-01')))) t(x);
select 'payment', pg_temp.st(x) from (select pg_temp.c('A','add_debt_payment', jsonb_build_object('client_request_id','d4','item_id',pg_temp.id('debt'),'fields',jsonb_build_object('amount',100,'paid_on','2026-12-05','note','x')))) t(x);
insert into r select 'pay', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('debt'))) #> '{body,data,payments,0,id}';
select 'payment listed', pg_temp.id('pay') is not null;
select 'pay month', pg_temp.st(x), jsonb_array_length(x #> '{body,data,payments}') from (select pg_temp.c('A','pay_debt_month', jsonb_build_object('client_request_id','d5','item_id',pg_temp.id('debt')))) t(x);
select 'undo pay month', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"d6","last":true}')), jsonb_array_length(pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('debt'))) #> '{body,data,payments}');
select 'skip month', pg_temp.st(pg_temp.c('A','skip_debt_month', jsonb_build_object('client_request_id','d7','item_id',pg_temp.id('debt'))));
select 'delete payment', pg_temp.st(pg_temp.c('A','delete_debt_payment', jsonb_build_object('client_request_id','d8','id',pg_temp.id('pay'))));
select 'close debt', pg_temp.c('A','close_debt', jsonb_build_object('client_request_id','d9','item_id',pg_temp.id('debt'))) #>> '{body,data,item,status}', pg_temp.c('A','reopen_debt', jsonb_build_object('client_request_id','d10','item_id',pg_temp.id('debt'))) #>> '{body,data,item,status}';
select 'B debt in A domain? (shared, allowed) / in B personal from A', pg_temp.st(pg_temp.c('A','create_debt', jsonb_build_object('client_request_id','d11','domain_id',(select db from dm),'counterparty','x','amount',1,'direction',(select (enum_range(null::public.debt_direction))[1]::text))));
select 'bad field', pg_temp.st(pg_temp.c('A','update_debt', jsonb_build_object('client_request_id','d12','item_id',pg_temp.id('debt'),'fields',jsonb_build_object('item_id','00000000-0000-0000-0000-000000000000'))));
reset role; select pg_temp.reset(); set role anon;

\echo ---- shopping
insert into r select 'shop', pg_temp.c('A','add_shopping_items', jsonb_build_object('client_request_id','s1','domain_id',(select sh from dm),'category','food','items',jsonb_build_array(jsonb_build_object('title','S3 milk','quantity','2','details','3%'), jsonb_build_object('title','S3 bread'))));
select 'add', pg_temp.st(v), jsonb_array_length(v #> '{body,data,items}'), v #>> '{body,data,items,0,quantity}', v #>> '{body,data,items,0,details}' from r where k='shop';
insert into r select 'milk', v #> '{body,data,items,0,id}' from r where k='shop';
select 'edit quantity', pg_temp.c('A','update_item', jsonb_build_object('client_request_id','s2','id',pg_temp.id('milk'),'fields',jsonb_build_object('quantity','3','shopping_category','urgent'))) #>> '{body,data,item,quantity}';
select 'department', pg_temp.st(pg_temp.c('A','choose_department', jsonb_build_object('client_request_id','s3','title','S3 milk','department_id',(select dep from dm))));
select 'department shows', (select x ->> 'department' from jsonb_array_elements(pg_temp.c('A','shopping_list') #> '{body,data,items}') x where x ->> 'title' = 'S3 milk') is not null;
select 'bought', pg_temp.c('A','complete_item', jsonb_build_object('client_request_id','s4','id',pg_temp.id('milk'))) #>> '{body,data,item,status}';
select 'staples', jsonb_array_length(pg_temp.c('A','list_staples') #> '{body,data,staples}') > 0;
insert into r select 'stap', (select x -> 'id' from jsonb_array_elements(pg_temp.c('A','list_staples') #> '{body,data,staples}') x where x ->> 'title' = 'S3 milk');
insert into r select 'stap2', (select x -> 'id' from jsonb_array_elements(pg_temp.c('A','list_staples') #> '{body,data,staples}') x where x ->> 'title' = 'S3 bread');
select 'rename staple', pg_temp.st(pg_temp.c('A','rename_staple', jsonb_build_object('client_request_id','s5','id',pg_temp.id('stap'),'fields',jsonb_build_object('title','S3 milk 3%'))));
select 'merge', pg_temp.st(x), jsonb_array_length(x #> '{body,data,merges}') from (select pg_temp.c('A','merge_staples', jsonb_build_object('client_request_id','s6','keep_id',pg_temp.id('stap'),'drop_id',pg_temp.id('stap2')))) t(x);
select 'unmerge', pg_temp.st(pg_temp.c('A','unmerge_staple', jsonb_build_object('client_request_id','s7','merge_id', pg_temp.c('A','list_staples') #>> '{body,data,merges,0,id}')));
select 'add department', pg_temp.st(x), x #>> '{body,data,row,name}' from (select pg_temp.c('A','add_department', jsonb_build_object('client_request_id','s8','fields',jsonb_build_object('name','S3 dep')))) t(x);
select 'order departments', pg_temp.st(pg_temp.c('A','order_departments', jsonb_build_object('client_request_id','s9','ids', (select jsonb_agg(x -> 'id' order by (x ->> 'position')::numeric desc) from jsonb_array_elements(pg_temp.c('A','list_departments') #> '{body,data,departments}') x))));
select 'run', pg_temp.st(pg_temp.c('A','create_shopping_run', jsonb_build_object('client_request_id','s10','category','food')));
reset role; select pg_temp.reset(); set role anon;

\echo ---- entities, domains, lists, data, tracker, prerequisites
insert into r select 'ent', pg_temp.c('A','create_entity', jsonb_build_object('client_request_id','e1','fields',jsonb_build_object('kind','child','name','S3 child','birth_date','2020-01-01'))) #> '{body,data,row,id}';
select 'entity', pg_temp.id('ent') is not null, jsonb_array_length(pg_temp.c('A','get_entity', jsonb_build_object('id',pg_temp.id('ent'))) #> '{body,data,domains}') >= 0;
select 'no id number', pg_temp.st(pg_temp.c('A','update_entity', jsonb_build_object('client_request_id','e2','id',pg_temp.id('ent'),'fields',jsonb_build_object('id_number','123'))));
select 'rename entity', pg_temp.c('A','update_entity', jsonb_build_object('client_request_id','e3','id',pg_temp.id('ent'),'fields',jsonb_build_object('name','S3 kid','notes','n'))) #>> '{body,data,row,name}';
select 'A edits B personal entity', pg_temp.st(pg_temp.c('A','update_entity', jsonb_build_object('client_request_id','e4','id',(select pb from dm),'fields',jsonb_build_object('name','x'))));
select 'A domain in B personal', pg_temp.st(pg_temp.c('A','create_domain', jsonb_build_object('client_request_id','e5','entity_id',(select pb from dm),'fields',jsonb_build_object('name','x'))));
insert into r select 'dom', pg_temp.c('A','create_domain', jsonb_build_object('client_request_id','e6','entity_id',pg_temp.id('ent'),'fields',jsonb_build_object('name','S3 school'))) #> '{body,data,row,id}';
insert into r select 'domitem', pg_temp.c('A','create_item', jsonb_build_object('client_request_id','e7','fields',jsonb_build_object('title','S3 homework','domain_id',pg_temp.id('dom'),'time_mode','anytime'))) #> '{body,data,item,id}';
select 'list', pg_temp.st(x) from (select pg_temp.c('A','create_list', jsonb_build_object('client_request_id','e8','entity_id',pg_temp.id('ent'),'fields',jsonb_build_object('title','S3 sizes')))) t(x);
insert into r select 'list', pg_temp.c('A','get_entity', jsonb_build_object('id',pg_temp.id('ent'))) #> '{body,data,lists,0,id}';
select 'list value', pg_temp.st(pg_temp.c('A','add_list_value', jsonb_build_object('client_request_id','e9','list_id',pg_temp.id('list'),'fields',jsonb_build_object('value','34'))));
select 'B cannot add to A list? (child is shared: yes it can)', pg_temp.st(pg_temp.c('B','add_list_value', jsonb_build_object('client_request_id','e10','list_id',pg_temp.id('list'),'fields',jsonb_build_object('value','35'))));
select 'item data', pg_temp.st(pg_temp.c('A','add_item_data', jsonb_build_object('client_request_id','e11','item_id',pg_temp.id('domitem'),'fields',jsonb_build_object('label','teacher','value','Rina'))));
select 'item data 2', pg_temp.st(pg_temp.c('A','add_item_data', jsonb_build_object('client_request_id','e12','item_id',pg_temp.id('domitem'),'fields',jsonb_build_object('label','room','value','5'))));
select 'move data', pg_temp.st(x), x #>> '{body,data,data,0,label}' from (select pg_temp.c('A','move_item_data', jsonb_build_object('client_request_id','e13','id', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('domitem'))) #>> '{body,data,data,1,id}','step',-1))) t(x);
select 'condition', pg_temp.st(pg_temp.c('A','add_condition', jsonb_build_object('client_request_id','e14','item_id',pg_temp.id('domitem'),'fields',jsonb_build_object('description','books'))));
select 'dependency on B personal item', pg_temp.st(pg_temp.c('A','add_dependency', jsonb_build_object('client_request_id','e15','item_id',pg_temp.id('domitem'),'fields',jsonb_build_object('depends_on_item_id','00000000-0000-0000-0000-00000000dead'))));
select 'condition met', pg_temp.c('A','set_condition_met', jsonb_build_object('client_request_id','e16','id', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('domitem'))) #>> '{body,data,prerequisites,0,id}','fields',jsonb_build_object('is_met',true))) #>> '{body,data,row,is_met}';
reset role; select pg_temp.reset(); set role anon;
insert into r select 'trk', pg_temp.c('A','create_item', jsonb_build_object('client_request_id','e17','kind','tracker','fields',jsonb_build_object('title','S3 weight','domain_id',pg_temp.id('dom'),'tracker_unit','kg'))) #> '{body,data,item,id}';
select 'tracker entry', pg_temp.st(pg_temp.c('A','add_tracker_entry', jsonb_build_object('client_request_id','e18','item_id',pg_temp.id('trk'),'fields',jsonb_build_object('on_date','2026-12-17','value',20.5))));
select 'entity history', (select count(*) from jsonb_array_elements(pg_temp.c('A','list_history','{"limit":100}') #> '{body,data,entries}') e where e::text like '%entities%') > 0;
select 'B history hides nothing personal of A', pg_temp.c('B','list_history','{"limit":100}')::text like '%A private%';
select 'delete domain without confirm', pg_temp.st(x), x #>> '{body,would,items_to_complete}' from (select pg_temp.c('A','delete_domain', jsonb_build_object('client_request_id','e19','id',pg_temp.id('dom')))) t(x);
select 'delete domain', pg_temp.st(x), x #>> '{body,data,did,items_to_complete}' from (select pg_temp.c('A','delete_domain', jsonb_build_object('client_request_id','e20','id',pg_temp.id('dom'),'confirm',true))) t(x);
select 'item moved to complete', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('domitem'))) #>> '{body,data,is_complete}', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('domitem'))) #>> '{body,data,domain_id}';
select 'undo delete domain', (select x #>> '{body,reason}' from (select pg_temp.c('A','undo_action','{"client_request_id":"e21","last":true}')) t(x)), pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('domitem'))) #>> '{body,data,domain_id}' = pg_temp.id('dom');
select 'delete entity preview', x #> '{body,would}' from (select pg_temp.c('A','delete_entity', jsonb_build_object('client_request_id','e22','id',pg_temp.id('ent')))) t(x);
select 'delete B personal entity', pg_temp.st(pg_temp.c('A','delete_entity', jsonb_build_object('client_request_id','e23','id',(select pb from dm),'confirm',true)));
select 'delete entity', pg_temp.st(pg_temp.c('A','delete_entity', jsonb_build_object('client_request_id','e24','id',pg_temp.id('ent'),'confirm',true)));
select 'undo delete entity', pg_temp.st(x), x #>> '{body,error}', x #>> '{body,message}' from (select pg_temp.c('A','undo_action','{"client_request_id":"e25","last":true}')) t(x);
select 'entity back', pg_temp.st(pg_temp.c('A','get_entity', jsonb_build_object('id',pg_temp.id('ent'))));
