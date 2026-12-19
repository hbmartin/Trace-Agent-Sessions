# Phase 4 scan reconciliation

The shipping retry policy stays in place. The [timing experiment](2026-12-19-retry-timing/README.md) showed that simplifying it could add 55 seconds to recovery. Phase 3 was skipped. Phase 4 leaves existing cleanup, publication and scheduling in control.

## What a scan now records

* A request identifies the pass, work ordinal, index generation, revision, provider, registered root and frozen path mapping. It distinguishes the paths that prompted the request, the scopes authorized for verification and the paths sent to the adapter. An existing link can require root verification. Enumerating a legacy adapter's parent directory gives no additional coverage.
* Each verified discovery carries lexical entries and targets, all failure observations and the visits used to exclude nested roots. The coordinator consults prior membership for touched scopes only. It captures target rechecks in order and consumes one scope's history at a time. Deduplicated diagnostics remain separate from protection evidence.
* One reader processes each chosen source. All accepting roots share its outcome. The execution result summarizes complete, incomplete and failed reads, committed bytes and successful source deletions. The existing per-root coverage, blockers, retries and completed reconciliations travel with that result. A proposed removal contributes nothing to the committed count.
* An opt-in Debug comparison evaluates the candidate plan against the same inputs before membership updates, error replacement, each deletion and token completion. It compares navigation facts before delivery. The planner has no database, timers or publication callbacks. The tests compare stream failure inputs, then exercise the existing ledger with two independent streams.

## Verification

The starting revision was `7de838f`. The scan changes are in `472e568` and `c4e8f5a`. The comparison ran on synthetic files and temporary SQLite indexes on arm64 macOS using Xcode 27.3. The app's data model, public API and index format are unchanged.

| Check | Observed result |
| --- | --- |
| 20 comparison tests with the default test clock | All passed. No unexplained differences in protected scopes and targets, membership changes, proposed removals, blockers, failure ownership, navigation facts, stream requirements, retry work or recovery tokens |
| Missing or returning nested owner | Both warm and cold runs protected uncertain rows. A separate eligible deletion still completed. Recovery after reopening cleared the matching work |
| Link evidence | Both targets were protected in the proposed and existing decisions even with a single diagnostic. A confirmed presence kept the target protected in either order of conflicting rechecks |
| Legacy adapter and moved rows | A widened lookup decoded one selected row and retained the sibling. A file reassigned during ingestion appeared only under its new owner in the candidate query |
| Read and checkpoint boundaries | A partial final line left navigation uncovered until the remaining bytes committed. A failed external read held stream A at its previous checkpoint while B published 29. Recovery published A's 17 exactly once |
| 50 focused tests with `TASK_MEGA_YIELD_COUNT=0` | All passed. All 26 link and 50 return observations matched the phase 2 tables except for wall time |
| Project checks | All 394 Python tests passed. XcodeGen 2.46.0 reproduced the project. The source network check passed |
| Release build | TraceBench built against Release TraceCore. The symbol check found the comparison in Debug and no comparison or candidate planner symbols in Release |

### Broader test runs

The combined Core and App run with the default test clock was interrupted under high system load. One held-probe case timed out after 172 seconds and the next long clock wait stalled the run before it reached the App tests. The held-probe test passed in the 50-test run and in the separate Core run.

* The full Core bundle passed 624 of 626 tests with `TASK_MEGA_YIELD_COUNT=0`. The two failures, `testCheckpointOnlyRequestSkipsCoordinatorAndFailedWorkRetriesBeforeLaterWatermark` and `testMixedLegacyAndLifecycleResetOwnershipSurvivesExhaustion`, passed in isolation with that same setting.
* Eleven of twelve targeted App tests passed with that override. `testTargetOnlyReadFailureKeepsCachedReaderAndRetryAvailable` timed out waiting for a reader refresh. It passed on its own with `TASK_MEGA_YIELD_COUNT=1`. The full App suite remains unverified on this revision.

The override controls the background task yields in the test clock. It leaves the production clock and the asserted deadlines unchanged. Local logs are under `build/phase4/`. These results do not establish a clean full-suite run.

To repeat the comparison in the Trace scheme, run the four new `testScan…` methods below and the existing methods that use `checkingScan` in [IndexingRegressionTests.swift](../../Tests/TraceCoreTests/IndexingRegressionTests.swift) with parallel testing disabled.

* `testScanPlanUsesEveryObservationBeforeDeduplicatingWarnings`
* `testScanRequestDoesNotGrantLegacyParentCoverage`
* `testScanResultDistinguishesPartialBytesFromReadFailure`
* `testScanPlanWithholdsOnlyTheStreamWithFailedExternalRead`

No interactive UI or performance acceptance runs were part of this phase. The proposed planner is available for comparison only. Switching either cleanup path remains a separate phase.
