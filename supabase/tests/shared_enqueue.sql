-- Run with psql -v ON_ERROR_STOP=1 -f. Before the migration this exercises
-- upgrade/backfill in a rolled-back transaction. Afterwards it tests triggers.
\set disposable NO
\getenv disposable AAF_TEST_DISPOSABLE_PROJECT
select 1 / case when :'disposable' = 'YES' and current_database() = 'aaf_sync_task1' then 1 else 0 end;
\set owner NO
\getenv owner AAF_TEST_OWNER_ID
begin;
set local plpgsql.check_asserts = on;
set local timezone = 'Pacific/Kiritimati';
insert into app_private.import_owner(singleton,user_id) values(true, :'owner'::uuid)
  on conflict(singleton) do update set user_id=excluded.user_id;
select set_config('app.test.owner', :'owner', true);

-- Existing sources include a cleaned job with a surviving result, and library
-- records with arbitrary local IDs that cannot be treated as queue IDs.
insert into public.parse_jobs(id,user_id,kind,source_url,result_recipe_json) values
  ('10101010-1111-4111-8111-111111111111', :'owner','video','https://instagram.com/reel/Legacy/?t=1',null),
  ('10101010-1111-4111-8111-222222222222', :'owner','url',null,'{"source_url":"https://instagram.com/p/Result"}'),
  ('10101010-1111-4111-8111-333333333333', :'owner','text','https://instagram.com/p/Ignored',null);
insert into public.library_records values
  (:'owner','recipe','local-a',1,1,'{"source_url":"https://instagram.com/p/Saved"}',false,now()),
  (:'owner','draft','local-b',1,1,'{"recipe":{"source_url":"https://instagram.com/p/Draft"}}',false,now()),
  (gen_random_uuid(),'recipe','local-c',1,1,'{"source_url":"https://instagram.com/p/Other"}',false,now());
-- A deleted recipe can survive solely in the immutable change journal.
select to_regclass('app_private.shared_import_access') is null as seed_history \gset
\if :seed_history
insert into app_private.library_change_batches values
  (:'owner',987654,'[{"kind":"recipe","payload":{"source_url":"https://instagram.com/p/JournalOnly"}}]');
\ir ../migrations/20261210184124_shared_import_enqueue.sql
do $$ begin
  assert exists(select from app_private.shared_import_sources where source_identity='instagram:JournalOnly');
end $$;
\endif

do $$ declare r text; t regclass; begin
  foreach r in array array['anon','authenticated','service_role'] loop
    assert not has_schema_privilege(r,'app_private','usage');
    foreach t in array array['app_private.shared_import_access'::regclass,
                             'app_private.shared_import_sources'::regclass] loop
      assert not has_table_privilege(r,t,'select,insert,update,delete,truncate');
      assert (select relrowsecurity from pg_class where oid=t);
    end loop;
    assert has_function_privilege(r,'public.check_shared_import_token()','execute') = (r='anon');
    assert has_function_privilege(r,'public.enqueue_shared_import(text)','execute') = (r='anon');
  end loop;
  assert not public.check_shared_import_token();
  perform set_config('request.headers',jsonb_build_object('x-import-token',repeat('A',43))::text,true);
  assert not public.check_shared_import_token();
  assert public.enqueue_shared_import(null) = '{"status":"unauthorized"}'::jsonb;
end $$;

-- Fixed dummy credentials only in the disposable database.
insert into app_private.shared_import_access(owner_id,token_hash,enabled,daily_limit)
values(:'owner',sha256(convert_to(repeat('A',43),'UTF8')),true,2);
set local role anon;
do $$ declare token text; begin
  begin
    perform 1 from app_private.shared_import_access;
    raise exception 'anon read private access';
  exception when insufficient_privilege then null; end;
  foreach token in array array[null,'',repeat('A',42),repeat('A',44),repeat('B',43)] loop
    perform set_config('request.headers',jsonb_build_object('x-import-token',token)::text,true);
    assert public.check_shared_import_token() is false;
    assert public.enqueue_shared_import('https://instagram.com/p/Test')->>'status'='unauthorized';
  end loop;
  perform set_config('request.headers',jsonb_build_object('x-import-token',repeat('A',43))::text,true);
  assert public.check_shared_import_token();
