-- Shared links use a separate, revocable credential. Keep only its SHA-256
-- digest. Rotating it in place preserves the UTC admission counter.
create table app_private.shared_import_access (
  owner_id uuid primary key,
  token_hash bytea not null check (octet_length(token_hash)=32),
  enabled boolean not null default false,
  daily_limit int not null default 50 check (daily_limit between 1 and 1000),
  accepted_day date,
  accepted_count int not null default 0 check (accepted_count >= 0)
);

-- History survives queue cleanup, recipe deletion, and credential removal.
-- A library ID alone is not evidence that a particular queue job existed.
create table app_private.shared_import_sources (
  owner_id uuid not null,
  source_identity text collate "C" not null,
  canonical_url text not null,
  job_id text,
  first_seen_at timestamptz not null default clock_timestamp(),
  primary key (owner_id,source_identity)
);
alter table app_private.shared_import_access enable row level security;
alter table app_private.shared_import_sources enable row level security;
revoke all on schema app_private from public,anon,authenticated,service_role;
revoke all on app_private.shared_import_access,app_private.shared_import_sources
  from public,anon,authenticated,service_role;

-- Parse the raw authority and path before any URL library could normalize
-- credentials, ports, encoded separators or dot segments. Only the authority
-- folds case. The discarded suffix must still be free of controls/whitespace.
create function app_private.shared_import_source(p_url text)
returns table(source_identity text,canonical_url text)
language plpgsql immutable strict set search_path = '' as $$
declare parts text[]; authority text; path_match text[];
begin
  if length(p_url)>4096 or strpos(p_url,chr(92))>0
    or p_url collate "C" ~ U&'[\0001-\0020\007F-\00A0\1680\2000-\200A\2028\2029\202F\205F\3000\FEFF]'
    or p_url collate "C" ~* '%([01][0-9a-f]|7f|c2%[89][0-9a-f])'
  then return; end if;
  parts := regexp_match(p_url collate "C",'^([A-Za-z]+://[A-Za-z.]+)(/[^?#]*)(?:[?#].*)?$');
  authority := lower(parts[1] collate "C");
  if authority in ('https://instagram.com','https://www.instagram.com') then
    path_match := regexp_match(parts[2] collate "C",'^/(?:p|reel)/([A-Za-z0-9_-]{1,64})/?$');
    if path_match is not null then
      return query select 'instagram:'||path_match[1],'https://www.instagram.com/p/'||path_match[1]||'/';
    end if;
  elsif authority in ('https://tiktok.com','https://www.tiktok.com','https://m.tiktok.com') then
    path_match := regexp_match(parts[2] collate "C",'^/@([A-Za-z0-9_.]{1,64})/video/([0-9]{1,30})/?$');
    if path_match is not null then
      return query select 'tiktok:'||path_match[2],'https://www.tiktok.com/@'||path_match[1]||'/video/'||path_match[2];
    end if;
  end if;
end $$;

create function app_private.library_source_url(p_kind text,p_payload jsonb)
returns text language sql immutable strict set search_path = '' as $$
  select case p_kind when 'recipe' then p_payload->>'source_url'
                     when 'draft' then p_payload#>>'{recipe,source_url}' end
$$;

-- The unique key coordinates browser writes and admission, even before
-- provisioning. Never wait on access/owner locks while holding a job or
-- library row (bulk cleanup and worker publication can overlap).
create function app_private.remember_shared_source(p_owner uuid,p_url text,p_job text)
returns void language sql set search_path = '' as $$
  insert into app_private.shared_import_sources(owner_id,source_identity,canonical_url,job_id)
    select p_owner,source_identity,canonical_url,p_job from app_private.shared_import_source(p_url)
    on conflict do nothing
$$;

create function app_private.remember_library_sources()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op <> 'INSERT' and not old.deleted and old.kind in ('recipe','draft') then
    perform app_private.remember_shared_source(old.owner_id,app_private.library_source_url(old.kind,old.payload),null);
  end if;
  if tg_op <> 'DELETE' and not new.deleted and new.kind in ('recipe','draft') then
    perform app_private.remember_shared_source(new.owner_id,app_private.library_source_url(new.kind,new.payload),null);
  end if;
  return null;
end $$;

create function app_private.remember_job_sources()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op <> 'INSERT' and old.kind in ('video','url') then
    perform app_private.remember_shared_source(old.user_id,old.source_url,old.id);
    perform app_private.remember_shared_source(old.user_id,old.result_recipe_json->>'source_url',old.id);
  end if;
  if tg_op <> 'DELETE' and new.kind in ('video','url') then
    perform app_private.remember_shared_source(new.user_id,new.source_url,new.id);
    perform app_private.remember_shared_source(new.user_id,new.result_recipe_json->>'source_url',new.id);
  end if;
  return null;
end $$;

revoke all on function app_private.shared_import_source(text),app_private.library_source_url(text,jsonb),
  app_private.remember_shared_source(uuid,text,text),app_private.remember_library_sources(),
  app_private.remember_job_sources() from public,anon,authenticated,service_role;

