import Foundation

// The adapter may need to look outside the authorized scopes. Only scopes
// verified against the frozen mapping confer coverage or qualify stored rows.
struct ScanRequest: Sendable {
    enum Widening: Hashable, Sendable {
        case knownLink, rootMapping, legacyParent
    }
    let passID: UUID
    let ordinal: Int
    let generation: IndexContentGeneration?
    let revision: Int
    let databaseRootID: Int64
    let agent: AgentKind
    let root: SourceRoot
    let context: SourceRootPathContext
    let requestedPaths: Set<String>
    let scopes: [SourceRootScope]
    let lookupPaths: Set<String>
    let widening: Set<Widening>
}

struct ScanObservations: Sendable {
    let request: ScanRequest
    let result: VerifiedDiscoveryResult
    var visits: [(TraceFileIO.CanonicalPath, NestedRootVisit)] = []
}

// One history scope at a time. Rechecks belong to individual observations,
// even when the same path appeared earlier with a different answer.
struct CoverageHistory {
    struct Target {
        let path: String
        let missing: Bool
    }
    enum Check {
        case fileLink(TraceFileIO.CanonicalPath?, FileLinkTargetState, prior: [Target])
        case changedLink(ChangedLinkEvidence, targets: [Target])
        case unknown(DiscoveryFailureOrigin, regular: Bool, external: TraceFileIO.CanonicalPath?)
    }

    let scope: RootRelativeScope?
    let unavailable: Bool
    let conflicting: [DiscoveryFailureEvidence]
    let priorTargets: [String]
    let noHistory: Bool
    let unknownOwner: Bool
    let knownOrRetired: Bool
    let checks: [Check]
}

enum ScanReadOutcome: Sendable {
    case processed(complete: Bool, changed: Bool, committedBytes: Int64)
    case failed(descriptorLimited: Bool)
}

// A compact receipt of work that actually finished. In particular, planning a
// deletion or observing a whole root does not constitute committed cleanup.
struct ScanCommits: Sendable {
    private(set) var complete = 0
    private(set) var incomplete = 0
    private(set) var failed = 0
    private(set) var changed = 0
    private(set) var committedBytes: Int64 = 0
    var deletedSources = 0

    mutating func record(_ outcome: ScanReadOutcome) {
        switch outcome {
        case let .processed(finished, modified, bytes):
            if finished { complete += 1 } else { incomplete += 1 }
            if modified { changed += 1 }
            committedBytes += bytes
        case .failed:
            failed += 1
        }
    }
}

// Mutable only while the coordinator holds the pass permit. The scheduler
// consumes the frozen evidence, independently of public progress formatting.
struct ScanEvidence: Sendable {
    enum Outcome: Sendable { case complete, failed, cancelled }
    var generation: IndexContentGeneration
    var scope: IndexScope?
    var failedPaths: Set<String> = []
    var failedReconciliationPaths: Set<String> = []
    var navigation: IndexNavigationCoverage?

    func progress(_ presentation: IndexProgress, commits: ScanCommits) -> IndexProgress {
        var value = presentation
        value.checkpointContentGeneration = generation
        value.checkpointScope = scope
        value.navigationCoverage = navigation
        value.failedPaths = failedPaths
        value.failedReconciliationPaths = failedReconciliationPaths
        value.indexedFiles = commits.changed
        value.unchangedFiles = commits.complete + commits.incomplete - commits.changed
        value.committedBytes = commits.committedBytes
        return value
    }
}

enum LinkMembershipChange: Equatable, Sendable {
    case file(String), unavailable, changed(String), nonRegular(authoritative: Bool)
}

// This policy receives neither a database nor a link index. It cannot
// advance a checkpoint, mutate membership or turn an observation into a commit.
struct ReconciliationPlan: Sendable {
    let request: ScanRequest
    let scanned: Set<RootRelativeScope>
    let failures: [NormalizedDiscoveryFailure]
    let blockers: Set<TraceFileIO.CanonicalPath>
    struct LinkUpdate: Sendable {
        let location: SourceRootScope
        let change: LinkMembershipChange
    }

    let unavailableSubtrees: Set<RootRelativeScope>
    let conflictingSites: Set<RootRelativeScope>
    let preserved: Set<RootRelativeScope>
    let exhaustive: Bool
    let changes: [RootRelativeScope: LinkUpdate]
    private(set) var protected: Set<RootRelativeScope>
    private static let external = RootRelativeScope(components: ["\0external"], caseSensitive: true)

