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

    var excludedNestedRoots: Set<TraceFileIO.CanonicalPath> {
        Set(visits.compactMap { path, visit in
            if case .excluded = visit { return path }
            return nil
        })
    }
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
    let preserved: Set<RootRelativeScope>
    let exhaustive: Bool
    let changes: [RootRelativeScope: LinkMembershipChange]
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
        let observations = result.observations
        failures = result.failures
        protected = Set(observations.map(\.relativeScope)).union(fences)
        var sites: [RootRelativeScope: Set<DiscoveryFailureEvidence>] = [:]
        for entry in observations {
            if let site = entry.linkLocation { sites[site.relativeScope, default: []].insert(entry.failure.evidence) }
        }
        preserved = protected.union(sites.keys)
        let authoritative = examined.contains(where: \.isRoot) && fences.isEmpty
            && sites.values.allSatisfy { $0.count == 1 }
            && observations.allSatisfy {
                if case .fileLink(_, .nonRegular) = $0.failure.evidence { return true }
                return false
            }
        exhaustive = authoritative
        var updates: [RootRelativeScope: LinkMembershipChange] = [:]
        for (site, evidence) in sites where !fences.contains(where: { $0.contains(site) }) {
            guard evidence.count == 1 else { updates[site] = .unavailable; continue }
            switch evidence.first {
            case let .changedLink(change): updates[site] = .changed(change.capturedTarget.path)
            case .fileLink(_, .nonRegular): updates[site] = .nonRegular(authoritative: authoritative)
            case .fileLink: updates[site] = .unavailable
            default: break
            }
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

    var wholeView: Bool { scanned.contains(where: \.isRoot) && !protected.contains(where: \.isRoot) }
    var canFinish: Bool { wholeView && !protected.contains(where: Self.external.intersects) }

    func removes(_ row: IndexedSourcePath, isLive: Bool) -> Bool {
        guard !isLive, row.rootID == request.databaseRootID else { return false }
        let scope = request.root.navigationScope(forStoredPath: row.path, in: request.context)
        return (scanned.contains(where: \.isRoot) || scanned.contains(where: { $0.contains(scope) }))
            && !protected.contains(where: \.isRoot)
            && !protected.contains(where: { $0.contains(scope) })
    }
}

#if DEBUG
// Opt-in and scoped to one synthetic pass. Compare the input to each existing
// write before it runs. No row inventory or execution callbacks are retained.
struct ScanComparison: Sendable {
    typealias Path = TraceFileIO.CanonicalPath
    private(set) var differences: Set<String> = []
    private(set) var plans: [Int: ReconciliationPlan] = [:]
    var usesPlannedRemoval = false
    private(set) var candidatesByRoot: [Int64: Int] = [:]
    var candidateCount: Int { candidatesByRoot.values.reduce(0, +) }
    private(set) var removals: Set<Int64> = []
    private(set) var historyEntries = 0
    private(set) var checks = 0
    private(set) var failedPaths: Set<String> = []
    private(set) var failedReconciliation: Set<String> = []
    private(set) var blockers: [Path: Set<Path>] = [:]
    private(set) var retries: [Path: IndexCoordinator.RootRetryFailures] = [:]
    private(set) var completed: Set<Path> = []
    private(set) var wholeViews: Set<Path> = []
    private(set) var commits = ScanCommits()
    private(set) var finished = false
    private var regions: [String: [RootRelativeScope: Bool]] = [:]
    private var required: Set<Int64> = []
    private var tokens: [Int64: String] = [:]
    private var selected: [Int64: Int] = [:]

    mutating func check(_ matches: Bool, _ action: String) {
        if !matches { differences.insert(action) }
    }

    mutating func capture(_ plan: ReconciliationPlan, optional: Bool) {
        let request = plan.request
        plans[request.ordinal] = plan
        for scope in plan.scanned { regions[request.root.id, default: [:]][scope] = true }
        if !optional {
            for scope in plan.protected { regions[request.root.id, default: [:]][scope] = false }
        }
    }

    mutating func count(_ history: CoverageHistory) {
        historyEntries += history.priorTargets.count
        checks += history.checks.count
    }

    mutating func qualify(_ request: ScanRequest, replacement: DiscoveryErrorReplacement,
                          token: String?, forcedBackoff: Bool) {
        guard let plan = plans[request.ordinal] else { differences.insert("missing scan"); return }
        let id = replacement.rootID, path = request.context.scanPath
        selected[id] = request.ordinal
        let permanent = plan.failures.filter { $0.failure.pathIssue != .descriptorLimit }
        let limited = plan.failures.filter { $0.failure.pathIssue == .descriptorLimit }
        let replaceable = plan.scanned.filter { scope in !limited.contains { scope.intersects($0.relativeScope) } }
        check(request.databaseRootID == id && permanent == replacement.failures
            && replaceable == replacement.scannedScopes, "failure ownership")
        if !plan.blockers.isEmpty {
            required.insert(id)
            blockers[path, default: []].formUnion(plan.blockers)
            failedReconciliation.insert(path.path)
        } else if token != nil && plan.scanned.contains(where: \.isRoot) && !plan.canFinish {
            failedReconciliation.insert(path.path)
            retries[path, default: .init()].reconciliationPaths.insert(path.path)
        }
        if !plan.failures.isEmpty {
            let paths = plan.failures.map(\.scanPath.path)
            failedReconciliation.formUnion(paths)
            retries[path, default: .init()].reconciliationPaths.formUnion(paths)
            retries[path, default: .init()].descriptorLimitedScopes.formUnion(limited.map(\.scanPath.path))
            if forcedBackoff { retries[path, default: .init()].hasNonAbsenceDiscoveryFailure = true }
        }
    }

