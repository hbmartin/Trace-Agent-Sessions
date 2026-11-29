import Foundation
import TraceCore

// Compiled without @testable to keep the discovery failure scope usable by clients.
struct ExternalDiscoverySource: SessionSource {
    let agent = AgentKind.claudeCode
    let roots: [SourceRoot]

    func discover() throws -> [DiscoveredSourceFile] { [] }

    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let requested = paths?.sorted().first ?? roots[0].url.path
        return DiscoveryResult(failures: [DiscoveryFailure(
            agent: agent, root: roots[0].url,
            path: "/unmappable/failed-directory", message: "unreadable",
            requestedScopePath: requested
        )])
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        throw NSError(domain: "ExternalDiscoverySource", code: 1)
    }
}

// Keep both scheduler entry points available without @testable imports.
func compileRebuildResetCallbackClient(_ scheduler: IndexScheduler) async {
    await scheduler.request(rebuild: true)
    await scheduler.request(rebuild: true, onRebuildReset: {})
    await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: {}, automaticallyRetryReset: false)
}

func compileResolvedReleaseFunctionReference() {
    let wait: @Sendable (String, Int) async throws -> Void = TraceTestHooks.waitForRelease(path:timeoutMilliseconds:)
    _ = wait
}

// Additive navigation references remain usable without @testable or row-ID assumptions.
func compileNavigationReferenceClient(_ database: IndexDatabase, sessionID: Int64) async throws {
    let reference: SessionNavigationReference? = try await database.captureNavigationReference(sessionID: sessionID)
    if let reference { _ = try await database.resolveNavigationReference(reference) }
}

func compileOrdinaryCoverageClient(_ scheduler: IndexScheduler) async {
    await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: {},
        automaticallyRetryReset: false, onOrdinaryWorkCompleted: {})
}

func compileGenerationOwnedNavigationClient(_ database: IndexDatabase, scheduler: IndexScheduler, sessionID: Int64) async throws {
    let generation: IndexContentGeneration = database.contentGeneration
    _ = try await database.session(id: sessionID, expectedGeneration: generation)
    _ = try await database.transcriptSnapshot(sessionID: sessionID, expectedGeneration: generation)
    let captured = try await database.captureNavigationReferences([sessionID: nil], expectedGeneration: generation)
    _ = try await database.captureNavigationReferences([sessionID: nil], expectedGeneration: generation, expectedReferences: captured)
    if let reference = captured[sessionID] { _ = reference.preservingAnchor(from: reference) }
    if let reference = captured[sessionID], let identity = try await database.messages(sessionID: sessionID).first?.navigationIdentity {
        _ = reference.matchesAnchor(identity)
    }
    _ = try await database.resolveNavigationReferences(Dictionary(captured.values.map { ($0, Optional<Int>.none) }, uniquingKeysWith: { _, last in last }))
    await scheduler.requestOrdinaryRecovery(reconcile: true, onOrdinaryWorkCompleted: {})
}

// Shared checkpoint admission is additive; legacy entry points above stay usable.
func compileReservedCheckpointClient(_ database: IndexDatabase, coordinator: IndexCoordinator) async throws {
    var changes = SourceChanges()
    changes.wrappedStreams = ["external"]
    let ledger = IndexCheckpointLedger()
    ledger.seed(stream: "external", checkpoint: try await database.eventCheckpointRecord(volumeID: "external"))
    let reserve: ([String: UInt64], [String: Set<String>], Bool, Set<String>, Set<String>, Set<String>) -> IndexCheckpointReservation = ledger.reserve
    _ = reserve([:], [:], false, [], [], [])
    _ = ledger.reserve(watermarks: [:], streamRoots: [:], hasIndexWork: false)
    let reservation = ledger.reserve(watermarks: ["external": 100], streamRoots: ["external": ["/tmp/external"]],
        hasIndexWork: true, wrappedStreams: changes.wrappedStreams, paths: ["/tmp/external/session.jsonl"])
    let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
        checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            try? await database.saveQualifiedEventCheckpoints(updates)
        })
    await scheduler.request(paths: ["/tmp/external/session.jsonl"], onRebuildReset: {}, onRebuildDeferred: {},
        onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
    await scheduler.requestOrdinaryRecovery(paths: ["/tmp/external/session.jsonl"], checkpointReservations: [reservation])
    await scheduler.stop()
}

func compileCheckpointAvailabilityClient(_ coordinator: IndexCoordinator, ledger: IndexCheckpointLedger) async {
    let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
        checkpointLedger: ledger, didChangePausedCheckpointStreams: { paused in _ = paused })
    await scheduler.stop()
}

