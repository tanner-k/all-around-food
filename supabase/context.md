# supabase/

## Scope

Hosted migrations, owner-scoped import/library RPCs, shared-link Edge admission,
and disposable SQL/Deno checks. The browser retains its IndexedDB copy; the Mac
worker consumes the existing leased parse queue. Read [README.md](README.md),
[ADR 0011](../docs/decisions/0011-shared-import-enqueue.md) and the
[shared-import guide](../docs/testing/shared-import-enqueue.md) before changing admission.

## Conventions

Never rewrite a deployed migration or infer the live target from a connected tool.
Use a new migration, inspect target history and review deployment separately.
Private token/source tables are not browser-accessible. Keep function grants,
empty search paths, owner gates and lock ordering explicit. Token rotation must
preserve UTC quota counters. Do not log bearer credentials or source URLs.

`tests/run.sh` uses a disposable local container and synthetic accounts only.
Deno handler tests run without network permissions. Live gateway, social redirects
and physical-device smoke checks are separate release evidence. Keep existing
worker completion, acknowledgement, cleanup and browser retry contracts compatible.
