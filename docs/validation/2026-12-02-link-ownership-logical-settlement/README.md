# Failed-link ownership and logical settlement

Follow-up to merged #121. Frozen implementation and harness: `0f38957c53f2b8abe3438ce97760305c62203b21`. Base: `ab275b06df4d7f7cc90d20e1fae5b369a3e27692`.

Healthy sibling links cannot retire uncertainty for another external target. Repeated cold/warm failure, changed ancestor links, permission denial, loops and non-directory parents preserve affected rows and withhold absence. Stable directory/FIFO/socket replacements remain file-scoped and do not block unrelated cleanup. Type failures distinguish confirmed absence from unavailability without resolving every retained target again.

Preparation preserves committed or rolled-back file work independently of logical publication and synchronization. Version-2 completion records bind claimed journal and guard hashes/device/inode before the guard is claimed. Partial writes, truncation and failed synchronization leave a blocker; a later verification flush cannot certify them. Valid kill-after-claim proof can qualify publication independently. Fully owned pre-install failure can restore captured prior state once, while ambiguous or foreign state stays blocked. Safe receipt reads reject FIFO/symlink inputs and release locks.

All 47 final checks passed: 419 selected Debug Core tests (one layout-specific skip covered by 5 supplementary tests), 10 App tests, 37 Release Core tests and 329 script tests. Five repetitions each passed 29 Core, 70 preparation, 12 tooling, 19 prior settlement-contract, 10 prior synchronization-contract and 21 new logical-publication methods. Debug/Release builds, external-client compatibility, pinned tools, project drift, signing, network surface and pinned whitespace passed.

The authoritative native control uses exact merged-#121 production bytes: four failed methods with 15 assertion failures and no unexpected errors; the ordinary-file safety companion passes. Six before-fix script methods report seven assertion records including subtests. Initial bind/socket fixture failures, development failures and instrumentation-marker corrections remain separate in `failed-attempts.json`. Final error assertions require original causes, retained outcomes, blocked/publication state and unchanged foreign data.

Python 3.13.18 and XcodeGen 2.46.0 are exact existing installations registered in task-local mise state. No global or clean-download provisioning claim. Duplicate IssueReporting-class diagnostics remain in native logs; checks are not described as warning-free. Python 3.9 support is outside scope.

UI, all measurements, complete native suites and three Release comparison pairs are **omitted as selected**. Zero accepted performance samples; no new local 10% acceptance claim. No physical disk-loss, multi-account, exFAT/FAT/SMB or drive-cache durability acceptance. Historical evidence is preserved and qualified by `contract-qualification.md`; logical verification is not physical persistence certification.

All 151 canonical source inputs match the frozen commit and tested checkout. The preserved 3015-entry vendor snapshot matches its historical canonical map after final builds, including pre-existing local edits not claimed as committed. Seven tested binaries are hashed in the local inventory.

Raw payloads are **local-only**, not downloadable repository/CI artifacts. Exact commands, results, source hashes, prior snapshots, product hashes, failed attempts and vendor provenance are recorded in the companion JSON files. Hosted CI remains separate.
