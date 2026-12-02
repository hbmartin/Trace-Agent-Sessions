# Discovery provenance and settlement durability

Follow-up to merged #120. Frozen implementation and tooling: `14c1db53ea8437f70526351e2959fc4d96bbb683`. Base: `4784110470e04320e7efe78efef63c83babecf8e`.

A replacement symlink cannot retain ordinary-file admission provenance. Failure deduplication preserves link evidence, including revalidated unknown link origin, before message order. Unresolved regular external targets remain ownership-uncertain on cold scans. Both row-deletion reproductions are fixed while known ordinary failures remain narrow and later authoritative discovery can settle removal.

Preparation records installed outcome independently from confirmed coordination synchronization. Late signals preserve committed/rolled-back output and first-signal exit status. Verification and reuse must synchronize settled state successfully; a later successful verification can confirm durability after a writer sync failure. Malformed and active state remain blocked with recovery locations. Nonblocking descriptor opening rejects FIFO locks, failed initial guard claims do not attempt nonexistent restoration, and cached-mode comments match live validation.

All 42 selected final checks passed: 414 selected Debug Core cases (one layout-specific skip covered by 5 supplementary cases), 10 App cases, 32 Release Core cases and 308 script cases. Five repetitions each passed 24 Core, 70 preparation, 12 tooling, 19 settlement-contract and 10 durability cases. Debug/Release builds, external-client compatibility, exact pinned tools, project drift, signing, network surface and pinned whitespace passed.

Negative controls use exact merged-#120 production bytes: three failed native tests with twelve assertion failures, while the ordinary-file safety companion passes. Eight before-fix script methods record ten assertion failures and one error including subtests. The initial Swift comparator build failure and the rejected Python registration are preserved separately; both were corrected before freezing. Final tests strengthen structured-outcome assertions rather than removing error checks.

The pinned task-local mise environment resolves Python 3.13.18 and XcodeGen 2.46.0. It registers existing installations without changing global tools; clean-download provisioning is not claimed. XcodeGen version matching ignores stderr warnings and preserves their diagnostics. Existing duplicate IssueReporting-class warnings remain in native logs; these checks are not described as warning-free.

UI tests, performance measurements, complete native suites and three Release comparison pairs are **omitted as explicitly selected**. Zero accepted performance samples; no new local 10% acceptance claim. Comparison-script tests use synthetic fixtures, not measured native workloads. Historical evidence remains unchanged. Synchronization and permission faults are deterministic injections, not real disk-failure, multi-account or non-POSIX-filesystem acceptance. Hosted CI status is separate.

All 150 canonical source inputs match the frozen commit and tested checkout. The preserved 3015-entry vendor snapshot matches its canonical historical map after final builds, including pre-existing local edits that are not claimed as committed. Raw reports and committed copies use identical bytes.

Raw payloads are **local-only**, not downloadable repository/CI artifacts. Exact commands, outcomes, hashes, before-fix sources and provenance appear in `verification.json`, `source-hashes.json`, `vendor-verification.json`, `failed-attempts.json` and `raw-artifacts.json`.
