# ADR 0011: A scoped shared-link enqueue endpoint

Date: December 10, 2026
Status: Implemented for review; hosted rollout pending

## Context

A phone share action needs to queue a recipe without opening the PWA, exposing a
service-role credential, or repeating an import after temporary job cleanup.
The existing worker already publishes durable draft revisions (ADR 0010 and
migration 0007). Its queue IDs, claim leases and explicit browser Retry must stay
compatible. Tanner deferred the remaining Mac reboot/login check and authorized
this endpoint work on December 10.

## Decision

Use the `enqueue-shared-import` Supabase Edge Function for bounded HTTP parsing
and TikTok short-link redirects. A database RPC performs authentication, source
reservation, daily quota accounting and queue insertion in one transaction.
The Edge Function uses a public project key, never a service-role key.

The custom bearer credential is 32 random bytes encoded as 43 base64url
characters. Only its SHA256 digest is stored in a private owner-scoped row.
The configured import owner supplies identity; request bodies cannot select an
owner, job kind or parser payload. Both the preflight RPC and the transactional
enqueue RPC check token validity. Revocation during redirect resolution therefore
prevents enqueue. Configure `verify_jwt = false` for this function because it
validates this scoped credential rather than a Supabase user JWT.

Only Instagram post/reel and TikTok video links are supported. Tracking
parameters are removed; Instagram shortcode or TikTok numeric video ID defines
source identity. TikTok short links resolve with manual redirects restricted to
exact TikTok hosts and supported paths, at most three requests and five seconds
per request. Every response body is cancelled and no caller/project credentials
are sent to social hosts. The SQL canonicalizer independently validates final
URLs. Arbitrary websites remain outside this endpoint's scope.

The private source ledger survives queue cleanup and library deletion. Backfill
registers supported links in jobs, current account-synced library records and retained immutable
journal payloads. Narrow triggers capture subsequent changes and old sources
before cleanup/deletion. Erased history and unresolved historical short links
cannot be reconstructed. Legacy-only cloud recipes and device-only records are
outside this ledger until copied into account sync. Ledger entries have no cascading queue/library foreign
keys. A duplicate returns `already_seen` without charging quota or resurrecting
an expired, failed or deleted import. Browser entry remains the deliberate
reimport route and retains its existing UUID and Retry behavior.

Enqueue locks the owner singleton for share, then its access row for update and
rechecks authorization after waiting. Source reservation uses a unique key and
`INSERT ... ON CONFLICT DO NOTHING`; only the reservation winner may create a
job. Registration triggers never lock owner/access rows or existing jobs, avoiding
cycles with worker completion and cleanup. Queue, reservation and quota changes
commit together. The default daily quota is 50 accepted new sources per UTC day;
operator rotation preserves counters.

## Consequences and verification

One small HTTP adapter and a private admission ledger are added; the worker and
browser queue protocol remain unchanged. Disabling the scoped credential stops
shared enqueue without disabling ordinary signed-in imports. Retain the ledger
on rollback to preserve duplicate recognition.

Deno tests cover the HTTP/auth/redirect boundary. Disposable PostgreSQL tests
cover permissions, backfill, lifecycle, atomic rollback and genuinely concurrent
connections. Minimal local auth/storage fixtures do not verify the hosted API
gateway: deployment review still includes a real gateway smoke test with a
short-lived scoped token. Provisioning and rollout are documented in
[the operator guide](../testing/shared-import-enqueue.md).

Supabase documents [custom endpoint authentication](https://supabase.com/docs/guides/functions/auth)
and [default function secrets](https://supabase.com/docs/guides/functions/secrets).