    mutating func compareDiscovery(active: [Path: Set<String>], requiring: Set<Int64>,
                                   existingTokens: [Int64: String], blockers: [Path: Set<Path>],
                                   views: Set<Path>, failed: Set<String>) {
        let observed = Set(plans.values.filter(\.wholeView).map(\.request.root.id))
        var done: Set<String> = []
        for (id, ordinal) in selected {
            guard let plan = plans[ordinal], plan.canFinish else { continue }
            done.insert(plan.request.root.id)
            tokens[id] = existingTokens[id]
        }
        wholeViews = Set(active.keys.filter { active[$0]?.subtracting(observed).isEmpty == true })
        completed = Set(active.keys.filter { active[$0]?.subtracting(done).isEmpty == true })
        check(wholeViews == views && self.blockers == blockers, "nested blockers")
        check(required == requiring, "required recovery")
        check(failedReconciliation == failed, "stream reconciliation before canonicalization")
    }

    // Canonicalize once in the coordinator so a replay cannot follow a
    // different alias. Independently reduce those inputs to minimal failures.
    mutating func canonicalize(_ paths: [Path]) {
        let groups = Dictionary(grouping: paths, by: \.comparisonKey)
        failedReconciliation = Set(groups.values.compactMap { group in
            guard let path = group.min(by: { $0.path < $1.path }),
                  !paths.contains(where: { $0.comparisonKey != path.comparisonKey && $0.contains(path) })
            else { return nil }
            return path.path
        })
    }

    mutating func read(_ file: DiscoveredSourceFile, accepted: Set<String>, outcome: ScanReadOutcome,
                       roots: [String: SourceRoot], contexts: [String: SourceRootPathContext]) {
        let covered: Bool
        switch outcome {
        case let .processed(complete, _, _): covered = complete
        case .failed:
            failedPaths.insert(file.url.path)
            covered = false
        }
        for id in accepted {
            guard let root = roots[id], let context = contexts[id] else { continue }
            regions[id, default: [:]][root.navigationScope(forStoredPath: file.url.path, in: context)] = covered
            if let lexical = root.lexicalDiscoveryScope(file.discoveryPath, in: context) {
                regions[id, default: [:]][lexical.relativeScope] = covered
            }
            guard case let .failed(limited) = outcome else { continue }
            let path = context.scanPath
            var retry = retries[path] ?? .init()
            retry.filePaths.insert(file.url.path)
            if limited { retry.descriptorLimitedFiles.insert(file.url.path) }
            if !path.contains(file.canonicalPath) {
                failedReconciliation.insert(path.path)
                retry.externalFilePaths.insert(file.url.path)
                retry.reconciliationPaths.insert(path.path)
                if limited { retry.descriptorLimitedScopes.insert(path.path) }
            }
            retries[path] = retry
        }
    }

    mutating func compareRemoval(_ row: IndexedSourcePath, rootID: Int64,
                                 isLive: Bool, legacy: Bool) {
        candidatesByRoot[rootID, default: 0] += 1
        guard let ordinal = selected[rootID], let plan = plans[ordinal] else {
            differences.insert("missing candidate owner")
            return
        }
        let proposed = plan.removes(row, isLive: isLive)
        if proposed { removals.insert(row.id) }
        check(proposed == legacy, "removal of row \(row.id)")
    }

    mutating func compareRecovery(_ completedTokens: [Int64: String], progress: IndexProgress,
                                  retries: [Path: IndexCoordinator.RootRetryFailures]) {
        check(tokens == completedTokens, "token completion")
        check(failedPaths == progress.failedPaths && failedReconciliation == progress.failedReconciliationPaths,
              "stream requirements")
        check(self.retries == retries, "remaining work")
    }

    mutating func finish(_ regions: [IndexNavigationCoverage.Region], completed: Set<Path>, commits: ScanCommits) {
        for region in regions {
            check(region.facts.mapValues(\.covered) == (self.regions[region.root.id] ?? [:]), "navigation \(region.root.id)")
        }
        check(self.completed == completed, "completed roots")
        check(removals.count == commits.deletedSources, "committed removals")
        self.commits = commits
        finished = true
    }
}
#endif
