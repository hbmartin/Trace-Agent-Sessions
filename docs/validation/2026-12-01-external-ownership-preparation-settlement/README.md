# External ownership and atomic preparation settlement

Follow-up to merged #119. Frozen implementation and harness: `66f6f46cdce682298935ad9f9a01597ddabbeed7`. Base: `3099b6cbedba08d40e7eb8d72890bd29b76eb3ff`.

Ordinary discovery failures no longer imply unknown external alias ownership. Provenance survives revalidation, preserving cold/warm link failures and unresolved discovery scopes while allowing unrelated removed external rows and navigation absence to settle.

Settlement claims the guard into history instead of unlinking a checked live pathname. Version-1 private coordination state remains active until claims and synchronization complete, so hard termination during guard retirement cannot enable consumption. Empty historical locks and format-3 manifests remain supported. First-signal precedence, successful rollback, committed output and later evidence errors remain distinct. Failed workloads cannot return success through zero or truncated exit codes. Reuse avoids duplicate manifest validation while retaining live receipt/output checks. Rejected metadata lists only actual artifacts and is published atomically. TOML pins and missing-generator diagnostics are validated before project mutation.

All 36 selected final checks passed: 411 selected Debug Core cases (one layout-specific skip covered by 5 supplementary cases), 10 App cases, 29 Release Core cases and 298 script cases. Five repetitions each passed 21 Core, 70 preparation, 12 evidence and 19 settlement-contract cases. Debug/Release builds, external-client compilation, pinned project drift, signing, network-surface and pinned whitespace checks passed.

The native negative control uses exact #119 production code: one failed test with 14 assertion failures; both safety companions pass. The script before-fix control records 22 assertion failures and one error across 15 methods, including subtests. The development suite's three legacy exit-status expectations and their correction remain preserved separately. No failing assertion was weakened to classify an unrelated failure.

UI tests, performance measurements, complete local native suites and three Release comparison pairs are **omitted as explicitly selected**. Zero accepted performance samples; no new local 10% acceptance claim. Script tests of comparison drivers use synthetic fixtures, not performance workloads. Historical measurement evidence is unchanged. The prior hosted App pending-receipt assertion remains unclassified; its unchanged selector passes the selected local App group. Hosted CI status is separate.

All 149 canonical source inputs match the frozen commit and tested worktree. The same preserved 3015-entry vendor snapshot matches the canonical historical map after final builds; local vendor edits are not claimed as committed. Raw reports and committed copies use identical bytes. Ownership/permission failure tests are deterministic injections, not multi-account or real exFAT/FAT/SMB acceptance.

Raw payloads are **local-only**, not downloadable repository/CI artifacts. See `verification.json`, `source-hashes.json`, `vendor-verification.json`, `failed-attempts.json` and `raw-artifacts.json` for exact commands, outcomes, hashes and provenance.