    init(request: ScanRequest, result: VerifiedDiscoveryResult,
         unavailable: Set<TraceFileIO.CanonicalPath>,
         visits: [(TraceFileIO.CanonicalPath, NestedRootVisit)] = []) {
        self.request = request
        let examined = Set(request.scopes.map(\.relativeScope))
        scanned = examined
        var candidates = unavailable
        for (path, visit) in visits {
            if case .excluded = visit { candidates.remove(path) }
        }
        let blocked = candidates.compactMap { path -> SourceRootScope? in
            guard let site = request.root.scope(forScanPath: path, in: request.context),
                  !site.relativeScope.isRoot, examined.contains(where: site.relativeScope.intersects)
            else { return nil }
            return site
        }
        blockers = Set(blocked.map(\.scanPath))
        let fences = Set(blocked.map(\.relativeScope))
        unavailableSubtrees = fences
        let observations = result.observations
        failures = result.failures
        protected = Set(observations.map(\.relativeScope)).union(fences)
        var sites: [RootRelativeScope: (location: SourceRootScope, evidence: Set<DiscoveryFailureEvidence>)] = [:]
        for entry in observations {
            guard let location = entry.linkLocation else { continue }
            sites[location.relativeScope, default: (location, [])].evidence.insert(entry.failure.evidence)
        }
        preserved = protected.union(sites.keys)
        conflictingSites = Set(sites.compactMap { $0.value.evidence.count > 1 ? $0.key : nil })
        let authoritative = examined.contains(where: \.isRoot) && fences.isEmpty
            && conflictingSites.isEmpty && observations.allSatisfy {
                if case .fileLink(_, .nonRegular) = $0.failure.evidence { return true }
                return false
            }
        exhaustive = authoritative
        var updates: [RootRelativeScope: LinkUpdate] = [:]
        for (site, group) in sites where !fences.contains(where: { $0.contains(site) }) {
            let change: LinkMembershipChange
            if group.evidence.count > 1 {
                change = .unavailable
            } else {
                switch group.evidence.first {
                case let .changedLink(retarget): change = .changed(retarget.capturedTarget.path)
                case .fileLink(_, .nonRegular): change = .nonRegular(authoritative: authoritative)
                case .fileLink: change = .unavailable
                default: continue
                }
            }
            updates[site] = .init(location: group.location, change: change)
        }
        changes = updates
    }

    mutating func observe(_ history: CoverageHistory) {
        let root = request.root, context = request.context
        func location(_ path: String) -> RootRelativeScope {
            root.navigationScope(forStoredPath: path, in: context)
        }
        let unknown = history.noHistory || history.unknownOwner
        var withholdExternal = history.unavailable || !history.conflicting.isEmpty
        if withholdExternal {
            if let scope = history.scope { protected.insert(scope) }
            protected.formUnion(history.priorTargets.map(location))
            for evidence in history.conflicting {
                protected.formUnion(evidence.observedTargets.map(location))
            }
        }
        for check in history.checks {
            let targets: [CoverageHistory.Target]
            switch check {
            case .fileLink(_, .nonRegular, _):
                if !exhaustive && (unknown || !history.knownOrRetired) { withholdExternal = true }
                continue
            case let .fileLink(target, state, prior):
                if unknown || target == nil || history.priorTargets.isEmpty { withholdExternal = true }
                targets = prior + (target.map { [.init(path: $0.path, missing: state == .missing)] } ?? [])
            case let .changedLink(change, checked):
                if unknown || (change.currentState == .unavailable && change.currentTarget == nil) {
                    withholdExternal = true
                }
                targets = checked
            case let .unknown(origin, regular, external):
                protected.formUnion(history.priorTargets.map(location))
                let identified = external.map { path in
                    history.priorTargets.contains {
                        TraceFileIO.comparisonKey($0, caseSensitive: path.isCaseSensitive) == path.comparisonKey
                    }
                } ?? true
                if history.unknownOwner || origin == .link || (origin == .unresolvedScope && !(regular && identified)) {
                    withholdExternal = true
                }
                continue
            }
            for target in targets {
                let path = location(target.path)
                if !target.missing || Self.external.contains(path) || !scanned.contains(where: { $0.contains(path) }) {
                    protected.insert(path)
                }
            }
        }
        if withholdExternal { protected.insert(Self.external) }
    }

    var wholeRoot: Bool { scanned.contains(where: \.isRoot) }
    var rootProtected: Bool { protected.contains(where: \.isRoot) }
    var wholeView: Bool { wholeRoot && !rootProtected }
    var externalProtected: Bool { protected.contains(where: Self.external.intersects) }
    var canFinish: Bool { wholeView && !externalProtected }

    var errorReplacement: DiscoveryErrorReplacement {
        let temporary = Set(failures.lazy.filter { $0.failure.pathIssue == .descriptorLimit }.map(\.relativeScope))
        return .init(rootID: request.databaseRootID,
            scannedScopes: scanned.filter { scope in !temporary.contains { $0.intersects(scope) } },
            failures: failures.filter { $0.failure.pathIssue != .descriptorLimit })
    }

    func removes(_ row: IndexedSourcePath, isLive: Bool) -> Bool {
        guard !isLive, row.rootID == request.databaseRootID, !rootProtected else { return false }
        let scope = request.root.navigationScope(forStoredPath: row.path, in: request.context)
        return (wholeRoot || scanned.contains(where: { $0.contains(scope) }))
            && !protected.contains(where: { $0.contains(scope) })
    }
}

#if DEBUG
// Opt-in summaries of one real pass. No alternative policies or replay.
struct ScanReport: Sendable {
    var requests: [ScanRequest] = []
    var candidatesByRoot: [Int64: Int] = [:]
    var candidateCount: Int { candidatesByRoot.values.reduce(0, +) }
    var removals: Set<Int64> = []
    var historyEntries = 0
    var checks = 0
    var failedPaths: Set<String> = []
    var failedReconciliation: Set<String> = []
    var commits = ScanCommits()
    var finished = false
}
#endif
