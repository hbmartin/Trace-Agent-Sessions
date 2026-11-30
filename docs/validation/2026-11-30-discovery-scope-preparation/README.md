# Discovery scope and preparation validation

Follow-up to merged #113. Implementation and harness frozen at `11b778b6961231f061a631cb39556616f92b8011`,
from base `53ad3437e7139ae77e4c60b20e4fa6e1587830f4`. Publication adds validation evidence only.

An internal transcript link changing during discovery now withholds only its
qualified lexical scope and protected targets. Unrelated deleted rows can settle.
Lost membership identity remains conservatively fenced, including values rebuilt
through the public adapter initializer. Current type and identity checks remain.

Preparation uses original input snapshots, pre-mutation rollback ownership and a
pending recovery journal. The initial manifest remains immutable; validated reruns
record separate attempts. Relative paths, distinct admission layouts, staged edits,
rollback, and cancellation have deterministic regression coverage.

## Accepted checks

- Debug: 414 executed, 413 passed, one fixture-layout skip, zero failures. The
  skipped case passed separately in its required normal-temp layout.
- Release behavior: 22 passed. All 205 script tests passed on the frozen candidate.
- Five ownership repetitions: 70 Core, 15 App and 90 script test executions passed.
- Debug/Release app builds, Core test compilation, external-client Release
  compilation, project drift, signing settings, actual signatures, source/binary
  network checks and pinned whitespace passed.
- All nine standalone workload compiles and nine correctness smokes passed across
  pinned #112, #113 and candidate. Smoke timings and footprint output are excluded
  from performance evidence.
- A public-API executable reproduces #113 retaining an unrelated deleted session
  after an internal-link race; the candidate cleans it up. External-link controls
  remain narrow. Two in-memory negative controls prove the new script regressions
  reject late rollback registration and ignored cancellation.
- All 148 canonical hashes were derived from and checked against the frozen
  commit. Three declared exports and all 3,015 vendor inputs verified unchanged;
  vendor HEAD and dirty state were preserved.

## Limitations and failed attempts

The user explicitly instructed: **“Skip measurements; publish with that limitation.”**
Targeted paired measurements were not run; accepted samples are zero. The runtime
cost of fresh discovery validation remains unmeasured. UI execution, complete native
suites and the three full Release comparison pairs remain omitted as selected.
**No local 10% performance-acceptance claim is made.**

The first candidate broadened localization to public values whose link identity had
been lost. The existing regression caught that in Debug and Release; the correction
passed both final groups. Two test-injection/interface failures and the missing
nested export Git metadata were also corrected. All original attempts and expected
negative-control failures are retained in `attempts.json` and the raw directory.
There is no unsupported inherited/unrelated-failure classification.

Raw payloads are **local-only**, not downloadable repository/CI artifacts. Their
provenance paths and snapshot hashes are in `raw-artifacts.json`. The rejected
candidate export was relocated; `attempts.json` records its old and preserved paths
without rewriting historical commands or snapshots.

No migration, index-format change, public Swift signature change or retry timer.
