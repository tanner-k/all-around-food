-- 0009_share_sheet_import.sql — one-tap imports from a phone share sheet.
--
-- Adds `public.enqueue_shared_import(p_token, p_url)`, callable with only the
-- public anon key plus a personal share token, so an iOS Shortcut (or any
-- other sender, such as a scheduled agent) can queue a link without a Supabase
-- sign-in. It:
--   * checks the token against a SHA-256 hash in app_private (plaintext is
--     never stored; no service-role key leaves the worker);
--   * normalizes the link (Instagram and TikTok lose tracking parameters, and
--     Instagram links collapse to their post code);
--   * skips links already queued, already in the library, or shared before;
--   * caps new links per rolling day;
--   * inserts a normal `parse_jobs` row for the import owner, so the worker,
--     draft publication and review flow are unchanged.
--
-- Issue a token once in the SQL editor (as the database administrator):
--   select app_private.issue_share_token('iPhone shortcut');
-- Copy the returned value into the Shortcut; it cannot be shown again.
-- Revoke one with:
--   update app_private.share_tokens set revoked_at = now() where label = 'iPhone shortcut';

create table app_private.share_tokens (
  token_hash bytea primary key,
  label text not null check (length(label) between 1 and 80),
  created_at timestamptz not null default now(),
  last_used_at timestamptz,
  revoked_at timestamptz
);
revoke all on app_private.share_tokens from public, anon, authenticated;

-- Durable memory of shared links. parse_jobs rows expire, and a rejected draft
-- leaves only a tombstone, so this table is what stops a daily sweep of a saved
-- collection from re-importing the same posts forever.
create table app_private.shared_import_sources (
  owner_id uuid not null,
  source_key text not null check (length(source_key) <= 4096),
  job_id text,
  queued boolean not null default false,
  first_seen timestamptz not null default now(),
  primary key (owner_id, source_key)
);
create index shared_import_sources_recent on app_private.shared_import_sources (owner_id, first_seen);
revoke all on app_private.shared_import_sources from public, anon, authenticated;

-- Pull the first http(s) link out of shared text ("Check this out https://…").
create function app_private.share_extract_url(p_text text) returns text
language sql immutable set search_path = '' as $$
  select substring(p_text from '(?i)https?://[^[:space:]<>"]+')
$$;

-- Stable identity for a link. Instagram: `instagram:<shortcode>` (posts, reels
-- and tv share one code space). TikTok: `tiktok:<video id>` when the link has
-- one, else host + path for short links. Anything else: lower-cased host +
-- path, without query, fragment, `www.`/`m.` or a trailing slash.
create function app_private.import_source_key(p_url text) returns text
language plpgsql immutable set search_path = '' as $$
declare v_host text; v_path text; v_code text;
begin
  if p_url is null or p_url !~* '^https?://[^/?#[:space:]]+' then return null; end if;
  v_host := lower(substring(p_url from '(?i)^https?://(?:[^/?#@]*@)?([^/?#:]+)'));
  v_host := regexp_replace(v_host, '^(www|m)\.', '');
  v_path := coalesce(substring(p_url from '(?i)^https?://[^/?#]+([^?#]*)'), '');
  if v_host in ('instagram.com', 'instagr.am') then
    v_code := substring(v_path from '^/(?:[^/]+/)?(?:p|reel|reels|tv)/([A-Za-z0-9_-]+)');
    if v_code is not null then return 'instagram:' || v_code; end if;
  elsif v_host = 'tiktok.com' or v_host like '%.tiktok.com' then
    v_code := substring(v_path from '/(?:video|photo)/([0-9]+)');
    if v_code is not null then return 'tiktok:' || v_code; end if;
  end if;
  v_path := regexp_replace(v_path, '/+$', '');
  return v_host || v_path;
end $$;

-- The link the worker should fetch. Instagram becomes the canonical
-- www.instagram.com form the worker accepts; TikTok drops tracking query
-- parameters; other sites keep the link exactly as shared.
create function app_private.share_clean_url(p_url text) returns text
language plpgsql immutable set search_path = '' as $$
declare v_key text := app_private.import_source_key(p_url); v_kind text;
begin
  if v_key like 'instagram:%' then
    v_kind := coalesce(substring(p_url from '(?i)/(p|reel|tv)s?/[A-Za-z0-9_-]+'), 'p');
    return 'https://www.instagram.com/' || lower(v_kind) || '/' || substring(v_key from 11) || '/';
  elsif lower(substring(p_url from '(?i)^https?://([^/?#:]+)')) ~ '(^|\.)tiktok\.com$' then
    return substring(p_url from '(?i)^(https?://[^?#]+)');
  end if;
  return p_url;
