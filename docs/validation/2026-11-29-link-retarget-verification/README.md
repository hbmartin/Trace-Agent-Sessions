# Verified link retarget and verification-cancellation evidence

Follow-up to merged PR #111. Frozen implementation/harness candidate: `8980589c9d5ee567ca381d99358ab7f4fa3a5bf4`.
Base: `0c59495ae272a69b8b1e78bbcdd7850107606e5d`. Paired baseline: `14a30051eeb968127f6073dc61f20e2d9be08fbf`.
Native candidate: `3d53efb64b3ddfd7bc924acb2deead1bcecf08a1`. Later commits add validation documentation only.

A revalidated nonregular retarget retires an alias's known former target while
retaining its lexical location. Other live aliases retain ownership. Missing or
unreadable targets remain protected; unknown former ownership remains unproven,
including after coordinator replacement. This can intentionally retain cached
external sessions when ownership cannot safely be reconstructed.

Built-in ordinary-file enumeration carries private type provenance. Verification
reuses it; a subsequent ingestion failure fences that file without withholding
unrelated cleanup. Public reconstruction does not inherit this trust and retains
conservative validation. Public signatures and schema are unchanged by this
follow-up. The existing Core fixture helper is additive, as corrected in the docs.

Verification setup now owns and bounds its git/xcrun children, checks cancellation
during input hashing, preserves first-signal/cleanup outcomes, normalizes signal
exit status while retaining raw return codes, and avoids labeling prelaunch
cancellation as launch failure. No application retry timer was added.

## Selected results

- Debug groups executed 409 cases: 407 passed, one failed and one skipped. All 293 indexing cases had no assertion failures. The layout-specific `/var` case passed separately in its required normal temporary-directory layout.
- Focused App: nine passed, including selected-reader settlement after external retarget. Source safety/metadata: 67 passed; Release behavior: 18 passed.
- The final 183-case script selection passed on Python 3.13. Five ownership repetitions passed: 50 Core, 15 App and 50 script executions.
- Debug/Release app builds, Core test compilation in both configurations, external-client Release compilation, project drift, signing settings, actual signatures, source/binary network checks and pinned whitespace passed.
- All 146 canonical tracked-input hashes match Git and the worktree; all 3,015 recorded vendor inputs, vendor HEAD and dirty status remain unchanged.

Only the benchmark preparer's older-layout handling and its Python regression
changed after the native candidate. Normal Sources, native tests and configuration
are byte-identical; the final script selection covers the refrozen harness.
`input-equivalence.json` records both commits and the changed paths.

## Unmatched watcher failure

The 40-case watcher/sidecar group had one failure:
`testStartupRebuildsStaleSnapshotAndRechecksAfterActivation`, line 750,
“XCTAssertTrue failed.” All three predetermined alternating Debug control pairs
passed on both pinned #111 and candidate. The original failure remains a failure;
there is no matching-baseline, root-cause or failure-rate claim. The controls and
original output are retained, and the assertion was not weakened.

## Reproducible workloads and measurement limits

Both committed preparers stage and hash one standalone Swift fixture resolver
alongside all three workloads. Pinned #110 (`8976b92`), #111 and candidate each
compiled all three tools and passed a small correctness smoke. Their Core fixture
helper files match their original commits exactly; no local compatibility method
was injected. The #110 support is an explicit older layout, not a claim that every
workload supports arbitrary historical Core interfaces.

The ordinary-verification smoke recorded 5,000 attribute-query calls for #111 and
zero for candidate, preserving acceptance of all ordinary files. These are API
call counts, not filesystem syscall counts. Smoke timing and footprint fields
are explicitly unaccepted and may overlap native preparation.

The user requested ready-PR publication after the pending measurement gate was disclosed. Targeted paired measurements remain unrun. All tools compile and correctness smokes pass, but no timing or footprint sample is accepted.

UI execution, complete native suites and the three full Release pairs are omitted
as selected. No local 10% performance-acceptance claim is made, and this record does
not retroactively complete earlier PRs' unrun gates.

## Failed attempts and raw availability

The first Core compile caught a new test's incorrect `SessionSummary.path` name;
its corrected `sourcePath` assertion passes. The first runner group exposed stale
mock call signatures and a genuine late-signal reporting regression; both were
corrected without weakening cancellation assertions. The first export preparation
rejected #110's one-query verifier under the newer two-query expectation. Explicit
layout validation and its regression now pass; failed exports remain preserved.

`attempts.json` preserves original commands and outcomes. `test-counts.json` verifies
nonzero, exact selected counts. `source-hashes.json` is the single canonical map;
full per-file transformed-export verification remains local. Raw payloads are
local-only at `/Volumes/Pro2T/TraceValidation/link-retarget-verification-followup`, not downloadable repository/CI artifacts.
`raw-artifacts.json` hashes top-level regular files and lists generated directories
without recursively hashing them. Later publication receipts are outside its snapshot.
