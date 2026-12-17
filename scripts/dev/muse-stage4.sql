\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
create temp table ids as
select (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') a,
       (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000b') b,
       (select household_id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') h;
create temp table dm as
select (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='home' and e.household_id = ids.h and d.role='regular' order by d.sort_order limit 1) dh,
       (select e.id from public.entities e, ids where e.kind='home' and e.household_id = ids.h) eh,
       (select e.id from public.entities e, ids where e.kind='personal' and e.member_id = ids.b) pb,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='personal' and e.member_id = ids.b and d.role='regular' limit 1) db,
       (select e.id from public.entities e join public.members m on m.household_id = e.household_id where m.user_id = '00000000-0000-0000-0000-00000000000c' and e.kind = 'home') ec,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id join public.members m on m.household_id = e.household_id where m.user_id = '00000000-0000-0000-0000-00000000000c' and e.kind = 'home' and d.role = 'regular' limit 1) dc;
create temp table tok (who text, token text);
create temp table r (k text, v jsonb);
grant all on tok, ids, dm, r to anon, authenticated, service_role;
update public.muse_tokens set revoked_at = now() where revoked_at is null;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false) is not null;
insert into tok select 'A', token from public.create_muse_token('s4 A', 5, 'full');
insert into tok select 'AR', token from public.create_muse_token('s4 A read', 5, 'read');
insert into tok select 'AX', token from public.create_muse_token('s4 A revoked', 5, 'full');
insert into tok select 'AE', token from public.create_muse_token('s4 A expired', 5, 'full');
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000b',false) is not null;
insert into tok select 'B', token from public.create_muse_token('s4 B', 5, 'full');
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000c',false) is not null;
insert into tok select 'C', token from public.create_muse_token('s4 C', 5, 'full');
reset role;
update public.muse_tokens set revoked_at = now() where name = 's4 A revoked';
update public.muse_tokens set expires_at = now() - interval '1 second' where name = 's4 A expired';
create function pg_temp.reset() returns void language sql as $f$ update public.muse_tokens set write_calls = 0, window_calls = 0 $f$;
-- What Storage does after a signed upload: the object, with its size and type.
create function pg_temp.put(p_internal jsonb, p_size bigint, p_type text) returns void language sql as $f$
  insert into storage.objects (bucket_id, name, metadata)
  values (p_internal ->> 'bucket', p_internal ->> 'path', jsonb_build_object('size', p_size, 'mimetype', p_type)) $f$;
create function pg_temp.c(p_who text, p_action text, p_params jsonb default '{}') returns jsonb language sql as $f$
  select public.muse_call((select token from tok where who = p_who), p_action, p_params) $f$;
create function pg_temp.f(p_who text, p_action text, p_params jsonb default '{}') returns jsonb language sql as $f$
  select public.muse_files_call((select token from tok where who = p_who), p_action, p_params) $f$;
create function pg_temp.st(j jsonb) returns text language sql as $f$ select (j ->> 'status') || coalesce(' ' || (j #>> '{body,error}'), '') $f$;
create function pg_temp.id(k text) returns text language sql as $f$ select v #>> '{}' from r where r.k = $1 $f$;
grant execute on function pg_temp.put(jsonb, bigint, text) to service_role;
grant select on all tables in schema public to service_role; alter role service_role bypassrls; grant usage on schema storage to service_role; grant select on storage.objects to service_role;

\echo ---- the doors
set role anon;
select 'anon cannot call muse_files_call', (select count(*) from pg_proc p where p.proname = 'muse_files_call' and has_function_privilege('anon', p.oid, 'execute'));
select 'authenticated cannot', (select count(*) from pg_proc p where p.proname in ('muse_files_call','muse_files_purge') and has_function_privilege('authenticated', p.oid, 'execute'));
select 'anon still has muse_call only', (select string_agg(p.proname, ',') from pg_proc p where p.pronamespace = 'public'::regnamespace and (p.proname like 'muse%' or p.proname like 'activity%') and has_function_privilege('anon', p.oid, 'execute'));
insert into r select 'item', pg_temp.c('A','create_item', jsonb_build_object('client_request_id','i1','fields',jsonb_build_object('title','[בדיקת Muse] S4 item','domain_id',(select dh from dm),'time_mode','anytime'))) #> '{body,data,item,id}';
insert into r select 'itemB', pg_temp.c('B','create_item', jsonb_build_object('client_request_id','i2','fields',jsonb_build_object('title','S4 B personal','domain_id',(select db from dm),'time_mode','anytime'))) #> '{body,data,item,id}';
insert into r select 'itemC', pg_temp.c('C','create_item', jsonb_build_object('client_request_id','i3','fields',jsonb_build_object('title','S4 C item','domain_id',(select dc from dm),'time_mode','anytime'))) #> '{body,data,item,id}';
select 'items made', pg_temp.id('item') is not null, pg_temp.id('itemB') is not null, pg_temp.id('itemC') is not null;
select 'files actions are not on the main door', pg_temp.st(pg_temp.c('A','create_attachment_upload', jsonb_build_object('client_request_id','x','item_id',pg_temp.id('item'))));
select 'get_item lists no attachments yet', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('item'))) #> '{body,data,attachments}';
reset role;
set role service_role;

