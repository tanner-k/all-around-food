# Shared import endpoint: contract and operator guide

December 10, 2026 · AAF-58 · implementation for review, not deployed.

## Client contract

`POST https://<project-ref>.supabase.co/functions/v1/enqueue-shared-import`
with `Content-Type: application/json`, `Authorization: Bearer <scoped-token>`
and body `{"url":"https://www.instagram.com/reel/Example/"}`.
Only `url` is accepted: at most 4,096 Unicode characters, inside at most 8,192
UTF-8 body bytes. Use a dedicated 32-byte random bearer token, not a Supabase
service-role key or owner login token. Keep it in the personal shortcut; do not
publish a shortcut containing it or place it in a URL.

| HTTP      | JSON status                       | Client behavior                                                          |
| --------- | --------------------------------- | ------------------------------------------------------------------------ |
| 202       | `queued`, `job_id`                | Show “Queued”; the existing worker will produce a reviewable draft.      |
| 200       | `already_seen`, optional `job_id` | Show “Already imported or queued”; do not retry automatically.           |
| 400       | `invalid`                         | Ask for a supported link.                                                |
| 401       | `unauthorized`                    | Replace the revoked/invalid scoped credential.                           |
| 429       | `rate_limited`, `retry_after`     | Wait at least `Retry-After` seconds before trying a new source.          |
| 503       | `error`                           | Retry the same URL later; a committed first request deduplicates safely. |
| 405 / 415 | `invalid`                         | Correct the HTTP method / content type.                                  |

Every response has `Cache-Control: no-store`. Queue acceptance is not parsing
success. An old failed, expired or deleted import still returns `already_seen`.
Use the app's deliberate reimport or existing Retry flow when that is intended.

Instagram `instagram.com` and `www.instagram.com` `/p/<code>` and `/reel/<code>`
normalize to `https://www.instagram.com/p/<code>/`; case-sensitive shortcodes
identify posts. TikTok root, `www` and `m` hosts with `/@<user>/video/<id>` normalize
to `www`; the numeric video ID identifies a source regardless of username.
Tracking query strings and fragments are discarded. `vm.tiktok.com` and
`vt.tiktok.com` short links may redirect only to these exact TikTok hosts and
supported paths. Credentials, explicit ports, whitespace, controls, encoded path
separators and arbitrary websites are rejected. If TikTok returns a page rather
than a usable redirect, share the full video URL.

## Verification

```bash
deno fmt --check supabase/functions/enqueue-shared-import
deno lint --no-config supabase/functions/enqueue-shared-import
deno check --no-config supabase/functions/enqueue-shared-import/index.ts
deno test --no-config supabase/functions/enqueue-shared-import
bash supabase/tests/run.sh
```

The SQL runner creates and removes a disposable PostgreSQL 17 container with no
host ports or mounted host data; its anonymous data volume is removed on exit. It uses synthetic accounts and minimal auth/storage
fixtures, applies migrations 0001–0008, exercises upgrade/backfill in a rollback,
applies the new migration, and tests library sync, draft publication, fingerprint
compatibility, shared enqueue and overlapping transactions. Never point these
fixtures at a hosted or populated database. CI runs the same checks. Hosted API
gateway and actual phone/share behavior still require the rollout smoke test.

## Provision or rotate a credential

Run only after reviewing and applying migration
`20261210184124_shared_import_enqueue.sql`. Verify the existing configured import
owner first. The SQL below follows owner-row then access-row lock order and never
resets the quota on rotation. Default quota is 50 newly accepted sources per UTC
day; duplicates do not consume it. Access defaults disabled until provisioned.

This example writes the credential and its hash-only provisioning SQL to new
mode-600 files outside the repository. It prints paths, never the token:

```python
import os
import secrets
import hashlib
from datetime import datetime, timezone
from pathlib import Path
from uuid import UUID

folder = Path.home() / '.config' / 'all-around-food' / 'shared-import'
folder.mkdir(parents=True, exist_ok=True, mode=0o700)
stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
expected_owner = UUID(input('Expected existing owner UUID: ').strip())
token = secrets.token_urlsafe(32)
digest = hashlib.sha256(token.encode('ascii')).hexdigest()
sql = """begin;
select user_id from app_private.import_owner where singleton for share;
do $$ begin
  if public.import_owner_uid() is distinct from '%s'::uuid then
    raise exception 'Configured owner differs from the reviewed expected UUID';
  end if;
end $$;
insert into app_private.shared_import_access(owner_id,token_hash,enabled)
values(public.import_owner_uid(),decode('%s','hex'),true)
on conflict(owner_id) do update
  set token_hash=excluded.token_hash,enabled=true;
commit;
""" % (expected_owner, digest)
for suffix, content in [('token', token), ('sql', sql)]:
    path = folder / f'{stamp}.{suffix}'
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as output:
        output.write(content)
    print(path)
```

Apply only the generated `.sql` file as the database administrator after reviewing
its target. Copy the `.token` value into the personal shortcut through a local
editor/password manager; avoid terminal output, shell history and shared logs.
Rotation invalidates the old credential on commit; update the shortcut afterward.
The database retains only the digest. Keep or remove the local token file according
to the operator's credential storage practice.

Revoke admission immediately without touching the worker or browser imports:

```sql
update app_private.shared_import_access
set enabled=false where owner_id=public.import_owner_uid();
```

For changes that also modify the configured owner, lock the owner singleton first
in the same transaction, disable **all** existing shared access rows, then change
the owner. Provision a new credential for the explicit expected UUID afterward.
Otherwise switching back to a previous owner can reactivate that owner's old token. Limit changes use `daily_limit` (1–1000)
and should preserve `accepted_day` and `accepted_count`.

## Reviewed rollout

1. Review the diff and backup the target database. Verify the intended project
   reference explicitly; do not assume a connected tool targets this app. Check
   `supabase_migrations.schema_migrations` against deployed 0001–0008 and reconcile
   discrepancies. The earlier fingerprint repair remains a separate history check.
2. Apply only the new reviewed migration in a transaction and record its version
   using the existing deployment process. Inspect backfilled source counts. No
   token is enabled by the migration. Avoid an unfiltered push of unrelated files.
3. Deploy `enqueue-shared-import` to that explicit project with
   `supabase functions deploy enqueue-shared-import --project-ref <verified-ref>`.
   Keep the checked-in function-specific `verify_jwt = false`. The function uses
   `SUPABASE_URL`, prefers `.default` in the injected `SUPABASE_PUBLISHABLE_KEYS`
   map and falls back to injected `SUPABASE_ANON_KEY`. No service-role credential
   is read. Missing/unusable public configuration returns 503 without details.
4. Provision a scoped token for this smoke test. Tokens do not expire automatically:
   arrange revocation after the test, including failed or interrupted runs. Verify the deployed HTTP gateway rejects
   absent/wrong/revoked tokens and invalid URLs, then returns 202 for one chosen
   new accessible link and 200 with the same ID for its duplicate. Confirm exactly
   one worker job and draft revision. Test a full TikTok link and a short redirect
   on real devices; local tests cannot prove current social-platform behavior.
5. Review and retain or remove the test draft through the app, then rotate/revoke
   the smoke-test token. Provision the personal shortcut credential. Record hosted
   and physical-device evidence before calling this capability released.

For feature rollback, disable **all** shared access rows, then disable/remove the
Edge Function:

```sql
update app_private.shared_import_access set enabled=false;
```

Removing Edge alone does not disable its public RPCs, which can be called directly
with a valid scoped token. Retain the
ledger, migration and completed jobs/library records; dropping them loses durable
duplicate recognition. Existing browser imports and worker RPCs stay available.

## Durability limits

The ledger registers canonical sources from surviving jobs/results, current
account-synced `library_records` recipes/drafts and immutable historical journal payloads. Triggers capture future
sources before job cleanup or record deletion, even before a token is provisioned.
Already erased history and unresolved historical short links cannot be recovered.
Legacy-only `public.recipes` and device-only IndexedDB records are outside this
ledger until copied into account sync; their links may queue again before then.
A library-only source may therefore return `already_seen` without a job ID.
The ledger deliberately retains source identity after deletion to prevent a share
from silently restoring deleted work. It is not a general audit log or a retry queue.