create trigger remember_library_sources
  after insert or update of owner_id,kind,payload,deleted or delete on public.library_records
  for each row execute function app_private.remember_library_sources();
create trigger remember_job_sources
  after insert or update of user_id,kind,source_url,result_recipe_json or delete on public.parse_jobs
  for each row execute function app_private.remember_job_sources();

-- Seed after installing capture. Prefer the oldest surviving job ID, then
-- current library data, then historical versions (including deleted recipes).
insert into app_private.shared_import_sources(owner_id,source_identity,canonical_url,job_id)
  select j.user_id,s.source_identity,s.canonical_url,j.id
  from public.parse_jobs j
  cross join lateral (values(j.source_url),(j.result_recipe_json->>'source_url')) u(url)
  cross join lateral app_private.shared_import_source(u.url) s
  where j.kind in ('video','url')
  order by j.created_at,j.id,s.canonical_url
  on conflict do nothing;
insert into app_private.shared_import_sources(owner_id,source_identity,canonical_url)
  select r.owner_id,s.source_identity,s.canonical_url
  from public.library_records r
  cross join lateral app_private.shared_import_source(app_private.library_source_url(r.kind,r.payload)) s
  where not r.deleted and r.kind in ('recipe','draft')
  order by r.revision,r.entity_id
  on conflict do nothing;
insert into app_private.shared_import_sources(owner_id,source_identity,canonical_url)
  select b.owner_id,s.source_identity,s.canonical_url
  from app_private.library_change_batches b
  cross join lateral jsonb_array_elements(b.records) as r(item)
  cross join lateral app_private.shared_import_source(
    app_private.library_source_url(r.item->>'kind',r.item->'payload')) s
  where r.item->>'kind' in ('recipe','draft')
  order by b.revision
  on conflict do nothing;

create function app_private.shared_import_token_hash()
returns bytea language plpgsql stable set search_path = '' as $$
declare token jsonb;
begin
  token := nullif(current_setting('request.headers',true),'')::jsonb->'x-import-token';
  if jsonb_typeof(token)='string' and (token#>>'{}') collate "C" ~ '^[A-Za-z0-9_-]{43}$' then
    return sha256(convert_to(token#>>'{}','UTF8'));
  end if;
  return null;
exception when invalid_text_representation then return null;
end $$;
revoke all on function app_private.shared_import_token_hash() from public,anon,authenticated,service_role;

-- Read-only preflight before following a short link. Admission always checks
-- again under locks, even if a caller bypasses the Edge Function entirely.
create function public.check_shared_import_token()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select from app_private.shared_import_access
    where owner_id=public.import_owner_uid() and enabled and token_hash=app_private.shared_import_token_hash())
$$;

create function public.enqueue_shared_import(p_url text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_owner uuid;
  v_access app_private.shared_import_access;
  v_source record;
  v_job text;
  v_now timestamp;
  v_count int;
begin
  -- Operators changing both rows must use this same order. FOR SHARE fences
  -- owner switches. FOR UPDATE rechecks authorization after rotation/revocation.
  select user_id into v_owner from app_private.import_owner
    where singleton and user_id=public.import_owner_uid() for share;
  select * into v_access from app_private.shared_import_access
    where owner_id=v_owner and enabled and token_hash=app_private.shared_import_token_hash() for update;
  if not found then return '{"status":"unauthorized"}'; end if;

  select * into v_source from app_private.shared_import_source(p_url);
  if not found then return '{"status":"invalid"}'; end if;

  v_job := gen_random_uuid()::text;
  insert into app_private.shared_import_sources(owner_id,source_identity,canonical_url,job_id)
    values(v_owner,v_source.source_identity,v_source.canonical_url,v_job)
    on conflict do nothing returning job_id into v_job;
  if not found then
    select job_id into strict v_job from app_private.shared_import_sources
      where owner_id=v_owner and source_identity=v_source.source_identity;
    return jsonb_strip_nulls(jsonb_build_object('status','already_seen','job_id',v_job));
  end if;

  -- Sample UTC after *both* access and identity waits. Release only our own
  -- uncommitted reservation on rejection. Other errors abort the transaction.
  v_now := clock_timestamp() at time zone 'UTC';
  v_count := case when v_access.accepted_day=v_now::date then v_access.accepted_count else 0 end;
  if v_count >= v_access.daily_limit then
    delete from app_private.shared_import_sources
      where owner_id=v_owner and source_identity=v_source.source_identity and job_id=v_job;
    return jsonb_build_object('status','rate_limited',
      'retry_after',ceil(extract(epoch from ((v_now::date+1)::timestamp-v_now)))::int);
  end if;

  update app_private.shared_import_access set accepted_day=v_now::date,accepted_count=v_count+1
    where owner_id=v_owner;
  insert into public.parse_jobs(id,user_id,kind,source_url)
    values(v_job,v_owner,'video',v_source.canonical_url);
  return jsonb_build_object('status','queued','job_id',v_job);
end $$;
revoke all on function public.check_shared_import_token(),public.enqueue_shared_import(text)
  from public,anon,authenticated,service_role;
grant execute on function public.check_shared_import_token(),public.enqueue_shared_import(text) to anon;
