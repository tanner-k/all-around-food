-- Only the task-owned disposable database; no hosted project or source template.
\set disposable NO
\getenv disposable AAF_TEST_DISPOSABLE_PROJECT
select 1 / case when :'disposable' = 'YES' and current_database() = 'aaf_sync_task1' then 1 else 0 end;
\set owner NO
\getenv owner AAF_TEST_OWNER_ID
begin;
select set_config('app.test.owner', :'owner', true);
insert into app_private.import_owner(singleton,user_id) values(true, :'owner'::uuid)
  on conflict(singleton) do update set user_id=excluded.user_id;
select set_config('app.test.token', app_private.issue_share_token('test phone'), true);
select set_config('app.test.revoked', app_private.issue_share_token('old phone'), true);
update app_private.share_tokens set revoked_at = now() where label = 'old phone';

-- Link identity: tracking parameters, mobile hosts and profile prefixes collapse.
do $$
declare c record;
begin
  for c in select * from (values
    ('https://www.instagram.com/reel/DAbc-12_x/?igsh=MWQ1ZGUxMzBkMA==', 'instagram:DAbc-12_x', 'https://www.instagram.com/reel/DAbc-12_x/'),
    ('https://instagram.com/p/DAbc-12_x', 'instagram:DAbc-12_x', 'https://www.instagram.com/p/DAbc-12_x/'),
    ('https://m.instagram.com/chef.name/reel/DAbc-12_x/', 'instagram:DAbc-12_x', 'https://www.instagram.com/reel/DAbc-12_x/'),
    ('https://www.instagram.com/reels/DAbc-12_x/', 'instagram:DAbc-12_x', 'https://www.instagram.com/reel/DAbc-12_x/'),
    ('https://www.tiktok.com/@cook/video/7301234567890123456?is_from_webapp=1&sender_device=pc', 'tiktok:7301234567890123456', 'https://www.tiktok.com/@cook/video/7301234567890123456'),
    ('https://vm.tiktok.com/ZMabc123/', 'vm.tiktok.com/ZMabc123', 'https://vm.tiktok.com/ZMabc123/'),
    ('https://WWW.Example.com/Recipes/Soup/?utm_source=x#jump', 'example.com/Recipes/Soup', 'https://WWW.Example.com/Recipes/Soup/?utm_source=x#jump')
  ) as t(url, want_key, want_clean) loop
    if app_private.import_source_key(c.url) is distinct from c.want_key
      then raise exception 'key for % was %', c.url, app_private.import_source_key(c.url); end if;
    if app_private.share_clean_url(c.url) is distinct from c.want_clean
      then raise exception 'clean url for % was %', c.url, app_private.share_clean_url(c.url); end if;
  end loop;
  if app_private.import_source_key('not a link') is not null then raise exception 'non-link got a key'; end if;
  if app_private.share_extract_url('Look at this https://www.instagram.com/reel/DAbc-12_x/ so good')
    <> 'https://www.instagram.com/reel/DAbc-12_x/' then raise exception 'link not found in shared text'; end if;
end $$;

