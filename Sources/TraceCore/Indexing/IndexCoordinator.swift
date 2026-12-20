import Clocks
import Foundation
import GRDB
import os

public enum IndexActivity: String, Equatable, Sendable {
    case initialBuild
    case launchCatchUp
    case launchReconciliation
    case cachedLaunch
    case fileChanges
    case subtreeRecovery
    case rootRecovery
    case eventStreamRecovery
    case safetyVerification
    case rebuild
    case scopeChange
}

extension IndexActivity {
    public var satisfiesSafetyReconciliation: Bool {
        switch self {
        case .initialBuild, .launchReconciliation, .safetyVerification:
            true
        default:
            false
        }
    }

    public static func moreSignificant(
        _ current: IndexActivity?, _ next: IndexActivity
    ) -> IndexActivity {
        guard let current else { return next }
        func rank(_ activity: IndexActivity) -> Int {
            switch activity {
            case .cachedLaunch: 0
            case .fileChanges: 1
            case .launchCatchUp: 2
            case .launchReconciliation: 3
            case .subtreeRecovery: 4
            case .eventStreamRecovery: 5
            case .safetyVerification: 6
            case .initialBuild: 7
            case .rootRecovery: 8
            case .scopeChange: 9
            case .rebuild: 10
            }
        }
        return rank(next) > rank(current) ? next : current
    }
}

public struct IndexProgress: Sendable {
    public enum Phase: String, Sendable {
        case waiting, discovering, indexing, reconciling, aggregating, complete, cancelled, failed
    }
    public var phase: Phase
    public var activity: IndexActivity = .initialBuild
    public var incremental: Bool = false
    public var agent: AgentKind?
    public var completedFiles: Int
    public var totalFiles: Int
    public var indexedFiles: Int = 0
    public var indexChanged: Bool = false
    public var rollupsChanged: Bool = false
    public var passID = UUID()
    public var mutationRevision: Int = 0
    public var unchangedFiles: Int = 0
    public var failedFiles: Int = 0
    public var unresolvedFailedFiles: Int = 0
    public var unresolvedDiscoveryFailures: Int = 0
    public var navigationCoverage: IndexNavigationCoverage? = nil
    public var failedPaths: Set<String> = []
    public var failedReconciliationPaths: Set<String> = []
    public var committedBytes: Int64 = 0
    public var currentFileBytes: Int64 = 0
    public var currentFileTotalBytes: Int64 = 0
    public var projectName: String?
    public var currentPath: String?
    public var error: String?
    public var metadataWarning: String?
    public var rollupError: String?
    var checkpointContentGeneration: IndexContentGeneration?
    var checkpointScope: IndexScope?

    public init(phase: Phase, agent: AgentKind? = nil, completedFiles: Int = 0,
                totalFiles: Int = 0, currentPath: String? = nil, error: String? = nil) {
        self.phase = phase
        self.agent = agent
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.currentPath = currentPath
        self.error = error
    }

    public static func shouldPublishIncrementalTerminal(
        _ update: IndexProgress, after previous: IndexProgress, wasVisible: Bool
    ) -> Bool {
        wasVisible || update.phase == .failed || update.failedFiles > 0
            || previous.phase == .failed || previous.failedFiles > 0
            || update.unresolvedFailedFiles > 0 || previous.unresolvedFailedFiles > 0
            || update.unresolvedDiscoveryFailures > 0
            || previous.unresolvedDiscoveryFailures > 0
            || update.metadataWarning != previous.metadataWarning
            || update.rollupError != nil || previous.rollupError != nil
    }
}

private actor PassMutationTracker {
    private var revision = 0
    func markChanged() { revision += 1 }
    func version() -> Int { revision }
    func hasChanges() -> Bool { revision > 0 }
}

/// Actors are reentrant at database awaits: an explicit permit protects an entire pass.
private actor IndexRunGate {
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !held { held = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        if waiting.isEmpty { held = false }
        else { waiting.removeFirst().resume() }
    }
}

// Exact identity always survives; only a file captured on a case-insensitive
// volume authorizes folded membership. A root may contain another mounted volume.
struct ReconciliationLivePaths {
    private let exact: Set<String>
    private let insensitive: Set<String>

    init(_ paths: [TraceFileIO.CanonicalPath]) {
        exact = Set(paths.map(\.path))
        insensitive = Set(paths.filter { !$0.isCaseSensitive }.map(\.comparisonKey))
    }

    func contains(storedPath: String) -> Bool {
        let path = URL(fileURLWithPath: storedPath).standardized.path
        return exact.contains(path) || insensitive.contains(
            TraceFileIO.comparisonKey(path, caseSensitive: false))
    }
}

