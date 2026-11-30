# Discovery admission and verification finalization

Follow-up to merged #112. Frozen implementation/harness: `a258b07338bcc9882b171cfd69067d60af3f4f32`.
Base: `7d9fa108a65365ba9c126db02de1fd8f9fbf8f46`. Pinned paired baseline: `0377543d4bdfd0b31ed89004fa543c19413cf488`.
The final publication commit adds validation/documentation only. No migration,
index-format change, breaking public Swift signature, or retry timer is added.

Cached discovery now requires current type and lexical-to-canonical identity.
Historical metadata only localizes failures. Exhaustive qualified root discovery
can settle unknown former external ownership when every possible membership is
accounted for; partial, missing, unreadable and unknown discovery remains
conservative. Other live aliases retain ownership.

The verifier holds top-level success until final unchanged-input/artifact checks.
Signal collection spans command admission and finalization. Preparation stages
sources, bundle and receipt together, rolls back failures, and retains an unusable-
export journal when rollback cannot finish. Instrumentation is version 2.

## Accepted functional validation

- Debug groups: 413 executed, 412 passed and one fixture-layout skip. The skipped
  `/private/var` case passed separately under its required normal-temp layout.
- Release behavior: 21 passed. Core/App ownership: 65 + 15 passed across five
  repetitions; script ownership: 65 passed across five repetitions.
- All 190 script cases passed in the final serial run. An earlier attempt failed;
  its inventory timeout and child-join assertion remain unmatched, with no baseline
  attribution. Raw evidence and commands are preserved.
- Debug/Release app builds, Core test compilation, external-client Release compile,
  project drift, signing settings, actual signatures, source/binary network checks,
  and pinned whitespace passed.
- All nine standalone Swift workload compiles and nine correctness smokes passed
  across #110, #112 and candidate. The frozen optimized negative control reproduces
  #112 accepting a cached file replaced by an external symlink; candidate rejects it.
- All 146 canonical inputs, all declared export transformations, and all 3,015
  pre-existing vendor inputs verified. Vendor HEAD and dirty state are unchanged.

## Measurement and availability limitations

Targeted pairs remain required and pending fresh desktop-idle confirmation. They are not waived. Zero performance samples are accepted; ready-PR publication does not complete this acceptance step.
UI execution, complete native suites, and three full Release comparison pairs
remain omitted as selected. No local 10% performance-acceptance claim is made.
Correctness-smoke timing/footprint fields are never accepted as performance samples.

Raw payloads are local-only at `/Volumes/Pro2T/TraceValidation/discovery-admission-finalization-followup`. They are not attached as downloadable
repository or CI artifacts. JSON records include exact commands, selectors, counts,
canonical hashes, failed attempts, export provenance and raw artifact hashes.