-- A library recipe imported before share links existed.
insert into app_private.library_sync_heads(owner_id) values(:'owner'::uuid) on conflict do nothing;
insert into public.library_records(owner_id,kind,entity_id,schema_version,revision,payload,deleted,updated_at)
values(:'owner'::uuid,'recipe','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',1,1,
  $recipe${"id":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","title":"Soup","description":null,"source_url":"https://www.example.com/recipes/old-soup?ref=feed","source_attribution":null,"prep_time_min":null,"cook_time_min":null,"total_time_min":null,"servings":2,"yield_text":null,"ingredients":[{"name":"water","quantity":{"value":1,"unit":"cup","as_written":"1 cup"},"preparation":null,"optional":false,"group":null,"notes":null}],"steps":[{"order":1,"instruction":"Boil.","duration_min":null,"temperature_f":null}],"cuisine":null,"course":null,"difficulty":null,"nutrition":null,"notes":null,"storage_instructions":null,"parse_confidence":null,"created_at":"2026-09-25T00:00:00Z"}$recipe$::jsonb,
  false, now());

-- The shortcut calls with only the anon key: no signed-in user.
set local role anon;
select set_config('request.jwt.claim.role','anon',true);
do $$
declare r jsonb; r2 jsonb; first_id text;
begin
  begin
    perform public.enqueue_shared_import('wrong', 'https://www.instagram.com/reel/DAbc-12_x/');
    raise exception 'wrong token accepted';
  exception when insufficient_privilege then null; end;
  begin
    perform public.enqueue_shared_import(current_setting('app.test.revoked'), 'https://www.instagram.com/reel/DAbc-12_x/');
    raise exception 'revoked token accepted';
  exception when insufficient_privilege then null; end;
  begin
    perform public.enqueue_shared_import(current_setting('app.test.token'), 'just words');
    raise exception 'text without a link accepted';
  exception when invalid_parameter_value then null; end;

  r := public.enqueue_shared_import(current_setting('app.test.token'),
    'Look at this https://www.instagram.com/reel/DAbc-12_x/?igsh=abc so good');
  if r->>'status' <> 'queued' or r->>'kind' <> 'video' then raise exception 'first share not queued: %', r; end if;
  first_id := r->>'id';
  perform set_config('app.test.first', first_id, true);

  r2 := public.enqueue_shared_import(current_setting('app.test.token'), 'https://m.instagram.com/p/DAbc-12_x/?utm_source=ig');
  if r2->>'status' <> 'already_seen' or r2->>'id' <> first_id then raise exception 'repeat not skipped: %', r2; end if;

  r := public.enqueue_shared_import(current_setting('app.test.token'), 'https://example.com/recipes/old-soup/');
  if r->>'status' <> 'already_seen' or r->>'id' <> 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
    then raise exception 'library recipe not recognised: %', r; end if;

  r := public.enqueue_shared_import(current_setting('app.test.token'), 'https://www.example.com/recipes/new-stew');
  if r->>'status' <> 'queued' or r->>'kind' <> 'url' then raise exception 'website not queued: %', r; end if;
end $$;
reset role;

do $$ begin
  if not exists(select 1 from public.parse_jobs where id = current_setting('app.test.first')
      and user_id = current_setting('app.test.owner')::uuid and kind = 'video' and status = 'pending'
      and source_url = 'https://www.instagram.com/reel/DAbc-12_x/')
  then raise exception 'queued row is not a normal owner video job'; end if;
  if (select count(*) from public.parse_jobs where source_url like '%instagram%') <> 1
  then raise exception 'repeat created a second job'; end if;
  if (select last_used_at from app_private.share_tokens where label = 'test phone') is null
  then raise exception 'token use not recorded'; end if;
end $$;

-- A failed import can be retried by sharing again.
update public.parse_jobs set status = 'error', error = 'blocked', attempts = 3
  where id = current_setting('app.test.first');
set local role anon;
select set_config('request.jwt.claim.role','anon',true);
do $$ declare r jsonb; begin
  r := public.enqueue_shared_import(current_setting('app.test.token'), 'https://www.instagram.com/reel/DAbc-12_x/');
  if r->>'status' <> 'queued' or r->>'id' = current_setting('app.test.first')
  then raise exception 'failed import not retried: %', r; end if;
end $$;
reset role;

-- The worker claims a shared job like any other.
set local role service_role;
select set_config('request.jwt.claim.role','service_role',true);
do $$ declare claimed boolean := false; begin
  -- claim_parse_jobs hands out one job per call; both shared jobs are pending.
  for i in 1..2 loop
    claimed := claimed or exists(select 1 from public.claim_parse_jobs(1) where kind = 'video'
      and source_url = 'https://www.instagram.com/reel/DAbc-12_x/');
  end loop;
  if not claimed then raise exception 'worker could not claim the shared job'; end if;
end $$;
reset role;

-- A daily cap stops a runaway sender.
insert into app_private.shared_import_sources(owner_id, source_key, job_id, queued)
  select :'owner'::uuid, 'example.com/bulk/' || g, null, true from generate_series(1, 50) g;
set local role anon;
select set_config('request.jwt.claim.role','anon',true);
do $$ declare r jsonb; begin
  r := public.enqueue_shared_import(current_setting('app.test.token'), 'https://www.example.com/recipes/one-more');
  if r->>'status' <> 'daily_limit' then raise exception 'daily cap not applied: %', r; end if;
  begin
    perform 1 from app_private.share_tokens;
    raise exception 'anon can read share tokens';
  exception when insufficient_privilege then null; end;
end $$;
reset role;
rollback;
