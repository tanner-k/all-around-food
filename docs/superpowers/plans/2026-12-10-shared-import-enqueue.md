# Share-to-import endpoint implementation plan

> For agentic workers: use subagent-driven-development or executing-plans to complete this plan; track authoritative status in Onigiri AAF-58.

**Goal:** A scoped phone-share request safely creates one existing-format import job,
with durable duplicate recognition and a daily limit.

**Architecture:** Supabase Edge HTTP adapter + private SHA256 token and source
ledger + atomic PostgreSQL enqueue. The existing Mac worker consumes the job.
See [ADR 0011](../../decisions/0011-shared-import-enqueue.md) for the contract and
[the operator guide](../../testing/shared-import-enqueue.md) for rollout.

**Stack:** Deno 2.8.3, Supabase Edge Functions, PostgreSQL 17; no new application dependency.

1. AAF-59: Specify request/status semantics, supported links, revocation and reimport behavior.
2. AAF-60–62: Write failing SQL/Edge tests, implement normalization, private access/ledger,
   safe short-link resolution and transactional enqueue. Backfill retained history.
3. AAF-63: Run the HTTP suite and real concurrent PostgreSQL checks; regress library
   sync, publication, acknowledgement, cleanup and fingerprint behavior.
4. AAF-64: Document safe token provisioning/rotation, staged rollout and disablement;
   add repeatable CI checks and review the diff.
5. AAF-65: Tanner reviews the endpoint change. Hosted migration/function deployment
   and live gateway acceptance remain a separate rollout step; do not mark them done
   based on local tests. The Mac reboot/login check remains deferred in AAF-54.
