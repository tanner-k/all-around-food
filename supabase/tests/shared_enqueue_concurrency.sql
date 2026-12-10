-- Run after the migration on a fresh disposable fixture. dblink sees commits.
\set disposable NO
\getenv disposable AAF_TEST_DISPOSABLE_PROJECT
select 1 / case when :'disposable' = 'YES' and current_database() = 'aaf_sync_task1' then 1 else 0 end;
\set owner NO
\getenv owner AAF_TEST_OWNER_ID
set plpgsql.check_asserts = on;
create extension if not exists dblink;
insert into app_private.import_owner(singleton,user_id) values(true, :'owner'::uuid)
  on conflict(singleton) do update set user_id=excluded.user_id;
insert into app_private.shared_import_access(owner_id,token_hash,enabled,daily_limit)
values(:'owner',sha256(convert_to(repeat('A',43),'UTF8')),true,2);
select set_config('request.headers',jsonb_build_object('x-import-token',repeat('A',43))::text,false);
select dblink_connect('sender','dbname='||current_database()||' user=postgres');
select dblink_exec('sender','set statement_timeout = ''10s''');
select dblink_exec('sender',format('set request.headers = %L',current_setting('request.headers')));
select dblink_exec('sender','set role anon');

-- Prove the contender actually overlaps each transaction. A busy socket alone
-- is insufficient because its query may not have reached the database yet.
create function pg_temp.wait_for_contender() returns void language plpgsql as $$
begin
  for attempt in 1..200 loop
    if exists(select from pg_stat_activity where pg_backend_pid()=any(pg_blocking_pids(pid))) then
      return;
    end if;
    perform pg_stat_clear_snapshot();
    perform pg_sleep(0.01);
  end loop;
  raise exception 'sender never blocked on this transaction';
end $$;
create function pg_temp.expect_response(expected text) returns void language plpgsql as $$
declare response jsonb;
begin
  select result into strict response from dblink_get_result('sender') as x(result jsonb);
  assert response->>'status'=expected,format('expected %s, got %s',expected,response);
  perform * from dblink_get_result('sender') as x(result jsonb);
end $$;

begin;
do $$ begin assert public.enqueue_shared_import('https://instagram.com/p/RaceA')->>'status'='queued'; end $$;
select dblink_send_query('sender',$q$select public.enqueue_shared_import('https://instagram.com/reel/RaceA/?x')$q$);
select pg_temp.wait_for_contender();
commit;
select pg_temp.expect_response('already_seen');

begin;
do $$ begin assert public.enqueue_shared_import('https://instagram.com/p/RaceB')->>'status'='queued'; end $$;
select dblink_send_query('sender',$q$select public.enqueue_shared_import('https://instagram.com/p/RaceC')$q$);
select pg_temp.wait_for_contender();
commit;
select pg_temp.expect_response('rate_limited');
do $$ begin
  assert (select count(*)=2 from public.parse_jobs where source_url like 'https://www.instagram.com/p/Race%');
  assert (select accepted_count=2 from app_private.shared_import_access where owner_id=public.import_owner_uid());
  assert not exists(select from app_private.shared_import_sources where source_identity='instagram:RaceC');
end $$;

-- Concurrent manual registration wins even at quota. The unique identity,
-- independent of the access lock, must settle before deciding the outcome.
begin;
insert into public.parse_jobs(user_id,kind,source_url) values(:'owner','video','https://instagram.com/p/RaceD');
select dblink_send_query('sender',$q$select public.enqueue_shared_import('https://instagram.com/p/RaceD')$q$);
select pg_temp.wait_for_contender();
commit;
select pg_temp.expect_response('already_seen');

-- A concurrent owner switch fences an otherwise valid token.
begin;
update app_private.import_owner set user_id=gen_random_uuid();
select dblink_send_query('sender',$q$select public.enqueue_shared_import('https://instagram.com/p/RaceA')$q$);
select pg_temp.wait_for_contender();
commit;
select pg_temp.expect_response('unauthorized');
update app_private.import_owner set user_id=:'owner';

-- A previously valid token loses authorization while waiting for revocation.
begin;
update app_private.shared_import_access set enabled=false where owner_id=:'owner';
select dblink_send_query('sender',$q$select public.enqueue_shared_import('https://instagram.com/p/RaceA')$q$);
select pg_temp.wait_for_contender();
commit;
select pg_temp.expect_response('unauthorized');
select dblink_disconnect('sender');

delete from public.parse_jobs where user_id=:'owner' and source_url in
 ('https://www.instagram.com/p/RaceA/','https://www.instagram.com/p/RaceB/','https://instagram.com/p/RaceD');
delete from app_private.shared_import_sources where owner_id=:'owner'
  and source_identity in ('instagram:RaceA','instagram:RaceB','instagram:RaceD');
delete from app_private.shared_import_access where owner_id=:'owner';
