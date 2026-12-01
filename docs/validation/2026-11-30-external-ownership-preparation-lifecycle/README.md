# External ownership and preparation lifecycle

Follow-up to merged #115. Frozen candidate `744c59f6ffc151fbeffa8a2bdfaebd18cf854e03`; base `aac2a895cfd23c7ffd13e1157bd7e2f6553385fa`.

Unknown external ownership remains fenced across changed admissions, repeated failures and root-configuration refresh. Captured fallback targets are not treated as successful prior ownership. Qualified discovery settles absence while unrelated internal cleanup proceeds.

Preparation uses phase-owned resources, a durable private journal and event log before exclusive publication, inode-qualified rollback, receipt revalidation, shared verification locking and post-teardown signal adjudication. Rollback retains created directories. Original operation diagnostics survive event-descriptor close errors. Format-3 receipts, CLI arguments and public Swift signatures remain compatible.

Final checks passed: 406 Debug Core cases (one layout-specific skip passed separately), 10 App cases, 24 Release Core behavior cases, and 240 script tests. Five ownership repetitions passed with parsed per-run counts. Debug/Release app builds, external-client compilation, project drift, signing, network and pinned whitespace checks passed.

The public-API control reproduces #115 cold-coordinator loss of stored external A when captured B changes before admission; the candidate retains A and withholds absence. Warm cases and unrelated cleanup pass. Old-workload negative controls fail the new lifetime/status tests as expected. Miniature preparation smokes use disabled measurement counters and are correctness evidence only.

The user explicitly requested: **“Skip measurements; publish with that limitation.”** Optimized pinned-baseline/candidate workloads compile, but no paired measurements were run and zero performance samples are accepted. No local 10% acceptance claim. UI tests, complete native suites and three full Release comparison pairs remain omitted as selected.

One canonical manifest verifies 140 source inputs against the candidate and working tree. 3015 preserved vendor inputs are unchanged. Failed fixture/compiler attempts, the before-fix regression, superseded exports and their manifests remain retained; none is classified unrelated without baseline evidence.

A prior #115 metadata count of 24 preparation tests per repetition undercounted the actual 28; see `historical-count-clarification.json`. This correction is appended without rewriting historical evidence.

Raw payloads are local-only, not downloadable repository/CI artifacts. Provenance: `/Volumes/Pro2T/TraceValidation/external-ownership-preparation-lifecycle-followup`. `raw-artifacts.json` inventories exact paths and hashes. GitHub review threads and Sonar state remain unchanged.