\echo ---- tokens
select 'no token', pg_temp.st(public.muse_files_call(null, 'get_attachment_url', '{}'));
select 'bad token', pg_temp.st(public.muse_files_call('mishkan_' || repeat('0', 64), 'get_attachment_url', '{}'));
select 'revoked', pg_temp.st(pg_temp.f('AX','create_attachment_upload', jsonb_build_object('client_request_id','t1','item_id',pg_temp.id('item'),'file_name','a.txt','content_type','text/plain','size',5)));
select 'expired', pg_temp.st(pg_temp.f('AE','get_entity_picture_url', jsonb_build_object('entity_id',(select eh from dm))));
select 'read key cannot upload', pg_temp.st(pg_temp.f('AR','create_attachment_upload', jsonb_build_object('client_request_id','t2','item_id',pg_temp.id('item'),'file_name','a.txt','content_type','text/plain','size',5)));
select 'unknown action', pg_temp.st(pg_temp.f('A','list_files'));

\echo ---- upload an attachment
insert into r select 'up', pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','u1','item_id',pg_temp.id('item'),'file_name','../dir/קבלה.PDF','content_type','application/pdf','size',1234));
select 'open', pg_temp.st(v), v #> '{body,data}' ? 'upload_id', (v #>> '{body,data,complete_within_minutes}') from r where k='up';
select 'no path in the answer', position('/' in (v -> 'body')::text) = 0 or (v -> 'body')::text not like '%' || (select household_id::text from public.members limit 1) || '%' from r where k='up';
insert into r select 'upid', v #> '{body,data,upload_id}' from r where k='up';
select 'same request again: same upload', pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','u1','item_id',pg_temp.id('item'),'file_name','x','content_type','text/plain','size',1)) #>> '{body,data,upload_id}' = pg_temp.id('upid');
insert into r select 'target', pg_temp.f('A','upload_target', jsonb_build_object('upload_id',pg_temp.id('upid'))) -> 'internal';
select 'path is the app''s', (v ->> 'path') ~ ('^' || (select h from ids) || '/' || pg_temp.id('item') || '/[0-9a-f-]{36}\.pdf$'), v ->> 'bucket' from r where k='target';
select 'B cannot see the upload of A', pg_temp.st(pg_temp.f('B','upload_target', jsonb_build_object('upload_id',pg_temp.id('upid'))));
select 'complete before upload', pg_temp.st(pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','u2','upload_id',pg_temp.id('upid'))));
reset role; select pg_temp.put((select v from r where k='target'), 999, 'application/pdf'); set role service_role;
select 'complete wrong size', pg_temp.st(pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','u3','upload_id',pg_temp.id('upid'))));
reset role; update storage.objects set metadata = jsonb_build_object('size', 1234, 'mimetype', 'text/html') where name = (select v ->> 'path' from r where k='target'); set role service_role;
select 'complete wrong type', pg_temp.st(pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','u4','upload_id',pg_temp.id('upid'))));
reset role; update storage.objects set metadata = jsonb_build_object('size', 1234, 'mimetype', 'application/pdf') where name = (select v ->> 'path' from r where k='target'); set role service_role;
insert into r select 'done', pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','u5','upload_id',pg_temp.id('upid')));
select 'complete', pg_temp.st(v), v #>> '{body,data,attachment,file_name}', v #>> '{body,data,attachment,size}', v #>> '{body,data,attachment,content_type}', (v #>> '{body,data,attachment,uploaded_by}') = (select a::text from ids) from r where k='done';
select 'no storage path in answer', (v::text) not like '%' || (select v ->> 'path' from r where k='target') || '%' from r where k='done';
insert into r select 'att', v #> '{body,data,attachment,id}' from r where k='done';
select 'complete again, same request: no second row', pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','u5','upload_id',pg_temp.id('upid'))) #>> '{body,replayed}', (select count(*) from public.attachments where item_id = pg_temp.id('item')::uuid);
select 'complete again, new request: 409', pg_temp.st(pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','u6','upload_id',pg_temp.id('upid'))));
select 'history logged as muse', (select count(*) from public.activity_log l where l.tbl='attachments' and l.op='I' and l.source='muse' and l.row_key = jsonb_build_object('id', pg_temp.id('att')::uuid));
reset role; set role anon;
select 'get_item lists it', jsonb_array_length(pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('item'))) #> '{body,data,attachments}'), pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('item'))) #>> '{body,data,attachments,0,file_name}';
select 'get_item has no path', (pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('item'))) -> 'body')::text not like '%storage_path%';
select 'history hides the path', (pg_temp.c('A','list_history', jsonb_build_object('item_id',pg_temp.id('item'))) -> 'body')::text not like '%' || (select v ->> 'path' from r where k='target') || '%';
reset role; set role service_role;

\echo ---- download
insert into r select 'dl', pg_temp.f('AR','get_attachment_url', jsonb_build_object('id',pg_temp.id('att')));
select 'read key downloads', pg_temp.st(v), (v #>> '{internal,path}') = (select v ->> 'path' from r where k='target'), (v -> 'body')::text not like '%' || (select v ->> 'path' from r where k='target') || '%' from r where k='dl';
select 'B (shared item) downloads', pg_temp.st(pg_temp.f('B','get_attachment_url', jsonb_build_object('id',pg_temp.id('att'))));
select 'C (other home)', pg_temp.st(pg_temp.f('C','get_attachment_url', jsonb_build_object('id',pg_temp.id('att'))));
select 'no such id', pg_temp.st(pg_temp.f('A','get_attachment_url', jsonb_build_object('id',gen_random_uuid())));
select 'bad id', pg_temp.st(pg_temp.f('A','get_attachment_url', jsonb_build_object('id','x')));

\echo ---- the other parent personal item and another home: 404 everywhere
select 'A upload on B personal', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','p1','item_id',pg_temp.id('itemB'),'file_name','a.txt','content_type','text/plain','size',5)));
select 'A upload on C item', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','p2','item_id',pg_temp.id('itemC'),'file_name','a.txt','content_type','text/plain','size',5)));
select 'A on no item', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','p3','item_id',gen_random_uuid(),'file_name','a.txt','content_type','text/plain','size',5)));
insert into r select 'upB', pg_temp.f('B','create_attachment_upload', jsonb_build_object('client_request_id','p4','item_id',pg_temp.id('itemB'),'file_name','b.txt','content_type','text/plain','size',3)) #> '{body,data,upload_id}';
reset role; select pg_temp.put(public.muse_files_call((select token from tok where who='B'), 'upload_target', jsonb_build_object('upload_id', pg_temp.id('upB'))) -> 'internal', 3, 'text/plain'); set role service_role;
insert into r select 'attB', pg_temp.f('B','complete_attachment_upload', jsonb_build_object('client_request_id','p5','upload_id',pg_temp.id('upB'))) #> '{body,data,attachment,id}';
select 'B attached to own personal', pg_temp.id('attB') is not null;
select 'A downloads B personal', pg_temp.st(pg_temp.f('A','get_attachment_url', jsonb_build_object('id',pg_temp.id('attB'))));
select 'A deletes B personal', pg_temp.st(pg_temp.f('A','delete_attachment', jsonb_build_object('client_request_id','p6','id',pg_temp.id('attB'))));
select 'A completes B upload', pg_temp.st(pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','p7','upload_id',pg_temp.id('upB'))));
select 'A picture of B personal', pg_temp.st(pg_temp.f('A','create_picture_upload', jsonb_build_object('client_request_id','p8','entity_id',(select pb from dm),'content_type','image/jpeg','size',10)));
select 'A picture url of B personal', pg_temp.st(pg_temp.f('A','get_entity_picture_url', jsonb_build_object('entity_id',(select pb from dm))));
select 'A delete picture of B personal', pg_temp.st(pg_temp.f('A','delete_entity_picture', jsonb_build_object('client_request_id','p9','entity_id',(select pb from dm))));
select 'A picture of C home', pg_temp.st(pg_temp.f('A','create_picture_upload', jsonb_build_object('client_request_id','p10','entity_id',(select ec from dm),'content_type','image/jpeg','size',10)));
select 'C downloads A', pg_temp.st(pg_temp.f('C','get_attachment_url', jsonb_build_object('id',pg_temp.id('att'))));
select 'C deletes A', pg_temp.st(pg_temp.f('C','delete_attachment', jsonb_build_object('client_request_id','p11','id',pg_temp.id('att'))));
select 'C picture of A home', pg_temp.st(pg_temp.f('C','get_entity_picture_url', jsonb_build_object('entity_id',(select eh from dm))));
reset role; select pg_temp.reset(); set role service_role;

\echo ---- rules
select 'too large', pg_temp.st(x), x #>> '{body,max_bytes}' from (select pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r1','item_id',pg_temp.id('item'),'file_name','big.bin','content_type','application/octet-stream','size',52428801))) t(x);
select 'no size', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r2','item_id',pg_temp.id('item'),'file_name','a.txt','content_type','text/plain')));
select 'zero size', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r3','item_id',pg_temp.id('item'),'file_name','a.txt','content_type','text/plain','size',0)));
select 'no name', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r4','item_id',pg_temp.id('item'),'file_name','//','content_type','text/plain','size',3)));
select 'bad type', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r5','item_id',pg_temp.id('item'),'file_name','a','content_type','text plain','size',3)));
select 'unknown field', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r6','item_id',pg_temp.id('item'),'file_name','a','content_type','text/plain','size',3,'path','x/y')));
select 'no request id', pg_temp.st(pg_temp.f('A','create_attachment_upload', jsonb_build_object('item_id',pg_temp.id('item'),'file_name','a','content_type','text/plain','size',3)));
select 'picture must be jpeg', pg_temp.st(pg_temp.f('A','create_picture_upload', jsonb_build_object('client_request_id','r7','entity_id',(select eh from dm),'content_type','image/png','size',10)));
select 'name kept as sanitized', public.muse_file_name(E'../a\nb/c\\d.pdf'), public.muse_file_ext('Report.Final.PDF'), public.muse_file_ext('noext'), public.muse_file_ext('x.p d#f');
select 'expired upload', (select count(*) from public.muse_uploads) > 0;
insert into r select 'upOld', pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','r8','item_id',pg_temp.id('item'),'file_name','old.txt','content_type','text/plain','size',3)) #> '{body,data,upload_id}';
reset role; update public.muse_uploads set created_at = now() - interval '31 minutes' where id = pg_temp.id('upOld')::uuid; select pg_temp.put(public.muse_files_call((select token from tok where who='A'), 'upload_target', jsonb_build_object('upload_id', pg_temp.id('upOld'))) -> 'internal', 3, 'text/plain'); set role service_role;
select 'complete after 30 minutes', pg_temp.st(pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','r9','upload_id',pg_temp.id('upOld'))));
reset role; select pg_temp.reset(); set role service_role;

\echo ---- delete and undo
insert into r select 'del', pg_temp.f('A','delete_attachment', jsonb_build_object('client_request_id','d1','id',pg_temp.id('att')));
select 'delete', pg_temp.st(v), v #>> '{body,data,deleted}' = pg_temp.id('att'), v #> '{body,data}' ? 'restore_until' from r where k='del';
select 'row gone, file kept', (select count(*) from public.attachments where id = pg_temp.id('att')::uuid), (select count(*) from storage.objects where name = (select v ->> 'path' from r where k='target')), (select released_at is not null from public.muse_files where path = (select v ->> 'path' from r where k='target'));
select 'read key cannot delete', pg_temp.st(pg_temp.f('AR','delete_attachment', jsonb_build_object('client_request_id','d2','id',pg_temp.id('att'))));
reset role; set role anon;
select 'undo the delete', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"d3","last":true}'));
reset role; set role service_role;
select 'row back, purge keeps the file', (select count(*) from public.attachments where id = pg_temp.id('att')::uuid), (select count(*) from public.muse_files_purge() p where p.path = (select v ->> 'path' from r where k='target'));
select 'kept for good again', (select released_at is null from public.muse_files where path = (select v ->> 'path' from r where k='target'));
select 'downloads again', pg_temp.st(pg_temp.f('A','get_attachment_url', jsonb_build_object('id',pg_temp.id('att'))));
reset role; select pg_temp.reset(); set role service_role;
select 'delete again', pg_temp.st(pg_temp.f('A','delete_attachment', jsonb_build_object('client_request_id','d4','id',pg_temp.id('att'))));
reset role; delete from storage.objects where name = (select v ->> 'path' from r where k='target'); set role anon;
select 'undo when the file is gone', pg_temp.st(x), x #>> '{body,reason}', x #>> '{body,message}' from (select pg_temp.c('A','undo_action','{"client_request_id":"d5","last":true}')) t(x);
reset role; set role service_role;

\echo ---- undo an upload
insert into r select 'up2', pg_temp.f('A','create_attachment_upload', jsonb_build_object('client_request_id','v1','item_id',pg_temp.id('item'),'file_name','note.txt','content_type','text/plain','size',4)) #> '{body,data,upload_id}';
insert into r select 'target2', pg_temp.f('A','upload_target', jsonb_build_object('upload_id',pg_temp.id('up2'))) -> 'internal';
reset role; select pg_temp.put((select v from r where k='target2'), 4, 'text/plain'); set role service_role;
insert into r select 'att2', pg_temp.f('A','complete_attachment_upload', jsonb_build_object('client_request_id','v2','upload_id',pg_temp.id('up2'))) #> '{body,data,attachment,id}';
reset role; set role anon;
select 'undo the upload', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"v3","last":true}'));
reset role; set role service_role;
select 'row gone', (select count(*) from public.attachments where id = pg_temp.id('att2')::uuid);
select 'purge', (select count(*) from public.muse_files_purge()) >= 0;
select 'its file is let go', (select released_at is not null from public.muse_files where path = (select v ->> 'path' from r where k='target2'));
select 'and gone for Muse', pg_temp.st(pg_temp.f('A','get_attachment_url', jsonb_build_object('id',pg_temp.id('att2'))));
reset role; update public.muse_files set released_at = now() - interval '31 days' where path = (select v ->> 'path' from r where k='target2');
update public.muse_uploads set created_at = now() - interval '4 hours' where id = pg_temp.id('upOld')::uuid; set role service_role;
select 'purge lists the old file and the never-completed upload', (select count(*) from public.muse_files_purge() p where p.path in ((select v ->> 'path' from r where k='target2'), (select path from public.muse_uploads where id = pg_temp.id('upOld')::uuid)));
select 'then forgets them', (select count(*) from public.muse_files where path = (select v ->> 'path' from r where k='target2')), (select discarded_at is not null from public.muse_uploads where id = pg_temp.id('upOld')::uuid);
reset role; select pg_temp.reset(); set role service_role;

\echo ---- entity picture
select 'no picture yet', pg_temp.st(pg_temp.f('A','get_entity_picture_url', jsonb_build_object('entity_id',(select eh from dm))));
select 'read key cannot set', pg_temp.st(pg_temp.f('AR','create_picture_upload', jsonb_build_object('client_request_id','e0','entity_id',(select eh from dm),'content_type','image/jpeg','size',10)));
insert into r select 'pic1', pg_temp.f('A','create_picture_upload', jsonb_build_object('client_request_id','e1','entity_id',(select eh from dm),'content_type','image/jpeg','size',10)) #> '{body,data,upload_id}';
insert into r select 'pt1', pg_temp.f('A','upload_target', jsonb_build_object('upload_id',pg_temp.id('pic1'))) -> 'internal';
select 'picture path', (v ->> 'path') ~ ('^' || (select h from ids) || '/' || (select eh from dm) || '/[0-9a-f-]{36}\.jpg$'), v ->> 'bucket' from r where k='pt1';
reset role; select pg_temp.put((select v from r where k='pt1'), 10, 'image/jpeg'); update public.entities set avatar_emoji = '🏠' where id = (select eh from dm); set role service_role;
select 'set picture', pg_temp.f('A','complete_picture_upload', jsonb_build_object('client_request_id','e2','upload_id',pg_temp.id('pic1'))) #> '{body,data}';
select 'emoji cleared, as the app', (select avatar_emoji is null and avatar_path = (select v ->> 'path' from r where k='pt1') from public.entities where id = (select eh from dm));
reset role; set role anon;
select 'get_entity has_photo', pg_temp.c('A','get_entity', jsonb_build_object('id',(select eh from dm))) #>> '{body,data,has_photo}';
reset role; set role service_role;
select 'picture url', pg_temp.st(x), x #>> '{body,data,content_type}', x #>> '{internal,bucket}' from (select pg_temp.f('AR','get_entity_picture_url', jsonb_build_object('entity_id',(select eh from dm)))) t(x);
insert into r select 'pic2', pg_temp.f('A','create_picture_upload', jsonb_build_object('client_request_id','e3','entity_id',(select eh from dm),'content_type','image/jpeg','size',20)) #> '{body,data,upload_id}';
insert into r select 'pt2', pg_temp.f('A','upload_target', jsonb_build_object('upload_id',pg_temp.id('pic2'))) -> 'internal';
reset role; select pg_temp.put((select v from r where k='pt2'), 20, 'image/jpeg'); set role service_role;
select 'replace picture', pg_temp.st(pg_temp.f('A','complete_picture_upload', jsonb_build_object('client_request_id','e4','upload_id',pg_temp.id('pic2'))));
select 'old picture let go, kept', (select released_at is not null from public.muse_files where path = (select v ->> 'path' from r where k='pt1')), (select count(*) from storage.objects where name = (select v ->> 'path' from r where k='pt1'));
reset role; set role anon;
select 'undo the replacement', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"e5","last":true}'));
reset role; set role service_role;
select 'old picture back', (select avatar_path = (select v ->> 'path' from r where k='pt1') from public.entities where id = (select eh from dm));
select 'purge', (select count(*) from public.muse_files_purge()) >= 0;
select 'purge: old kept, new let go', (select released_at is null from public.muse_files where path = (select v ->> 'path' from r where k='pt1')), (select released_at is not null from public.muse_files where path = (select v ->> 'path' from r where k='pt2'));
reset role; select pg_temp.reset(); set role service_role;
select 'delete picture', pg_temp.f('A','delete_entity_picture', jsonb_build_object('client_request_id','e6','entity_id',(select eh from dm))) #>> '{body,data,has_photo}';
select 'delete picture again', pg_temp.st(pg_temp.f('A','delete_entity_picture', jsonb_build_object('client_request_id','e7','entity_id',(select eh from dm))));
reset role; set role anon;
select 'undo picture delete', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"e8","last":true}')), pg_temp.c('A','get_entity', jsonb_build_object('id',(select eh from dm))) #>> '{body,data,has_photo}';
select 'history: no picture path', (pg_temp.c('A','list_history', '{}') -> 'body')::text not like '%' || (select v ->> 'path' from r where k='pt1') || '%';
reset role; set role service_role;

\echo ---- write limit applies
reset role; update public.muse_tokens set write_calls = 30, write_window_started_at = now() where name = 's4 A'; set role service_role;
select 'write limit', pg_temp.st(pg_temp.f('A','delete_entity_picture', jsonb_build_object('client_request_id','w1','entity_id',(select eh from dm))));
reset role; update public.muse_tokens set window_calls = 60, window_started_at = now() where name = 's4 A'; set role service_role;
select 'call limit (also on url requests)', pg_temp.st(pg_temp.f('A','get_entity_picture_url', jsonb_build_object('entity_id',(select eh from dm))));
reset role; select pg_temp.reset();
select 'no paths in muse_requests answers', (select count(*) from public.muse_requests q where q.answer::text ~ '[0-9a-f-]{36}/[0-9a-f-]{36}/');
