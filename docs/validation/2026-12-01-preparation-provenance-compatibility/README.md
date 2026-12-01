# Preparation provenance and completion validation

Follow-up to merged #117. Frozen implementation and harness: `0e8915faf0c1ae9b5a84d1ecb4f77c7d46e37fae`.
Base: `5673ef76fe05c8bbc057e9c4d846deb9b58fe559`. Targeted baseline: `becb2d85e14af2d1f1733f12d242c14e9a72b4cc`.

The follow-up supports real #111/#112 qualification sources, refuses missing original manifests, records actual staged modes for new files, preserves existing modes before publication, and makes structured recovery failures nonzero. Settlement evidence distinguishes journal verification from completed guard retirement and later teardown/evidence failures. Failed ordinary admission through a configured-root alias no longer creates false leaf-link history. Interrupted verification receipts distinguish uncaptured inputs from incomplete final checks.

Validation: 409 selected Debug Core cases with one layout-specific skip covered separately; 10 App cases; 27 Release Core cases; 267 script cases. Five ownership repetitions passed with 19 Core, 3 App and 70 script cases each. Debug/Release app builds, external-client compatibility, project drift, signing, network-surface and pinned whitespace checks passed. Historical #111/#112 optimized exports and the synchronized workload compile successfully.

**Targeted measurements were not run: The user explicitly requested: Skip measurements; publish with that limitation. Zero accepted samples; optimized tools compile.**

UI tests, complete native suites and the three full Release comparison pairs are omitted as selected. No new local 10% performance-acceptance claim. Script tests for the UI runner are noninteractive unit tests, not UI execution.

All 134 canonical source inputs match the frozen commit and tested working files. The preserved 3015-entry dependency map is linked by commit/path/hash and compared across exports; it includes pre-existing vendor edits. Historical commands, digests and raw snapshots are unchanged.

The before-fix script selection ran 14 methods and produced eight assertion-failure records and nine error records, including subtests. The native negative control reproduces one failing test with two assertions under #117's original classification; its companion leaf-link case passes. Original failed attempts and a reporting-parser correction are retained and distinguished from final acceptance.

Synthesized permission modes are tested by fault injection; no real exFAT/FAT/SMB validation is claimed. Cross-user export verification is outside scope. Existing-output rollback retains its documented exchange/history contract, and persistent coordination files remain intentional.

Raw payloads are **local-only**, not attached as downloadable repository/CI artifacts. `raw-artifacts.json` records their provenance paths, byte counts and SHA-256 values. See `verification.json`, `source-hashes.json`, `historical-layouts.json`, `vendor-inputs.json` and `failed-attempts.json` for exact evidence.
