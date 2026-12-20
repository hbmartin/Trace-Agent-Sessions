# Nested retry timing experiment

**The current policy recovered 55 seconds sooner at the cap when a matching event arrived immediately after the directory returned.** Without an event, both policies recovered at the scheduled deadline. Keep the current behavior until the delay is an explicit product decision.

## Results

These are checkpoint publication delays on the scheduler's virtual clock, rounded to milliseconds. The burst is three events for another file under the returned owner. All 50 trials used a real directory, JSONL file, symlink, index and search query.

| Interval | Burst, current | Burst, direct only | Added wait | No event, either | Stalled probes with burst, either |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 5 | 5 | 5 | 0 | 5 | 5 |
| 10 | 5 | 10 | 5 | 10 | 10 |
| 20 | 5 | 20 | 15 | 20 | 20 |
| 40 | 5 | 40 | 35 | 40 | 40 |
| 60 | 5 | 60 | 55 | 60 | 60 |

A matching event 1 ms before the scheduled deadline saved 1 ms under the current policy for intervals above five seconds. At five seconds the cooldown applied to both. An event 1 ms after the deadline found the work already complete in every trial.

Every return had one ancestor walk, one matching search result, one publication of checkpoint 42 and zero outstanding retries for the target after recovery. With free capacity the scheduler checked the owner once. With both slots occupied it verified the ancestor at the deadline without a separate target probe. Before the armed deadline the test checked for an empty search result and a held checkpoint. It verified the final path after recovery. The callback captured the virtual instant of publication. The search ran after the scan settled.

In the [13 link scenarios](links.csv), seven target deadlines moved from five seconds to ten. These cover an absent owner, an absent default, a non-directory ancestor, an unmounted alias, a stale nested owner, a case-sensitive owner and a firmlink. The other six already waited ten seconds. All 26 runs finished with one search hit and one checkpoint publication. Two details matter.

* The event named the returned transcript itself in `absentOwner`. Both variants made it searchable immediately, while the parent checkpoint waited for recovery. A slower probe need not delay an ordinary file refresh.
* In `staleNestedOwner` the shared timer still woke at five seconds under the direct-only policy. The target ancestor was due at ten. Reading the shared clock alone understates the change.

The [return measurements](returns.csv) list both callback timestamps as elapsed seconds at nanosecond precision. Wall samples cover triggering recovery, publication, waiting for idle and querying the index. The medians for the current policy were 0.02516 s and 0.03723 s. The medians for the direct-only policy were 0.02302 s and 0.05057 s. These samples include scheduling and polling on a heavily loaded machine. They cannot establish an I/O cost or performance regression. The 55 seconds above is entirely scheduled waiting. It is specific to a return at the start of a 60-second interval with a five-second cooldown. It is not a bound on real-world recovery.

## Reference

