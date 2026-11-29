# Link qualification and verification outcome evidence

Follow-up to merged PR #110. Frozen implementation/harness candidate: `238c18079c01c43efb9accaa8fb6c6b57c64fa48`.
Base: `d19d1aa93990430bf00da9e40789c1e0d49a6e44`. Pinned reviewed/performance baseline: `8976b921c1d1217c7984e3a830558b31711639a5`.
Later commits contain validation evidence only.

Link failures now preserve lexical ownership and the last successfully verified
regular-file target. A link to a directory does not withhold the entire target
subtree. Unknown external ownership remains conservative. Failed reconstructed
public adapter values cannot become live files; legacy discovery keeps healthy
files and defers unavailable candidate reads. Scoped link membership is maintained
incrementally; complete scans and configuration changes may still visit the full
membership.

The local verification runner records command outcomes independently of receipt
write errors, preserves the first interruption through reporting, and treats
handler-restoration failures as fatal cleanup failures. Fixture-root overrides
are validated and forwarded to the bounded child. Documented runner commands use
Python 3.13. No application retry timer, schema change, or breaking interface was
added.

## Selected validation

- Debug selections executed 405 cases: 403 passed, one failed, and one skipped. The `/var` alias case skipped under the configured external fixture parent passed separately under the normal temporary-directory layout.
- All 290 indexing cases had no assertion failures; 67 source-safety/metadata cases and eight focused App cases passed. The 40 watcher/sidecar cases include the failure below.
- Fifteen Release behavioral regressions passed. Core tests compiled in Debug and Release; production Debug/Release app builds and Release external-client compatibility passed.
- All 171 script cases passed; the 74-case verification-runner group also passed on Python 3.13. Five ownership repetitions passed: 50 native and 60 script executions.
- Project drift, signing settings, actual app signatures, source/linked-binary network surface, and pinned whitespace passed.
- All 143 canonical tracked-input hashes match candidate Git bytes and the worktree. All 3,015 pre-existing vendor inputs, vendor HEAD and dirty status remain unchanged.

Native validation ran at `5951bd6a701a3fd013f27207d612a3612e165217`. Normal production Sources, native tests,
and configuration are byte-identical to the final candidate. Subsequent changes
only correct standalone harness/API/setup behavior and its script test/documentation;
the final script selection and optimized paired builds cover those changes.
`input-equivalence.json` records the paths; full transformed-export verification
is retained locally.

## Remaining watcher failure

`SidecarDependencyTests/testRelevantChangesSurviveWatcherReplacement` failed at
line 889: “unrelated traffic must not reach the callback.” One of three predetermined
Debug runs at pinned #110 failed at the same assertion; two passed. All three runs
remain recorded in `baseline-comparison.json`. This establishes a matching baseline
failure, not its cause or frequency, and does not turn the candidate run green.

## Targeted measurements and omissions

Targeted measurements were omitted at the user’s direction. Optimized baseline/candidate exports and all three CLI tools compile; no performance sample is accepted.

UI execution, complete native suites, and the three full Release comparison pairs
are omitted as selected. No local 10% performance-acceptance claim is made, and
this evidence does not retroactively complete earlier PRs’ unrun gates.

## Retained failed attempts

Original raw records and commands remain unchanged. Development runner attempts
exposed incorrect old test expectations and missing secondary diagnostics; corrected
runner tests pass. The initial public-candidate regression deleted an unavailable
clone, so conservative lost-origin protection was added. The first frozen indexing
run found four real compatibility failures from validating target type before
provider/membership identity; those were fixed before native revalidation. An
internal former-file retarget probe reproduced stale-row retention and was fixed.

The first paired export was abandoned before optimized building when the native
candidate changed. A later standalone harness compile failed because it called an
internal API; it now uses the public equivalent incremental entry point. A captured
verification smoke failed correctness because requested regular files were absent;
those files are now created before timing. These are retained failed/development
attempts, not accepted performance measurements or unrelated baseline failures.

`attempts.json` contains original command metadata, including failed attempts.
`source-hashes.json` is the single canonical final input map; historical snapshots
remain local. `raw-artifacts.json` inventories top-level regular raw files and lists
generated directories without recursively hashing them. Raw payloads are local-only
at `/Volumes/Pro2T/TraceValidation/link-qualification-runner-outcomes-followup` and are not attached as downloadable repository or CI artifacts.