end $$;

create function app_private.issue_share_token(p_label text) returns text
language plpgsql volatile set search_path = '' as $$
declare v_token text := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
begin
  insert into app_private.share_tokens(token_hash, label)
    values (pg_catalog.sha256(pg_catalog.convert_to(v_token, 'UTF8')), p_label);
  return v_token;
end $$;
revoke all on function app_private.issue_share_token(text) from public, anon, authenticated, service_role;

create function public.enqueue_shared_import(p_token text, p_url text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_owner uuid := public.import_owner_uid();
  v_url text; v_key text; v_kind text; v_id text;
  v_seen app_private.shared_import_sources;
  v_daily_limit constant int := 50;
begin
  if v_owner is null then raise exception 'imports are not configured' using errcode = '55000'; end if;
  if p_token is null or length(p_token) > 200 or not exists(
      select 1 from app_private.share_tokens
      where token_hash = pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8')) and revoked_at is null)
  then raise exception 'invalid share token' using errcode = '42501'; end if;
  update app_private.share_tokens set last_used_at = now()
    where token_hash = pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8'));

  v_url := app_private.share_extract_url(left(coalesce(p_url, ''), 8192));
  v_key := app_private.import_source_key(v_url);
  if v_key is null or length(v_url) > 4096 then
    raise exception 'no link found in what was shared' using errcode = '22023';
  end if;
  v_url := app_private.share_clean_url(v_url);
  v_kind := case
    when v_key like 'instagram:%' or v_url ~* '^https?://([a-z]+\.)?tiktok\.com/' then 'video'
    else 'url' end;

  -- Serialize concurrent shares of the same link (a double tap, or a sweep
  -- racing the shortcut).
  perform pg_advisory_xact_lock(hashtextextended(v_owner::text || ' ' || v_key, 0));

  select * into v_seen from app_private.shared_import_sources
    where owner_id = v_owner and source_key = v_key;
  -- Shared before: skip, unless that attempt failed, so sharing again retries.
  if found and not exists(select 1 from public.parse_jobs
      where id = v_seen.job_id and status = 'error') then
    return jsonb_build_object('status', 'already_seen', 'id', v_seen.job_id);
  end if;

  -- Queued or imported some other way (pasted in the app, or before this
  -- migration): remember it, then skip.
  if not found then
    select j.id into v_id from public.parse_jobs j
      where j.user_id = v_owner and j.status in ('pending', 'processing', 'done')
        and app_private.import_source_key(j.source_url) = v_key
      limit 1;
    if v_id is null then
      select r.entity_id into v_id from public.library_records r
        where r.owner_id = v_owner and not r.deleted and (
          (r.kind = 'recipe' and app_private.import_source_key(r.payload->>'source_url') = v_key)
          or (r.kind = 'draft' and app_private.import_source_key(r.payload#>>'{recipe,source_url}') = v_key))
        limit 1;
    end if;
    if v_id is not null then
      insert into app_private.shared_import_sources(owner_id, source_key, job_id)
        values (v_owner, v_key, v_id);
      return jsonb_build_object('status', 'already_seen', 'id', v_id);
    end if;
  end if;

  if (select count(*) from app_private.shared_import_sources
      where owner_id = v_owner and queued and first_seen > now() - interval '1 day') >= v_daily_limit then
    return jsonb_build_object('status', 'daily_limit', 'limit', v_daily_limit);
  end if;

  v_id := gen_random_uuid()::text;
  insert into public.parse_jobs(id, user_id, kind, source_url)
    values (v_id, v_owner, v_kind, v_url);
  insert into app_private.shared_import_sources(owner_id, source_key, job_id, queued)
    values (v_owner, v_key, v_id, true)
    on conflict (owner_id, source_key) do update
      set job_id = excluded.job_id, queued = true, first_seen = now();
  return jsonb_build_object('status', 'queued', 'id', v_id, 'kind', v_kind);
end $$;
revoke all on function public.enqueue_shared_import(text, text) from public;
grant execute on function public.enqueue_shared_import(text, text) to anon, authenticated;
