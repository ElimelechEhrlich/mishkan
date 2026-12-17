\set ON_ERROR_STOP 1
\pset format unaligned
\pset tuples_only on
create temp table ids as
select (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') a,
       (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000b') b,
       (select id from public.members where user_id = '00000000-0000-0000-0000-00000000000c') c,
       (select household_id from public.members where user_id = '00000000-0000-0000-0000-00000000000a') h;
create temp table dm as
select (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='home' and e.household_id = ids.h and d.role='regular' order by d.sort_order limit 1) dh,
       (select d.id from public.domains d join public.entities e on e.id = d.entity_id, ids where e.kind='personal' and e.member_id = ids.a and d.role='regular' order by d.sort_order limit 1) da;
create temp table tok (who text, token text);
create temp table r (k text, v jsonb);
grant all on tok, ids, dm, r to anon, authenticated;
update public.muse_tokens set revoked_at = now() where revoked_at is null;
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000a',false) is not null;
insert into tok select 'A', token from public.create_muse_token('s2 A', 5, 'full');
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-00000000000b',false) is not null;
insert into tok select 'B', token from public.create_muse_token('s2 B', 5, 'full');
reset role;
set role anon;
create function pg_temp.c(p_who text, p_action text, p_params jsonb default '{}') returns jsonb language sql as $f$
  select public.muse_call((select token from tok where who = p_who), p_action, p_params) $f$;
create function pg_temp.st(j jsonb) returns text language sql as $f$ select (j ->> 'status') || coalesce(' ' || (j #>> '{body,error}'), '') $f$;
create function pg_temp.mk(p_title text, p_fields jsonb, p_kind text default 'task') returns uuid language sql as $f$
  select (pg_temp.c('A','create_item', jsonb_build_object('client_request_id', 'mk-' || p_title, 'force', true, 'kind', p_kind,
     'fields', jsonb_build_object('title', p_title, 'domain_id', (select dh from dm)) || p_fields)) #>> '{body,data,item,id}')::uuid $f$;
insert into r select 'dated', to_jsonb(pg_temp.mk('S2 dated', '{"time_mode":"scheduled","due_date":"2030-03-01"}'));
insert into r select 'timed', to_jsonb(pg_temp.mk('S2 timed', '{"time_mode":"scheduled","due_date":"2030-03-01","due_time":"17:30"}'));
insert into r select 'loose', to_jsonb(pg_temp.mk('S2 loose', '{"time_mode":"anytime"}'));
insert into r select 'mine', to_jsonb((pg_temp.c('A','create_item', jsonb_build_object('client_request_id','mk-mine','fields', jsonb_build_object('title','S2 mine','domain_id',(select da from dm),'time_mode','scheduled','due_date','2030-03-01'))) #>> '{body,data,item,id}'));
create function pg_temp.id(k text) returns text language sql as $f$ select v #>> '{}' from r where r.k = $1 $f$;
select 'made', count(*) filter (where v #>> '{}' is not null) from r;

\echo ---- reminders
select 'default on a dated item', pg_temp.st(x), x #>> '{body,data,reminders,0,rule}', x #>> '{body,data,reminders,0,at_time}' from (select pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r1','item_id',pg_temp.id('dated')))) t(x);
select 'default on a timed item', x #>> '{body,data,reminders,0,rule}', x #>> '{body,data,reminders,0,minutes_before}' from (select pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r2','item_id',pg_temp.id('timed')))) t(x);
select 'default without a day', x #>> '{body,data,reminders,0,rule}', (x #>> '{body,data,reminders,0,at}') is not null from (select pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r3','item_id',pg_temp.id('loose')))) t(x);
select 'recipients', pg_temp.st(x), (x #> '{body,data,reminders,1,member_ids}') = jsonb_build_array((select b from ids)) from (select pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r4','item_id',pg_temp.id('dated'),'reminder',jsonb_build_object('rule','before','days_before',null,'member_ids',jsonb_build_array((select b from ids)))))) t(x);
select 'recipient of another house', pg_temp.st(pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r5','item_id',pg_temp.id('dated'),'reminder',jsonb_build_object('member_ids',jsonb_build_array((select c from ids))))));
select 'unknown field', pg_temp.st(pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r6','item_id',pg_temp.id('dated'),'reminder',jsonb_build_object('sent_at','2030-01-01'))));
insert into r select 'rem', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('dated'))) #> '{body,data,reminders,0,id}';
select 'update reminder', pg_temp.st(x), x #>> '{body,data,reminders,0,at_time}' from (select pg_temp.c('A','update_reminder', jsonb_build_object('client_request_id','r7','id',pg_temp.id('rem'),'reminder',jsonb_build_object('at_time','20:15')))) t(x);
insert into r select 'remmine', pg_temp.c('A','add_reminder', jsonb_build_object('client_request_id','r8','item_id',pg_temp.id('mine'))) #> '{body,data,reminder_id}';
select 'B edits A personal reminder', pg_temp.st(pg_temp.c('B','update_reminder', jsonb_build_object('client_request_id','b1','id',pg_temp.id('remmine'),'reminder',jsonb_build_object('at_time','10:00'))));
select 'B deletes it', pg_temp.st(pg_temp.c('B','delete_reminder', jsonb_build_object('client_request_id','b2','id',pg_temp.id('remmine'))));
select 'delete reminder', pg_temp.st(x), jsonb_array_length(x #> '{body,data,reminders}') from (select pg_temp.c('A','delete_reminder', jsonb_build_object('client_request_id','r9','id',pg_temp.id('rem')))) t(x);

\echo ---- snooze
select 'snooze', pg_temp.st(x), (x #>> '{body,data,snoozed_until}') is not null, x #>> '{body,data,item,due_date}' from (select pg_temp.c('A','snooze_reminder', jsonb_build_object('client_request_id','z1','item_id',pg_temp.id('dated'),'choice','tomorrow'))) t(x);
select 'snooze too far', pg_temp.st(pg_temp.c('A','snooze_reminder', jsonb_build_object('client_request_id','z2','item_id',pg_temp.id('dated'),'until','2031-01-01T00:00:00Z')));
select 'B sees no snooze of A', pg_temp.c('B','get_item', jsonb_build_object('id',pg_temp.id('dated'))) #>> '{body,data,snoozed_until}' is null;
select 'undo snooze', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"z3","last":true}')), pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('dated'))) #>> '{body,data,snoozed_until}' is null;
select 'snooze again, cancel', pg_temp.st(pg_temp.c('A','snooze_reminder', jsonb_build_object('client_request_id','z4','item_id',pg_temp.id('dated'),'choice','hour1'))), pg_temp.c('A','cancel_snooze', jsonb_build_object('client_request_id','z5','item_id',pg_temp.id('dated'))) #>> '{body,data,snoozed_until}' is null;

\echo ---- repeats and occurrences
reset role;
update public.muse_tokens set write_calls = 0, window_calls = 0;
set role anon;
insert into r select 'rep', to_jsonb(pg_temp.mk('S2 daily', '{"time_mode":"anytime"}'));
select 'set repeat', pg_temp.st(x), x #>> '{body,data,repeat,unit}', x #>> '{body,data,current_occurrence,on_date}' from (select pg_temp.c('A','set_repeat', jsonb_build_object('client_request_id','p1','item_id',pg_temp.id('rep'),'every',1,'unit','day','starts_on','2026-12-10','times',jsonb_build_array('08:00')))) t(x);
insert into r select 'cur', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('rep'))) #> '{body,data,current_occurrence,original_date}';
select 'wrong day', pg_temp.st(x), (x #>> '{body,current_occurrence,original_date}') = pg_temp.id('cur') from (select pg_temp.c('A','complete_occurrence', jsonb_build_object('client_request_id','p2','item_id',pg_temp.id('rep'),'on_date','2020-01-01'))) t(x);
select 'done', pg_temp.st(x), (x #>> '{body,data,current_occurrence,on_date}')::date > pg_temp.id('cur')::date from (select pg_temp.c('A','complete_occurrence', jsonb_build_object('client_request_id','p3','item_id',pg_temp.id('rep'),'on_date',pg_temp.id('cur')))) t(x);
select 'unmark', pg_temp.st(x), x #>> '{body,data,current_occurrence,on_date}' = pg_temp.id('cur') from (select pg_temp.c('A','unmark_occurrence', jsonb_build_object('client_request_id','p4','item_id',pg_temp.id('rep'),'on_date',pg_temp.id('cur')))) t(x);
select 'skip', pg_temp.st(x), (x #>> '{body,data,current_occurrence,on_date}')::date > pg_temp.id('cur')::date, x #>> '{body,data,occurrences,0,status}' from (select pg_temp.c('A','skip_occurrence', jsonb_build_object('client_request_id','p5','item_id',pg_temp.id('rep'),'on_date',pg_temp.id('cur')))) t(x);
select 'undo skip', pg_temp.st(pg_temp.c('A','unmark_occurrence', jsonb_build_object('client_request_id','p6','item_id',pg_temp.id('rep'),'on_date',pg_temp.id('cur'))));
select 'move', pg_temp.st(x), x #>> '{body,data,current_occurrence,on_date}', x #>> '{body,data,current_occurrence,moved}', (x #>> '{body,data,current_occurrence,original_date}') = pg_temp.id('cur') from (select pg_temp.c('A','move_occurrence', jsonb_build_object('client_request_id','p7','item_id',pg_temp.id('rep'),'on_date',pg_temp.id('cur'),'to_date','2030-05-05','to_time','10:00'))) t(x);
select 'moved one is still named by its day', pg_temp.st(pg_temp.c('A','skip_occurrence', jsonb_build_object('client_request_id','p8x','item_id',pg_temp.id('rep'),'on_date','2030-05-05')));
select 'unmove', pg_temp.st(x), x #>> '{body,data,current_occurrence,on_date}' = pg_temp.id('cur'), x #>> '{body,data,current_occurrence,moved}' from (select pg_temp.c('A','unmove_occurrence', jsonb_build_object('client_request_id','p8','item_id',pg_temp.id('rep')))) t(x);
select 'stop', pg_temp.st(x), (x #>> '{body,data,repeat,stopped_on}') is not null from (select pg_temp.c('A','stop_repeat', jsonb_build_object('client_request_id','p9','item_id',pg_temp.id('rep')))) t(x);
select 'resume', pg_temp.st(x), (x #>> '{body,data,repeat,stopped_on}') is null from (select pg_temp.c('A','resume_repeat', jsonb_build_object('client_request_id','p10','item_id',pg_temp.id('rep')))) t(x);
reset role;
update public.muse_tokens set write_calls = 0, window_calls = 0;
set role anon;
select 'series', pg_temp.st(x), x #>> '{body,data,item,kind}', x #>> '{body,data,repeat,unit}', x #>> '{body,data,repeat,end_count}' from (select pg_temp.c('A','create_appointment_series', jsonb_build_object('client_request_id','p11','every',1,'unit','week','count',3,'fields',jsonb_build_object('title','S2 series','domain_id',(select dh from dm),'starts_at','2030-02-01T16:00:00+02:00')))) t(x);

\echo ---- Google Calendar and feed
select 'not connected', pg_temp.st(pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g0','item_id',pg_temp.id('dated'),'on',true)));
reset role;
update public.muse_tokens set write_calls = 0, window_calls = 0;
insert into public.google_links (household_id, refresh_token) select h, 'test' from ids;
set role anon;
select 'mark dated (no reminder)', pg_temp.st(x), x #>> '{body,data,google,in_calendar}', x #>> '{body,data,reminders,0,rule}', x #>> '{body,data,reminders,0,at_time}' from (select pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g1','item_id',pg_temp.id('dated'),'on',true))) t(x);
insert into r select 'dated2', to_jsonb(pg_temp.mk('S2 dated two', '{"time_mode":"scheduled","due_date":"2030-03-02"}'));
select 'mark dated, no reminders: 09:00 on the day', pg_temp.st(x), x #>> '{body,data,google,in_calendar}', x #>> '{body,data,reminders,0,rule}', x #>> '{body,data,reminders,0,at_time}', x #>> '{body,data,item,due_date}' from (select pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g1b','item_id',pg_temp.id('dated2'),'on',true))) t(x);
select 'mark timed', x #>> '{body,data,google,in_calendar}', jsonb_array_length(x #> '{body,data,reminders}') from (select pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g2','item_id',pg_temp.id('timed'),'on',true))) t(x);
reset role;
delete from public.item_reminders where item_id = (select pg_temp.id('loose')::uuid);
set role anon;
select 'mark without day', pg_temp.st(pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g3','item_id',pg_temp.id('loose'),'on',true)));
select 'mark personal', pg_temp.st(pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g4','item_id',pg_temp.id('mine'),'on',true)));
select 'unmark dated', x #>> '{body,data,google,in_calendar}', x #>> '{body,data,google,choice}', jsonb_array_length(x #> '{body,data,reminders}') from (select pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g5','item_id',pg_temp.id('dated'),'on',false))) t(x);
insert into r select 'appt', to_jsonb((pg_temp.c('A','create_item', jsonb_build_object('client_request_id','g6','kind','appointment','fields',jsonb_build_object('title','S2 appt','domain_id',(select dh from dm),'starts_at','2030-02-02T09:00:00+02:00'))) #>> '{body,data,item,id}'));
reset role;
update public.muse_tokens set write_calls = 0, window_calls = 0;
set role anon;
select 'appointment in by default', pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('appt'))) #>> '{body,data,google,in_calendar}';
select 'appointment out', x #>> '{body,data,google,in_calendar}', x #>> '{body,data,google,choice}' from (select pg_temp.c('A','set_google_calendar', jsonb_build_object('client_request_id','g7','item_id',pg_temp.id('appt'),'on',false))) t(x);
select 'undo it', pg_temp.st(pg_temp.c('A','undo_action','{"client_request_id":"g8","last":true}')), pg_temp.c('A','get_item', jsonb_build_object('id',pg_temp.id('appt'))) #>> '{body,data,google,in_calendar}';
select 'feed on', pg_temp.c('A','set_calendar_feed', jsonb_build_object('client_request_id','f1','item_id',pg_temp.id('dated'),'on',true)) #>> '{body,data,in_calendar_feed}', pg_temp.c('B','get_item', jsonb_build_object('id',pg_temp.id('dated'))) #>> '{body,data,in_calendar_feed}';
select 'feed off', pg_temp.c('A','set_calendar_feed', jsonb_build_object('client_request_id','f2','item_id',pg_temp.id('dated'),'on',false)) #>> '{body,data,in_calendar_feed}';
select 'read token cannot', pg_temp.st(public.muse_call(null, 'snooze_reminder', '{}'));
reset role;
select 'history sources', string_agg(distinct source, ','), count(distinct txid) from public.activity_log where token_id in (select id from public.muse_tokens where name like 's2 %');
