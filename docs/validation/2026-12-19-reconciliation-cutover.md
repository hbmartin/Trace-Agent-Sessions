# Phase 5 cleanup and recovery

The [phase 4 comparison](2026-12-19-scan-reconciliation.md) evaluated both policies against the same discovery. The [retry timing decision](2026-12-19-retry-timing/README.md) still applies. Both cutovers keep the current retry classifier and deadlines.

## Review boundaries

* **5a** in #177 changes the decision to remove a missing row for unambiguous file refreshes. A single ambiguous scope, shared target, overlapping root, link, recovery obligation or widened lookup keeps the entire pass on the original implementation. A focused test checks both routes.
* **5b** extends the same decision to nested roots and links. This commit retires the route selector, duplicate policy and Debug comparison. Returning to 5a restores the old path for those cases. There is no schema migration.

## What can change

* Before discovery the database records the SQLite writer connection and its data version. The version detects commits from another connection. When coordinators share one writer, overlapping discovery passes both lose permission to delete. A contested deletion keeps the row and requests a fresh root scan. This is conservative even when the other writer was working on an unrelated path. There is no open transaction across discovery or callbacks.
* The writer checks the index generation, provider, registered root, row ID, exact path, device, inode, content generation and byte offset in the deletion transaction. A generation mismatch cancels the old pass. A row moved or updated after selection stays indexed and the root needs a fresh observation. Only successful deletes count. They still update search, membership and rollups through the existing transaction.
* One reader serves a shared provider and target. A failed or incomplete read withholds navigation coverage at every verified link site, including aliases the selected reader did not use. A different provider retains its own reader.
* The plan considers all failure observations and prior link membership before pruning history. A partial scan may add blockers. A whole-root view can replace them. Cleanup completion separately requires sufficient coverage and a matching pending token. A superseded token leaves the root pending and withholds coverage.
* If another writer already removed a candidate, cleanup checks both its ID and provider/path under a valid root. When both are absent there is no deletion to count or root scan to request. A mismatch that leaves either identity in use still requires recovery.
* A rejected removal can persist a parent token just before cancellation or failure. The scheduler carries that parent into the retry of the interrupted request. The original delay and retry budget still apply. An unrelated narrow refresh cannot clear the token.
* Explicit root removal, rebuilds, format changes, metadata and ingestion keep their previous paths.

## Verification

The #177 review follow-up reproduced three failures before the fix. A refresh that paused after observing an absence lost a newer indexed result, a duplicate removal requested a root walk, and an interrupted leaf retry left the parent token pending. All eight focused tests passed after the fix, including both writer configurations, the serial deletion control, bookmark resolution, and same-session recovery without a watcher event.

### Original cutover checks

These checks used synthetic fixtures and disposable SQLite indexes on arm64 macOS with Xcode 27.3. Logs are local to `build/phase5/`. The focused and broader batches overlap.

| Check | Outcome |
| --- | --- |
| 5a Debug build and 37 focused Core tests | Passed with the default test clock after correcting an eligibility check that ran before discovery. The leaf test checked one decoded row per refresh, committed offsets, message IDs, search results and deletion of only the missing source. |
| 5b Debug build and 17 focused Core tests | Passed with the default test clock. Four links across two roots shared one reader. After the final link disappeared, the stale index row was removed and the target file remained on disk. |
| Recovery across reopen | A pass interrupted before deletion, after one deletion or before token completion retained the pending token with zero, one or two deletions committed. A superseding token survived the earlier pass. A fresh coordinator finished each recovery with two distinct retained sources and the original navigation anchor. |
| Retry comparison | All 26 link observations and 50 return observations matched the phase 2 tables, excluding wall samples. |
| Tooling | The nine reconciliation and eight link qualification benchmark tests passed. The runtime network surface check passed. |
| Release | TraceBench built with Release TraceCore. The symbol check found the scan report and cleanup probes in Debug only. |

The full Core bundle passed all 632 tests with `TASK_MEGA_YIELD_COUNT=0`. This included every case in the 91-test selection. In an earlier run of that selection, `testCancellationCommitsCheckpointAndResumesWithoutDuplicates` timed out at its existing latch. It passed in isolation and in the full run. No timeout or assertion changed.

The 12 targeted App cases passed. The full App bundle passed 459 of 461 tests with `TASK_MEGA_YIELD_COUNT=1`. Two cases timed out while waiting for app state. Both passed together on a separate run with the same setting.

* `testManualRefreshAfterInvalidationRotatesIdentityOnlyOnPublication`
* `testPausedManualMissingRetryPreservesCacheUntilAcceptedTerminalPass`

The background yield settings apply to the test clock. They leave production deadlines unchanged. These runs cover noninteractive XCTest bundles. Desktop UI verification and local performance acceptance remain separate.
