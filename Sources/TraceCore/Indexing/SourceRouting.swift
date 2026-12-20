import Foundation

// Shared by watcher delivery and replay. Keep the canonical values used
// for classification with both sets of obligations until admission.
@_spi(TraceApp) public struct SourceRoutingPlan: Sendable {
    public var changes: SourceChanges
    public var recoveryEligible: Bool
    private var canonicalPaths: Set<TraceFileIO.CanonicalPath>
    private var canonicalReconciliation: Set<TraceFileIO.CanonicalPath>
    private var canonicalRoots: [String: Set<TraceFileIO.CanonicalPath>]
    private var navigationPaths: Set<TraceFileIO.CanonicalPath>
    private var navigationReconciliation: Set<TraceFileIO.CanonicalPath>
    public init(changes: SourceChanges, recoveryEligible: Bool,
         canonicalPaths: Set<TraceFileIO.CanonicalPath>? = nil,
         canonicalReconciliation: Set<TraceFileIO.CanonicalPath>? = nil,
         canonicalRoots: [String: Set<TraceFileIO.CanonicalPath>]? = nil,
         navigationRoots: [TraceFileIO.CanonicalPath]? = nil) {
        self.changes = changes; self.recoveryEligible = recoveryEligible
        let needsInputs = changes.hasIndexWork || (!changes.watermarks.isEmpty && changes.checkpointReservations.isEmpty)
        self.canonicalPaths = needsInputs ? (canonicalPaths ?? Set(changes.paths.map(TraceFileIO.canonicalPath))) : []
        self.canonicalReconciliation = needsInputs ? (canonicalReconciliation ?? Set(changes.reconciliationPaths.map(TraceFileIO.canonicalPath))) : []
        self.canonicalRoots = needsInputs ? (canonicalRoots ?? changes.streamRoots.mapValues { Set($0.map(TraceFileIO.canonicalPath)) }) : [:]
        let paths = self.canonicalPaths, reconciliation = self.canonicalReconciliation
        navigationPaths = navigationRoots.map { roots in paths.filter { path in roots.contains { $0.contains(path) } } } ?? paths
        navigationReconciliation = navigationRoots.map { roots in
            Set(reconciliation.flatMap { path in roots.compactMap { root in
                root.intersects(path) ? (path.contains(root) ? root : path) : nil
            } })
        } ?? reconciliation
    }
    public mutating func merge(_ other: Self) {
        changes.merge(other.changes)
        recoveryEligible = recoveryEligible || other.recoveryEligible
        navigationPaths.formUnion(other.navigationPaths)
        navigationReconciliation.formUnion(other.navigationReconciliation)
        canonicalPaths.formUnion(other.canonicalPaths)
        canonicalReconciliation.formUnion(other.canonicalReconciliation)
        for (stream, roots) in other.canonicalRoots { canonicalRoots[stream, default: []].formUnion(roots) }
    }
    public var navigationInputs: IndexNavigationInputs {
        .init(canonicalPaths: navigationPaths, canonicalReconciliationPaths: navigationReconciliation)
    }
    public var checkpointInputs: IndexCheckpointInputs? {
        guard !changes.watermarks.isEmpty, changes.checkpointReservations.isEmpty else { return nil }
        return .init(watermarks: changes.watermarks, canonicalStreamRoots: canonicalRoots,
            hasIndexWork: changes.hasIndexWork, wrappedStreams: changes.wrappedStreams,
            canonicalPaths: canonicalPaths, canonicalReconciliationPaths: canonicalReconciliation,
            streamEpochs: changes.streamEpochs)
    }
    public static func checkpointable(_ changes: SourceChanges, excluding unavailable: Set<String>) -> SourceChanges {
        var changes = changes
        changes.watermarks = changes.watermarks.filter { !unavailable.contains($0.key) }
        changes.streamRoots = changes.streamRoots.filter { !unavailable.contains($0.key) }
        changes.wrappedStreams.subtract(unavailable)
        return changes
    }
    /// Content preparation and reservation qualification share canonical values.
    public static func normalizeTranscript(_ changes: SourceChanges,
                                    rootsByAgent: [AgentKind: [TraceFileIO.CanonicalPath]],
                                    unavailableStreams: Set<String>) -> Self {
        let roots = rootsByAgent.values.flatMap { $0 }
        var relevant = changes, eligible = false, recoveryReconciliation = false
        var canonicalByRaw: [String: TraceFileIO.CanonicalPath] = [:]
        var paths: Set<TraceFileIO.CanonicalPath> = [], reconciliation: Set<TraceFileIO.CanonicalPath> = []
        for path in changes.paths {
            let canonical = TraceFileIO.canonicalPath(path)
            canonicalByRaw[path] = canonical
            guard roots.contains(where: { $0.contains(canonical) }) else { continue }
            if rootsByAgent.contains(where: { agent, roots in
                TraceFileIO.isSessionTranscript(URL(fileURLWithPath: canonical.path), agent: agent)
                    && roots.contains { $0.contains(canonical) }
            }) { eligible = true }
            paths.insert(canonical)
        }
        // FSEvents preserves the observed location before canonicalizing its
        // target. Rediscover the owning root for an external file link; never
        // admit an external directory tree as a configured transcript source.
        var locations = TraceFileIO.FileLocationResolver()
        for raw in changes.lexicalPaths.union(changes.paths) {
            let canonical = canonicalByRaw[raw] ?? TraceFileIO.canonicalPath(raw)
            guard !roots.contains(where: { $0.contains(canonical) }) || changes.lexicalPaths.contains(raw) || changes.structuralPaths.contains(raw) else { continue }
            let location = locations.location(raw)
            guard !location.matchesCanonicalPath(canonical) else { continue }
            for (agent, configured) in rootsByAgent {
                for root in configured where location.isWithin(root) {
                    reconciliation.insert(root)
                    if TraceFileIO.isSessionTranscript(URL(fileURLWithPath: raw), agent: agent) { eligible = true }
                }
            }
        }
        for path in changes.reconciliationPaths {
            let canonical = TraceFileIO.canonicalPath(path)
            for root in roots where root.intersects(canonical) {
                reconciliation.insert(canonical.contains(root) ? root : canonical)
                recoveryReconciliation = true
            }
        }
        // Directory creation can arrive as topology alone. Only a structural
        // change at a configured nested root needs to wake its deferred scan.
        if !changes.structuralPaths.isEmpty {
            let nestedRoots = rootsByAgent.values.flatMap { configured in
                configured.filter { root in
                    configured.contains { $0.comparisonKey != root.comparisonKey && $0.contains(root) }
                }
            }
            if !nestedRoots.isEmpty {
                let locale = Locale(identifier: "en_US_POSIX")
                func nameKey(_ path: String) -> String {
                    (path as NSString).lastPathComponent.folding(options: .caseInsensitive, locale: locale)
                }
                let nestedByName = Dictionary(grouping: nestedRoots, by: { nameKey($0.path) })
                for path in changes.structuralPaths {
                    guard let candidates = nestedByName[nameKey(path)] else { continue }
                    let location = locations.location(path)
                    for root in candidates where location.matchesCanonicalPath(root) {
                        reconciliation.insert(root)
                        recoveryReconciliation = true
                    }
                }
            }
        }
        relevant.paths = Set(paths.map(\.path)); relevant.reconciliationPaths = Set(reconciliation.map(\.path))
        discardConsumedTopology(&relevant)
        relevant = checkpointable(relevant, excluding: unavailableStreams)
        let known = Dictionary(roots.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let canonicalRoots = relevant.watermarks.isEmpty || !relevant.checkpointReservations.isEmpty ? [:]
            : relevant.streamRoots.mapValues { Set($0.map { known[$0] ?? TraceFileIO.canonicalPath($0) }) }
        return .init(changes: relevant, recoveryEligible: eligible || recoveryReconciliation,
            canonicalPaths: paths, canonicalReconciliation: reconciliation, canonicalRoots: canonicalRoots)
    }
    public static func normalizeMetadata(_ changes: SourceChanges, navigationRoots: [TraceFileIO.CanonicalPath] = []) -> Self {
        // CodexMetadataWatcher has already mapped lexical/structural topology to
        // configured indexing paths before this app-only handoff.
        var relevant = changes
        discardConsumedTopology(&relevant)
        return .init(changes: relevant, recoveryEligible: relevant.hasIndexWork, navigationRoots: navigationRoots)
    }
    private static func discardConsumedTopology(_ changes: inout SourceChanges) {
        changes.lexicalPaths = []; changes.structuralPaths = []
    }
    public static func activity(for changes: SourceChanges) -> IndexActivity {
        guard changes.requiresReconciliation else {
            return changes.historyDone ? .launchCatchUp : .fileChanges
        }
        if changes.recoveryReasons.contains(.eventsDropped)
            || changes.recoveryReasons.contains(.eventIDsWrapped) { return .eventStreamRecovery }
        if changes.recoveryReasons.contains(.rootChanged) { return .rootRecovery }
        return .subtreeRecovery
    }
}

// Scope and safety are captured synchronously before the scheduler hop.
// An uncommitted reset cannot force ordinary file work to reset the index.
@_spi(TraceApp) public struct SourceIndexRequest: Sendable {
    public let changes: SourceChanges
    public let scope: IndexScope?
    public let activity: IndexActivity
    public let safety: Bool

