# Adapter discovery and reconciliation measurements

Current preparation acceptance uses the [portable settlement protocol](#portable-settlement-and-explicit-outcomes) and is **logical publication**, not a promise of
power-loss durability. The [logical publication contract](#logical-publication-contract)
below supersedes earlier synchronization wording in this document. Historical
commands, results and hashes remain evidence of the functional checks they ran.

`SessionSource.supportsFileScopedDiscovery` defaults to `false`. Existing external
adapters receive containing-directory discovery requests for changed files. Trace
accepts only files and coverage within the original request. Returning an empty
successful directory discovery is authoritative classification; thrown errors and
reported discovery failures withhold coverage. Built-in sources opt into exact-file
requests, including deleted paths. An external adapter can opt in under the same
contract without changing its existing discovery/read methods.

Returned files must belong to the requested provider and a compatible configured
root. Canonical aliases and overlapping configured roots share the actual read
outcome. Incompatible identities produce discovery failure rather than successful
coverage. Direct built-in discovery follows full enumeration's hidden/package
policy; an explicitly configured hidden/package root remains eligible.

## Reproducing the optimized reconciliation harness

The decoded-row counter is measurement instrumentation, not a normal TraceCore API.
Apply the same committed preparer to isolated exports using their explicit layouts:

```sh
# Pinned #107 baseline:
python3 Scripts/prepare-reconciliation-benchmark.py --source-root /absolute/baseline --layout count-cache
# This follow-up candidate:
python3 Scripts/prepare-reconciliation-benchmark.py --source-root /absolute/export --layout connection-matcher
xcodebuild build -project /absolute/export/Trace.xcodeproj -scheme Trace \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /absolute/products \
  'OTHER_SWIFT_FLAGS=$(inherited) -DTRACE_CHECKPOINT_BENCHMARK'
xcrun swiftc -O -parse-as-library -DTRACE_CHECKPOINT_BENCHMARK \
  -target arm64-apple-macos15.0 \
  -F /absolute/products/Build/Products/Release \
  -I /absolute/products/Build/Products/Release -framework TraceCore -framework GRDB \
  -Xlinker -rpath -Xlinker /absolute/products/Build/Products/Release \
  Scripts/BenchmarkFixtureRoot.swift Scripts/benchmark-incremental-reconciliation.swift -o /absolute/incremental
/absolute/incremental 1000 candidate ascii
```

Create the export from the pinned Git revision, populate its configured recursive
vendor snapshot, and keep dependency Git metadata local to that snapshot so SQLite
overlay validation can read its pinned originals. Include the package frameworks
embedded in the built app in `DYLD_FRAMEWORK_PATH` when executing a standalone
binary. Record source, dependency, preparer, harness, toolchain and product hashes.
The preparer rejects Git checkouts, missing/duplicate anchors and conflicting
instrumentation; identical second preparation is a no-op. Do not edit the primary
checkout or silently reuse an instrumented framework from another revision.

Use `query-insensitive` and `query-unicode` to isolate a single stored-path query
over up to 1,000 scopes after corpus setup; `ascii` and `unicode` retain the
100-append end-to-end refresh workload. Query mode reports the exact scope count.

The counter counts materialized `IndexedSourcePath` values, not SQLite rows visited
or physical I/O. Predicate-count assertions run separately from accepted timings.
Reservation timing includes per-call latency sampling; validation and retirement
are separate phases. Correctness failures, including on a baseline, invalidate
performance samples. All workload exits unwind fixture cleanup before exiting.

Prepared UI provenance now uses format 2 with product-relative manifest names and
streaming hashes. An old receipt must be prepared again; reuse never rebuilds it.
The existing complete Debug inventory and before/after-case checks remain in place.

Historical #106 exports use `--layout pr106`; #107 uses `--layout count-cache`;
this follow-up uses `--layout connection-matcher`. Missing or incompatible layouts
fail before writing. All three layouts count materialized rows and fallback queries
consistently. `functionRegistrations` counts actual per-connection registrations only
in `connection-matcher`; older layouts substitute the number of fallback queries.
Do not compare those registration values as equivalent metrics. `query-sensitive-ascii` and
`query-sensitive-mixed` separate the first cold query from 100 warm queries.
Actual captured filesystem policies and forced SQL policies are reported
separately; forced queries do not establish physical mixed-volume coverage.

The follow-up's ASCII-sensitive fast path caches a count per provider/root, not
source-path copies. It classifies inside the same writer read snapshot as its
query and qualifies that count by connection identity and SQLite data_version.
Committed membership changes adjust known counts; content appends do not.
Other-writer commits invalidate qualification, and reset/root retirement removes
entries. Unicode-bearing roots retain fallback matching; this does not make
normalization-sensitive filesystems equivalent to APFS. No filesystem policy or
normalization semantics change is implied by the optimization.

External transcript links retain lexical discovery membership separately from their
canonical ingestion identity. A proven link returned by whole-root discovery is
indexed even when its target is outside the root. Narrow link-topology changes
reconcile the owning root when old target membership cannot be proved locally;
no additional watcher is installed for an external directory. File-local identity
failures cannot grant successful root coverage or suppress unrelated cleanup.

The reconciliation matcher function is registered once per connection. Its
context is installed/restored synchronously on the GRDB connection queue and is
not declared pure. Repeated preparation preserves `sourceSHA256` for the original
uninstrumented source; `inputSHA256` identifies the bytes supplied to the first
preparation. The immutable manifest is not replaced on a validated rerun. Current
input hashes and the manifest hash are recorded separately in
`.trace-<name>-attempts/<id>.json`. Changed outputs are atomically replaced.
Reservation benchmark metric
version 2 accumulates admissions before retirement; version 1 measurements must
not be compared without rerunning synchronized harnesses.

## Local UI runner interpreter and interruptions

Invoke `Scripts/run-selected-ui-verification.py` with Python 3.13 or later on
macOS (for example, `python3.13 Scripts/run-selected-ui-verification.py ...`).
The runner requires `os.waitid` with `WNOWAIT` so its direct child remains unreaped
until process-group cleanup is confirmed. Older or incompatible interpreters
exit with code 2 before launching commands, with a failed receipt when writable.
Importing the module does not enforce this execution requirement.

A collected interruption takes precedence over receipt-write errors. Owned-child
cleanup and handler restoration still complete; write and cleanup errors remain
in diagnostics. If terminal persistence is impossible, stderr reports it and the
runner retains the signal-derived exit code. No receipt can be guaranteed on an
unwritable filesystem.

Directory events containing a known external link reconcile its owning root.
Unobserved links behind failed directories cannot establish absence; successful
observations still qualify their own external targets. The protocol's default
scoped discovery retains lexical link membership for identity verification.

Legacy array discovery retains recognized file-link candidates and defers their
individual read failures. Result-based discovery returns healthy candidates plus
file-local failures. Directory-enumeration failures retain their existing error
semantics. Qualified failed-link targets are captured and revalidated; unknown
subtree failures still withhold external absence. Cleanup and navigation share
that qualification, including internal deletion proved by a successful scan.

The first observed interruption has exit-code precedence. Cleanup and handler
restoration failures stop the batch and remain recorded even during interruption.
Receipt errors never replace the immutable command outcome; evidence failure
still fails verification. Secondary write errors remain diagnostic; an unwritable receipt
cannot be guaranteed to exist. Cleanup-benchmark signal masking restores the
previous mask even if interruption occurs while blocking signals.

`benchmark-link-discovery.swift` uses the same exported instrumentation for both
revisions. It separates captured scoped-discovery validation from lexical mapping,
reports process CPU and execution-thread CPU distinctly, and releases captured
inputs before the retained-footprint sample. These targeted comparisons do not
constitute the three-pair local performance acceptance.

Verification may opt into an existing, task-owned absolute fixture directory with
TRACE_TEST_FIXTURE_ROOT (the opted-in Core/App fixture helpers, including their
bounded session-file child) and TRACE_BENCHMARK_TMPDIR
(`benchmark-link-discovery.swift`, `benchmark-incremental-reconciliation.swift`,
and `benchmark-link-qualification.swift`). Both retain system-temporary-directory defaults when unset. Python
fixture checks use their standard TMPDIR. Use the same explicit native workload
root for baseline and candidate; record its volume and permission policy. No
application setting or normal indexing path changes. `TraceTestHooks.fixtureRoot(for:environment:)` is an additive public verification helper; there is no breaking public API change.


## Link qualification follow-up

A directory-target link fails at its lexical location; it does not withhold the
whole target directory. Missing or unreadable links preserve their last verified
file target. Without prior ownership, unresolved links conservatively withhold
external absence. Publicly rebuilt, invalid candidates with unprovable lexical
origin withhold root absence rather than authorizing deletion. Healthy explicit
observations still qualify independently. Known internal deletion remains
qualified by successful coverage of its own source scope.

Link membership uses an actor-owned component index. Incremental maintenance
visits scanned scopes and affected descendants; failures preserve their own
memberships. Full scans and root-context changes still visit retained membership.

Prepare paired link measurements with the same committed script in both exports:
`prepare-link-qualification-benchmark.py --source-root /absolute/export --layout pr110`
for pinned #110, `--layout component-index` for #111/#112, and
`--layout live-admission` for this follow-up. Compile
`benchmark-link-qualification.swift` with `TRACE_CHECKPOINT_BENCHMARK`. Its
`membership`, `membership-prune`, `rich`, `ordinary`, `legacy-1`, and `legacy-8` modes accept
1,000 or 10,000 inputs. Locations count lexical memberships, including unavailable
leaves. Canonicalization counts are function calls, not filesystem calls.
Absorption CPU uses same-thread counters only around synchronous absorption;
process CPU spans execution intervals. Setup, producer writes, validation and
retained waits are outside those intervals. These targeted samples do not replace
three-pair local performance acceptance.

A former internal file proved missing by its own successful scan can settle even
when its alias now points to a directory. Unavailable external identities remain
protected. Top-level diagnostic-write failures retain the command's nonzero exit
code; outside child ownership, signals collect into the same first-signal state.

Captured scoped-verification measurements materialize the requested regular-file
fixtures before timing. Lexical-only modes retain metadata-only fixtures. This
keeps current eligibility validation in the measured path rather than bypassing
it to accept nonexistent synthetic files. Reconciliation instrumentation v4
adds this setup helper; row/counter meanings are unchanged.


## Verified retargets and standalone workloads

A revalidated directory/nonregular target retires the alias's known former file;
other live aliases retain their ownership. The lexical location remains tracked.
Missing or unreadable targets preserve prior identities, and unknown former
ownership withholds external absence for partial or uncertain discovery. An
exhaustive root discovery with only revalidated nonregular-link failures accounts
for every possible regular membership and can settle unreturned external rows.
Built-in ordinary discovery carries historical type provenance only to localize
failures. Verification always checks current type and lexical-to-canonical identity;
cached values cannot admit a replacement symlink. If an ordinary file disappears,
its failure does not block unrelated deletion cleanup. A healthy link that changes
between enumeration and admission also fails only its qualified lexical scope,
including links to targets inside the root. Prior target protection remains in
force; changed roots and unprovable membership remain conservative.

Both committed preparers stage a hashed workload bundle containing the three
Swift workloads and `Scripts/BenchmarkFixtureRoot.swift`. Run the current
preparer against each exported baseline/candidate tree. Compile the shared file
alongside the selected workload, for example:

```sh
xcrun swiftc -O -parse-as-library -DTRACE_CHECKPOINT_BENCHMARK \
  -F "$PRODUCTS" -F "$PRODUCTS/PackageFrameworks" -I "$PRODUCTS" \
  -framework TraceCore -framework GRDB \
  "$EXPORT/Scripts/BenchmarkFixtureRoot.swift" \
  "$EXPORT/Scripts/benchmark-link-qualification.swift" -o "$TOOL"
```

The shared resolver has no TraceCore dependency. No uncommitted Core compatibility
helper is needed. Retain both preparers' source/instrumentation and workload-bundle
hashes. The `ordinary` link workload captures built-in regular files before timing,
then measures actual verification with attribute-query counts. These counts are
API calls, not filesystem syscalls. The pinned #111 and candidate use identical
instrumentation and harnesses; setup, controls, validation and idle remain outside
execution timing. Unsupported historical layouts must fail explicitly.


Qualification instrumentation v2 supports explicit `pr110`, `component-index`
(#111/#112), and `live-admission` (#113 and later) layouts. The verifier's admission
contract is checked independently of shared probe counts; the layouts are not
interchangeable. Preparation recipe/manifest format 3 preserves the initial
source and bundle hashes. Use fresh exports for older or unverifiable receipts.

Both preparers normalize relative and `..` export paths before staging. Captured
input bytes, modes, file identities and parent identities qualify the recipe.
On macOS, preflight requires descriptor-relative atomic exchange and exclusive
rename on the export volume. Unsupported volumes fail before source mutation;
there is no compare-and-replace fallback. The cooperative preparer lock does not
lock editors. Existing destinations exchange inodes with staged candidates; new
destinations use exclusive moves. Rollback uses the same retention operations.
The actual displaced inode survives, including later writes through open file
descriptors. Parent directories remain held and are revalidated before mutation.

Versions, snapshots and mutation events remain under
`.trace-benchmark-history/<transaction>/` until the complete export is explicitly
retired. No-op reuse does not copy source versions. Conflicts preserve encountered
versions and the pending journal; no automatic overwrite retry is attempted.
Hard interruption retains recovery evidence; this is not a power-loss guarantee. Repair or replace the export
rather than deleting its recovery evidence. Ordinary errors retain exit code 2;
SIGINT/SIGTERM settle first and retain exit codes 130/143, with original and
recovery errors reported separately. The initial manifest remains immutable and
reuse produces a separate attempt record. Older recipes require fresh exports.

Consumers must reject `.trace-benchmark-preparation.pending.json` and
`.trace-benchmark-preparation.settling.json`, reject active or invalid coordination
state, and verify all prepared-output hashes immediately before build/use. The shared
`verify_preparation(root, name=...)` helper performs that check for format 3.
Verification certifies a boundary, not immunity from later edits. Never remove
retained versions while editors might still hold the original inodes.

A failed admission keeps both the listed alias target and its current qualified
target, independently of coordinator-local history. This is distinct from fresh,
revalidated nonregular-link discovery. A later authoritative scan can settle true
removal without widening the alias failure to unrelated root contents.

The paired preparation workload is run with the identical harness against both
modules, for example:

```sh
python3.13 Scripts/benchmark-preparation.py --module "$EXPORT/Scripts/benchmark_workload_bundle.py" \
  --revision "$REVISION" --count 1000 --mode commit
```

Use `commit`, `rollback`, and `noop` at 1,000 and 10,000 inputs, with one warm-up
and five recorded samples per revision. Physical footprint and signed retained
growth are separate from retained history disk bytes. Payload collections,
correctness checks, synchronization and exports are excluded from timing.

Historical #112 equivalence evidence groups `benchmark-process-cleanup.py` under
`workloadBundle`. The bundle itself contains four Swift files; the cleanup harness
was separately copied by the recorded preparation driver and hash-verified. Its
recorded hash is valid; this is a staging-label correction, not a new input claim.

The `admission-change` qualification workload captures healthy aliases alongside
independent regular memberships, removes the aliases during setup, and times
verification. Both revisions must retain the independently readable files and
report exactly one failed admission per removed alias. Alias-only cold-coordinator
coverage failures are separate correctness controls, not accepted timing samples.


## Preparation lifecycle and unknown external ownership

A changed admission with no verified prior alias ownership fences external
absence for that configured source. Captured fallback targets remain unproven
across repeated failures and cache refreshes; they are not promoted to successful
ownership merely by being cached. Qualified discovery or exhaustive root
settlement clears that uncertainty. Internal unrelated cleanup remains available.

Preparation owns descriptors from acquisition through settlement. The event log
is initialized and durable, and the private journal is complete and durable,
before an exclusive rename publishes the pending marker. Install and settlement
events are appended afterward. Partial journal writes or event-log open failures
leave no transaction-owned pending marker. Interrupted publication is reconciled
by inode identity. Reuse rechecks the original receipt without rewriting it.

Rollback retains created directories until the complete export is retired. It
never removes a live directory pathname, including an editor's empty replacement.
For a newly created output, an unexpected replacement captured during rollback is
restored exclusively if its live name is free. For an existing output, rollback
restores the original inode by exchange and retains the editor's replacement in
the transaction history. An occupied destination keeps the capture in history
and reports a conflict. Inspection or event-log errors do not suppress guarded
restoration attempts, and all cleanup diagnostics remain separate from the
original operation outcome.

Settlement creates and synchronizes `.trace-benchmark-preparation.settling.json` before
claiming the pending journal. An inspection failure attempts to restore the
claimed journal; the guard keeps verification and preparation blocked even when
that restoration fails. Incomplete settlement requires repair or replacement of
the export. Healthy commit and rollback retire the invocation's guard only after
the journal has been verified and synchronized.

Verification takes a shared, nonblocking preparation lock for the complete
manifest/output read window. It may create a missing coordination lock only when
the current effective user owns the export directory; it does not modify prepared
outputs or receipts. Existing locks are opened read-only. Other users must ask
the export owner to establish a missing lock, rather than creating a private lock
with different ownership. Permission diagnostics retain the underlying cause. This
excludes cooperating writers, not arbitrary later editor writes. Format-3
receipts remain compatible. Incomplete historical journals require repair or
export replacement.

Collected termination is adjudicated after signal handlers and masks are restored,
including teardown following a failed operation. Benchmark status mapping honors
bare and wrapped interruption/exit contracts. Expected rollback tracebacks are
released before retained-memory sampling. Commit, rollback and reuse lifetime
tests use live payload-object counts to detect retained payloads; they do not
measure physical footprint or directly count all exception objects.

Use the same corrected workload harness for both revisions. Fixture setup,
sampler-start synchronization, independent post-run correctness checks, exports
and retained-footprint idle waits are outside timing. Transaction lock acquisition,
internal validation and settlement are included in end-to-end preparation timing.
Process CPU includes sampler activity during that interval; same-thread CPU
measures synchronous preparation separately.

The follow-up evidence includes an accessible dependency comparison and the exact
historical 28-test selector/membership. See
`validation/2026-11-30-external-ownership-settlement/`; historical raw payloads,
commands and digests remain unchanged.


## Preparation provenance and completion

Qualification layouts are checked against exact historical source fixtures:
`component-index` supports both #111 and #112, independently of the optional
captured-type optimization. Instrumentation already present in an export requires
its original matching manifest. Deleting the manifest does not turn prepared
sources into original inputs; use a fresh export instead. Valid reuse preserves
the original manifest bytes and appends a separate attempt.

Payload staging records the actual permission mode of each new file before the
manifest is constructed. Existing-file modes must be preserved before pending
state is published. The observed mode qualifies commit checks, rollback and later
verification; unsupported atomic operations still fail preflight. This permits
volumes with synthesized modes without pretending they enforce POSIX permissions.
The format-3 fields retain their existing meaning and older valid receipts remain
compatible.

`settlementStarted` and `journalVerified` describe intermediate facts. A `settled`
event is appended only after journal verification, synchronization and durable
retirement of the settlement guard. Failures before that boundary leave the
export blocked. A later event-log or descriptor failure is still nonzero, but
reports that commit or rollback already settled; it does not claim an unfinished
recovery journal exists. All structured preparation failures are nonzero, even
when an intercepted `SystemExit` requested zero. Clean bare zero exit requests
remain zero, and SIGINT/SIGTERM retain 130/143.

Exports and their private coordination locks are supported for the same macOS
user. Verification can create a missing lock; it does not change an existing
lock's permissions or bypass it for another user. The stable lock inode remains
for the export's lifetime. Existing-output rollback continues restoring the
original inode and retaining an editor replacement in history, with a conflict;
this follow-up does not adopt a different live-edit policy.

Configured-root aliases are mapped before deciding whether a failed admission
changed a leaf link. A root mapping-context change still requires renewed
ownership qualification; a normal scan with the same context does not invalidate
that qualification. Verification receipts distinguish checks that never started
from captured inputs or artifacts whose final checks were interrupted.


### Discovery failure and validation follow-up

A proven root-mapped lexical origin keeps an admission failure scoped to that
file, including public adapter values without private enumeration evidence.
Unrelated deletions in the same scan may settle. A reconstructed ordinary leaf
requires an available canonical parent; a lost intermediate link remains
conservative. Changed links retain captured/current target protection.

Preparation records staged ownership before validating output permissions.
A rejected existing-file mode retains its candidate with a transaction-local
`<index>.rejected.json` description (destination, input/output hashes and modes,
and phase). This is retained history, not installed output or a published
preparation. Failure to persist that description reports both the original mode
error and the metadata error plus candidate location. Existing history and
exchange/rollback policy are unchanged. A completed rollback is reported
separately from the original preparation failure; it does not move that failure
to a later phase.

Generate and check the project with the XcodeGen version pinned in `.mise.toml`:

```sh
mise install
mise exec -- xcodegen generate
mise exec -- Scripts/check-project-drift.sh
```

The drift check rejects a different generator before touching project files.
Historical qualification fixtures remain byte-for-byte snapshots. The Sonar
configuration excludes only their directory from duplication counting, leaving
other analysis and the quality threshold unchanged.

Appended vendor comparison evidence records each export revision, entry count,
normalized map digest and canonical-map reference. Earlier manifests and raw
attempts are preserved. The three development runs questioned in #118 passed;
their expected fault-injection diagnostics do not make them failed attempts.


### Qualified failures and atomic guard settlement

Private discovery provenance distinguishes ordinary-file failures from link-origin
failures and unresolved discovery scopes. Revalidating a failed link cannot erase
its origin when the path becomes regular. A proven ordinary-file failure with no
uncertain link membership withholds its own scope without fencing unrelated
external rows. Unreadable scopes and lost origins remain conservative. Public
adapter signatures are unchanged.

The private coordination lock now carries a version-1 transaction state. An empty
lock remains compatible with historical format-3 exports; malformed, unknown, or
active state rejects both preparation and verification. Active ownership is
synchronized before publishing a journal. Journal and guard are claimed through
exclusive renames into history and their captured identities are verified there.
Unexpected captures are preserved and restoration is exclusive. A hard termination
between guard claim and validation therefore remains blocked even if both public
marker names are absent. Complete state is synchronized only after successful
claims and directory synchronization; `settled` is appended afterward. No manifest
or recipe migration is required. Do not delete coordination state to bypass recovery.

Guard/journal inspection failures identify their history and coordination locations.
Rollback inspection errors describe an unverified capture, rather than asserting
that an editor changed it. Completed rollback reports the original operation
failure separately; failures after a committed preparation are post-settlement
diagnostics. Late termination preserves the completed outcome and first signal.
Every failed-workload exit is normalized to 1 through 255, or 2 otherwise; a bare
`SystemExit(0)` in a failure path is not a valid measurement.

Reuse caches validated manifest bytes and mode maps, while still checking receipt
identity and live outputs before acceptance. A rejected mode produces a candidate-
specific record containing only retained artifacts. JSON is written to a retained
`<index>.rejected.partial` and exclusively published as `<index>.rejected.json`
after successful writing. Failed metadata publication identifies both retained
locations and the candidate; partial bytes are never presented as complete JSON.

The project-drift check requires Python 3.11 or newer for standard-library TOML
parsing, reads only `[tools].xcodegen`, and accepts a string or version table. Missing
or failing XcodeGen prints the pinned installation instructions before mutation.
These changes have focused functional validation only. Targeted measurements and
the three full Release comparison pairs are omitted by explicit user selection;
there is no new local 10% performance-acceptance claim. Historical measurements
remain separate evidence and are not reclassified by this follow-up.


### Admission provenance and synchronization boundaries

A formerly regular candidate replaced by a symlink retains link-origin uncertainty
at admission. Failure deduplication preserves link evidence ahead of message-text
ordering. An unresolved failure naming a regular external target does not establish
which root alias owned it on a cold scan. Known ordinary failures remain narrow;
a later authoritative scan may settle removal without retaining obsolete rows.

The coordination descriptor is opened nonblocking and checked as a regular file
before locking or reading. Partial active-state errors identify the coordination
path and retained history; repair or replace that export rather than clearing its
markers. A guard that was never claimed is not restored from a nonexistent capture.

Installed file-work outcome, logical publication, and synchronization results are
separate facts. A later flush is not evidence that a failed write was harmless.
The version-2 logical publication protocol below keeps incomplete work blocked
and preserves the installed outcome without certifying physical persistence.
A late SIGINT or SIGTERM preserves that outcome and first-signal status (130/143).

`mise install` now provisions Python 3.13.18 and XcodeGen 2.46.0. The drift checker
compares XcodeGen stdout only and preserves stderr diagnostics separately. Focused
functional checks are required for this follow-up. UI, performance measurements,
complete native suites, and the three Release comparison pairs are omitted by user
selection; zero accepted performance samples and no new local 10% claim.


### Logical publication contract

The version-2 protocol below describes historical records. New preparations use
the portable sealed protocol in the next section; existing records are qualified
according to their recorded version.

An export is accepted at a verifiable logical boundary, with prepared-output
hashes matching the manifest. The protocol does not certify that drive caches
have reached permanent media. No `F_FULLFSYNC` requirement is introduced, and
verification performs no flush to clear an earlier failed write.

Version-2 private coordination records bind the installed outcome and transaction
history to the expected SHA-256 and device/inode identity of both claimed journal
and guard. The complete record is written and synchronized while the guard is still
live. Short writes, truncation and synchronization failures therefore leave an
explicit blocker even if some settled bytes are visible. Outcome remains committed
or rolled back; publication status and synchronization result are reported separately.

After the guard is claimed, verification independently checks the complete proof,
absence of live blockers, current coordination ownership and prepared-output hashes.
Termination before the worker inspects a valid claim may still leave a logically
published export if the verifier can validate the proof. Missing, replaced, foreign
or incomplete claims cannot pass. Errors after that boundary retain the published
outcome and a nonzero exit. Historical empty locks and version-1 records remain
supported with their original hash qualification; format-3 manifests are unchanged.

A complete, owned active record may be unwound once before any output installation
when captured inputs, previous coordination state and marker ownership remain valid.
That writes back the captured prior state rather than accepting a later bare flush.
Ambiguous partial state, foreign ownership, editor changes or failed recovery stays
blocked with the original error and phase-qualified recovery locations. In particular,
the staged journal under the transaction history is identified before public journal
publication. Source receipt reads are nonblocking, reject symbolic/nonregular files,
and release the shared lock on every failure.

Discovery tracks ownership for each failing target, not whether sibling links exist.
Canonical identities and target-volume comparison rules are reused without resolving
all retained targets again. Changed ancestor links and unavailable type observations
retain uncertainty. Confirmed ordinary membership, including non-session replacements
with stable parents, remains narrowly scoped. Python 3.13.18 remains pinned; Python
3.9 support is outside this follow-up.

The #121 validation records remain unchanged. Their passing functional fault tests
did not establish power-loss durability, and the previous statement that a later
successful verification could certify it is withdrawn. This follow-up has focused
functional acceptance only: no UI, measurements, complete native suites or full
Release comparison pairs, and no new local 10% acceptance claim.


### Portable settlement and explicit outcomes

New preparation uses private coordination version 3; format-3 manifests and public
Swift/helper interfaces are unchanged. The settled proof binds relative transaction
history, installed outcome, and journal, guard and completion-seal hashes. Persistent
device/inode numbers are not portable proof: copies, restores and remounts can change
them. Device/inode comparisons still fence descriptors and atomic claims during the
live transaction.

The expected proof is written and synchronized while the settlement guard remains
live. After claiming and validating that guard, preparation writes and synchronizes
`.completion-seal.candidate` in the owned history and exclusively publishes it as
`completion-seal.json`. That seal is the logical publication boundary. A crash after
guard rename but before validation or seal publication cannot pass. A valid published
seal may be verified independently after interruption. Partial seal preparation,
foreign claims, malformed binding and live blockers remain rejected. Later directory,
audit or descriptor errors preserve published file work and return nonzero. No flush
at verification repairs a failed write or certifies power-loss persistence.

Historical empty locks and version-1 records retain their prior qualification.
Version-2 proofs with matching live identities retain their prior hash/claim checks.
If those saved identities differ, portable reuse additionally requires a final,
complete JSONL `settled` event matching the outcome in the same bound history. The
reader opens a regular no-follow/nonblocking event file and examines at most its
last 64 KiB. Partial, missing, unsafe or contradictory legacy evidence remains
blocked with a fresh-export diagnostic. Reading does not migrate old manifests.

Coordination parsing, retained prior bytes and final comparison share one captured
snapshot. Later reads only compare against that qualified snapshot; they cannot
replace it with unparsed bytes. Unchanged valid prior state after a zero-write
activation failure is `not-installed` without a rewrite. A complete verified unwind
also reports `not-installed` when synchronization failed, preserving that failure
separately. Ambiguous bytes, changed inputs or foreign ownership remain blocked.
The existing receipt is included among the captured inputs checked during unwind.

File work, publication and synchronization are independent reported facts. Ownership
errors before writing do not claim that synchronization ran. Error labels identify
the actual publication phase; only genuinely blocked state receives repair advice.
Original errors, nonzero operation status and the first SIGINT/SIGTERM remain intact.

Rollback audit events are ancillary evidence: a failed event write does not suppress
restoration or a separately verified completion seal. Such a transaction can be
logically usable with an incomplete audit log while its operation still returns a
nonzero error and preserves every diagnostic. The seal is mandatory and is not an
audit event. The extra final-event requirement applies only to portable legacy
version-2 records whose filesystem identities no longer match.

Admission failure caused by a changed ancestor retains both its captured target and
qualified current canonical target, including during subsequent failure revalidation.
A regular leaf is not assumed to be a leaf symlink. Neither old nor new affected
source can be reported absent until authoritative recovery qualifies it; unavailable
ancestry remains provisional. The socket regression uses `/usr/bin/python3` like
other native fixtures, independently of XCTest PATH. Repository scripts remain
pinned to Python 3.13.18; this is not general Python 3.9 support.

This follow-up has focused correctness acceptance only. UI, measurements, complete
native suites and full Release comparison pairs are omitted by user selection;
zero accepted performance samples and no new local 10% acceptance claim. Historical
#122 commands, results and raw payloads are preserved, with its earlier guard-claim
publication boundary identified as version-2 behavior.


### Missing ancestry and phase-qualified settlement follow-up

A confirmed missing parent is distinct from unreadable or non-directory ancestry.
Changed-link evidence retains the captured and prior targets without inventing a
new canonical target. Known ownership therefore protects only the affected targets;
unknown ownership and genuinely unavailable ancestry retain their conservative
external-coverage fence. Healthy admission adds no extra filesystem read.

An invocation starts with publication `not-started`, which does not certify the
current export's health. Activation transitions to `blocked`; verified unwind can
report `not-installed`. Errors before activation carry no false blocked/repair
advice. Successful synchronization is recorded before later visibility inspection,
independently of logical qualification and without a power-loss guarantee.

After live guard identity and content have been validated, failed seal-rename
reconciliation uses the same content and coordination proof as portable verification.
A byte-identical published seal can qualify on another inode; it does not make a
foreign live guard acceptable. A missing seal is unpublished, not an additional
inspection fault. Corrupt or unsafe evidence remains blocked. The original rename
error and nonzero operation result survive even when publication qualifies. Errors
identify the actual failed operation independently of the final publication outcome.

The two settlement crash-boundary suites share a 30-second child deadline. Set
`TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS` to a finite value from 1 through 300 for a
slower runner. Timeout remains a test failure and includes boundary, command and
captured stdout/stderr after the child has been killed and reaped. Historical
10-second timeout attempts remain preserved; their cause is not reclassified.


### Coherent absence and shared reporting context

A captured resolved identity is a hint for failed admission, not proof of current
absence. The failure qualifier refreshes the lexical path's mapping and rejects a
changed hint as unavailable. Missing-parent qualification requires missing status
for the lexical leaf and its parent, followed by a leaf recheck. Captured/prior
targets remain protected; dangling, unreadable and non-directory ancestry remains
conservative. These are bounded observations, not an atomic filesystem snapshot.
The internal invocation-owned failure probe runs only during failed qualification;
healthy discovery adds no filesystem lookup or probe invocation.

Signal handling, descriptor ownership and preparation share a private invocation
reporting context created before setup. The original failed operation stays separate
from the current recovery phase and final publication outcome. Error objects receive
independent snapshots. Optional diagnostic fields `failed_phase`, `phase`,
`sync_phase` and `sync_steps` preserve existing helper call forms and status values;
the persisted preparation formats and public Swift signatures are unchanged.

`not-started` describes activation, even when staging has retained candidates and
an event log. Setup, late-signal and descriptor errors carry the same phase context.
Messages do not print an empty recovery-failure label. Handler-restoration failures
retain an earlier body exception, or the completed outcome when the body succeeded.

Synchronization is tracked separately for activation, completion record, seal
staging, publication directories and pre-install unwind. Staging completion never
stands in for publication-directory synchronization. A rename error may reconcile
to a valid published seal while directory synchronization remains not started;
the original rename operation and nonzero exit remain visible. Verification does
not add a flush, and no physical/power-loss persistence guarantee is introduced.

The portable, logical and crash-support test modules support direct scripts,
individual unittest paths/modules and discovery without a PYTHONPATH workaround.
The shared child deadline remains 30 seconds by default, configurable from 1 to
300 seconds. Diagnostic formatting uses deterministic timeout injection. The real
kill/reap fixture has an owned readiness pipe, a 30-second startup bound and a
five-second exceptional cleanup bound, so its one-second command timeout starts
only after fixture startup and output are ready. Historical startup/timeout causes
remain unclassified.


### Missing ancestry and signal ownership follow-up

Failed admission walks missing lexical ancestors to an available directory anchor.
A higher dangling alias, unreadable ancestry, a cycle or a non-directory component
remains unavailable; it cannot qualify external absence. A healthy alias can
still establish a directory anchor for genuinely missing descendants. Identity and
leaf status are checked again before reporting missing. Captured/prior targets
remain protected. This bounded observation is not an atomic filesystem snapshot;
healthy admission adds no filesystem call.

Signal ownership captures both original handlers before installing collectors.
Failed entry restores every saved handler; exit attempts every restoration even
when an earlier one fails. Handler mutation is masked and the prior signal mask
is restored during cleanup. Unresolved restoration fails the invocation and keeps
all diagnostics. A collected signal records interruption location separately from
an operation failure: successful settlement remains committed/published, while the
invocation retains the first signal's nonzero exit. A genuine operation failure
remains the original failure when a signal or cleanup error follows it.

Structured errors retain their journal and seal locations through outer teardown.
Optional `operation` and `interruption_phase` diagnostics preserve existing helper
call forms; read-only verification uses verification-specific wording. Empty
diagnostic lists produce no separator. The pending journal's publication-directory
sync has a separate retained step, so later rollback sync cannot obscure its
failure. No persisted format, public Swift signature, live proof qualification,
verification-time flush or physical/power-loss guarantee changes.

The timeout fixture reports failed startup readiness as a distinct RuntimeError.
Its bounded readiness and kill/reap cleanup remain separate from the expected
workload timeout assertion.

### Ancestry bounds and signal reporting

The ancestry walk uses the failure's originating root, its frozen scan path and
the volume's case policy. A receiving root can share the failure, but its
ancestors cannot establish absence on behalf of a missing nested root. The walk
is bounded by lexical membership. Checking an interior symlink can inspect a
target directory outside that boundary. If the configured alias disappears or
is repointed, reads still start from the frozen scan path. An unavailable nested
root fences its own reconciliation and the matching subtree in an ancestor root
for the same agent. The ancestor holds prior link targets and defers external-row
cleanup until discovery can verify that subtree.
The coordinator checks relevant nested directories around each attempt using the
final scopes after incremental widening. Built-in adapters also record whether
the walk encountered each expected directory. A later availability check cannot
clear a failure observed during the earlier walk. If an ancestor traversal
fails above a readable nested directory, the failure stays with the ancestor
and the nested directory can still be reconciled through its own configured
root. A missing nested root under a hidden or package directory can report its
own error without blocking an ancestor scan that excludes that directory.
A never-scanned, non-symlinked default root that stayed absent throughout the
attempt stays optional. This includes a default path whose parent is a file. If an
adapter reports only that its own root is missing from a narrower scope, the
coordinator confirms that the captured root path is absent before suppressing the
error and leaving the root unscanned. An unreadable root, a file at the root
path, and a previously scanned root that is absent still receive diagnostics.
Descriptor exhaustion withholds coverage while leaving the affected scan
history available for a retry, even when another visit opens the same directory.
An affected ancestor remains queued for whole-root reconciliation until qualified
cleanup completes, even across restarts. A whole-root scan can refresh the list
of blocking nested directories while cleanup is still pending. Automatic
availability checks run on a shared filesystem queue with four running slots
per process and at most two probes per scheduler. A running probe holds its slot
until its filesystem calls return, including after its scheduler stops. Checks
start after five seconds and back off to one minute. When all slots are in use,
polling waits for capacity. A matching filesystem event or reconciliation
request can schedule a whole-ancestor verification once its scan backoff
expires. Verification can run while all four process slots are reserved, while
both local slots have been held for five seconds, or after the ancestor's own
probe has held its slot for five seconds. A matching request remains pending
while its probe runs. Matching events can bring an availability check forward,
with at least five seconds between checks. Repeated events leave the whole-scan
backoff intact.

A whole-root scan that verifies the last blocker cleared can make reconciliation
ready while a probe is waiting or running. A whole-root scan that refreshes the
blocker list also satisfies a pending verification. If a covering ordinary
scan finds no remaining blockers and hits the descriptor limit, the retry waits
for its existing deadline or another five seconds, whichever is later. An
availability check can still advance a retry when blockers remain. A failed
deferred scan keeps its backoff while coverage is uncertain or discovery or
file reads fail. A verification scan that establishes a whole-root blocker
view and finds only nested blockers keeps its scan backoff and allows matching
events to advance the next availability check. A first ordinary scan keeps its
own retry budget while earlier nested work is deferred. After that budget is
spent, the deferred whole-root scan takes
ownership of descriptor-limited work and failed external targets it can cover.
Ordinary scans that cover the ancestor include those targets, but a failed
ordinary scan retries or parks only the work it was asked to do.
Failures handed back after the blocker clears get one ordinary retry after five
seconds or join an already scheduled ordinary retry.
Incomplete link history cannot establish external absence.
Conflicting observations of the same link preserve uncertainty and all observed
targets for reconciliation. Equivalent observations share coverage work. Link
history uses the verified lexical link location, even when a diagnostic refers
to the target's scope.
An unmounted interior mount point that leaves an empty directory behind can still
look like a directory anchor.

A sole interruption during signal handler entry or exit is re-raised to Python
callers as the original `KeyboardInterrupt` or `SystemExit` once handlers and the
mask are restored. The preparation CLIs report the recorded settlement and lock
evidence if restoration is interrupted after commit. They exit nonzero without writing
the manifest to stdout. Signals collected during preparation still carry
structured settlement information when available. If a handler or mask fault
follows a pure interruption, the fault is primary and the first signal is
recorded separately. An earlier operation fault stays primary.
Only unresolved restoration steps are retried, and repeated reports of the same
fault appear once. A genuine restoration fault after settlement includes the
coordination lock path when no more specific recovery evidence exists. A handler
that Python cannot restore is refused before any handler or export changes.

Descriptor cleanup and rollback faults keep their operation labels when an
interruption preceded them. This includes rollback conflicts that retain evidence
and block export verification. Failures after initial verification are labeled
`verification` or `preparation setup`. Read-only verification messages omit
publication and synchronization states.

## Scan and recovery contract

A provider may enumerate a parent to answer a file request. Only the verified request scopes authorize removal. Admission uses the captured root mapping and provider identity. Equivalent warnings may collapse after every observation has contributed to protection. Link history is read before pruning and failed sites retain the last qualified targets. Unknown ownership can withhold external absence while a proven sibling deletion proceeds.

One reader handles each provider and canonical target. Every accepting root and verified lexical alias shares the read outcome. A partial final line keeps its uncommitted suffix. Failed or incomplete reads withhold navigation at the affected paths. A failed external read also holds dependent stream work. An independent stream can advance through its own completed prefix.

An unavailable nested owner adds a blocker. An examined whole root may replace its blocker list. A later availability check cannot supply a missed directory walk. Only a qualifying cleanup can complete the matching durable root token. A narrow refresh can commit bytes while that token remains pending. A concurrently changed source stays indexed for fresh observation. An old generation cannot delete from its replacement.

The checkpoint probe remains in `IndexScheduler.swift`. The ingress preparer recognizes the mailbox in both the historical `TraceModel.swift` and current `IndexingService.swift` layouts. The current driver imports the app-only TraceCore routing interface, so it measures the same classification and reservation work as the app. The preparation contract still selects whether historical fixtures retain topology fields. Run the preparer on an isolated export of the revision under test.
