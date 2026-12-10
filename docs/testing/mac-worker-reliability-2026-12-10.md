# Mac worker reliability verification — December 10, 2026

The installed worker passed runtime checks and launchd replaced it after a controlled
crash. The interrupted test job recovered naturally and published one durable draft. Fresh
reboot/login and sleep/wake checks remain open; this does not close AAF-52.

## Installed runtime

- Mac16,10, macOS 26.6.2; deployed worker checkout `50894c8` at
  `.worktrees/mac-import-worker`. Worker, config and installer source match
  `origin/dev` (`96ae5df`) and `origin/main` (`c4c7aae`).
- LaunchAgent `com.allaroundfood.worker` runs the checkout's Python 3.12.13
  virtualenv with `--watch --interval 30 --limit 1`, `RunAtLoad`, `KeepAlive`
  and a 30-second throttle. The existing process began shortly after the
  November 5 boot. That historical observation is not a fresh login test.
- Installer `--check-only` passed. The `.env` and installed plist are mode
  `0600`; the log directory is `0700` (its files are `0644`). No credential or
  claim-token values are included here.
- `ffmpeg`, `yt-dlp` and Tesseract are present. The pre-fetched `small.en`
  model is readable (487,614,201 bytes) and loaded successfully through
  `WhisperCppTranscriber` with CPU-only settings in 0.596 seconds. This is
  model-load evidence, not a speech transcription test.
- Supabase project `pkvdoucwssyjltvqsxcq` returned HTTP 200 for the owner RPC
  and owner-scoped queue read; configured owner matched the server. The queue
  had no pending or processing jobs before this test. The sampled log tail
  contained 406 idle polls and no watch-cycle or cleanup failures.

## Controlled crash

One synthetic text recipe, **AAF worker reliability check — buttered toast**,
was submitted directly to the existing owner-scoped queue. This exercises the
installed worker and hosted queue; it does not exercise phone submission or
browser review/Save. The test aborts rather than terminating the worker if
another active job is present.

| Event                                        | Observed UTC time on December 10                                     |
| -------------------------------------------- | -------------------------------------------------------------------- |
| Test job enqueued                            | 08:43:05                                                             |
| Attempt 1 observed processing                | 08:43:19                                                             |
| Worker PID 1179 terminated with SIGKILL      | 08:43:19.321                                                         |
| launchd replacement PID 889 observed running | 08:43:20.352                                                         |
| Interrupted lease expires                    | 08:53:19.147                                                         |
| Natural reclaim and final publication        | Attempt 2 completed at 08:53:33.814; one shared draft at revision 24 |

The replacement was observed about one second after termination. It was started
by `KeepAlive`; no manual `kickstart` was used. The test job ID is
`2aac1fc8-ad58-40a7-80a7-cfd44a1657fc`.

The recovered result contains two ingredients and two steps. It published exactly
one current shared draft record (revision 24), with no saved recipe record for
this test ID. The old claim returned HTTP 400 with `P0001: import claim lost`.
The same replacement worker remained running after completion.

The parser returned the generic title **Imported recipe** and no serving count;
this is evidence of worker recovery, not a parser-accuracy verdict. The draft
contains bread and butter and is left available for Tanner to inspect or discard
through the normal review UI. The source text's test label did not become its
display title. No recipe was automatically saved.

A process restart and job recovery are different outcomes. The existing SQL
leases last ten minutes and healthy work renews them. An interrupted job must
wait for lease expiry, the next 30-second poll and processing. This test leaves
the lease untouched so recovery is measured rather than forced.

An explicit parse error is different: it remains an error until the owner uses
Retry in the app. Restarting the worker does not reset error rows or the server's
three-attempt limit.

## Automated checks

- Installer black-box suite: **8 passed** (2.449 seconds).
- Worker and import RPC wrapper tests: **25 passed** (0.23 seconds).

Both runs used an empty environment and `/private/tmp` as the working directory
to avoid loading live configuration. The worker tests selected deployed source
through `PYTHONPATH` and used the existing development virtualenv; the deployed
runtime has no pytest dependency. No packages were installed into the worker.

```sh
# Run from /private/tmp, substituting the actual existing checkouts.
env -i PYTHONDONTWRITEBYTECODE=1 PATH=/usr/bin:/bin \
  "$WORKER_CHECKOUT/backend/.venv/bin/python" \
  "$WORKER_CHECKOUT/infra/worker/test_install_macos_worker.py"
env -i PYTHONDONTWRITEBYTECODE=1 PATH=/usr/bin:/bin \
  PYTHONPATH="$WORKER_CHECKOUT/backend/src" \
  "$DEV_CHECKOUT/backend/.venv/bin/python" \
  -m pytest -q -p no:cacheprovider \
  "$WORKER_CHECKOUT/backend/tests/test_worker.py" \
  "$WORKER_CHECKOUT/backend/tests/test_supabase_client_imports.py"
```

## Remaining gates

- Queue a controlled job, restart the Mac at an agreed time, unlock FileVault
  and log in, then observe automatic startup and completion. No reboot or
  logout was performed in this run.
- Verify sleep/wake and accessible website/video sources separately. These
  have distinct platform and source-access failure modes.
- Verify phone/browser submission, draft receipt and review/Save in the later
  iPhone shortcut story. No synthetic recipe is automatically saved to the
  cookbook by this test.
- Tanner reviews the evidence in AAF-57. AAF-54 and the broader release TODO
  stay open while the fresh startup check remains outstanding.
