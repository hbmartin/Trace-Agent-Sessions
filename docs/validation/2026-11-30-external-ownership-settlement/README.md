# External ownership and preparation settlement

Follow-up to merged #116. Frozen implementation and harness: `114965441c731d5506d3c93439ed1f521d734793`. Base: `db4693caf34bc33d0e8ccba406b74a5981f2ff38`. Paired baseline: `c3a0035f7eca24380588732f4adb41ad2dda3ba4`.

Unknown external ownership remains protected when a discovered link failure becomes generic during revalidation. The public-API control reproduces the baseline cold-coordinator row loss and false absence authority; the candidate preserves that row and withholds absence. Warm ownership, unrelated internal deletion and later qualified settlement remain covered.

Preparation settlement publishes a durable guard before moving the journal. Inspection/restoration failures remain blocked. Guarded rollback proceeds despite event-log failures and restores unconfirmed editor replacements without overwriting competing entries. Local error ownership and flat cleanup diagnostics preserve original outcomes and termination status. Format-3 verification can create only a missing coordination lock; outputs and receipts remain unchanged.

Final checks passed: 407 selected Debug Core cases (1 layout-specific skip passed separately), 10 App cases, 25 Release Core cases and 250 script tests. Five ownership repetitions passed; exact selections and parsed counts are in `verification.json`. Debug/Release app builds, external-client compilation, project drift, signing, network and pinned whitespace checks passed.

Before-fix fault injection ran 10 test methods and produced 18 failed assertion records and 2 error records. These expected reproductions remain retained separately from the passing final checks.

**Published at the user’s request before targeted measurements. These workloads remain unrun: zero accepted samples; optimized tools compile.** UI tests, complete native suites and three full Release comparison pairs are omitted as selected. No local 10% performance-acceptance claim.

`source-hashes.json` verifies 141 committed inputs against the frozen candidate and working tree. `vendor-inputs.json` supplies the accessible 3,015-entry comparison for the preserved dependency snapshot used with both revisions, including pre-existing vendor edits. `historical-count-reproduction.json` gives the exact selector, source hashes and membership behind the earlier verified 28-test count; original historical commands, payloads and digests are unchanged.

Raw payloads are **local-only**, not downloadable repository or CI artifacts. Provenance: `/Volumes/Pro2T/TraceValidation/external-ownership-settlement-followup`. `raw-artifacts.json` records exact paths and hashes. GitHub threads and Sonar state were not modified; the five rejected/nonactionable alerts are explained in `review-dispositions.json`.