end $$;
reset role;
do $$ begin
  update app_private.shared_import_access set enabled=false;
  assert not public.check_shared_import_token();
  assert public.enqueue_shared_import(null)->>'status'='unauthorized';
  update app_private.shared_import_access set enabled=true,token_hash=sha256(convert_to(repeat('B',42)||'A','UTF8'));
  assert not public.check_shared_import_token();
  assert public.enqueue_shared_import(null)->>'status'='unauthorized';
  perform set_config('request.headers',jsonb_build_object('x-import-token',repeat('B',42)||'A')::text,true);
  update app_private.import_owner set user_id=gen_random_uuid();
  assert not public.check_shared_import_token();
  assert public.enqueue_shared_import(null)->>'status'='unauthorized';
  delete from app_private.import_owner;
  assert not public.check_shared_import_token();
  assert public.enqueue_shared_import(null)->>'status'='unauthorized';
  insert into app_private.import_owner(user_id) values(current_setting('app.test.owner')::uuid);
  assert public.check_shared_import_token();
end $$;

set local role anon;
do $$ declare url text; begin
  foreach url in array array[null,'','http://instagram.com/p/x','https://instagram.com.evil/p/x',
    'https://foo.instagram.com/p/x','https://instagram.com:443/p/x','https://x@instagram.com/p/x',
    'https://instagram.com/P/x','https://instagram.com/p/../p/x','https://instagram.com/p/a%2fb',
    'https://instagram.com/p/x?bad=%c2%85',U&'https://instagram.com/p/x#\00a0',
    'https://instagram.com/p/x\y','https://instagram.com/p/x?bad space','https://instagram.com/p/x#%0a',
    E'https://instagram.com/p/x?\n','https://instagram.com/p/'||repeat('x',65),
    'https://instagram.com/p/x?'||repeat('t',4096),'https://vm.tiktok.com/X/',
    'https://tiktok.com/@x/video/1a','https://tiktok.com/@x/video/'||repeat('1',31)] loop
    assert public.enqueue_shared_import(url)='{"status":"invalid"}'::jsonb, 'invalid URL accepted';
  end loop;
  foreach url in array array['Legacy','Result','Saved','Draft'] loop
    assert public.enqueue_shared_import('https://instagram.com/p/'||url)->>'status'='already_seen',url;
  end loop;
end $$;
reset role;

-- Source edits, tombstones and physical cleanup cannot erase history.
update public.library_records set payload='{"source_url":"https://instagram.com/p/Edited"}' where entity_id='local-a';
update public.library_records set deleted=true,payload=null where entity_id='local-a';
delete from public.library_records where entity_id='local-b';
delete from public.parse_jobs where id='10101010-1111-4111-8111-111111111111';
do $$ begin
  assert public.enqueue_shared_import('https://instagram.com/p/Legacy')->>'job_id'='10101010-1111-4111-8111-111111111111';
  assert public.enqueue_shared_import('https://instagram.com/p/Edited')->>'status'='already_seen';
  assert public.enqueue_shared_import('https://instagram.com/p/Draft')='{"status":"already_seen"}'::jsonb;
  assert not exists(select from app_private.shared_import_sources where owner_id=public.import_owner_uid()
    and source_identity in ('instagram:Ignored','instagram:Other'));
  assert (select accepted_count=0 from app_private.shared_import_access where owner_id=public.import_owner_uid());
end $$;

-- Reject the actual queue write and ensure no phantom reservation or charge.
create function pg_temp.reject_job() returns trigger language plpgsql as $$
begin raise check_violation; end $$;
create trigger reject_job before insert on public.parse_jobs for each row execute function pg_temp.reject_job();
do $$ begin
  begin
    perform public.enqueue_shared_import('https://instagram.com/p/legacy');
    raise exception 'queue failure was swallowed';
  exception when check_violation then null; end;
  assert not exists(select from app_private.shared_import_sources where source_identity='instagram:legacy');
  assert (select accepted_count=0 from app_private.shared_import_access where owner_id=public.import_owner_uid());
end $$;
drop trigger reject_job on public.parse_jobs;

set local role anon;
do $$ declare result jsonb; begin
  result := public.enqueue_shared_import('HTTPS://Instagram.COM/reel/legacy/?tracking=yes#here');
  assert result->>'status'='queued';
  perform set_config('app.test.job',result->>'job_id',true);
  assert public.enqueue_shared_import('https://m.tiktok.com/@a.b/video/123/?x=1')->>'status'='queued';
  assert public.enqueue_shared_import('https://www.tiktok.com/@renamed/video/123')->>'status'='already_seen';
  result := public.enqueue_shared_import('https://instagram.com/p/Other');
  assert result->>'status'='rate_limited' and (result->>'retry_after')::int between 1 and 86400;