// Prepared inputs are additive; the existing reservation signatures stay usable.
func compilePreparedCheckpointClient(_ ledger: IndexCheckpointLedger, changes: SourceChanges) {
    let prepared = IndexCheckpointInputs(watermarks: changes.watermarks, streamRoots: changes.streamRoots,
        hasIndexWork: changes.hasIndexWork, wrappedStreams: changes.wrappedStreams,
        paths: changes.paths, reconciliationPaths: changes.reconciliationPaths, streamEpochs: changes.streamEpochs)
    _ = ledger.reserve(prepared)
}

func compileCanonicalCheckpointClient(_ ledger: IndexCheckpointLedger, changes: SourceChanges) {
    let prepared = IndexCheckpointInputs(watermarks: changes.watermarks,
        canonicalStreamRoots: changes.streamRoots.mapValues { Set($0.map(TraceFileIO.canonicalPath)) },
        hasIndexWork: changes.hasIndexWork, wrappedStreams: changes.wrappedStreams,
        canonicalPaths: Set(changes.paths.map(TraceFileIO.canonicalPath)),
        canonicalReconciliationPaths: Set(changes.reconciliationPaths.map(TraceFileIO.canonicalPath)),
        streamEpochs: changes.streamEpochs)
    _ = ledger.reserve(prepared)
}

func compileMultiAnchorCoverageClient(_ database: IndexDatabase, progress: IndexProgress, sessionID: Int64) async throws {
    let generation = database.contentGeneration
    let reference = try await database.captureNavigationReference(sessionID: sessionID)
    let requests = [NavigationCaptureRequest(sessionID: sessionID, expectedReference: reference, anchorGeneration: generation),
        NavigationCaptureRequest(sessionID: sessionID, expectedReference: reference, stableAnchor: reference, anchorGeneration: generation)]
    let captured: [SessionNavigationReference?] = try await database.captureNavigationReferences(requests, expectedGeneration: generation)
    if let reference = captured.first ?? nil, let coverage: IndexNavigationCoverage = progress.navigationCoverage {
        _ = coverage.covers(reference)
        _ = coverage.merging(coverage).contentGeneration
    }
}

// Source work is independent of FSEvents/checkpoint availability.
func compileNavigationWorkClient(_ scheduler: IndexScheduler, reference: SessionNavigationReference,
                                 coverage: IndexNavigationCoverage) async {
    let ledger = IndexNavigationWorkLedger()
    let work: [IndexNavigationWork] = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath("/tmp/source.jsonl")],
        canonicalReconciliationPaths: [])
    var changes = SourceChanges(); changes.navigationWork = IndexNavigationWork.coalesced(work)
    _ = ledger.permitsAbsence(reference, coverage: coverage)
    _ = reference.hasStableAnchor
    await scheduler.request(paths: changes.paths, checkpointReservations: [], navigationWork: changes.navigationWork)
    await scheduler.requestOrdinaryRecovery(paths: changes.paths, checkpointReservations: [], navigationWork: changes.navigationWork)
}

func compilePreparedNavigationClient(_ ledger: IndexNavigationWorkLedger) {
    let inputs = IndexNavigationInputs(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
    let prepared = ledger.reserve(inputs)
    _ = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
    for work in prepared { work.retire() }
}

func compileCommittedScopeClient(_ database: IndexDatabase) async throws {
    let _: IndexScope = database.committedIndexScope
    let _: IndexScope = try await database.storedIndexScope()
}

// Old adapters inherit the conservative default; file-aware adapters may opt in.
struct FileScopedDiscoveryClient: SessionSource {
    var agent: AgentKind { .claudeCode }
    var roots: [SourceRoot] { [] }
    var supportsFileScopedDiscovery: Bool { true }
    func discover() throws -> [DiscoveredSourceFile] { [] }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> { AsyncThrowingStream { $0.finish() } }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> { records(in: file, from: offset, through: boundary) }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage { throw SessionSourceError.unsupportedLocator }
}
func compileDiscoveryCapabilities(_ legacy: ExternalDiscoverySource, _ current: FileScopedDiscoveryClient) -> (Bool, Bool) {
    (legacy.supportsFileScopedDiscovery, current.supportsFileScopedDiscovery)
}

// Observed locations remain separate from canonical ingestion identities.
func compileFileLocationPreparation(_ path: String, root: TraceFileIO.CanonicalPath) {
    var resolver = TraceFileIO.FileLocationResolver()
    let location = resolver.location(path)
    _ = location.isWithin(root)
    _ = location.matchesCanonicalPath(TraceFileIO.canonicalPath(path))
}

func compileFixturePlacementClient() throws {
    _ = try TraceTestHooks.fixtureRoot(for: "TRACE_EXTERNAL_CLIENT_FIXTURE_ROOT")
    _ = try TraceTestHooks.fixtureRoot(for: "TRACE_EXTERNAL_CLIENT_FIXTURE_ROOT", environment: [:])
}