    public init(changes: SourceChanges, scope: IndexScope?, safety: Bool) {
        self.changes = changes
        self.scope = scope
        self.safety = safety
        activity = safety ? .safetyVerification
            : (changes.hasIndexWork ? SourceRoutingPlan.activity(for: changes) : .fileChanges)
    }
}

extension IndexScheduler {
    @_spi(TraceApp) public func submit(_ plan: SourceIndexRequest, completion: (@Sendable () -> Void)?) {
        let changes = plan.changes
        if let scope = plan.scope {
            request(paths: changes.paths, reconciliationPaths: changes.reconciliationPaths, scope: scope,
                activity: plan.activity, satisfiesSafetyReconciliation: plan.safety ? true : nil,
                watermarks: changes.watermarks, streamRoots: changes.streamRoots,
                onOrdinaryWorkCompleted: completion, checkpointReservations: changes.checkpointReservations,
                navigationWork: changes.navigationWork)
        } else {
            requestOrdinaryRecovery(paths: changes.paths, reconciliationPaths: changes.reconciliationPaths,
                activity: plan.activity, satisfiesSafetyReconciliation: plan.safety ? true : nil,
                watermarks: changes.watermarks, streamRoots: changes.streamRoots,
                onOrdinaryWorkCompleted: completion, checkpointReservations: changes.checkpointReservations,
                navigationWork: changes.navigationWork)
        }
    }
}