public actor IndexCoordinator {
    // Actor-owned component index. Incremental requests touch only their scope;
    // failed leaves retain the last *successful* target, never a guessed spelling.
    private final class DiscoveredLinks {
        struct Entry { let location: String; let target: String?; let retiredKnownTarget: Bool; let unknownOwnership: Bool }
        typealias Observation = LinkMembershipChange
        private final class Node {
            var children: [String: Node] = [:]
            var entry: Entry?
            var count = 0
        }
        let context: SourceRootPathContext
        private let root: SourceRoot
        private let tree = Node()
        #if DEBUG
        var maintenanceVisits = 0
        var coverageHistoryEntries = 0
        #endif
        var count: Int { tree.count }
        init(root: SourceRoot, context: SourceRootPathContext) { self.root = root; self.context = context }
        private func components(_ scope: RootRelativeScope) -> [String] {
            scope.components.map { TraceFileIO.comparisonKey($0, caseSensitive: context.scanPath.isCaseSensitive) }
        }
        private func node(_ scope: RootRelativeScope) -> Node? {
            var current = tree
            for component in components(scope) {
                guard let child = current.children[component] else { return nil }
                current = child
            }
            return current
        }
        func hasLink(below scope: RootRelativeScope) -> Bool { (node(scope)?.count ?? 0) > 0 }
        func entries(in scope: RootRelativeScope) -> [Entry] {
            guard let start = node(scope) else { return [] }
            var pending = [start], result: [Entry] = []
            while let next = pending.popLast() {
                if let entry = next.entry { result.append(entry) }
                pending.append(contentsOf: next.children.values)
            }
            return result
        }
        func record(location: String, relativeScope: RootRelativeScope? = nil, observation: Observation) {
            guard let scope = relativeScope ?? root.lexicalDiscoveryScope(location, in: context)?.relativeScope else { return }
            var current = tree, ancestors = [tree]
            for component in components(scope) {
                #if DEBUG
                maintenanceVisits += 1
                #endif
                if current.children[component] == nil { current.children[component] = Node() }
                current = current.children[component]!
                ancestors.append(current)
            }
            if current.entry == nil { for ancestor in ancestors { ancestor.count += 1 } }
            let previous = current.entry
            switch observation {
            case let .file(target):
                current.entry = .init(location: location, target: target, retiredKnownTarget: false, unknownOwnership: false)
            case let .nonRegular(authoritative):
                let known = authoritative || (previous?.unknownOwnership == false && (previous?.target != nil || previous?.retiredKnownTarget == true))
                current.entry = .init(location: location, target: nil,
                    retiredKnownTarget: known, unknownOwnership: !known)
            case let .changed(captured):
                current.entry = .init(location: location, target: previous?.target ?? captured,
                    retiredKnownTarget: previous?.retiredKnownTarget ?? false,
                    unknownOwnership: previous?.unknownOwnership ?? true)
            case .unavailable:
                current.entry = .init(location: location, target: previous?.target,
                    retiredKnownTarget: previous?.retiredKnownTarget ?? false,
                    unknownOwnership: previous?.unknownOwnership ?? true)
            }
        }
        func prune(scanned: Set<RootRelativeScope>, failed: Set<RootRelativeScope>) {
            func pruneNode(_ node: Node, _ path: [String], _ exclusions: [RootRelativeScope]) {
                #if DEBUG
                maintenanceVisits += 1
                #endif
                let scope = RootRelativeScope(components: path, caseSensitive: context.scanPath.isCaseSensitive)
                if exclusions.contains(where: { $0.contains(scope) }) { return }
                let descendants = exclusions.filter { scope.contains($0) }
                if descendants.isEmpty {
                    node.children.removeAll(); node.entry = nil; node.count = 0
                    return
                }
                if node.entry != nil { node.entry = nil; node.count -= 1 }
                for key in Array(node.children.keys) {
                    let child = node.children[key]!, before = child.count
                    pruneNode(child, path + [key], descendants)
                    node.count += child.count - before
                    if child.count == 0 { node.children.removeValue(forKey: key) }
                }
            }
            for scope in scanned {
                let parts = components(scope)
                var current = tree, chain: [(Node, String, Node)] = []
                for part in parts {
                    guard let child = current.children[part] else { break }
                    chain.append((current, part, child)); current = child
                }
                guard chain.count == parts.count else { continue }
                let before = current.count
                pruneNode(current, parts, Array(failed))
                let delta = current.count - before
                for (parent, key, child) in chain.reversed() {
                    parent.count += delta
                    if child.count == 0 { parent.children.removeValue(forKey: key) }
                }
            }
        }
    }
    private var discoveredLinks: [String: DiscoveredLinks] = [:]

    private func linkMembership(for root: SourceRoot, in context: SourceRootPathContext) -> DiscoveredLinks {
        if let current = discoveredLinks[root.id], current.context == context { return current }
        let refreshed = DiscoveredLinks(root: root, context: context)
        if let previous = discoveredLinks[root.id] {
            for entry in previous.entries(in: .init(components: [], caseSensitive: previous.context.scanPath.isCaseSensitive)) {
                // A changed root context cannot inherit retired-target authority.
                refreshed.record(location: entry.location, observation: entry.target.map { .changed($0) } ?? .unavailable)
            }
        }
        discoveredLinks[root.id] = refreshed
        return refreshed
    }
    #if DEBUG
    func linkMembershipStateForTesting(root: SourceRoot) -> (count: Int, visits: Int, coverageHistoryEntries: Int) {
        let value = linkMembership(for: root, in: root.mappingContext)
        return (value.count, value.maintenanceVisits, value.coverageHistoryEntries)
    }
    #endif
    private struct SourceFileKey: Hashable {
        let agent: AgentKind
        let comparisonPath: String
    }

    private struct RootDiscoveryAttempt {
        let request: ScanRequest
        let scannedScopes: Set<RootRelativeScope>
        let failures: [NormalizedDiscoveryFailure]
        let uncoveredScopes: Set<RootRelativeScope>
        let blockingNestedRoots: Set<TraceFileIO.CanonicalPath>
        let ordinaryPlan: ReconciliationPlan?

        var root: SourceRoot { request.root }
        var mappingContext: SourceRootPathContext { request.context }

        func shouldRemove(_ stored: IndexedSourcePath, isLive: Bool, coversWholeRoot: Bool) -> Bool {
            if isLive { return false }
            if !coversWholeRoot {
                guard let relative = root.relativeScope(forStoredPath: stored.path, in: mappingContext),
                      scannedScopes.contains(where: { $0.contains(relative) }) else { return false }
            }
            let scope = root.navigationScope(forStoredPath: stored.path, in: mappingContext)
            return !uncoveredScopes.contains(where: { $0.contains(scope) })
        }
    }

    private struct RootAvailabilityFailure {
        let observation: NormalizedDiscoveryFailure
        let reported: Bool

        var priority: Int {
            let failure = observation.failure
            let kind = failure.pathIssue == .descriptorLimit ? 2 : failure.reportsRootAbsence ? 0 : 4
            return kind + (reported ? 1 : 0)
        }
    }

    private struct NestedOwner {
        let root: SourceRoot
        let context: SourceRootPathContext
        let scopeInAncestor: SourceRootScope

        func observe() -> NestedDirectoryStatus { .observe(context.scanPath.path) }

        func availabilityFailures(
            _ failures: [DiscoveryFailure], scanner: SourceRoot
        ) -> [DiscoveryFailure] {
            failures.filter { failure in
                guard failure.agent == root.agent, failure.origin == .unresolvedScope,
                      root.lexicalDiscoveryScope(failure.path, in: context)?.relativeScope.isRoot == true
                else { return false }
                return failure.root.path == root.url.path
                    || (failure.kind == .unreadable && failure.root.path == scanner.url.path
                        && failure.pathIssue != .rejectedStart)
            }
        }

        func traversalWasBlocked(_ observations: [NormalizedDiscoveryFailure], scanner: SourceRoot) -> Bool {
            let scope = scopeInAncestor.relativeScope
            return observations.contains { entry in
                let failure = entry.failure
                return failure.agent == scanner.agent && failure.root.path == scanner.url.path
                    && failure.kind == .unreadable && failure.origin == .unresolvedScope
                    && entry.relativeScope.contains(scope)
                    && (entry.relativeScope != scope || failure.pathIssue == .rejectedStart)
            }
        }
    }

    private static func nestedAvailabilityIssue(
        statuses: [NestedDirectoryStatus], visit: NestedRootVisit?
    ) -> (kind: DiscoveryFailure.Kind, message: String, pathIssue: DiscoveryPathIssue?)? {
        if statuses.contains(.notDirectory) {
            return (.unreadable, "The configured source root is not a directory", nil)
        }
        if statuses.contains(.unreadable) {
            return (.unreadable, "The configured source root could not be read during discovery", nil)
        }
        let directories = statuses.filter(\.isDirectory)
        if let first = directories.first, directories.contains(where: { $0 != first }) {
            return (.unreadable, "The configured source root changed during discovery", nil)
        }
        if statuses.contains(.descriptorLimit), directories.isEmpty || !statuses.contains(where: \.isAbsent) {
            return (.unreadable, "The system could not open another file during discovery", .descriptorLimit)
        }
        if statuses.contains(.ancestorNotDirectory) {
            return (.missingRoot, "A parent of the configured source root is not a directory", .ancestorNotDirectory)
        }
        if statuses.contains(.missing) {
            return (.missingRoot, "The configured source root is not currently available", nil)
        }
        if case .unvisited = visit {
            return (.unreadable, "The configured source root could not be verified during discovery", nil)
        }
        return nil
    }

    private struct LinkFailureGroup {
        let location: SourceRootScope
        var evidence: Set<DiscoveryFailureEvidence>

        static func group(_ observations: [NormalizedDiscoveryFailure]) -> [RootRelativeScope: Self] {
            var groups: [RootRelativeScope: Self] = [:]
            for observation in observations {
                guard let location = observation.linkLocation else { continue }
                groups[location.relativeScope, default: .init(location: location, evidence: [])]
                    .evidence.insert(observation.failure.evidence)
            }
            return groups
        }
    }

    private struct CoverageFailure: Hashable {
        let scope: RootRelativeScope
        let linkSite: RootRelativeScope?
        let evidence: DiscoveryFailureEvidence
        let origin: DiscoveryFailureOrigin
        let path: String?

        init(_ observation: NormalizedDiscoveryFailure) {
            scope = observation.relativeScope
            linkSite = observation.linkLocation?.relativeScope
            evidence = observation.failure.evidence
            origin = observation.failure.origin
            path = evidence == .unknown ? observation.failure.path : nil
        }

        var historyScope: RootRelativeScope? { origin == .link ? linkSite : scope }
    }

    private static let externalScope = RootRelativeScope(components: ["\0external"], caseSensitive: true)

    private static func hasExhaustiveLinkMembership(
        _ failures: [NormalizedDiscoveryFailure], scanned: Set<RootRelativeScope>
    ) -> Bool {
        scanned.contains(where: \.isRoot) && failures.allSatisfy {
            if case .fileLink(_, .nonRegular) = $0.failure.evidence { return true }
            return false
        }
    }

    // Read only the history of touched regions, then consume each group before
    // advancing. A repeated target can change between two checks.
    private static func collectCoverageHistory(
        _ failures: [NormalizedDiscoveryFailure], root: SourceRoot,
        context: SourceRootPathContext, links: DiscoveredLinks,
        unavailableSubtrees: Set<RootRelativeScope>, linkGroups: [RootRelativeScope: LinkFailureGroup],
        consume: (CoverageHistory) -> Void
    ) {
        func recheck(_ path: String) -> CoverageHistory.Target {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: path)
                return .init(path: path, missing: false)
            } catch {
                let error = error as NSError
                let missing = (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileReadNoSuchFile.rawValue)
                    || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
                return .init(path: path, missing: missing)
            }
        }
        // Keep observation order at disputed sites. The grouped set is only
        // an equivalence check and must not choose a winning target.
        var conflicts: [RootRelativeScope: [DiscoveryFailureEvidence]] = [:]
        if linkGroups.values.contains(where: { $0.evidence.count > 1 }) {
            for entry in failures {
                guard let site = entry.linkLocation?.relativeScope,
                      let group = linkGroups[site], group.evidence.count > 1 else { continue }
                conflicts[site, default: []].append(entry.failure.evidence)
            }
        }
        let unique = Set(failures.lazy.map(CoverageFailure.init).filter { failure in
            failure.linkSite.flatMap { conflicts[$0] } == nil
        })
        let byHistoryScope = Dictionary(grouping: unique, by: \.historyScope)
        let historyScopes = Set(byHistoryScope.keys)
            .union(unavailableSubtrees.map(Optional.some)).union(conflicts.keys.map(Optional.some))
        for scope in historyScopes {
            let prior = scope.map { links.entries(in: $0) } ?? []
            #if DEBUG
            links.coverageHistoryEntries += prior.count
            #endif
            let priorTargets = prior.compactMap(\.target)
            let checks: [CoverageHistory.Check] = (byHistoryScope[scope] ?? []).compactMap { failure in
                switch failure.evidence {
                case let .fileLink(target, state):
                    return .fileLink(target, state, prior: state == .nonRegular ? [] : priorTargets.map(recheck))
                case let .changedLink(evidence):
                    var targets = Set(priorTargets)
                    targets.insert(evidence.capturedTarget.path)
                    if evidence.currentState != .nonRegular, let current = evidence.currentTarget {
                        targets.insert(current.path)
                    }
                    return .changedLink(evidence, targets: targets.map(recheck))
                case .unknown:
                    // Unknown evidence always carries the original, unresolved path.
                    guard let path = failure.path else { return nil }
                    let type = discoveryAdmissionStatus(at: path).type
                    let external = failure.origin == .unresolvedScope
                        && root.relativeScope(forStoredPath: path, in: context) == nil
                    return .unknown(failure.origin, regular: type == .typeRegular,
                        external: external ? TraceFileIO.canonicalPath(path) : nil)
                }
            }
            consume(.init(scope: scope, unavailable: scope.map(unavailableSubtrees.contains) ?? false,
                conflicting: scope.flatMap { conflicts[$0] } ?? [], priorTargets: priorTargets, noHistory: prior.isEmpty,
                unknownOwner: prior.contains(where: \.unknownOwnership),
                knownOrRetired: prior.contains { $0.target != nil || $0.retiredKnownTarget }, checks: checks))
        }
    }

    // Existing policy remains authoritative. This function never probes the filesystem.
    static func protectDiscoveryScopes(
        _ history: CoverageHistory, root: SourceRoot, context: SourceRootPathContext,
        scanned: Set<RootRelativeScope>, exhaustiveMembership: Bool, uncovered: inout Set<RootRelativeScope>
    ) {
        func withhold(_ target: String) {
            uncovered.insert(root.navigationScope(forStoredPath: target, in: context))
        }
        func protect(_ target: CoverageHistory.Target) {
            if target.missing, let path = root.relativeScope(forStoredPath: target.path, in: context),
               scanned.contains(where: { $0.contains(path) }) { return }
            withhold(target.path)
        }
        if let scope = history.scope, history.unavailable || !history.conflicting.isEmpty {
            uncovered.insert(scope)
            uncovered.insert(externalScope)
            history.priorTargets.forEach(withhold)
            for evidence in history.conflicting { evidence.observedTargets.forEach(withhold) }
        }
        let unknownOwnership = history.unknownOwner || history.noHistory
        for check in history.checks {
            switch check {
            case let .fileLink(target, state, prior):
                if state == .nonRegular {
                    if !exhaustiveMembership && (unknownOwnership || !history.knownOrRetired) {
                        uncovered.insert(externalScope)
                    }
                    continue
                }
                if let target { protect(.init(path: target.path, missing: state == .missing)) }
                prior.forEach(protect)
                if target == nil || history.priorTargets.isEmpty || unknownOwnership {
                    uncovered.insert(externalScope)
                }
            case let .changedLink(evidence, targets):
                targets.forEach(protect)
                if unknownOwnership || (evidence.currentTarget == nil && evidence.currentState == .unavailable) {
                    uncovered.insert(externalScope)
                }
            case let .unknown(origin, regular, external):
                history.priorTargets.forEach(withhold)
                let unknownExternal = external.map { failed in
                    !history.priorTargets.contains { target in
                        TraceFileIO.comparisonKey(target, caseSensitive: failed.isCaseSensitive) == failed.comparisonKey
                    }
                } ?? false
                if origin == .link || history.unknownOwner || (origin == .unresolvedScope && (!regular || unknownExternal)) {
                    uncovered.insert(externalScope)
                }
            }
        }
    }

    private let database: IndexDatabase
    private let failures = IndexFailureEpisodes()
    #if DEBUG
    private var preparationGateForTesting: Task<Void, Never>?
    private(set) var preparationWaitingForTesting = false
    private var postResetGateForTesting: Task<Void, Never>?
    private(set) var postResetWaitingForTesting = false
    func gatePostResetForTesting(_ gate: Task<Void, Never>?) { postResetGateForTesting = gate }
    func gatePreparationForTesting(_ gate: Task<Void, Never>?) { preparationGateForTesting = gate }
    #endif
    private var failedAdmissionProbe: FailedDiscoveryAdmissionProbe?
    func probeFailedAdmissionForTesting(_ probe: FailedDiscoveryAdmissionProbe?) { failedAdmissionProbe = probe }
    private let sources: [any SessionSource]
    private let clock: AnyClock<Duration>
    private let gate = IndexRunGate()
    private struct CodexNameCacheEntry {
        let result: CodexSessionNamesLoadResult
        let loadedAt: AnyClock<Duration>.Instant
    }
    private struct EffectiveCodexNames {
        let names: [String: CodexName]
        let complete: Bool
        let fillOnlyOrigins: Set<CodexNameOrigin>
        let localOriginDirectory: String?
        let warnings: [String]
    }
    private enum CodexWarningKind: Hashable {
        case metadata
        case metadataLoad
        case lookup
        case fileWrite
        case rootWrite
        case deferredLegacy
    }
    private struct CodexWarningKey: Hashable {
        let rootID: String
        let kind: CodexWarningKind
        let sourcePath: String?
    }
    private var codexNameCache: [String: CodexNameCacheEntry] = [:]
    private var cachedSidecarMapping: (directories: [String], mapping: CodexMetadataSidecarMapping)?
    private var codexNameLoadCounts: [String: Int] = [:]
    private var codexWarnings: [CodexWarningKey: Set<String>] = [:]
    #if DEBUG
    private var resetFailuresForUITesting = TraceTestHooks.isUITesting
        ? max(0, Int(TraceTestHooks.environment["TRACE_TEST_REBUILD_RESET_FAILURE_COUNT"] ?? "0") ?? 0) : 0
    #endif
    private var deferredCodexSessionIDs: [String: Set<IndexDatabase.CodexSessionIdentity>] = [:]
    #if DEBUG
    func codexWriteWarningsForTesting() -> (file: Int, root: Int) {
        (codexWarnings.keys.filter { $0.kind == .fileWrite }.count,
         codexWarnings.keys.filter { $0.kind == .rootWrite }.count)
    }
    #endif

    private func codexWarningMessage() -> String? {
        let warnings = Set(codexWarnings.values.flatMap { $0 })
        guard !warnings.isEmpty else { return nil }
        return "Codex title lookup: " + warnings.sorted().joined(separator: "; ")
    }

    private func replaceCodexWarnings(
        _ warnings: [String], kind: CodexWarningKind, for rootID: String,
        sourcePath: String? = nil, in status: inout IndexProgress
    ) {
        let key = CodexWarningKey(rootID: rootID, kind: kind, sourcePath: sourcePath)
        if warnings.isEmpty { codexWarnings.removeValue(forKey: key) }
        else { codexWarnings[key] = Set(warnings) }
        status.metadataWarning = codexWarningMessage()
    }

    private func clearFileCodexWarnings(for rootID: String, in status: inout IndexProgress) {
        codexWarnings = codexWarnings.filter { key, _ in
            key.rootID != rootID || (key.kind != .lookup && key.kind != .fileWrite)
        }
        status.metadataWarning = codexWarningMessage()
    }

    private func clearResolvedFileCodexWarnings(
        for rootID: String, in status: inout IndexProgress
    ) async {
        let keys = codexWarnings.keys.filter {
            $0.rootID == rootID && ($0.kind == .lookup || $0.kind == .fileWrite)
        }
        for key in keys {
            guard let path = key.sourcePath else { continue }
            do {
                if let state = try await database.sourceState(agent: .codex, path: path),
                   try await database.hasUntitledCodexSessions(sourceID: state.id) {
                    continue
                }
                codexWarnings.removeValue(forKey: key)
            } catch {
                // Keep the warning when we cannot verify that its source recovered.
            }
        }
        status.metadataWarning = codexWarningMessage()
    }

    private func rootIsAvailableForCodexNames(_ root: SourceRoot) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return true
    }

    private func hasCodexMetadataFile(in directory: URL) -> Bool {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory.resolvingSymlinksInPath(), includingPropertiesForKeys: nil
        ) else { return false }
        return contents.contains { url in
            guard TraceFileIO.isCodexMetadataSidecar(url) else { return false }
            let target = url.resolvingSymlinksInPath()
            return (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }


    func codexNameLoadCountForTesting(directory: URL) -> Int {
        codexNameLoadCounts[directory.standardizedFileURL.path, default: 0]
    }

    public init(database: IndexDatabase, sources: [any SessionSource],
                clock: any Clock<Duration> = ContinuousClock()) {
        self.database = database
        self.sources = sources
        self.clock = AnyClock(clock)
    }

    private func codexNames(
        directory: URL, retryIncomplete: Bool = false
    ) async throws -> CodexSessionNamesLoadResult {
        let key = directory.standardizedFileURL.path
        if let cached = codexNameCache[key],
           cached.loadedAt.duration(to: clock.now) < .seconds(30),
           !(retryIncomplete && cached.result.needsRetry) {
            return cached.result
        }
        let result = try await Self.loadCodexNames(directory: directory, failures: failures)
        codexNameLoadCounts[key, default: 0] += 1
        codexNameCache[key] = .init(result: result, loadedAt: clock.now)
        return result
    }

    private func codexMetadataDirectories(
        for root: SourceRoot, in source: any SessionSource
    ) -> [URL] {
        guard let defaultRoot = source.roots.first(where: \.isDefault) ?? source.roots.first
        else { return [] }
        let defaultDirectory = Self.codexMetadataDirectory(for: defaultRoot)
        let localDirectory = Self.codexMetadataDirectory(for: root)
        let caseSensitive = defaultRoot.scanPath.isCaseSensitive
        let configuredRoot = TraceFileIO.comparisonKey(
            root.url.path, caseSensitive: caseSensitive
        )
        let configuredDefault = TraceFileIO.comparisonKey(
            defaultRoot.url.path, caseSensitive: caseSensitive
        )
        let configuredNested = configuredRoot == configuredDefault
            || configuredRoot.hasPrefix(configuredDefault + "/")
        let resolvedNested = defaultRoot.scanPath.contains(root.scanPath)
        let aliasIntoDefault = resolvedNested && !configuredNested && root.hasSymlinkedComponent
        var directories = configuredNested || resolvedNested ? [defaultDirectory] : []
        if (!aliasIntoDefault || hasCodexMetadataFile(in: localDirectory))
            && !directories.contains(where: {
            $0.standardizedFileURL.path == localDirectory.standardizedFileURL.path
        }) {
            directories.append(localDirectory)
        }
        return directories
    }

    private func effectiveCodexNames(
        for root: SourceRoot, in source: any SessionSource,
        retryIncomplete: Bool = false
    ) async throws -> EffectiveCodexNames {
        guard let defaultRoot = source.roots.first(where: \.isDefault) ?? source.roots.first
        else {
            return .init(
                names: [:], complete: false, fillOnlyOrigins: [],
                localOriginDirectory: nil, warnings: []
            )
        }
        let localDirectory = Self.codexMetadataDirectory(for: root)
        let isDefaultRoot = root.id == defaultRoot.id
        let directories = codexMetadataDirectories(for: root, in: source)

        var names: [String: CodexName] = [:]
        var complete = true
        var localIncomplete = false
        var defaultOrigins: Set<CodexNameOrigin> = []
        var fillOnlyOrigins: Set<CodexNameOrigin> = []
        var warnings: Set<String> = []
        for directory in directories {
            try Task.checkCancellation()
            let isLocal = directory.standardizedFileURL.path
                == localDirectory.standardizedFileURL.path
            switch try await codexNames(
                directory: directory, retryIncomplete: retryIncomplete
            ) {
            case .loaded(let loaded):
                if isLocal && !isDefaultRoot { localIncomplete = !loaded.complete }
                if !isLocal { defaultOrigins.formUnion(loaded.names.values.map(\.origin)) }
                names.merge(loaded.names) { _, local in local }
                complete = complete && loaded.complete
                fillOnlyOrigins.formUnion(loaded.fillOnlyOrigins)
                if let warning = loaded.warning {
                    warnings.insert("\(directory.path): \(warning)")
                }
            case .absent:
                break
            case .missingDirectory:
                complete = false
                if isLocal && !isDefaultRoot { localIncomplete = true }
            case .unavailable(let warning):
                complete = false
                if isLocal && !isDefaultRoot { localIncomplete = true }
                warnings.insert("\(directory.path): \(warning)")
            }
        }
        return .init(
            names: names, complete: complete,
            fillOnlyOrigins: fillOnlyOrigins.union(localIncomplete ? defaultOrigins : []),
            localOriginDirectory: localDirectory.standardizedFileURL.path,
            warnings: warnings.sorted()
        )
    }

    public func indexAll(scope: IndexScope, rebuild: Bool = false,
                         activity: IndexActivity? = nil,
                         satisfiesSafetyReconciliation: Bool? = nil,
                         progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async {
        _ = await indexAllResult(
            scope: scope, rebuild: rebuild, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation,
            progress: progress
        )
    }

    public func indexAllResult(scope: IndexScope, rebuild: Bool = false,
                               activity: IndexActivity? = nil,
                               satisfiesSafetyReconciliation: Bool? = nil,
                               progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async -> IndexProgress {
        await indexAllResult(scope: scope, rebuild: rebuild, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation, onRebuildReset: {}, progress: progress)
    }

    func indexAllResult(scope: IndexScope, rebuild: Bool, activity: IndexActivity?,
                        satisfiesSafetyReconciliation: Bool?,
                        onRebuildReset: @escaping @Sendable () -> Void,
                        onIndexReset: @escaping @Sendable (IndexContentGeneration) -> Void = { _ in },
                        progress: @escaping @Sendable (IndexProgress) async -> Void) async -> IndexProgress {
        await gate.acquire()
        let activity = activity ?? (rebuild ? .rebuild : .initialBuild)
        let result = await run(
            scope: scope, paths: nil, reconciliationPaths: [], rebuild: rebuild,
            onRebuildReset: onRebuildReset, onIndexReset: onIndexReset, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation
                ?? activity.satisfiesSafetyReconciliation,
            progress: progress
        )
        await gate.release()
        return result.progress
    }

    public func refresh(paths: Set<String>, scope: IndexScope,
                        activity: IndexActivity = .fileChanges,
                        satisfiesSafetyReconciliation: Bool? = nil,
                        progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async {
        _ = await refreshResult(
            paths: paths, scope: scope, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation,
            progress: progress
        )
    }

    func refreshResult(paths: Set<String>, scope: IndexScope,
                       activity: IndexActivity = .fileChanges,
                       satisfiesSafetyReconciliation: Bool? = nil,
                       progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async -> IndexProgress {
        await gate.acquire()
        let result = await run(
            scope: scope, paths: paths, reconciliationPaths: [], rebuild: false,
            activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation
                ?? activity.satisfiesSafetyReconciliation,
            progress: progress
        )
        await gate.release()
        return result.progress
    }

    @discardableResult
    public func reconcile(paths: Set<String>, changedPaths: Set<String> = [], scope: IndexScope,
                          activity: IndexActivity,
                          satisfiesSafetyReconciliation: Bool? = nil,
                          progress: @escaping @Sendable (IndexProgress) async -> Void = { _ in }) async -> IndexProgress {
        await gate.acquire()
        let result = await run(
            scope: scope, paths: changedPaths, reconciliationPaths: paths,
            rebuild: false, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation
                ?? activity.satisfiesSafetyReconciliation,
            progress: progress
        )
        await gate.release()
        return result.progress
    }

    /// Ordinary work accompanying an unfulfilled reset updates the committed
    /// scope. It must not infer a second destructive reset from requested scope.
    func recoverOrdinaryResult(paths: Set<String>?, reconciliationPaths: Set<String>, scope: IndexScope,
                               activity: IndexActivity, satisfiesSafetyReconciliation: Bool,
                               progress: @escaping @Sendable (IndexProgress) async -> Void) async -> IndexProgress {
        await gate.acquire()
        let result = await run(scope: scope, paths: paths, reconciliationPaths: reconciliationPaths,
            rebuild: false, preservingCommittedScope: true, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation, progress: progress)
        await gate.release()
        return result.progress
    }

    #if DEBUG
    private var checkpointReadResultGate: (stream: String, task: Task<Void, Never>)?
    private(set) var checkpointReadResultWaitingForTesting = false
    func gateCheckpointReadResultForTesting(stream: String, task: Task<Void, Never>) {
        checkpointReadResultGate = (stream, task)
    }
    #endif
    func checkpointRecord(stream: String) async throws -> IndexEventCheckpoint? {
        let result: Result<IndexEventCheckpoint?, Error>
        do { result = .success(try await database.eventCheckpointRecord(volumeID: stream)) }
        catch { result = .failure(error) }
        #if DEBUG
        if let gate = checkpointReadResultGate, gate.stream == stream {
            checkpointReadResultGate = nil
            checkpointReadResultWaitingForTesting = true
            await gate.task.value
            checkpointReadResultWaitingForTesting = false
        }
        #endif
        switch result {
        case .success(let checkpoint):
            failures.succeeded("Checkpoint initialization", scope: stream)
            return checkpoint
        case .failure(let error):
            if !(error is CancellationError) { failures.record(error, operation: "Checkpoint initialization", scope: stream) }
            throw error
        }
    }

    /// Timing evidence only. All three outcomes still withhold discovery coverage.
    enum RetryDiscoveryOutcome: Equatable {
        case directAbsence, linkedRootAbsence, failure

        init(_ entry: NormalizedDiscoveryFailure, isInAbsentRoot: (TraceFileIO.CanonicalPath) -> Bool) {
            let failure = entry.failure
            if failure.pathIssue == .descriptorLimit {
                self = .failure
            } else if failure.reportsRootAbsence {
                self = .directAbsence
            } else if entry.linkLocation != nil, let target = failure.retryAbsenceTarget, isInAbsentRoot(target) {
                self = .linkedRootAbsence
            } else {
                self = .failure
            }
        }
    }

    #if DEBUG
    enum CleanupBoundary: Sendable {
        case beforeRemoval(IndexedSourcePath), afterRemoval, staleRemoval, beforeTokenCompletion
    }
    private var cleanupProbe: (@Sendable (CleanupBoundary) async throws -> Void)?
    func observeCleanupForTesting(_ probe: (@Sendable (CleanupBoundary) async throws -> Void)?) {
        cleanupProbe = probe
    }

    private var compareNextScan = false
    private(set) var scanComparisonForTesting: ScanComparison?

    func compareNextScanForTesting() {
        scanComparisonForTesting = nil
        compareNextScan = true
    }

    private var retryFailureForTesting: (@Sendable (RetryDiscoveryOutcome) -> Bool)?

    func setRetryFailureForTesting(_ classify: @escaping @Sendable (RetryDiscoveryOutcome) -> Bool) {
        retryFailureForTesting = classify
    }
    #endif

    private func countsAsRetryFailure(_ outcome: RetryDiscoveryOutcome) -> Bool {
        #if DEBUG
        if let retryFailureForTesting { return retryFailureForTesting(outcome) }
        #endif
        return outcome == .failure
    }

    struct RootRetryFailures: Equatable, Sendable {
        var filePaths: Set<String> = []
        var externalFilePaths: Set<String> = []
        var reconciliationPaths: Set<String> = []
        var descriptorLimitedFiles: Set<String> = []
        var descriptorLimitedScopes: Set<String> = []
        /// A discovery failure that the absence of a path or a configured root does not explain.
        var hasNonAbsenceDiscoveryFailure = false

        var hitDescriptorLimit: Bool {
            !descriptorLimitedFiles.isEmpty || !descriptorLimitedScopes.isEmpty
        }
    }

    struct ScheduledExecutionResult: Sendable {
        let progress: IndexProgress
        let commits: ScanCommits
        var passID: UUID { progress.passID }
        var generation: IndexContentGeneration? { progress.checkpointContentGeneration }
        var scope: IndexScope? { progress.checkpointScope }
        var coverage: IndexNavigationCoverage? { progress.navigationCoverage }

        let performedFullScan: Bool
        // Checkpoint proof retains every failed scope. Scheduling also needs the
        // original retry paths and the nested directories that can unblock them.
        let retryReconciliationPaths: Set<String>
        let retryFailuresByRoot: [TraceFileIO.CanonicalPath: RootRetryFailures]
        let nestedReconciliationBlockers: [TraceFileIO.CanonicalPath: Set<TraceFileIO.CanonicalPath>]
        let nestedBlockersWithAvailabilityFailures: Set<TraceFileIO.CanonicalPath>
        // A whole-root view can replace old blockers before cleanup can finish.
        let wholeRootBlockerViews: Set<TraceFileIO.CanonicalPath>
        let completedRootReconciliations: Set<TraceFileIO.CanonicalPath>
        let staleCleanupPaths: Set<String>
    }

    /// Scheduler execution shares one permit and one reset-commit observer for
    /// every mode, including an implicit scope reset in an incremental pass.
    func executeScheduled(paths: Set<String>, reconciliationPaths: Set<String>,
                          canonicalPaths: Set<TraceFileIO.CanonicalPath>, canonicalReconciliation: Set<TraceFileIO.CanonicalPath>, fullScan: Bool,
                          rebuild: Bool, preservingCommittedScope: Bool, scope: IndexScope,
                          activity: IndexActivity, satisfiesSafetyReconciliation: Bool,
                          onRebuildReset: @escaping @Sendable () -> Void,
                          onIndexReset: @escaping @Sendable (IndexContentGeneration) -> Void,
                          progress: @escaping @Sendable (IndexProgress) async -> Void) async -> ScheduledExecutionResult {
        await gate.acquire()
        let result = await run(scope: scope, paths: fullScan ? nil : Set(canonicalPaths.map(\.path)),
            reconciliationPaths: fullScan ? [] : Set(canonicalReconciliation.map(\.path)), rebuild: rebuild,
            metadataPaths: paths, metadataReconciliationPaths: reconciliationPaths, pathsAreCanonical: true,
            preservingCommittedScope: preservingCommittedScope, onRebuildReset: onRebuildReset,
            onIndexReset: onIndexReset, activity: activity,
            satisfiesSafetyReconciliation: satisfiesSafetyReconciliation, progress: progress)
        await gate.release()
        return result
    }

    nonisolated var checkpointContentGeneration: IndexContentGeneration { database.contentGeneration }
    nonisolated var checkpointScope: IndexScope { database.checkpointScope }
    nonisolated var checkpointContext: (generation: IndexContentGeneration, scope: IndexScope) { database.checkpointContext }

    private func run(scope requestedScope: IndexScope, paths: Set<String>?, reconciliationPaths: Set<String>,
                     rebuild: Bool, metadataPaths: Set<String>? = nil, metadataReconciliationPaths: Set<String>? = nil,
                     pathsAreCanonical: Bool = false, preservingCommittedScope: Bool = false, onRebuildReset: @escaping @Sendable () -> Void = {},
                     onIndexReset: @escaping @Sendable (IndexContentGeneration) -> Void = { _ in }, activity: IndexActivity,
                     satisfiesSafetyReconciliation: Bool,
                     progress: @escaping @Sendable (IndexProgress) async -> Void) async -> ScheduledExecutionResult {
        // Directory notifications require discovery, not negative leaf evidence.
        let directoryInputs = Set((paths ?? []).filter { path in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        })
        let reconciliationPaths = reconciliationPaths.union(directoryInputs)
        var performedFullScan = false
        var commits = ScanCommits()
        #if DEBUG
        var comparison = compareNextScan ? ScanComparison() : nil
        compareNextScan = false
        #endif
        var retryFailuresByRoot: [TraceFileIO.CanonicalPath: RootRetryFailures] = [:]
        var nestedReconciliationBlockers: [TraceFileIO.CanonicalPath: Set<TraceFileIO.CanonicalPath>] = [:]
        var nestedBlockersWithAvailabilityFailures: Set<TraceFileIO.CanonicalPath> = []
        var wholeRootBlockerViews: Set<TraceFileIO.CanonicalPath> = []
        var completedRootReconciliations: Set<TraceFileIO.CanonicalPath> = []
        var staleCleanupPaths: Set<String> = []
        var status = IndexProgress(phase: .discovering)
        status.checkpointContentGeneration = database.contentGeneration
        status.activity = activity
        status.incremental = activity == .fileChanges
        status.metadataWarning = codexWarningMessage()
        let mutations = PassMutationTracker()
        var firstDiscoveryError: String?
        var firstFileError: String?
        if let counts = try? await database.unresolvedSourceFailureCounts() {
            status.unresolvedFailedFiles = counts.fileFailures
            status.unresolvedDiscoveryFailures = counts.discoveryFailures
        }
        do {
            #if DEBUG
            if rebuild, let delay = TraceTestHooks.delayMilliseconds(
                for: "TRACE_TEST_REBUILD_PREPARATION_HOLD_MS", cappedAt: 120_000,
                marker: .line(status.passID.uuidString, pathKey: "TRACE_TEST_REBUILD_PREPARATION_STARTED_PATH")) {
                try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_REBUILD_PREPARATION_RELEASE_PATH",
                                                       timeoutMilliseconds: delay)
            }
            if let gate = preparationGateForTesting {
                preparationGateForTesting = nil
                preparationWaitingForTesting = true
                await gate.value
                preparationWaitingForTesting = false
            }
            #endif
            try Task.checkCancellation()
            let oldScope = try await database.storedIndexScope()
            let scope = preservingCommittedScope ? (oldScope ?? requestedScope) : requestedScope
            status.checkpointScope = scope
            try Task.checkCancellation()
            if rebuild || (!preservingCommittedScope && oldScope != scope) {
                #if DEBUG
                if rebuild, resetFailuresForUITesting > 0 {
                    resetFailuresForUITesting -= 1
                    await database.setResetFaultForTesting(.rollback)
                    TraceTestHooks.appendLine(status.passID.uuidString, pathKey: "TRACE_TEST_REBUILD_RESET_FAILURE_ATTEMPT_PATH")
                }
                #endif
                let committed = OSAllocatedUnfairLock(initialState: false)
                var resetError: (any Error)?
                do {
                    try await database.clearIndex(scope: scope, onCommitted: {
                        committed.withLock { $0 = true }
                        onIndexReset(database.contentGeneration)
                        if rebuild { onRebuildReset() }
                    })
                } catch { resetError = error }
                if committed.withLock({ $0 }) {
                    status.checkpointContentGeneration = database.contentGeneration
                    deferredCodexSessionIDs = [:]
                    codexWarnings = codexWarnings.filter { $0.key.kind != .deferredLegacy }
                    status.metadataWarning = codexWarningMessage()
                    await mutations.markChanged()
                }
                if let resetError { throw resetError }
                #if DEBUG
                if rebuild, let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_REBUILD_POST_COMMIT_HOLD_MS", cappedAt: 120_000,
                    marker: .touch(pathKey: "TRACE_TEST_REBUILD_POST_COMMIT_STARTED_PATH")) {
                    try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_REBUILD_POST_COMMIT_RELEASE_PATH", timeoutMilliseconds: delay)
                }
                if let gate = postResetGateForTesting {
                    postResetGateForTesting = nil
                    postResetWaitingForTesting = true
                    await gate.value
                    postResetWaitingForTesting = false
                }
                #endif
            } else {
                try await database.setIndexScope(scope)
            }
            status.mutationRevision = await mutations.version()
            let scopeResetDelay = (oldScope != scope || rebuild) ? TraceTestHooks.delayMilliseconds(
                for: "TRACE_TEST_SCOPE_RESET_HOLD_MS", cappedAt: 30_000,
                marker: .touch(pathKey: "TRACE_TEST_SCOPE_RESET_ENTERED_PATH")
            ) : nil
            try Task.checkCancellation()
            await progress(status)
            if let delay = scopeResetDelay {
                try await TraceTestHooks.waitForRelease(
                    pathKey: "TRACE_TEST_SCOPE_RESET_RELEASE_PATH", timeoutMilliseconds: delay
                )
            }
            var rootIDs: [String: Int64] = [:]
            try await database.beginDiscovery(status.passID)
            var existingReconciliationTokens: [Int64: String] = [:]
            var rootsByID: [String: SourceRoot] = [:]
            var sourcesByRootID: [String: any SessionSource] = [:]
            var mappingContexts: [String: SourceRootPathContext] = [:]
            for source in sources {
                for root in source.roots {
                    let registered = try await database.registerRootForDiscovery(root)
                    rootIDs[root.id] = registered.id
                    existingReconciliationTokens[registered.id] = registered.reconciliationToken
                    rootsByID[root.id] = root
                    if sourcesByRootID[root.id] == nil { sourcesByRootID[root.id] = source }
                    mappingContexts[root.id] = root.mappingContext
                }
            }
            var allFiles: [DiscoveredSourceFile] = []
            let fullScan = (paths == nil && reconciliationPaths.isEmpty) || oldScope != scope || rebuild
            performedFullScan = fullScan
            if oldScope != scope && !rebuild { status.activity = .scopeChange }
            let metadataDirectories = sources.filter { $0.agent == .codex }
                .flatMap(\.roots).map { Self.codexMetadataDirectory(for: $0) }
            let directoryPaths = metadataDirectories.map(\.path)
            let dependencyChanged = cachedSidecarMapping.map { cached in
                (metadataPaths ?? paths ?? []).contains { path in
                    cached.mapping.isMetadataStructurePath(path)
                        || !cached.mapping.configuredRawChangePaths(for: path).isEmpty
                } && cached.mapping.topologyHasChanged
            } ?? true
            if fullScan || cachedSidecarMapping?.directories != directoryPaths || dependencyChanged {
                cachedSidecarMapping = (directoryPaths, CodexMetadataSidecarMapping(metadataDirectories: metadataDirectories))
            }
            let sidecarMapping = cachedSidecarMapping!.mapping
            let metadataChangePaths = (metadataPaths ?? paths ?? []).flatMap { path in
                [path] + sidecarMapping.configuredChangePaths(for: path)
            }
            let changedMetadataDirectories = Set(metadataChangePaths.compactMap { path -> String? in
                let url = URL(fileURLWithPath: path)
                guard TraceFileIO.isCodexMetadataChangePath(url) else { return nil }
                return TraceFileIO.canonicalPath(
                    url.deletingLastPathComponent().path
                ).comparisonKey
            })
            var codexRefreshRoots: Set<String> = []
            var invalidatedMetadataDirectories: Set<String> = []
            for source in sources where source.agent == .codex {
                for root in source.roots {
                    let directories = codexMetadataDirectories(for: root, in: source)
                    // Match the configured home even after its last sidecar disappears.
                    // The loader still excludes an unrelated alias parent with no sidecar.
                    let changeCandidates = directories + [Self.codexMetadataDirectory(for: root)]
                    let changed = changeCandidates.filter {
                        changedMetadataDirectories.contains(
                            TraceFileIO.canonicalPath($0.path).comparisonKey
                        )
                    }
                    let reconciled = (metadataReconciliationPaths ?? reconciliationPaths).contains {
                        root.reconciliationScope(
                            forRawPath: $0, in: mappingContexts[root.id] ?? root.mappingContext
                        ) != nil
                    }
                    guard fullScan || satisfiesSafetyReconciliation || reconciled
                        || !changed.isEmpty else { continue }
                    codexRefreshRoots.insert(root.id)
                    invalidatedMetadataDirectories.formUnion(
                        changeCandidates.map { $0.standardizedFileURL.path }
                    )
                }
            }
            let refreshCodexNames = !codexRefreshRoots.isEmpty
            for directory in invalidatedMetadataDirectories {
                codexNameCache.removeValue(forKey: directory)
            }
            var pendingDiscovery: [ScanObservations] = []
            var discoveryAttempts: [RootDiscoveryAttempt] = []
            var acceptedRootsByFile: [SourceFileKey: Set<String>] = [:]


            let rootsByAgent = Dictionary(grouping: rootsByID.values, by: \.agent)
            var unavailableOwners: [String: RootAvailabilityFailure] = [:]
            var observedOwnerIDs: Set<String> = []
            var lastNestedChecks: [String: (owner: NestedOwner, status: NestedDirectoryStatus)] = [:]
            // Roots seen present, or with an availability failure, during this pass. Either can
            // mean a link target inside the root was genuinely broken before the root disappeared.
            var retryDisputedRootIDs: Set<String> = []
            var observedDirectoryPaths: Set<SourceRoot.ExactPath> = []

            func recordRetryDirectory(_ path: String, rootID: String) {
                retryDisputedRootIDs.insert(rootID)
                observedDirectoryPaths.insert(.init(path))
            }

            func recordBlockerAvailabilityFailure(_ path: TraceFileIO.CanonicalPath, rootID: String) {
                nestedBlockersWithAvailabilityFailures.insert(path)
                retryDisputedRootIDs.insert(rootID)
            }

            func recordUnavailable(
                root: SourceRoot, context: SourceRootPathContext,
                kind: DiscoveryFailure.Kind, message: String, reported: Bool, pathIssue: DiscoveryPathIssue? = nil
            ) {
                let scope = root.rootScope(in: context)
                var failure = DiscoveryFailure(agent: root.agent, root: root.url, path: scope.scanPath.path,
                    message: message, kind: kind, requestedScope: scope)
                failure.pathIssue = pathIssue
                if pathIssue == .descriptorLimit {
                    recordBlockerAvailabilityFailure(scope.scanPath, rootID: root.id)
                }
                let issue = RootAvailabilityFailure(observation: .init(failure: failure, scope: scope), reported: reported)
                if unavailableOwners[root.id].map({ $0.priority >= issue.priority }) != true {
                    unavailableOwners[root.id] = issue
                }
            }

            func observeNestedOwner(
                _ owner: NestedOwner, before: NestedDirectoryStatus, after: NestedDirectoryStatus,
                visit: NestedRootVisit?
            ) {
                var statuses = [before, after]
                var directoryWasObserved = before.isDirectory || after.isDirectory
                if case let .observed(observation) = visit {
                    if let status = observation.status { statuses.append(status) }
                    if observation.descriptorExhausted { statuses.append(.descriptorLimit) }
                    directoryWasObserved = directoryWasObserved || observation.directoryWasObserved
                }
                if statuses.contains(where: \.isDirectory) { observedOwnerIDs.insert(owner.root.id) }
                if directoryWasObserved { recordRetryDirectory(owner.context.scanPath.path, rootID: owner.root.id) }
                // A later absence can determine the diagnostic while discovery still observed descriptor pressure.
                if statuses.contains(.descriptorLimit) {
                    recordBlockerAvailabilityFailure(owner.context.scanPath, rootID: owner.root.id)
                }
                if let issue = Self.nestedAvailabilityIssue(statuses: statuses, visit: visit) {
                    recordUnavailable(root: owner.root, context: owner.context,
                        kind: issue.kind, message: issue.message, reported: false, pathIssue: issue.pathIssue)
                }
            }

            func recordNestedChecks(
                _ owners: [NestedOwner], before: [NestedDirectoryStatus], after: [NestedDirectoryStatus],
                scanner: SourceRoot, visits: [String: NestedRootVisit] = [:],
                projected: [String: [DiscoveryFailure]] = [:], observations: [NormalizedDiscoveryFailure] = []
            ) {
                for ((owner, prior), current) in zip(zip(owners, before), after) {
                    let id = owner.root.id
                    if let previous = lastNestedChecks[id]?.status, previous != prior {
                        observeNestedOwner(owner, before: previous, after: prior, visit: nil)
                    }
                    for failure in projected[id] ?? [] {
                        recordUnavailable(root: owner.root, context: owner.context,
                            kind: failure.kind, message: failure.message, reported: failure.root.path == owner.root.url.path,
                            pathIssue: failure.pathIssue)
                    }
                    var visit = visits[id]
                    // A stable directory behind a failed ancestor traversal can
                    // still be scanned through its own configured entry point.
                    if case .unvisited = visit, prior.isDirectory, prior == current,
                       owner.traversalWasBlocked(observations, scanner: scanner) {
                        visit = nil
                    }
                    observeNestedOwner(owner, before: prior, after: current, visit: visit)
                    lastNestedChecks[id] = (owner, current)
                }
            }

            func recordListedRetryDirectories(
                _ result: DiscoveryResult, root: SourceRoot, context: SourceRootPathContext,
                listingRootContext: DiscoveredSourceFile.ListingRootContext?, scannerAlreadyObserved: Bool,
                directlyObservedIDs: Set<String>
            ) throws -> Bool {
                // Keys use the scan-path spelling, so a listed parent spelled through /private still matches.
                func matchKey(_ path: String, caseSensitive: Bool) -> String {
                    TraceFileIO.comparisonKey(TraceFileIO.scanPathSpelling(path), caseSensitive: caseSensitive)
                        .precomposedStringWithCanonicalMapping
                }
                var pendingRoots: [Bool: [String: [(id: String, path: String)]]] = [:]
                var shortestKeyLengths: [Bool: Int] = [:]
                func track(_ id: String, at scanPath: TraceFileIO.CanonicalPath) {
                    let caseSensitive = scanPath.isCaseSensitive
                    let key = matchKey(scanPath.path, caseSensitive: caseSensitive)
                    pendingRoots[caseSensitive, default: [:]][key, default: []].append((id, scanPath.path))
                    shortestKeyLengths[caseSensitive] = min(shortestKeyLengths[caseSensitive] ?? .max, key.utf8.count)
                }
                var scannerObserved = scannerAlreadyObserved
                if !scannerObserved { track(root.id, at: context.scanPath) }

                // Roots already seen by a preflight, nested tracking or an earlier source need no listing.
                for candidate in rootsByID.values {
                    guard candidate.id != root.id, !directlyObservedIDs.contains(candidate.id),
                          !retryDisputedRootIDs.contains(candidate.id),
                          let scanPath = mappingContexts[candidate.id]?.scanPath,
                          root.scope(forScanPath: scanPath, in: context)?.relativeScope.isRoot == false
                    else { continue }
                    track(candidate.id, at: scanPath)
                }
                if pendingRoots.isEmpty { return scannerObserved }

                func credit(_ matches: [(id: String, path: String)], caseSensitive: Bool) {
                    for match in matches {
                        recordRetryDirectory(match.path, rootID: match.id)
                        if match.id == root.id { scannerObserved = true }
                    }
                    if pendingRoots[caseSensitive]?.isEmpty == true { pendingRoots.removeValue(forKey: caseSensitive) }
                }

                // The listed parent was resolved during discovery. A fresh lookup could follow
                // a different alias, and the canonical file path could point at a link's target.
                // Every tracked root is at or below the scanned root, and a folder already walked
                // had each match on its chain removed, so a walk stops at either one.
                var cache = ListedRetryDirectoryCache()
                func recordListedParent(_ path: String) {
                    guard cache.shouldWalkParent(path) else { return }
                    for caseSensitive in [true, false] {
                        guard pendingRoots[caseSensitive] != nil, let shortest = shortestKeyLengths[caseSensitive] else { continue }
                        var key = matchKey(path, caseSensitive: caseSensitive)
                        while key.utf8.count >= shortest {
                            guard cache.shouldVisitAncestor(key, caseSensitive: caseSensitive) else { break }
                            if let matches = pendingRoots[caseSensitive]?.removeValue(forKey: key) {
                                credit(matches, caseSensitive: caseSensitive)
                                if pendingRoots[caseSensitive] == nil { break }
                            }
                            guard let parent = TraceFileIO.parentPath(of: key) else { break }
                            key = parent
                        }
                    }
                }

                // A legacy entry listed through a link can observe its declared root separately.
                // Alternate spellings need proof from the listing, when the directory still exists.
                let scannerCaseSensitive = context.scanPath.isCaseSensitive
                let scannerSpelling = TraceFileIO.scanPathSpelling(context.scanPath.path)
                let scannerKey = matchKey(context.scanPath.path, caseSensitive: scannerCaseSensitive)
                for file in result.files {
                    if pendingRoots.isEmpty { return scannerObserved }
                    try Task.checkCancellation()
                    guard file.agent == root.agent else { continue }
                    if let parent = file.listedParentPath { recordListedParent(parent) }
                    if !scannerObserved, file.observedListingRoot(at: scannerSpelling, in: listingRootContext),
                       var matches = pendingRoots[scannerCaseSensitive]?[scannerKey],
                       let index = matches.firstIndex(where: { $0.id == root.id }) {
                        let scanner = matches.remove(at: index)
                        pendingRoots[scannerCaseSensitive]?[scannerKey] = matches.isEmpty ? nil : matches
                        credit([scanner], caseSensitive: scannerCaseSensitive)
                    }
                }
                for link in result.rejectedFileLinks {
                    if pendingRoots.isEmpty { break }
                    try Task.checkCancellation()
                    if link.agent == root.agent, let parent = link.listedParentPath { recordListedParent(parent) }
                }
                return scannerObserved
            }

            func discover(source: any SessionSource, request: ScanRequest) throws {
                let root = request.root, context = request.context
                let scopes = request.scopes, requestedPaths = request.lookupPaths
                let owners = (rootsByAgent[root.agent] ?? []).compactMap { owner -> NestedOwner? in
                    guard owner.id != root.id, let ownerContext = mappingContexts[owner.id],
                          let relative = root.scope(forScanPath: ownerContext.scanPath, in: context),
                          !relative.relativeScope.isRoot,
                          scopes.contains(where: { $0.relativeScope.intersects(relative.relativeScope) })
                    else { return nil }
                    return .init(root: owner, context: ownerContext, scopeInAncestor: relative)
                }
                // Keep boundary observations for custom adapters and roots that disappear before
                // the shared adapter's preflight. A directory entry is enough for retry evidence.
                func recordCurrentRootPresence() -> Bool {
                    var info = stat()
                    let path = context.scanPath.path
                    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
                    recordRetryDirectory(path, rootID: root.id)
                    return true
                }
                let rootWasPresent = recordCurrentRootPresence()
                var rootSeenDuringDiscovery = false
                defer {
                    if !rootWasPresent && !rootSeenDuringDiscovery { _ = recordCurrentRootPresence() }
                }
                let before = owners.map { $0.observe() }
                let listingRootContext = rootWasPresent ? nil : DiscoveredSourceFile.ListingRootContext(
                    agent: root.agent, scanPath: context.scanPath)
                var result: DiscoveryResult
                do {
                    result = try DiscoveredSourceFile.ListingRootContext.$current.withValue(listingRootContext) {
                        if !owners.isEmpty, let trackingSource = source as? any NestedRootTrackingSource {
                            let scopeByID = Dictionary(uniqueKeysWithValues: owners.map { ($0.root.id, $0.scopeInAncestor) })
                            return try trackingSource.discoverResult(scopedTo: requestedPaths,
                                tracking: .init(scannerID: root.id, directories: scopeByID))
                        }
                        return try source.discoverResult(scopedTo: requestedPaths)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    recordNestedChecks(owners, before: before, after: owners.map { $0.observe() }, scanner: root)
                    recordDiscoveryFailure(error, request: request)
                    return
                }
                rootSeenDuringDiscovery = result.preflightDirectoryPaths[root.id] != nil
                for (id, path) in result.preflightDirectoryPaths where rootsByID[id] != nil {
                    recordRetryDirectory(path, rootID: id)
                }
                let after = owners.map { $0.observe() }
                // A listing can show a directory that vanished before verification: the scanned
                // root when no preflight saw it, and nested roots that neither a preflight nor
                // nested tracking observed, such as another agent's root. Keep that evidence for
                // retry timing, independent of file admission.
                if !result.files.isEmpty || !result.rejectedFileLinks.isEmpty {
                    var directlyObservedIDs: Set<String> = []
                    for ((owner, prior), current) in zip(zip(owners, before), after) {
                        if prior.isDirectory || current.isDirectory {
                            directlyObservedIDs.insert(owner.root.id)
                        } else if case let .observed(observation) = result.nestedRootVisits[owner.root.id],
                                  observation.directoryWasObserved {
                            directlyObservedIDs.insert(owner.root.id)
                        }
                    }
                    rootSeenDuringDiscovery = try recordListedRetryDirectories(result, root: root, context: context,
                        listingRootContext: listingRootContext, scannerAlreadyObserved: rootWasPresent || rootSeenDuringDiscovery,
                        directlyObservedIDs: directlyObservedIDs)
                }
                var projected: [String: [DiscoveryFailure]] = [:]
                if !result.failures.isEmpty {
                    for owner in owners {
                        let failures = owner.availabilityFailures(result.failures, scanner: root)
                        if !failures.isEmpty { projected[owner.root.id] = failures }
                    }
                }
                if !projected.isEmpty {
                    // The nested owner reports availability. The ancestor receives
                    // only the coverage fence, alongside its own file diagnostics.
                    let failures = Set(projected.values.flatMap { $0 })
                    result.failures.removeAll(where: failures.contains)
                }
                let checked = verifiedDiscoveryResult(result, agent: source.agent, root: root,
                    capturedContext: context, currentContext: root.mappingContext,
                    configuredRoots: source.roots, configuredContexts: mappingContexts,
                    scopes: scopes, failedAdmissionProbe: failedAdmissionProbe)
                recordNestedChecks(owners, before: before, after: after, scanner: root,
                    visits: result.nestedRootVisits, projected: projected, observations: checked.observations)
                let visits = owners.compactMap { owner in
                    result.nestedRootVisits[owner.root.id].map { (owner.context.scanPath, $0) }
                }
                pendingDiscovery.append(.init(request: request, result: checked, visits: visits))
            }

            // Decide eligibility before pruning history. One ambiguous scope
            // anywhere in the batch keeps all removals on the original path.
            var ordinaryPass = !fullScan && reconciliationPaths.isEmpty
            func absorbDiscoveryResult(
                _ result: VerifiedDiscoveryResult, observations scan: ScanObservations, optional: Bool,
                unavailable: Set<TraceFileIO.CanonicalPath>
            ) {
                let request = scan.request
                let root = request.root, mappingContext = request.context, scopes = request.scopes
                let unavailableRoots = unavailable.subtracting(scan.excludedNestedRoots)
                allFiles += result.files
                var links: [String: String] = [:]
                for file in result.files {
                    if let lexical = root.lexicalDiscoveryScope(file.discoveryPath, in: mappingContext),
                       lexical.scanPath.path != file.canonicalPath.path {
                        links[lexical.scanPath.path] = file.canonicalPath.path
                    }
                }
                let prior = linkMembership(for: root, in: mappingContext)
                let scannedScopes = Set(scopes.map(\.relativeScope))
                if ordinaryPass {
                    ordinaryPass = !optional && !root.hasSymlinkedComponent && request.widening.isEmpty
                        && prior.count == 0 && links.isEmpty && result.observations.isEmpty
                        && existingReconciliationTokens[request.databaseRootID] == nil
                        && !mappingContexts.contains { id, other in
                            id != root.id && mappingContext.scanPath.intersects(other.scanPath)
                        }
                        && scopes.allSatisfy { scope in
                            !scope.relativeScope.isRoot && request.requestedPaths.contains(scope.scanPath.path)
                                && sourceFormat(for: URL(fileURLWithPath: scope.scanPath.path, isDirectory: false),
                                                agent: request.agent) != nil
                        }
                        && scopes.count == request.requestedPaths.count
                }
                var needsPlan = ordinaryPass
                #if DEBUG
                needsPlan = needsPlan || comparison != nil
                #endif
                var plan = needsPlan ? ReconciliationPlan(request: request, result: result,
                    unavailable: unavailable, visits: scan.visits) : nil
                var unavailableSubtrees: Set<RootRelativeScope> = []
                var blockingNestedRoots: Set<TraceFileIO.CanonicalPath> = []
                for path in unavailableRoots {
                    guard let scope = root.scope(forScanPath: path, in: mappingContext)?.relativeScope,
                          !scope.isRoot, scannedScopes.contains(where: { $0.intersects(scope) }) else { continue }
                    unavailableSubtrees.insert(scope)
                    blockingNestedRoots.insert(path)
                }
                let observations = result.observations
                let linkGroups = LinkFailureGroup.group(observations)
                let exhaustiveMembership = unavailableSubtrees.isEmpty
                    && !linkGroups.values.contains(where: { $0.evidence.count > 1 })
                    && Self.hasExhaustiveLinkMembership(observations, scanned: scannedScopes)
                var uncovered = Set(observations.map(\.relativeScope))
                Self.collectCoverageHistory(observations, root: root, context: mappingContext, links: prior,
                    unavailableSubtrees: unavailableSubtrees, linkGroups: linkGroups) { history in
                    Self.protectDiscoveryScopes(history, root: root, context: mappingContext, scanned: scannedScopes,
                        exhaustiveMembership: exhaustiveMembership, uncovered: &uncovered)
                    plan?.observe(history)
                    #if DEBUG
                    comparison?.count(history)
                    #endif
                }
                let preserved = Set(observations.map(\.relativeScope)).union(unavailableSubtrees).union(linkGroups.keys)
                #if DEBUG
                if let plan {
                    comparison?.check(plan.protected == uncovered, "protected scopes and targets")
                    comparison?.check(plan.blockers == blockingNestedRoots, "owner blockers")
                    comparison?.check(plan.preserved == preserved && plan.exhaustive == exhaustiveMembership, "membership pruning")
                    comparison?.capture(plan, optional: optional)
                }
                var changedSites = 0
                #endif
                prior.prune(scanned: scannedScopes, failed: preserved)
                for (location, target) in links { prior.record(location: location, observation: .file(target)) }
                for group in linkGroups.values {
                    let location = group.location
                    if unavailableSubtrees.contains(where: { $0.contains(location.relativeScope) }) { continue }
                    let observation: DiscoveredLinks.Observation
                    if group.evidence.count != 1 {
                        observation = .unavailable
                    } else {
                        switch group.evidence.first {
                        case let .fileLink(_, state):
                            observation = state == .nonRegular ? .nonRegular(authoritative: exhaustiveMembership) : .unavailable
                        case let .changedLink(evidence):
                            observation = .changed(evidence.capturedTarget.path)
                        default: continue
                        }
                    }
                    #if DEBUG
                    comparison?.check(plan?.changes[location.relativeScope] == observation, "link membership change")
                    changedSites += 1
                    #endif
                    prior.record(location: location.scanPath.path, relativeScope: location.relativeScope, observation: observation)
                }
                #if DEBUG
                comparison?.check(plan?.changes.count == changedSites, "link membership count")
                #endif
                discoveryAttempts.append(.init(
                    request: request, scannedScopes: scannedScopes,
                    failures: result.failures, uncoveredScopes: uncovered,
                    blockingNestedRoots: blockingNestedRoots, ordinaryPlan: ordinaryPass ? plan : nil
                ))
            }

            func recordDiscoveryFailure(_ error: Error, request: ScanRequest) {
                let message = safeIndexDescription(error, operation: "Discovery", fallback: "Could not update the index. Try again.")
                let failures = request.scopes.map { scope in
                    var failure = DiscoveryFailure(agent: request.agent, root: request.root.url,
                        path: scope.scanPath.path, message: message)
                    if hitDescriptorLimit(error) { failure.pathIssue = .descriptorLimit }
                    return NormalizedDiscoveryFailure(failure: failure, scope: scope)
                }
                pendingDiscovery.append(.init(request: request, result: .init(files: [], observations: failures)))
            }

            if fullScan {
                for source in sources {
                    for root in source.roots {
                        try Task.checkCancellation()
                        guard let context = mappingContexts[root.id], let registered = rootIDs[root.id] else { continue }
                        let scope = root.rootScope(in: context)
                        try discover(source: source, request: .init(passID: status.passID, ordinal: pendingDiscovery.count,
                            generation: status.checkpointContentGeneration, revision: status.mutationRevision,
                            databaseRootID: registered, agent: source.agent, root: root, context: context,
                            requestedPaths: [scope.scanPath.path], scopes: [scope], lookupPaths: [scope.scanPath.path], widening: []))
                    }
                }
            } else {
                let discoveryPaths = reconciliationPaths.union(paths ?? [])
                if !discoveryPaths.isEmpty {
                    for source in sources {
                        for root in source.roots {
                            try Task.checkCancellation()
                            guard let context = mappingContexts[root.id], let registered = rootIDs[root.id] else { continue }
                            let membership = linkMembership(for: root, in: context)
                            var inputs: Set<String> = []
                            var widening: Set<ScanRequest.Widening> = []
                            let scopes = Self.minimalRootScopes(discoveryPaths.compactMap { path in
                                let lexical = root.lexicalDiscoveryScope(path, in: context)
                                if let lexical, membership.hasLink(below: lexical.relativeScope) {
                                    inputs.insert(path)
                                    widening.insert(.knownLink)
                                    return root.rootScope(in: context)
                                }
                                guard let mapped = root.reconciliationScope(forRawPath: path, in: context) else { return nil }
                                inputs.insert(path)
                                if mapped.relativeScope.isRoot, lexical?.relativeScope.isRoot != true {
                                    widening.insert(.rootMapping)
                                }
                                return mapped
                            })
                            guard !scopes.isEmpty else { continue }
                            // A legacy directory enumerator cannot classify a
                            // file merely by returning no entries for that file.
                            // Broaden discovery, never the accepted coverage.
                            let discoveryScopes = source.supportsFileScopedDiscovery
                                ? Set(scopes.map(\.scanPath.path))
                                : Set(scopes.map { scope in
                                    if scope.relativeScope.isRoot { return scope.scanPath.path }
                                    let url = URL(fileURLWithPath: scope.scanPath.path)
                                    let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
                                    if type == .typeDirectory { return url.path }
                                    widening.insert(.legacyParent)
                                    return url.deletingLastPathComponent().path
                                })
                            try discover(source: source, request: .init(passID: status.passID, ordinal: pendingDiscovery.count,
                                generation: status.checkpointContentGeneration, revision: status.mutationRevision,
                                databaseRootID: registered, agent: source.agent, root: root, context: context,
                                requestedPaths: inputs, scopes: scopes, lookupPaths: discoveryScopes, widening: widening))
                        }
                    }
                }
            }

            // Keep the scan-time failures even when the root is available now.
            for (owner, prior) in lastNestedChecks.values {
                try Task.checkCancellation()
                observeNestedOwner(owner, before: prior, after: owner.observe(), visit: nil)
            }
            var scopedMissingOwners: Set<String> = []
            for attempt in pendingDiscovery {
                let owner = attempt.request.root
                if !attempt.result.files.isEmpty
                    || attempt.result.observations.contains(where: { !$0.failure.reportsRootAbsence }) {
                    observedOwnerIDs.insert(owner.id)
                }
                if !attempt.result.observations.isEmpty, attempt.result.observations.allSatisfy({
                    $0.failure.reportsRootAbsence && $0.failure.root.path == owner.url.path
                        && $0.failure.origin == .unresolvedScope
                }) {
                    scopedMissingOwners.insert(owner.id)
                }
                for entry in attempt.result.observations where entry.relativeScope.isRoot {
                    let failure = entry.failure
                    guard failure.root.path == owner.url.path, failure.origin == .unresolvedScope,
                          owner.lexicalDiscoveryScope(failure.path, in: attempt.request.context)?.relativeScope.isRoot == true
                    else { continue }
                    recordUnavailable(root: owner, context: attempt.request.context,
                        kind: failure.kind, message: failure.message, reported: true, pathIssue: failure.pathIssue)
                }
            }
            var absentOptionalRoots: Set<String> = []
            var absentOptionalPaths: [AgentKind: Set<TraceFileIO.CanonicalPath>] = [:]
            var unavailableRoots: [AgentKind: Set<TraceFileIO.CanonicalPath>] = [:]
            for ownerID in Set(unavailableOwners.keys).union(scopedMissingOwners) {
                try Task.checkCancellation()
                guard let owner = rootsByID[ownerID], let rootID = rootIDs[ownerID],
                      let context = mappingContexts[ownerID] else { continue }
                let issue = unavailableOwners[ownerID]
                let failure = issue?.observation.failure
                let claimsAbsence = failure?.reportsRootAbsence ?? true
                if claimsAbsence, owner.isDefault, !owner.hasSymlinkedComponent,
                   !observedOwnerIDs.contains(ownerID), !(try await database.rootHasBeenScanned(rootID: rootID)),
                   (failure?.kind == .missingRoot && failure?.pathIssue != .ancestorNotDirectory)
                       || NestedDirectoryStatus.observe(context.scanPath.path).isAbsent {
                    absentOptionalRoots.insert(ownerID)
                    absentOptionalPaths[owner.agent, default: []].insert(context.scanPath)
                } else if let failure {
                    unavailableRoots[owner.agent, default: []].insert(context.scanPath)
                    if !failure.reportsRootAbsence {
                        recordBlockerAvailabilityFailure(context.scanPath, rootID: ownerID)
                    }
                }
            }
            let attemptedOwnerIDs = Set(pendingDiscovery.map(\.request.root.id))
            pendingDiscovery.reverse()
            while let attempt = pendingDiscovery.popLast() {
                try Task.checkCancellation()
                var result = attempt.result
                if let optionalPaths = absentOptionalPaths[attempt.request.root.agent] {
                    // A shared adapter can also report the failed lookup from
                    // an ancestor's scoped start. The optional owner decision
                    // applies to that same lookup, within the captured scope.
                    result = .init(files: result.files, observations: result.observations.filter { entry in
                        entry.failure.pathIssue != .ancestorNotDirectory
                            || !optionalPaths.contains { $0.contains(entry.scanPath) }
                    })
                }
                if let issue = unavailableOwners[attempt.request.root.id], !result.observations.contains(issue.observation) {
                    result = .init(files: result.files, observations: result.observations + [issue.observation])
                }
                absorbDiscoveryResult(result, observations: attempt, optional: absentOptionalRoots.contains(attempt.request.root.id),
                    unavailable: unavailableRoots[attempt.request.root.agent] ?? [])
            }
            for (ownerID, issue) in unavailableOwners where !attemptedOwnerIDs.contains(ownerID)
                && !absentOptionalRoots.contains(ownerID) {
                guard let owner = rootsByID[ownerID], let source = sourcesByRootID[ownerID],
                      let context = mappingContexts[ownerID], let registered = rootIDs[ownerID] else { continue }
                // An availability observation can withhold coverage without
                // replacing narrower errors or claiming successful enumeration.
                let request = ScanRequest(passID: status.passID, ordinal: discoveryAttempts.count,
                    generation: status.checkpointContentGeneration, revision: status.mutationRevision,
                    databaseRootID: registered, agent: source.agent, root: owner, context: context,
                    requestedPaths: [], scopes: [], lookupPaths: [], widening: [])
                #if DEBUG
                comparison?.capture(.init(request: request, result: .init(files: [], observations: [issue.observation]),
                    unavailable: []), optional: false)
                #endif
                discoveryAttempts.append(.init(request: request, scannedScopes: [], failures: [issue.observation],
                    uncoveredScopes: [issue.observation.relativeScope], blockingNestedRoots: [], ordinaryPlan: nil))
            }

            // Scan-time availability still protects coverage after a root returns. Probe timing
            // needs a configured root containing the link's target that is absent now, still
            // resolves to its scan path, and was not observed present during this pass. A root
            // observed present may have held a genuinely broken target before it disappeared.
            // A folder observed strictly inside the root also withholds absence, because seeing
            // it proves the root was reachable; seeing a parent says nothing about a child.
            // Observed folders match under case-folded names, like the disputes below.
            //
            // A disputed root disputes every group that can name the same folder: one reached
            // through the same directory, or one whose saved or pass-start path shares a
            // comparison key with either of its paths. The comparison key also joins spellings
            // that a volume keeps apart, which only keeps the backoff.
            typealias RetryLocation = SourceRoot.RetryPathProbe.Location
            var retryPathProbe = SourceRoot.RetryPathProbe()
            var retryRoots: [RetryLocation.Key: [(root: SourceRoot, location: RetryLocation)]]?
            var disputedRetryGroups: Set<RetryLocation.Key> = []
            var observedRetryLocations: [RetryLocation] = []
            var rootAbsenceForBackoff: [RetryLocation.Key: Bool] = [:]

            func retryPaths(of id: String) -> [TraceFileIO.CanonicalPath] {
                [rootsByID[id]?.scanPath, mappingContexts[id]?.scanPath].compactMap { $0 }
            }

            func isInAbsentRoot(_ target: TraceFileIO.CanonicalPath) -> Bool {
                if retryRoots == nil {
                    let groups = Dictionary(grouping: rootsByID.values.map { root in
                        (root: root, location: retryPathProbe.location(of: root.scanPath.path))
                    }, by: { $0.location.key })
                    var disputedLocations: Set<RetryLocation.Key> = []
                    var disputedComparisonKeys: Set<String> = []
                    for id in observedOwnerIDs.union(retryDisputedRootIDs) {
                        for path in retryPaths(of: id) {
                            disputedLocations.insert(retryPathProbe.location(of: path.path).key)
                            disputedComparisonKeys.insert(path.comparisonKey)
                        }
                    }
                    disputedRetryGroups = Set(groups.compactMap { key, owners in
                        disputedLocations.contains(key) || owners.contains { owner in
                            retryPaths(of: owner.root.id).contains { disputedComparisonKeys.contains($0.comparisonKey) }
                        } ? key : nil
                    })
                    observedRetryLocations = observedDirectoryPaths.map { retryPathProbe.location(of: $0.path) }
                    retryRoots = groups
                }
                guard let retryRoots else { return false }
                let targetLocation = retryPathProbe.location(of: target.path)
                // Any containing root can explain the target. One that cannot, such as a
                // deeper root whose link was repointed, must not hide another that can.
                return retryRoots.contains { key, owners in
                    guard let first = owners.first, !disputedRetryGroups.contains(key),
                          owners.contains(where: { $0.location.contains(targetLocation) }) else { return false }
                    if let absent = rootAbsenceForBackoff[key] { return absent }
                    let absent = NestedDirectoryStatus.observe(first.root.scanPath.path).isAbsent
                        && owners.contains { $0.root.hasCurrentScanPath($0.root.scanPath) }
                        && !owners.contains { owner in
                            retryPaths(of: owner.root.id).contains { path in
                                let location = retryPathProbe.location(of: path.path)
                                return observedRetryLocations.contains(where: location.mayStrictlyContain)
                            }
                        }
                    rootAbsenceForBackoff[key] = absent
                    return absent
                }
            }

            var discoveryErrorReplacements: [DiscoveryErrorReplacement] = []
            var attemptsByRootID: [Int64: RootDiscoveryAttempt] = [:]
            var requiringFullReconciliation: Set<Int64> = []
            var wholeRootObservationIDs: Set<String> = []
            var activeRootsByPath: [TraceFileIO.CanonicalPath: Set<String>] = [:]
            for (id, context) in mappingContexts where !absentOptionalRoots.contains(id) {
                activeRootsByPath[context.scanPath, default: []].insert(id)
            }
            discoveryAttempts.sort { lhs, rhs in
                (
                    lhs.request.agent.rawValue, lhs.root.scanPath.comparisonKey,
                    lhs.scannedScopes.map(\.comparisonKey).sorted().joined(separator: "\u{0}")
                ) < (
                    rhs.request.agent.rawValue, rhs.root.scanPath.comparisonKey,
                    rhs.scannedScopes.map(\.comparisonKey).sorted().joined(separator: "\u{0}")
                )
            }
            for attempt in discoveryAttempts {
                guard let rootID = rootIDs[attempt.root.id] else { continue }
                let failures = attempt.failures
                guard !absentOptionalRoots.contains(attempt.root.id) else { continue }
                let ancestor = attempt.mappingContext.scanPath
                if !attempt.blockingNestedRoots.isEmpty {
                    requiringFullReconciliation.insert(rootID)
                    nestedReconciliationBlockers[ancestor, default: []].formUnion(attempt.blockingNestedRoots)
                }
                let coversWholeRoot = attempt.scannedScopes.contains(where: \.isRoot)
                if coversWholeRoot, !attempt.uncoveredScopes.contains(where: \.isRoot) {
                    wholeRootObservationIDs.insert(attempt.root.id)
                }
                let stillBlocked = existingReconciliationTokens[rootID] != nil
                    && coversWholeRoot
                    && attempt.uncoveredScopes.contains(where: { $0.intersects(Self.externalScope) })
                if !attempt.blockingNestedRoots.isEmpty || stillBlocked {
                    status.failedReconciliationPaths.insert(ancestor.path)
                }
                if attempt.blockingNestedRoots.isEmpty, stillBlocked {
                    retryFailuresByRoot[ancestor, default: .init()].reconciliationPaths.insert(ancestor.path)
                }
                attemptsByRootID[rootID] = attempt
                let temporaryScopes = Set(failures.lazy.filter { $0.failure.pathIssue == .descriptorLimit }.map(\.relativeScope))
                let replacement = DiscoveryErrorReplacement(
                    rootID: rootID,
                    scannedScopes: attempt.scannedScopes.filter { scope in
                        !temporaryScopes.contains { $0.intersects(scope) }
                    },
                    failures: failures.filter { $0.failure.pathIssue != .descriptorLimit }
                )
                discoveryErrorReplacements.append(replacement)
                for entry in attempt.failures {
                    let failure = entry.failure
                    let failedScope = entry.scanPath
                    if failure.pathIssue == .descriptorLimit {
                        retryFailuresByRoot[ancestor, default: .init()].descriptorLimitedScopes.insert(failedScope.path)
                    }
                    status.failedFiles += 1
                    status.failedReconciliationPaths.insert(failedScope.path)
                    retryFailuresByRoot[ancestor, default: .init()].reconciliationPaths.insert(failedScope.path)
                    let outcome = RetryDiscoveryOutcome(entry, isInAbsentRoot: isInAbsentRoot)
                    if countsAsRetryFailure(outcome) {
                        retryFailuresByRoot[ancestor, default: .init()].hasNonAbsenceDiscoveryFailure = true
                    }
                    if firstDiscoveryError == nil { firstDiscoveryError = failure.message }
                    status.error = firstFileError ?? firstDiscoveryError
                }
                #if DEBUG
                comparison?.qualify(attempt.request, replacement: replacement, token: existingReconciliationTokens[rootID],
                    forcedBackoff: retryFailuresByRoot[ancestor]?.hasNonAbsenceDiscoveryFailure == true)
                #endif
            }
            wholeRootBlockerViews = Set(activeRootsByPath.compactMap { path, ids in
                ids.isSubset(of: wholeRootObservationIDs) ? path : nil
            })
            #if DEBUG
            comparison?.compareDiscovery(active: activeRootsByPath, requiring: requiringFullReconciliation,
                existingTokens: existingReconciliationTokens, blockers: nestedReconciliationBlockers,
                views: wholeRootBlockerViews, failed: status.failedReconciliationPaths)
            #endif
            try await database.replaceDiscoveryErrors(discoveryErrorReplacements,
                requiringFullReconciliation: requiringFullReconciliation,
                expectedGeneration: status.checkpointContentGeneration)
            let canonicalFailures = status.failedReconciliationPaths.map(TraceFileIO.canonicalPath)
            status.failedReconciliationPaths = Set(Self.minimalCanonicalScopes(canonicalFailures).map(\.path))
            #if DEBUG
            comparison?.canonicalize(canonicalFailures)
            #endif
            var unverifiedFiles: Set<SourceFileKey> = []
            var uniqueFiles: [SourceFileKey: DiscoveredSourceFile] = [:]
            for file in allFiles {
                let key = SourceFileKey(
                    agent: file.agent, comparisonPath: file.canonicalPath.comparisonKey
                )
                acceptedRootsByFile[key, default: []].insert("\(file.agent.rawValue):\(file.root.path)")
                for root in rootsByID.values where root.agent == file.agent {
                    if let context = mappingContexts[root.id], context.scanPath.contains(file.canonicalPath) {
                        acceptedRootsByFile[key, default: []].insert(root.id)
                    }
                }
                guard let existing = uniqueFiles[key] else {
                    uniqueFiles[key] = file
                    continue
                }
                let existingID = "\(existing.agent.rawValue):\(existing.root.path)"
                let candidateID = "\(file.agent.rawValue):\(file.root.path)"
                guard let existingRoot = rootsByID[existingID],
                      let candidateRoot = rootsByID[candidateID] else { continue }
                if Self.prefers(candidateRoot, over: existingRoot) {
                    uniqueFiles[key] = file
                }
            }
            ordinaryPass = ordinaryPass && !discoveryAttempts.isEmpty && allFiles.count == uniqueFiles.count
                && acceptedRootsByFile.values.allSatisfy { $0.count == 1 }
                && discoveryAttempts.count == attemptsByRootID.count
                && discoveryAttempts.allSatisfy { $0.ordinaryPlan != nil && $0.blockingNestedRoots.isEmpty }
            #if DEBUG
            comparison?.usesPlannedRemoval = ordinaryPass
            #endif
            allFiles = uniqueFiles.values.sorted {
                ($0.agent.rawValue, $0.url.path) < ($1.agent.rawValue, $1.url.path)
            }
            status.totalFiles = allFiles.count
            for file in allFiles {
                try Task.checkCancellation()
                let rootKey = "\(file.agent.rawValue):\(file.root.path)"
                guard let source = sourcesByRootID[rootKey],
                      let rootID = rootIDs[rootKey] else { continue }
                status.phase = .indexing
                status.agent = file.agent
                status.currentPath = file.url.path
                status.currentFileBytes = 0
                status.currentFileTotalBytes = (try? TraceFileIO.fingerprint(url: file.url).size) ?? 0
                status.mutationRevision = await mutations.version()
                await progress(status)
                let key = SourceFileKey(agent: file.agent, comparisonPath: file.canonicalPath.comparisonKey)
                var shouldRefreshMissingCodexTitle = false
                var needsFailureRecount = false
                do {
                    // The callback runs serially after committed batches, and never mutates the database.
                    let baseStatus = status
                    let outcome = try await process(
                        file: file, using: source, rootID: rootID, scope: scope,
                        mutation: { await mutations.markChanged() }
                    ) { bytes, newlyCommitted, project in
                        var update = baseStatus
                        update.currentFileBytes = bytes
                        update.projectName = project
                        update.committedBytes += newlyCommitted
                        update.mutationRevision = await mutations.version()
                        await progress(update)
                    }
                    let metadataChanged = try await refreshMetadata(file: file)
                    if metadataChanged { await mutations.markChanged() }
                    if outcome.hadRecordedError,
                       try await database.clearSourceError(
                           agent: file.agent, path: file.url.path
                       ) {
                        needsFailureRecount = true
                    }
                    shouldRefreshMissingCodexTitle = !fullScan && file.agent == .codex
                        && (outcome.changed || metadataChanged)
                    if outcome.changed { status.indexedFiles += 1 } else { status.unchangedFiles += 1 }
                    status.committedBytes += outcome.committedBytes
                    if !outcome.complete { unverifiedFiles.insert(key) }
                    let read = ScanReadOutcome.processed(complete: outcome.complete, changed: outcome.changed,
                        committedBytes: outcome.committedBytes)
                    commits.record(read)
                    #if DEBUG
                    comparison?.read(file, accepted: acceptedRootsByFile[key] ?? [], outcome: read,
                        roots: rootsByID, contexts: mappingContexts)
                    #endif
                } catch is CancellationError { throw CancellationError() }
                catch {
                    status.failedFiles += 1
                    needsFailureRecount = true
                    let message = safeIndexDescription(error, operation: "Index source", fallback: "Could not update the index. Try again.")
                    if firstFileError == nil { firstFileError = message }
                    status.error = firstFileError ?? firstDiscoveryError
                    status.failedPaths.insert(file.url.path)
                    // A stream-root reconciliation must not checkpoint past a
                    // failed external target whose canonical path lies outside
                    // its root. This affects checkpoint qualification only; the
                    // persisted error and navigation fact stay file-specific.
                    let descriptorLimited = hitDescriptorLimit(error)
                    let read = ScanReadOutcome.failed(descriptorLimited: descriptorLimited)
                    commits.record(read)
                    #if DEBUG
                    comparison?.read(file, accepted: acceptedRootsByFile[key] ?? [], outcome: read,
                        roots: rootsByID, contexts: mappingContexts)
                    #endif
                    for acceptedRoot in acceptedRootsByFile[key] ?? [] {
                        guard let context = mappingContexts[acceptedRoot] else { continue }
                        retryFailuresByRoot[context.scanPath, default: .init()].filePaths.insert(file.url.path)
                        if descriptorLimited {
                            retryFailuresByRoot[context.scanPath, default: .init()].descriptorLimitedFiles.insert(file.url.path)
                        }
                        if !context.scanPath.contains(file.canonicalPath) {
                            retryFailuresByRoot[context.scanPath, default: .init()].externalFilePaths.insert(file.url.path)
                            status.failedReconciliationPaths.insert(context.scanPath.path)
                            retryFailuresByRoot[context.scanPath, default: .init()].reconciliationPaths.insert(context.scanPath.path)
                            if descriptorLimited {
                                retryFailuresByRoot[context.scanPath, default: .init()].descriptorLimitedScopes.insert(context.scanPath.path)
                            }
                        }
                    }
                    unverifiedFiles.insert(key)
                    try await database.recordSourceError(
                        file: file, rootID: rootID, error: message
                    )
                }
                if shouldRefreshMissingCodexTitle {
                    var warningKind = CodexWarningKind.lookup
                    do {
                        if let state = try await database.sourceState(
                            agent: file.agent, path: file.url.path
                        ),
                           try await database.hasUntitledCodexSessions(sourceID: state.id) {
                            replaceCodexWarnings([], kind: .lookup, for: rootKey,
                                                 sourcePath: file.url.path, in: &status)
                            if let root = rootsByID[rootKey] {
                                warningKind = .metadataLoad
                                let metadata = try await effectiveCodexNames(
                                    for: root, in: source
                                )
                                replaceCodexWarnings([], kind: .metadataLoad,
                                                     for: root.id, in: &status)
                                replaceCodexWarnings(metadata.warnings, kind: .metadata,
                                                     for: root.id, in: &status)
                                if !metadata.names.isEmpty {
                                    warningKind = .fileWrite
                                    if try await database.updateCodexNames(
                                        metadata.names, root: file.root, sourceID: state.id,
                                        policy: .fillMissing
                                    ) {
                                        await mutations.markChanged()
                                    }
                                    replaceCodexWarnings([], kind: .fileWrite,
                                                         for: root.id, sourcePath: file.url.path,
                                                         in: &status)
                                }
                            }
                        } else {
                            replaceCodexWarnings([], kind: .lookup, for: rootKey,
                                                 sourcePath: file.url.path, in: &status)
                            replaceCodexWarnings([], kind: .fileWrite, for: rootKey,
                                                 sourcePath: file.url.path, in: &status)
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        replaceCodexWarnings(
                            [safeIndexDescription(error, operation: "Session metadata", fallback: "Could not refresh session metadata.")], kind: warningKind,
                            for: rootKey,
                            sourcePath: warningKind == .lookup || warningKind == .fileWrite
                                ? file.url.path : nil,
                            in: &status
                        )
                    }
                }
                status.completedFiles += 1
                if needsFailureRecount {
                    updateFailureCounts(&status, try? await database.unresolvedSourceFailureCounts())
                }
                status.mutationRevision = await mutations.version()
                await progress(status)
            }
            try Task.checkCancellation()
            var staleRoots: Set<String> = []
            if !discoveryAttempts.isEmpty {
                if fullScan || !reconciliationPaths.isEmpty {
                    status.phase = .reconciling
                    await progress(status)
                }
                try Task.checkCancellation()
                let liveByAgent = Dictionary(grouping: allFiles, by: \.agent).mapValues { files in
                    ReconciliationLivePaths(files.map(\.canonicalPath))
                }
                var completedReconciliation: [Int64: String] = [:]
                var completedRootIDs: Set<String> = []
                for (rootID, attempt) in attemptsByRootID.sorted(by: { $0.key < $1.key }) {
                    let failedScopes = attempt.uncoveredScopes
                    let coversWholeRoot = attempt.scannedScopes.contains(where: \.isRoot)
                    if failedScopes.contains(where: \.isRoot) { continue }
                    let live = liveByAgent[attempt.request.agent]
                    let plan = ordinaryPass ? attempt.ordinaryPlan : nil
                    // Processing can move a row between roots. Read candidates
                    // once, after ingestion and before the guarded write.
                    candidates: for stored in try await database.paths(agent: attempt.request.agent, rootID: rootID,
                        capturedScopes: coversWholeRoot ? nil : attempt.request.scopes.map(\.scanPath)) {
                        try Task.checkCancellation()
                        let isLive = live?.contains(storedPath: stored.path) == true
                        #if DEBUG
                        if comparison != nil {
                            let legacy = attempt.shouldRemove(stored, isLive: isLive, coversWholeRoot: coversWholeRoot)
                            comparison?.compareRemoval(stored, rootID: rootID, isLive: isLive, legacy: legacy)
                        }
                        #endif
                        let remove = plan?.removes(stored, isLive: isLive)
                            ?? attempt.shouldRemove(stored, isLive: isLive, coversWholeRoot: coversWholeRoot)
                        guard remove else { continue }
                        #if DEBUG
                        try await cleanupProbe?(.beforeRemoval(stored))
                        try Task.checkCancellation()
                        #endif
                        if let plan {
                            switch try await database.removeMissingSource(stored, for: plan.request) {
                            case .removed: break
                            case .alreadyAbsent: continue
                            case .stale:
                                staleRoots.insert(attempt.root.id)
                                staleCleanupPaths.insert(plan.request.context.scanPath.path)
                                #if DEBUG
                                try await cleanupProbe?(.staleRemoval)
                                #endif
                                break candidates
                            }
                        } else {
                            try await database.deleteSource(id: stored.id)
                        }
                        commits.deletedSources += 1
                        await mutations.markChanged()
                        #if DEBUG
                        try await cleanupProbe?(.afterRemoval)
                        #endif
                    }
                    if staleRoots.contains(attempt.root.id) { continue }
                    if coversWholeRoot, !failedScopes.contains(where: { $0.intersects(Self.externalScope) }) {
                        if let token = existingReconciliationTokens[rootID] { completedReconciliation[rootID] = token }
                        completedRootIDs.insert(attempt.root.id)
                    }
                }
                try Task.checkCancellation()
                #if DEBUG
                comparison?.compareRecovery(completedReconciliation, progress: status, retries: retryFailuresByRoot)
                if !completedReconciliation.isEmpty { try await cleanupProbe?(.beforeTokenCompletion) }
                try Task.checkCancellation()
                #endif
                if let generation = status.checkpointContentGeneration {
                    try await database.completeRootReconciliation(completedReconciliation, generation: generation)
                }
                for id in staleRoots {
                    guard let path = mappingContexts[id]?.scanPath else { continue }
                    wholeRootBlockerViews.remove(path)
                    status.failedReconciliationPaths.insert(path.path)
                    retryFailuresByRoot[path, default: .init()].reconciliationPaths.insert(path.path)
                }
                completedRootReconciliations = Set(activeRootsByPath.compactMap { path, ids in
                    ids.isSubset(of: completedRootIDs) ? path : nil
                })
                updateFailureCounts(&status, try? await database.unresolvedSourceFailureCounts())
            }
            for source in sources where source.agent == .codex && refreshCodexNames {
                for root in source.roots where codexRefreshRoots.contains(root.id) {
                    var warningKind = CodexWarningKind.metadataLoad
                    do {
                        let metadata = try await effectiveCodexNames(
                            for: root, in: source, retryIncomplete: true
                        )
                        replaceCodexWarnings([], kind: .metadataLoad,
                                             for: root.id, in: &status)
                        replaceCodexWarnings(metadata.warnings, kind: .metadata,
                                             for: root.id, in: &status)
                        let rootIsMissing = attemptsByRootID[rootIDs[root.id] ?? -1]?.failures.contains {
                            $0.failure.kind == .missingRoot && $0.relativeScope.isRoot
                        } == true
                        guard !rootIsMissing, rootIsAvailableForCodexNames(root),
                              let rootID = rootIDs[root.id],
                              !(try await database.rootHasUnresolvedRootFailure(rootID: rootID))
                        else { continue }
                        warningKind = .rootWrite
                        let update = try await database.updateCodexNamesResult(
                            metadata.names, root: root.url,
                            policy: metadata.complete ? .complete : .partial,
                            fillOnlyOrigins: metadata.fillOnlyOrigins,
                            localOriginDirectory: metadata.localOriginDirectory
                        )
                        if update.changed { await mutations.markChanged() }
                        replaceCodexWarnings([], kind: .rootWrite, for: root.id, in: &status)
                        if metadata.complete {
                            clearFileCodexWarnings(for: root.id, in: &status)
                        } else {
                            await clearResolvedFileCodexWarnings(for: root.id, in: &status)
                        }
                        var pending = metadata.complete ? Set<IndexDatabase.CodexSessionIdentity>() : (deferredCodexSessionIDs[root.id] ?? [])
                        pending.formIntersection(update.existingSessionIDs)
                        pending.subtract(update.resolvedSessionIDs)
                        pending.formUnion(update.deferredSessionIDs)
                        deferredCodexSessionIDs[root.id] = pending
                        let deferred = pending.count
                        let warning = deferred == 0 ? [] : [
                            "\(root.url.path): \(deferred) legacy Codex title rename(s) deferred until metadata is complete"
                        ]
                        replaceCodexWarnings(warning, kind: .deferredLegacy,
                                             for: root.id, in: &status)
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        replaceCodexWarnings(
                            [safeIndexDescription(error, operation: "Session metadata", fallback: "Could not refresh session metadata.")], kind: warningKind,
                            for: root.id, in: &status
                        )
                    }
                }
            }
            status.phase = .aggregating
            status.mutationRevision = await mutations.version()
            await progress(status)
            do {
                status.rollupsChanged = try await database.rebuildUsageRollupsIfDirty()
            }
            catch is CancellationError { throw CancellationError() }
            catch {
                status.rollupError = "Could not update token totals."
            }
            try Task.checkCancellation()
            let regions = rootsByID.values.compactMap { root -> IndexNavigationCoverage.Region? in
                guard let context = mappingContexts[root.id] else { return nil }
                if staleRoots.contains(root.id) {
                    let scope = root.rootScope(in: context).relativeScope
                    return .init(root: root, context: context, facts: [scope: .init(order: 0, covered: false)])
                }
                var facts: [RootRelativeScope: IndexNavigationCoverage.Fact] = [:]
                for attempt in discoveryAttempts where attempt.root.id == root.id {
                    for scope in attempt.scannedScopes { facts[scope] = .init(order: 0, covered: true) }
                    if !absentOptionalRoots.contains(root.id) {
                        for scope in attempt.uncoveredScopes { facts[scope] = .init(order: 0, covered: false) }
                    }
                }
                // Routing selects one reader; every accepting root shares its outcome.
                for file in allFiles where file.agent == root.agent {
                    let key = SourceFileKey(agent: file.agent, comparisonPath: file.canonicalPath.comparisonKey)
                    guard acceptedRootsByFile[key]?.contains(root.id) == true else { continue }
                    let failed = unverifiedFiles.contains(key)
                    facts[root.navigationScope(forStoredPath: file.url.path, in: context)] = .init(order: 0, covered: !failed)
                    if let lexical = root.lexicalDiscoveryScope(file.discoveryPath, in: context) {
                        facts[lexical.relativeScope] = .init(order: 0, covered: !failed)
                    }
                }
                // Empty regions retain configured-source membership. Another
                // provider scanning this directory cannot pay their obligations.
                return .init(root: root, context: context, facts: facts)
            }
            #if DEBUG
            comparison?.finish(regions, completed: completedRootReconciliations, commits: commits)
            #endif
            status.navigationCoverage = status.checkpointContentGeneration.map { .init(contentGeneration: $0, scope: scope, regions: regions, performedFullScan: fullScan) }
            status.phase = .complete
            status.currentPath = nil
            status.agent = nil
        } catch is CancellationError {
            status.phase = .cancelled
        } catch {
            status.phase = .failed
            status.error = safeIndexDescription(error, operation: "Index pass", fallback: "Could not update the index. Try again.")
        }
        await database.endDiscovery(status.passID)
        status.indexChanged = await mutations.hasChanges()
        status.mutationRevision = await mutations.version()
        let counts = try? await database.unresolvedSourceFailureCounts()
        updateFailureCounts(&status, counts)
        if status.phase == .complete {
            failures.succeeded("Index pass")
            if let counts {
                if counts.fileFailures == 0 { failures.succeeded("Index source") }
                if counts.discoveryFailures == 0 { failures.succeeded("Discovery") }
            }
            if !codexWarnings.keys.contains(where: { [.lookup, .fileWrite, .rootWrite].contains($0.kind) }) {
                failures.succeeded("Session metadata")
            }
        }
        #if DEBUG
        if let comparison { scanComparisonForTesting = comparison }
        #endif
        await progress(status)
        return .init(progress: status, commits: commits, performedFullScan: performedFullScan,
            retryReconciliationPaths: Set(retryFailuresByRoot.values.flatMap(\.reconciliationPaths)),
            retryFailuresByRoot: retryFailuresByRoot,
            nestedReconciliationBlockers: nestedReconciliationBlockers,
            nestedBlockersWithAvailabilityFailures: nestedBlockersWithAvailabilityFailures,
            wholeRootBlockerViews: wholeRootBlockerViews,
            completedRootReconciliations: completedRootReconciliations,
            staleCleanupPaths: staleCleanupPaths)
    }

    private func safeIndexDescription(_ error: Error, operation: String, fallback: String) -> String {
        failures.record(error, operation: operation)
        return IndexFailureDiagnostic.safeDescription(error, fallback: fallback)
    }

    #if DEBUG
    var failureDiagnosticsForTesting: [(String, IndexFailureDiagnostic)] { failures.recordedForTesting }
    #endif

    private func updateFailureCounts(
        _ status: inout IndexProgress, _ counts: SourceFailureCounts?
    ) {
        guard let counts else { return }
        status.unresolvedFailedFiles = counts.fileFailures
        status.unresolvedDiscoveryFailures = counts.discoveryFailures
    }

    private static func minimalCanonicalScopes(
        _ paths: [TraceFileIO.CanonicalPath]
    ) -> [TraceFileIO.CanonicalPath] {
        var unique: [String: TraceFileIO.CanonicalPath] = [:]
        for path in paths {
            if let existing = unique[path.comparisonKey], existing.path <= path.path { continue }
            unique[path.comparisonKey] = path
        }
        let canonical = Array(unique.values)
        return canonical.filter { candidate in
            !canonical.contains { other in
                other.comparisonKey != candidate.comparisonKey && other.contains(candidate)
            }
        }.sorted { $0.comparisonKey < $1.comparisonKey }
    }

    private static func minimalRootScopes(_ scopes: [SourceRootScope]) -> [SourceRootScope] {
        var unique: [RootRelativeScope: SourceRootScope] = [:]
        for scope in scopes {
            if let existing = unique[scope.relativeScope],
               existing.scanPath.path <= scope.scanPath.path { continue }
            unique[scope.relativeScope] = scope
        }
        let values = Array(unique.values)
        return values.filter { candidate in
            !values.contains { other in
                other.relativeScope != candidate.relativeScope
                    && other.relativeScope.contains(candidate.relativeScope)
            }
        }.sorted { $0.relativeScope.comparisonKey < $1.relativeScope.comparisonKey }
    }

    public func hydrate(_ summary: MessageSummary) async throws -> HydratedMessage {
        guard let source = source(for: agent(for: summary.sourceFormat)) else {
            throw SessionSourceError.unsupportedLocator
        }
        return try source.hydrate(
            fileURL: URL(fileURLWithPath: summary.sourcePath),
            format: summary.sourceFormat,
            locator: summary.locator
        )
    }

    public func hydrate(messageID: Int64) async throws -> HydratedMessage {
        try await hydrate(messageID: messageID, expectedGeneration: nil)
    }

    public func hydrate(messageID: Int64, expectedGeneration: IndexContentGeneration?) async throws -> HydratedMessage {
        guard let summary = try await database.message(id: messageID, expectedGeneration: expectedGeneration) else {
            throw SessionSourceError.missingRecord(String(messageID))
        }
        return try await hydrate(summary)
    }

    public func failures(for session: SessionSummary) async throws -> [SessionFailure] {
        var failures = try await database.failures(sessionID: session.id)
        let summaries = try await database.messages(sessionID: session.id)
        for summary in summaries where summary.hasError {
            try Task.checkCancellation()
            guard !failures.contains(where: { $0.locator == summary.locator }) else { continue }
            let message = try await hydrate(summary)
            failures.append(.init(timestampMilliseconds: summary.timestampMilliseconds,
                kind: message.toolName == nil && message.sections.toolOutput.isEmpty ? "failed message" : "failed tool",
                toolName: message.toolName,
                detail: message.sections.toolOutput.isEmpty ? message.sections.prose : message.sections.toolOutput,
                locator: summary.locator))
        }
        // Old event-only sessions stored just a boolean. Resolve them read-only, without reindexing.
        if session.hadError, try await database.needsLegacyFailureScan(sessionID: session.id),
           let (source, file, _) = classification(
               url: URL(fileURLWithPath: session.sourcePath), agent: session.agent
           ) {
            for try await record in source.records(in: file, from: 0) {
                try Task.checkCancellation()
                if case .event(let event) = record {
                    let failure = SessionFailure(timestampMilliseconds: event.timestampMilliseconds,
                        kind: event.kind.rawValue, toolName: nil,
                        detail: event.detail ?? "The source recorded an error without an explanation.", locator: event.locator)
                    let duplicate = failures.contains {
                        if let locator = failure.locator { return $0.locator == locator }
                        return $0.timestampMilliseconds == failure.timestampMilliseconds
                            && $0.kind == failure.kind && $0.detail == failure.detail
                    }
                    if !duplicate { failures.append(failure) }
                }
            }
        }
        return failures.sorted { $0.timestampMilliseconds > $1.timestampMilliseconds }
    }

    private func refreshMetadata(file: DiscoveredSourceFile) async throws -> Bool {
        guard let state = try await database.sourceState(
            agent: file.agent, path: file.url.path
        ) else { return false }
        let storedRevision = try await database.metadataRevision(sourceID: state.id)
        let stored = storedRevision.flatMap(MetadataRevision.init)
        let metadataVersion = file.format == .geminiJSON ? 3 : 2
        if stored?.version == metadataVersion,
           stored?.contentGeneration == state.contentGeneration,
           stored?.checkpoint == state.scannedBytes {
            return false
        }
        let canMerge = file.format != .geminiJSON
            && stored?.version == metadataVersion
            && stored?.contentGeneration == state.contentGeneration
            && (stored?.checkpoint ?? -1) >= 0
            && (stored?.checkpoint ?? .max) <= state.scannedBytes
        let startOffset = canMerge ? stored?.checkpoint ?? 0 : 0
        let mode: MetadataUpdateMode = canMerge ? .merge : .replace
        let initialSessionID: String?
        if !canMerge { initialSessionID = nil }
        else if file.format == .geminiJSONL {
            initialSessionID = state.metadataSessionID
        } else {
            initialSessionID = try await database.metadataSessionContext(sourceID: state.id, before: startOffset)
        }
        let before = try TraceFileIO.fingerprint(url: file.url)
        guard before.size == state.size, before.modificationNanoseconds == state.modificationNanoseconds else { return false }
        let scan = try await Self.scanMetadata(
            file: file,
            from: startOffset,
            through: state.scannedBytes,
            initialSessionID: initialSessionID
        )
        guard before == (try TraceFileIO.fingerprint(url: file.url)) else { return false }
        let revision = "\(metadataVersion):\(state.contentGeneration):\(scan.checkpoint)"
        return try await database.updateMetadata(sourceID: state.id, revision: revision, scan: scan, mode: mode)
    }

    private nonisolated static func scanMetadata(
        file: DiscoveredSourceFile,
        from offset: Int64,
        through boundary: Int64,
        initialSessionID: String?
    ) async throws -> SessionMetadataScan {
        let task = Task.detached(priority: .utility) {
            try SessionMetadataReader.scan(
                file: file,
                from: offset,
                through: boundary,
                initialSessionID: initialSessionID
            )
        }
        return try await withTaskCancellationHandler(
            operation: { try await task.value },
            onCancel: { task.cancel() }
        )
    }

    private nonisolated static func legacyGeminiSessionID(before offset: Int64, in url: URL) async throws -> String? {
        let task = Task.detached(priority: .utility) {
            try GeminiJSONLSessionIdentity.id(before: offset, in: url)
        }
        return try await withTaskCancellationHandler(
            operation: { try await task.value },
            onCancel: { task.cancel() }
        )
    }

    private nonisolated static func loadCodexNames(
        directory: URL, failures: IndexFailureEpisodes
    ) async throws -> CodexSessionNamesLoadResult {
        let task = Task.detached(priority: .utility) {
            try CodexSessionNames.load(directory: directory, failures: failures)
        }
        return try await withTaskCancellationHandler(
            operation: { try await task.value },
            onCancel: { task.cancel() }
        )
    }

    private nonisolated static func codexMetadataDirectory(
        for root: SourceRoot
    ) -> URL {
        root.url.deletingLastPathComponent()
    }

    private func process(
        file: DiscoveredSourceFile,
        using source: any SessionSource,
        rootID: Int64,
        scope: IndexScope,
        attempt: Int = 0,
        mutation: @escaping @Sendable () async -> Void = {},
        committed: @escaping @Sendable (Int64, Int64, String?) async -> Void = { _, _, _ in }
    ) async throws -> (changed: Bool, committedBytes: Int64, hadRecordedError: Bool, complete: Bool) {
        try Task.checkCancellation()
        let initialFingerprint = try TraceFileIO.fingerprint(url: file.url)
        var state = try await database.sourceState(agent: file.agent, path: file.url.path)
        var hadRecordedError = state?.hadRecordedError ?? false
        var promotedPlaceholder = false

        if let placeholder = state, placeholder.isPlaceholder {
            if let moved = try await database.movableSourceState(
                device: initialFingerprint.device, inode: initialFingerprint.inode,
                agent: file.agent, format: file.format, targetPath: file.url.path
            ) {
                try await database.replacePlaceholderWithMovedSource(
                    placeholderID: placeholder.id, movedID: moved.id,
                    rootID: rootID, path: file.url.path
                )
                hadRecordedError = hadRecordedError || moved.hadRecordedError
            } else {
                try await database.promotePlaceholder(
                    id: placeholder.id, rootID: rootID, file: file, fingerprint: initialFingerprint
                )
                promotedPlaceholder = true
            }
            await mutation()
            state = try await database.sourceState(agent: file.agent, path: file.url.path)
            hadRecordedError = hadRecordedError || (state?.hadRecordedError ?? false)
        } else if state == nil,
                  let moved = try await database.movableSourceState(
                    device: initialFingerprint.device, inode: initialFingerprint.inode,
                    agent: file.agent, format: file.format, targetPath: file.url.path
                  ) {
            try await database.moveSource(id: moved.id, rootID: rootID, path: file.url.path)
            hadRecordedError = moved.hadRecordedError
            await mutation()
            state = try await database.sourceState(agent: file.agent, path: file.url.path)
        }

        if let existing = state, existing.rootID != rootID {
            try await database.moveSource(id: existing.id, rootID: rootID, path: file.url.path)
            await mutation()
            state = try await database.sourceState(agent: file.agent, path: file.url.path)
        }

        if let existing = state, existing.format != file.format {
            try await database.deleteSource(id: existing.id)
            await mutation()
            state = nil
            hadRecordedError = false
        }

        if let state, !promotedPlaceholder,
           state.device == initialFingerprint.device,
           state.inode == initialFingerprint.inode,
           state.size == initialFingerprint.size,
           state.modificationNanoseconds == initialFingerprint.modificationNanoseconds,
           state.scannedBytes == state.size,
           state.headLength == initialFingerprint.headLength,
           state.headHash == initialFingerprint.headHash {
            return (false, 0, hadRecordedError, true)
        }

        // For small files the existing head digest covers the entire payload. This is a
        // trusted content hash, so an atomic save that only changed inode/mtime can update
        // its fingerprint without deleting and recreating otherwise identical messages.
        // Larger files deliberately stay on the cheap 4 KiB fingerprint path unless an
        // actual change requires parsing; hashing every large session would negate the cache.
        if let state, !promotedPlaceholder,
           state.size == initialFingerprint.size,
           state.scannedBytes == state.size,
           Int64(state.headLength) == state.size,
           Int64(initialFingerprint.headLength) == initialFingerprint.size,
           state.headHash == initialFingerprint.headHash {
            try await database.finishSource(
                id: state.id, fingerprint: initialFingerprint, scannedBytes: state.scannedBytes
            )
            return (false, 0, hadRecordedError, true)
        }

        if file.format == .geminiJSON {
            var fallbackTimestamp = initialFingerprint.modificationNanoseconds / 1_000_000
            if let state, !promotedPlaceholder {
                let comparison = try TraceFileIO.fingerprint(url: file.url, preferredHeadLength: state.headLength)
                if comparison.inode == state.inode, comparison.device == state.device,
                   comparison.size >= state.scannedBytes, comparison.headHash == state.headHash,
                   comparison.size > state.size,
                   try Self.snapshotAppendIsWhitespace(file.url, from: state.size, through: comparison.size) {
                    fallbackTimestamp = state.fallbackTimestampMilliseconds ?? fallbackTimestamp
                }
            }
            let sourceID = if let state {
                state.id
            } else {
                try await database.createSource(rootID: rootID, file: file, fingerprint: initialFingerprint)
            }
            try await processSnapshot(
                file: file,
                using: source,
                rootID: rootID,
                sourceID: sourceID,
                initialFingerprint: initialFingerprint,
                fallbackTimestamp: fallbackTimestamp,
                scope: scope,
                attempt: attempt,
                mutation: mutation
            )
            await committed(initialFingerprint.size, initialFingerprint.size, nil)
            return (true, initialFingerprint.size, hadRecordedError, true)
        }

        let sourceID: Int64
        let startOffset: Int64
        var resumesTimestampContext = false
        if let state {
            let comparison = try TraceFileIO.fingerprint(url: file.url, preferredHeadLength: state.headLength)
            let appendable = comparison.inode == state.inode
                && comparison.device == state.device
                && comparison.size >= state.scannedBytes
                && comparison.headHash == state.headHash
                && (comparison.size > state.size
                    || comparison.modificationNanoseconds == state.modificationNanoseconds)
            sourceID = state.id
            if promotedPlaceholder {
                startOffset = 0
            } else if appendable {
                startOffset = state.scannedBytes
                resumesTimestampContext = true
            } else {
                try await database.replaceSourceContents(id: state.id)
                await mutation()
                startOffset = 0
            }
        } else {
            sourceID = try await database.createSource(rootID: rootID, file: file, fingerprint: initialFingerprint)
            startOffset = 0
        }

        var contentSessionID: String?
        if file.format == .geminiJSONL {
            let fallback = file.url.deletingPathExtension().lastPathComponent
            if startOffset == 0 { contentSessionID = fallback }
            else if let inherited = state?.contentSessionID { contentSessionID = inherited }
            else {
                contentSessionID = try await Self.legacyGeminiSessionID(before: startOffset, in: file.url)
                    ?? fallback
            }
        }
        var batch: [ParsedRecord] = []
        var readContext = SourceReadContext(
            sessionID: contentSessionID,
            fallbackTimestampMilliseconds: resumesTimestampContext
                ? (state?.fallbackTimestampMilliseconds ?? initialFingerprint.modificationNanoseconds / 1_000_000)
                : initialFingerprint.modificationNanoseconds / 1_000_000,
            lastValidTimestampMilliseconds: resumesTimestampContext ? state?.lastValidTimestampMilliseconds : nil
        )
        var checkpoint = startOffset
        var persistedCheckpoint = startOffset
        var completedLines = 0
        var lastProgress: AnyClock<Duration>.Instant?
        var projectName: String?
        let testBatchDelay = TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_INDEX_BATCH_DELAY_MS", cappedAt: 5_000
        )
        for try await record in source.records(
            in: file, from: startOffset, through: initialFingerprint.size,
            initialContext: readContext
        ) {
            try Task.checkCancellation()
            if case .sessionContext(let id) = record { contentSessionID = id }
            if case .timestampContext(let timestamp) = record { readContext.lastValidTimestampMilliseconds = timestamp }
            if case .message(let message) = record, projectName == nil {
                projectName = ProjectCanonicalizer.canonicalProject(for: message.cwd).name
            }
            if case .checkpoint(let offset) = record {
                checkpoint = offset
                completedLines += 1
            } else if case .sessionContext = record {
                // The inherited identity is committed with the next checkpoint.
            } else if case .timestampContext = record {
                // Timestamp-only records belong to the same durable byte boundary.
            } else {
                batch.append(record)
            }
            if case .checkpoint = record, batch.count >= 250 || completedLines >= 250 {
                let isFirstBatch = persistedCheckpoint == startOffset
                if isFirstBatch, let testBatchDelay {
                    try await Task.sleep(for: .milliseconds(testBatchDelay))
                }
                let batchChanged = !batch.isEmpty
                try await database.insert(
                    records: batch, sourceFileID: sourceID, scope: scope,
                    checkpoint: checkpoint, contentSessionID: contentSessionID, readContext: readContext
                )
                batch.removeAll(keepingCapacity: true)
                completedLines = 0
                persistedCheckpoint = checkpoint
                if batchChanged { await mutation() }
                if lastProgress == nil || lastProgress!.duration(to: clock.now) >= .milliseconds(250) {
                    lastProgress = clock.now
                    await committed(checkpoint, max(0, checkpoint - startOffset), projectName)
                }
                if isFirstBatch, TraceTestHooks.isUITesting,
                   TraceTestHooks.environment["TRACE_TEST_INDEX_BATCH_RELEASE_PATH"] != nil {
                    TraceTestHooks.touch(pathKey: "TRACE_TEST_INDEX_BATCH_COMMITTED_PATH")
                    try await TraceTestHooks.waitForRelease(
                        pathKey: "TRACE_TEST_INDEX_BATCH_RELEASE_PATH", timeoutMilliseconds: 90_000
                    )
                }
                if let testBatchDelay {
                    try await Task.sleep(for: .milliseconds(testBatchDelay))
                }
            }
        }
        if !batch.isEmpty || checkpoint > persistedCheckpoint
            || (!resumesTimestampContext && persistedCheckpoint == startOffset) {
            let batchChanged = !batch.isEmpty
            try await database.insert(
                records: batch, sourceFileID: sourceID, scope: scope,
                checkpoint: checkpoint, contentSessionID: contentSessionID, readContext: readContext
            )
            if batchChanged { await mutation() }
        }
        await committed(checkpoint, max(0, checkpoint - startOffset), projectName)
        try Task.checkCancellation()

        let finalFingerprint = try TraceFileIO.fingerprint(
            url: file.url,
            preferredHeadLength: initialFingerprint.headLength == 0 ? nil : initialFingerprint.headLength
        )
        let wasReplaced = finalFingerprint.device != initialFingerprint.device
            || finalFingerprint.inode != initialFingerprint.inode
            || (initialFingerprint.headLength > 0 && finalFingerprint.headHash != initialFingerprint.headHash)
            || (finalFingerprint.size == initialFingerprint.size
                && finalFingerprint.modificationNanoseconds != initialFingerprint.modificationNanoseconds)
        if finalFingerprint.size < checkpoint || wasReplaced {
            try await database.replaceSourceContents(id: sourceID)
            await mutation()
            guard attempt < 2 else {
                throw SessionSourceError.unreadableFile("\(file.url.path) changed repeatedly while indexing")
            }
            let retried = try await process(
                file: file, using: source, rootID: rootID, scope: scope,
                attempt: attempt + 1, mutation: mutation, committed: committed
            )
            return (
                retried.changed, retried.committedBytes,
                hadRecordedError || retried.hadRecordedError, retried.complete
            )
        }
        // Persist the fingerprint of the boundary actually consumed. Later appends remain detectable.
        try await database.finishSource(id: sourceID, fingerprint: initialFingerprint, scannedBytes: checkpoint)
        return (checkpoint > startOffset, max(0, checkpoint - startOffset), hadRecordedError, checkpoint == initialFingerprint.size)
    }

    private func processSnapshot(
        file: DiscoveredSourceFile,
        using source: any SessionSource,
        rootID: Int64,
        sourceID: Int64,
        initialFingerprint: SourceFingerprint,
        fallbackTimestamp: Int64,
        scope: IndexScope,
        attempt: Int,
        mutation: @escaping @Sendable () async -> Void
    ) async throws {
        var records: [ParsedRecord] = []
        var checkpoint: Int64 = 0
        // Snapshots replay their records from the beginning, so only the fallback
        // survives an append. Their explicit timestamp context is reconstructed.
        var readContext = SourceReadContext(fallbackTimestampMilliseconds: fallbackTimestamp)
        do {
            for try await record in source.records(in: file, from: 0, through: nil, initialContext: readContext) {
                try Task.checkCancellation()
                if case .checkpoint(let offset) = record { checkpoint = offset }
                if case .timestampContext(let timestamp) = record { readContext.lastValidTimestampMilliseconds = timestamp }
                records.append(record)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let current = try? TraceFileIO.fingerprint(
                url: file.url,
                preferredHeadLength: initialFingerprint.headLength == 0 ? nil : initialFingerprint.headLength
            )
            guard current != initialFingerprint else { throw error }
            guard attempt < 2 else {
                throw SessionSourceError.unreadableFile("\(file.url.path) changed repeatedly while indexing")
            }
            _ = try await process(
                file: file, using: source, rootID: rootID, scope: scope,
                attempt: attempt + 1, mutation: mutation
            )
            return
        }
        try Task.checkCancellation()
        guard checkpoint == initialFingerprint.size else {
            let current = try TraceFileIO.fingerprint(
                url: file.url,
                preferredHeadLength: initialFingerprint.headLength == 0 ? nil : initialFingerprint.headLength
            )
            if current != initialFingerprint {
                guard attempt < 2 else {
                    throw SessionSourceError.unreadableFile("\(file.url.path) changed repeatedly while indexing")
                }
                _ = try await process(
                    file: file, using: source, rootID: rootID, scope: scope,
                    attempt: attempt + 1, mutation: mutation
                )
                return
            }
            throw SessionSourceError.malformedRecord("snapshot ended before a complete file checkpoint")
        }

        let finalFingerprint = try TraceFileIO.fingerprint(
            url: file.url,
            preferredHeadLength: initialFingerprint.headLength == 0 ? nil : initialFingerprint.headLength
        )
        guard finalFingerprint == initialFingerprint else {
            guard attempt < 2 else {
                throw SessionSourceError.unreadableFile("\(file.url.path) changed repeatedly while indexing")
            }
            _ = try await process(
                file: file, using: source, rootID: rootID, scope: scope,
                attempt: attempt + 1, mutation: mutation
            )
            return
        }

        try Task.checkCancellation()
        try await database.replaceSnapshotContents(
            id: sourceID,
            records: records,
            scope: scope,
            fingerprint: finalFingerprint,
            scannedBytes: checkpoint, readContext: readContext
        )
        await mutation()
    }

    private static func snapshotAppendIsWhitespace(_ url: URL, from offset: Int64, through boundary: Int64) throws -> Bool {
        let handle = try TraceFileIO.openRegularSessionFile(url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var remaining = boundary - offset
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: Int(min(remaining, 65_536))) ?? Data()
            guard !data.isEmpty, data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) else { return false }
            remaining -= Int64(data.count)
        }
        return true
    }

    private func source(for agent: AgentKind) -> (any SessionSource)? {
        sources.first { $0.agent == agent }
    }

    private func agent(for format: SourceFormat) -> AgentKind {
        switch format {
        case .claudeJSONL: .claudeCode
        case .codexJSONL: .codex
        case .geminiJSON, .geminiJSONL: .gemini
        }
    }

    private func classification(
        url: URL, agent: AgentKind
    ) -> (any SessionSource, DiscoveredSourceFile, SourceRoot)? {
        var contexts: [String: SourceRootPathContext] = [:]
        for source in sources where source.agent == agent {
            for root in source.roots where contexts[root.id] == nil {
                contexts[root.id] = root.mappingContext
            }
        }
        return classifications(
            url: url, mappingContexts: contexts, agent: agent
        ).first
    }

    private func classifications(
        url: URL, mappingContexts: [String: SourceRootPathContext],
        agent requestedAgent: AgentKind? = nil, includeAllRoots: Bool = false
    ) -> [(any SessionSource, DiscoveredSourceFile, SourceRoot)] {
        let candidate = TraceFileIO.canonicalPath(url.path)
        var accepted: [(any SessionSource, DiscoveredSourceFile, SourceRoot)] = []
        for source in sources where requestedAgent == nil || source.agent == requestedAgent {
            for root in source.roots {
                guard let context = mappingContexts[root.id],
                      root.scope(forScanPath: candidate, in: context) != nil else { continue }
                let format = sourceFormat(for: url, agent: source.agent)
                if let format {
                    let match = (
                        source,
                        DiscoveredSourceFile(
                            agent: source.agent, root: root.url, url: url, format: format
                        ),
                        root
                    )
                    accepted.append(match)
                }
            }
        }
        return includeAllRoots ? accepted : preferredClassifications(accepted)
    }

    private func preferredClassifications(_ accepted: [(any SessionSource, DiscoveredSourceFile, SourceRoot)])
        -> [(any SessionSource, DiscoveredSourceFile, SourceRoot)] {
        var matches: [AgentKind: (any SessionSource, DiscoveredSourceFile, SourceRoot)] = [:]
        for match in accepted {
            if let existing = matches[match.1.agent], !Self.prefers(match.2, over: existing.2) { continue }
            matches[match.1.agent] = match
        }
        return matches.values.sorted { $0.1.agent.rawValue < $1.1.agent.rawValue }
    }

    private static func prefers(_ candidate: SourceRoot, over existing: SourceRoot) -> Bool {
        candidate.rootSelectionDepth > existing.rootSelectionDepth
            || (candidate.rootSelectionDepth == existing.rootSelectionDepth
                && candidate.url.path < existing.url.path)
    }
}

struct ListedRetryDirectoryCache {
    private let limit = 256
    private var parents: Set<String> = []
    private var ancestors: [Bool: Set<String>] = [:]

    mutating func shouldWalkParent(_ path: String) -> Bool {
        if parents.count == limit {
            guard !parents.contains(path) else { return false }
            parents.removeAll(keepingCapacity: true)
        }
        return parents.insert(path).inserted
    }

    mutating func shouldVisitAncestor(_ key: String, caseSensitive: Bool) -> Bool {
        if ancestors[caseSensitive, default: []].count < limit {
            return ancestors[caseSensitive, default: []].insert(key).inserted
        }
        // Keep the shared ancestors from the first walks. Evicting partway up a new
        // path can discard the keys that would stop all subsequent walks.
        return ancestors[caseSensitive]?.contains(key) != true
    }
}

private struct MetadataRevision {
    let version: Int
    let contentGeneration: Int64
    let checkpoint: Int64

    init?(_ stored: String) {
        let components = stored.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 3,
              let version = Int(components[0]),
              let contentGeneration = Int64(components[1]),
              let checkpoint = Int64(components[2]) else { return nil }
        self.version = version
        self.contentGeneration = contentGeneration
        self.checkpoint = checkpoint
    }
}