The branch starts at `22e6d93` on `origin/main`. Its tree matches `5bba293`, the tested revision of [PR 174](https://github.com/hbmartin/Trace-Agent-Sessions/pull/174). The shipping policy still consults link evidence. No evidence collection, path caches, timers, deletion rules, checkpoint rules or index formats were retired.

The [Xcode 26.3 CI run](https://github.com/hbmartin/Trace-Agent-Sessions/actions/runs/48621919200/job/149422210819) recorded 1,073 passes and one failure. The archived result bundle reports 136 bytes versus 120 in `testDiscoveredSourceFileCapturesOnlyExistingListingParents`. The semantic and allocation assertions passed. Its original 120-byte assertion passes here. The separate layout test compares against a frozen field layout compiled on the same platform. It still detects growth while allowing system type layouts to differ. This Mac only has Xcode 27.3, so verification on 26.3 uses the archived result for the original code and a rerun of the revised test on 26.3 remains outstanding.

## What the experiment changes

The coordinator distinguishes direct absence, a failed link explained by a currently absent configured root, and other failures. It still records every failed scope. The scheduler separately decides whether a covering scan can clear backoff. A selected scan can impose backoff. An ordinary scan can only clear existing backoff for retained work. A complete view, remaining owners, and no competing failures are required for the exception.

The test-only policy counts a link explained by an absent root as a failure for retry timing. It leaves direct missing roots and non-directory ancestors eligible, and descriptor exhaustion ineligible. Both variants run the same physical evidence checks. This experiment measures the cost of waiting and cannot establish the performance benefit of deleting those checks.

## Method

* Run TraceCoreTests in Debug on arm64 macOS 27.2.1 with Xcode 27.3 (27C47), signing disabled, a case-insensitive temporary volume and an isolated SQLite database per trial. Use the same GRDB `36e30a6` and SQLite `69395d1` with the repository's custom SQLite configuration.
* Replay the 13 link fixtures with the current classifier and the direct-only override. Check the armed deadline, checkpoint hold and eventual results. A matching event naming the session can also trigger ordinary indexing.
* In separate simulations, recreate the directory and write a real JSONL transcript behind a link in a hidden configured descendant. For a matching event, name another leaf so that a direct refresh of the transcript cannot account for its recovery. Grow the intervals by holding two probe slots through due verification. Release those slots before recovery except in the stalled trials.
* Count checks of the target owner by the scheduler and passes that index its ancestor's marker. These are scoped counts, excluding unrelated probes, setup walks and low-level filesystem calls inside a walk. Check the search index before recovery and at settlement, count publication of checkpoint 42 and inspect retained work before teardown. The clock is virtual. Recreating a directory models return of a volume without mounting hardware.

## Reproduction

Run these selectors in the Trace scheme under `TraceCoreTests/IndexingRegressionTests` with parallel testing off.

* `testDescendantLinkBackoffRequiresCurrentConfiguredRootAbsence` and `testDirectAbsenceOnlyDescendantLinkBackoff`
* `testNestedReturnAtFiveSeconds`, `testNestedReturnAtTenSeconds`, `testNestedReturnAtTwentySeconds`, `testNestedReturnAtFortySeconds` and `testNestedReturnAtSixtySeconds`

The link tests emit `RETRY_LINK` rows and the interval tests emit `RETRY_RETURN` rows. Both runs use the Xcode-built Debug TraceCoreTests bundle via `xcrun xctest`. Run one uses `TASK_MEGA_YIELD_COUNT=0` and run two uses `TASK_MEGA_YIELD_COUNT=1`. Each run verifies 26 unique link rows and 50 unique return rows. The link results, checks, walks, hit counts and pending-work results must agree across runs.

The fixture holds occupied probe slots until explicit release, including teardown on failure. At one millisecond before each deadline it drains active work and checks for due retries, probe admissions, owner checks, ancestor walks and publication. It checks again after an event that should leave the deadline unchanged. Counting admission before enqueueing a probe covers delayed operation starts.

The test asserts the exact armed deadline. During setup it asks the scheduler to process work already due. During measurement the clock crosses the deadline by one nanosecond because TestClock accepts a new sleep at equality. The callback must run at the deadline or within that tick. The CSV retains the observed tick. Immediate recovery after a matching event must publish at the event instant. No extra request starts the measured recovery.

## Verification history

The branch contains separate commits for the baseline test (`bcc5302`), extraction (`04a7252`), comparison (`b664193`) and test synchronization (`9214d5d`, `2a8887a`). The shipping classifier still performs each lookup at its original point in the pass. I checked that the Release framework contained neither the comparison hook nor the retry snapshot symbols. Both were present in Debug.

* The seven experiment methods passed under the default test clock in isolation. All 30 focused tests passed on the final Xcode-built bundle with `TASK_MEGA_YIELD_COUNT=0`. Both runs agreed on all 76 cases, excluding wall time.
* The final full-suite attempt did not pass cleanly. In the default Core run 620 of 622 cases passed, including the revised 60-second test. `testDescendantLinkBackoffRequiresCurrentConfiguredRootAbsence` and `testNestedReturnAtTenSeconds` hit the held-probe timeout under high system load. Both passed in the two focused runs above. I stopped the repeated App run when it stalled on the first case. All 461 App cases passed in the preceding default run. The only intervening change was to the Core test fixture.
* All 394 Python tests passed with Python 3.13.18. Generated project verification with XcodeGen 2.46.0, signing settings, network checks, and checkpoint and link benchmark preparation passed. TraceExternalClientFixture built in Debug. TraceBench and CodexRefreshBenchmark built in Release.
* Early runs were affected by high local load. The unmodified suite stalled after 27 passes. The focused baseline controls passed with `TASK_MEGA_YIELD_COUNT=0`. The first complete diagnostic run with that override had six failing Core cases and 55 failing App cases. A copied bundle lacked its SQLite archive and one export lacked its GRDB project reference. Both passed on rerun with those inputs. The App cases all passed on follow-up and then as a full suite with the default clock.
* Earlier attempts exposed timing issues in the fixture. A queued probe can start after the scheduler goes idle. A cancelled sleep can also finish asynchronously. The fixture now waits for these operations and the indexing worker at fixed virtual time. It checks both the shared timer and the target deadline. Before the last setup change, the full default run passed 1,082 of 1,083 cases. The 60-second test observed 59.999999999 seconds left when an earlier scan completed during the setup clock's last tick. Settling setup at the exact deadline preserved the exact assertions.
* Raw attempts and result bundles remain in the worktree under `build/retry-experiment/`. This phase did not run interactive UI tests or the later local performance acceptance runs. No CI thresholds changed.