end $$;
reset role;
do $$ begin
  assert exists(select from public.parse_jobs where id=current_setting('app.test.job') and user_id=public.import_owner_uid()
    and kind='video' and status='pending' and attempts=0 and source_url='https://www.instagram.com/p/legacy/');
  assert exists(select from public.parse_jobs where source_url='https://www.tiktok.com/@a.b/video/123');
  assert (select accepted_count=2 and accepted_day=(clock_timestamp() at time zone 'UTC')::date
    from app_private.shared_import_access where owner_id=public.import_owner_uid());
  update public.parse_jobs set status='error',attempts=3 where id=current_setting('app.test.job');
  assert public.enqueue_shared_import('https://instagram.com/p/legacy')->>'status'='already_seen';
  assert exists(select from public.parse_jobs where id=current_setting('app.test.job') and status='error' and attempts=3);
  update app_private.shared_import_access set accepted_day=accepted_day-1;
  assert public.enqueue_shared_import('https://instagram.com/p/Other')->>'status'='queued';
  assert (select accepted_count=1 from app_private.shared_import_access where owner_id=public.import_owner_uid());
end $$;

-- Deliberate browser imports keep their own UUID, including retries of seen links.
set local role authenticated;
select set_config('request.jwt.claim.sub', :'owner',true);
select set_config('request.jwt.claim.role','authenticated',true);
insert into public.parse_jobs(id,user_id,kind,source_url) values
 ('10101010-1111-4111-8111-444444444444', :'owner','video','https://instagram.com/p/legacy'),
 ('10101010-1111-4111-8111-555555555555', :'owner','video','https://instagram.com/p/Browser');
reset role;
do $$ begin
  assert exists(select from public.parse_jobs where id='10101010-1111-4111-8111-444444444444');
  assert public.enqueue_shared_import('https://instagram.com/p/legacy')->>'job_id'=current_setting('app.test.job');
  assert public.enqueue_shared_import('https://instagram.com/reel/Browser')->>'job_id'='10101010-1111-4111-8111-555555555555';
end $$;
-- Expiry and eventual queue deletion must not enable a silent retry.
update public.parse_jobs set expires_at=clock_timestamp()-interval '1 day'
  where id=current_setting('app.test.job');
set local role service_role;
select set_config('request.jwt.claim.role','service_role',true);
select * from public.cleanup_import_jobs();
reset role;
update public.parse_jobs set expires_at=clock_timestamp()-interval '1 day'
  where id=current_setting('app.test.job');
set local role service_role;
select * from public.cleanup_import_jobs();
reset role;
do $$ begin
  assert not exists(select from public.parse_jobs where id=current_setting('app.test.job'));
  assert public.enqueue_shared_import('https://instagram.com/p/legacy')->>'job_id'=current_setting('app.test.job');
end $$;

-- A newly shared video must still publish through the existing worker RPC.
-- Simulate its live lease, acknowledge, clean the queue and discard the draft.
update public.parse_jobs set status='processing',attempts=1,
  claim_token='10101010-1111-4111-8111-666666666666',lease_until=clock_timestamp()+interval '5 minutes'
  where user_id=:'owner' and source_url='https://www.tiktok.com/@a.b/video/123'
  returning id as published_id \gset
set local role service_role;
select set_config('request.jwt.claim.role','service_role',true);
select public.finish_import_job(:'published_id','10101010-1111-4111-8111-666666666666',
  $recipe${"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","title":"Toast","description":null,"source_url":null,"source_attribution":null,"prep_time_min":null,"cook_time_min":null,"total_time_min":null,"servings":1,"yield_text":null,"ingredients":[{"name":"bread","quantity":{"value":1,"unit":"slice","as_written":"1 slice"},"preparation":null,"optional":false,"group":null,"notes":null}],"steps":[{"order":1,"instruction":"Toast.","duration_min":null,"temperature_f":null}],"cuisine":null,"course":null,"difficulty":null,"nutrition":null,"notes":null,"storage_instructions":null,"parse_confidence":null,"created_at":"2026-09-25T00:00:00Z"}$recipe$::jsonb ||
  jsonb_build_object('id',:'published_id','source_url','https://instagram.com/p/Published'));
reset role;
set local role authenticated;
select set_config('request.jwt.claim.role','authenticated',true);
select public.ack_import_job(:'published_id');
reset role;
set local role service_role;
select set_config('request.jwt.claim.role','service_role',true);
select * from public.cleanup_import_jobs();
reset role;
select set_config('app.test.published',:'published_id',true);
do $$ begin
  assert exists(select from public.parse_jobs where id=current_setting('app.test.published')
    and source_url is null and result_recipe_json is null);
  update public.library_records set deleted=true,payload=null where kind='draft'
    and entity_id=current_setting('app.test.published') and payload#>>'{recipe,source_url}'='https://instagram.com/p/Published';
  assert found;
  assert public.enqueue_shared_import('https://instagram.com/p/Published')->>'status'='already_seen';
  assert public.enqueue_shared_import('https://tiktok.com/@other/video/123')->>'status'='already_seen';
end $$;
rollback;
