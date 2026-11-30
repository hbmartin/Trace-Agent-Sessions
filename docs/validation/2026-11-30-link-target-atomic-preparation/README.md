# Captured link targets and atomic preparation

Follow-up to merged PR #114. Candidate `20a80c20a3494d134fb65d384cd74be5593be2ad`; base `f25788de469d1586b607f2a0d4851e94c6c306de`.

Changed alias admission preserves captured and current targets without blocking unrelated root cleanup. Preparation exchanges existing destinations atomically, installs new paths exclusively, and retains displaced inodes and snapshots until the export is explicitly retired. Rollback preserves concurrent edits and deletion intent. Interrupted cleanup retains the original failure and signal-derived exit.

The canonical source manifest verifies 139 inputs against the candidate. Native binaries and Swift harnesses were built at `51b0d74`; all 78 native input hashes are identical at the final candidate. The later changes affect Python preparation and its regressions and have separate final validation. Prior candidate manifests and raw attempts remain retained.

Passed: affected Debug Core/App groups, the skipped layout-specific case separately, 23 Release Core behavior cases, 225 script tests, five focused ownership repetitions, Debug/Release app builds, external-client compilation, drift, signing, network and pinned whitespace checks. The public-API probe reproduces #114 cold-coordinator row loss and verifies candidate cold/warm preservation. The hashing negative control fails when only cancellation forwarding is removed.

Targeted paired workloads are compiled but unrun. The user requested the ready PR while this gate remained incomplete; publication does not assert a measurement waiver or performance acceptance. There are zero accepted measurement samples and no local 10% acceptance claim. UI tests, complete native suites and three full Release comparison pairs are omitted as selected.

The broad Release test-build attempts failed and are retained; Release App test sources reference DEBUG-only hooks. Required Release app and scoped Core checks passed separately. These failures are not labeled unrelated without matching baseline evidence.

Seven applicable style alerts are addressed alongside the fixes. Two pre-existing style alerts, the exception-test false positive, and the already-correct success-cleanup interruption path remain documented in the PR #114 triage records. GitHub threads and Sonar state are unchanged.

Raw payloads are local-only, not downloadable repository or CI artifacts. Provenance: `/Volumes/Pro2T/TraceValidation/link-target-atomic-preparation-followup`. See `verification.json`, `native-proof.json` and `raw-artifacts.json`; expected negative controls are distinct from final verification.
