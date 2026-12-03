# Ancestry bound and signal reporting review fixes

Follow-up to merged #127. Frozen candidate: `c9e5cc94aa56ae96d9f3335e78555da9cda3fd25`. Base: `1f8da3ccca27b9fe12e1d49ebe4499d805ea13a5`.

This change addresses all ten findings from the #127 code review.

- **Signal entry and exit:** an interruption during handler entry or exit is re-raised as the original `KeyboardInterrupt` or `SystemExit`, not wrapped in a `PreparationError`. Genuine handler faults stay primary and cite no fake evidence location. Handlers that Python cannot restore are refused before any change. Each restoration fault is reported once.
- **Failure labels:** cleanup faults after an interruption keep their own label. Rollback has its own phase, and work after initial verification is labeled `verification` or `preparation setup`.
- **Verification messages:** read-only verification messages drop publication and synchronization states, and a sole cleanup fault is no longer repeated as its own diagnostic.
- **Ancestry walk:** the failed-admission ancestry walk stops at the source root. A missing root is unavailable ancestry, and a leaf outside the root cannot reach the walk.

## Results

| Check | Result |
| --- | --- |
| Python follow-up module before the fix (new tests, reviewed code) | 22 run; 8 failures, 4 errors (expected) |
| Python follow-up module after the fix | 22 run; pass |
| Full Python script suite | 390 run; pass |
| Swift new tests before the fix | 3 run; 1 expected failure (missing root reported `missing`) |
| Debug Core classes (Indexing, SessionFileSafety, SessionMetadata, FSEventsWatcher, SidecarDependency) | 429 run, 1 layout skip; pass |
| `/private/var` layout supplement (`TMPDIR` and fixture root unset) | 5 run, 0 skipped; pass |
| Debug build-for-testing and Release app build | succeeded |
| `git diff --check` | clean |

Commands, logs and counts are in `verification.json`. Development and invocation failures are in `failed-attempts.json`. Hashes of every changed file are in `source-hashes.json`.

## Qualification

- **Swift before-fix run:** it compiled the reviewed `SessionSource.swift` against every new test except `testAncestryWalkRejectsUnusableAnchors`. That test calls the walk directly through its new signature, so it cannot compile against reviewed code.
- **End-to-end missing-root test:** `testMissingRootRetainsExternalRowsUntilRecovery` passes before the fix. The missing-root discovery failure already stops reconciliation from deleting rows, so the walk bound adds protection on top of an existing safeguard; the test is kept as regression coverage.
- **Early-return test:** `testUnavailableLeafReturnsBeforeAncestryWalk` moves the loop, non-directory and unreadable modes out of the walk test, because those leaves fail before the walk runs. It skips the unreadable case when tests run as the superuser.
- **Python strictness change:** the tightened `PreparationError` assertion already passed before the fix.

## Not covered

- A mount point inside the root that unmounts and leaves an empty directory behind is not distinguished from a real directory anchor.
- The ancestry walk compares paths lexically, using either the lexical or the canonical spelling of the root. A leaf spelled differently, for example with different case on a case-insensitive volume, is treated as unavailable. That errs toward keeping rows.

These were **omitted as selected**: UI tests, App recovery and Release Core XCTest runs, ownership repetitions, signing, network-surface and external-client checks, and the three Release benchmark comparison pairs.

This record makes no performance claim. Test durations are not performance samples, and there are zero accepted samples and no new local 10% acceptance.

Raw logs are **local-only**, under `/Volumes/Pro2T/TraceValidation/ancestry-signal-review-fixes/`.
