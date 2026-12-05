import AppKit
import Clocks
import Combine
import CryptoKit
import Darwin
import Foundation
import GRDB
import os
import TraceCore

struct SidebarRevealRequest: Equatable, Sendable {
    let token = UUID()
    let projectCanonicalKey: String
    let sessionID: Int64
}

enum SourceReloadRecoveryState: Equatable, Sendable {
    case normal
    case failed(String)
    case retrying(String)

    var error: String? {
        switch self {
        case .normal: nil
        case .failed(let error), .retrying(let error): error
        }
    }

    var isRetrying: Bool {
        if case .retrying = self { return true }
        return false
    }
}

enum WatcherGroupingPolicy {
    case byVolume
    case byRoot

    func groupIdentifier(for root: URL, volumeIdentifier: String) -> String {
        switch self {
        case .byVolume:
            return volumeIdentifier
        case .byRoot:
            let key = TraceFileIO.canonicalPath(root.path).comparisonKey
            let digest = SHA256.hash(data: Data(key.utf8)).map {
                String(format: "%02x", $0)
            }.joined()
            return volumeIdentifier + ":root:" + digest
        }
    }
}

/// Serial, owner-scoped handoff from watcher queues to the main actor.
final class SourceIngressMailbox: Sendable {
    enum Transfer: Sendable, Equatable {
        case rejected, ordinaryTransferred, recoveryTransferred, retired
    }
    struct Prepared: Sendable {
        var changes: SourceChanges
        var recoveryEligible: Bool
        private var canonicalPaths: Set<TraceFileIO.CanonicalPath>
        private var canonicalReconciliation: Set<TraceFileIO.CanonicalPath>
        private var canonicalRoots: [String: Set<TraceFileIO.CanonicalPath>]
        private var navigationPaths: Set<TraceFileIO.CanonicalPath>
        private var navigationReconciliation: Set<TraceFileIO.CanonicalPath>
        init(changes: SourceChanges, recoveryEligible: Bool,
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
        mutating func merge(_ other: Self) {
            changes.merge(other.changes)
            recoveryEligible = recoveryEligible || other.recoveryEligible
            navigationPaths.formUnion(other.navigationPaths)
            navigationReconciliation.formUnion(other.navigationReconciliation)
            canonicalPaths.formUnion(other.canonicalPaths)
            canonicalReconciliation.formUnion(other.canonicalReconciliation)
            for (stream, roots) in other.canonicalRoots { canonicalRoots[stream, default: []].formUnion(roots) }
        }
        var navigationInputs: IndexNavigationInputs {
            .init(canonicalPaths: navigationPaths, canonicalReconciliationPaths: navigationReconciliation)
        }
        var checkpointInputs: IndexCheckpointInputs? {
            guard !changes.watermarks.isEmpty, changes.checkpointReservations.isEmpty else { return nil }
            return .init(watermarks: changes.watermarks, canonicalStreamRoots: canonicalRoots,
                hasIndexWork: changes.hasIndexWork, wrappedStreams: changes.wrappedStreams,
                canonicalPaths: canonicalPaths, canonicalReconciliationPaths: canonicalReconciliation,
                streamEpochs: changes.streamEpochs)
        }
    }
    final class Boundary: Sendable {
        let value: Prepared
        private let inputs: IndexCheckpointInputs?
        private let navigationInputs: IndexNavigationInputs
        private struct Enrollment { var reservations: [IndexCheckpointReservation]?; var navigation: [IndexNavigationWork]?; var retired = false }
        private let enrollment = OSAllocatedUnfairLock(initialState: Enrollment())
        init(_ value: Prepared) { self.value = value; inputs = value.checkpointInputs; navigationInputs = value.navigationInputs }
        @MainActor func reservations(in ledger: IndexCheckpointLedger, acceptsCheckpoints: Bool = true) -> [IndexCheckpointReservation] {
            enrollment.withLock { state in
                if state.reservations == nil {
                    state.reservations = !acceptsCheckpoints ? [] : !value.changes.checkpointReservations.isEmpty
                        ? value.changes.checkpointReservations : inputs.map { [ledger.reserve($0)] } ?? []
                }
                return state.reservations!
            }
        }
        @MainActor func navigation(in ledger: IndexNavigationWorkLedger) -> [IndexNavigationWork] {
            enrollment.withLock { state in
                if state.navigation == nil { state.navigation = value.changes.navigationWork.isEmpty ? ledger.reserve(navigationInputs) : value.changes.navigationWork }
                return state.navigation!
            }
        }
        func takeUndeliveredWork() -> (checkpoints: [IndexCheckpointReservation], navigation: [IndexNavigationWork])? {
            enrollment.withLock { state in
                guard !state.retired, let reserved = state.reservations else { return nil }
                state.retired = true
                return (reserved, state.navigation ?? [])
            }
        }
        /// Only the undelivered suffix is taken. Delivered coverage may remain
        /// unpaid in the ledger without becoming delivery debt again.
        func takeUndeliveredReservations() -> [IndexCheckpointReservation]? {
            takeUndeliveredWork()?.checkpoints
        }
    }
    struct Delivery: Sendable {
        let boundary: Boundary
        var changes: SourceChanges
        let startsBoundary: Bool
        let endsBoundary: Bool
        let diagnostics: [String]?
        @MainActor func enrolled(in ledger: IndexCheckpointLedger) -> SourceChanges {
            var changes = changes
            changes.checkpointReservations = boundary.reservations(in: ledger)
            return changes
        }
    }
    static func checkpointable(_ changes: SourceChanges, excluding unavailable: Set<String>) -> SourceChanges {
        var changes = changes
        changes.watermarks = changes.watermarks.filter { !unavailable.contains($0.key) }
        changes.streamRoots = changes.streamRoots.filter { !unavailable.contains($0.key) }
        changes.wrappedStreams.subtract(unavailable)
        return changes
    }
    /// Content preparation and reservation qualification share canonical values.
    static func normalizeTranscript(_ changes: SourceChanges,
                                    rootsByAgent: [AgentKind: [TraceFileIO.CanonicalPath]],
                                    unavailableStreams: Set<String>) -> Prepared {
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
    static func normalizeMetadata(_ changes: SourceChanges, navigationRoots: [TraceFileIO.CanonicalPath] = []) -> Prepared {
        // CodexMetadataWatcher has already mapped lexical/structural topology to
        // configured indexing paths before this app-only handoff.
        var relevant = changes
        discardConsumedTopology(&relevant)
        return .init(changes: relevant, recoveryEligible: relevant.hasIndexWork, navigationRoots: navigationRoots)
    }
    private static func discardConsumedTopology(_ changes: inout SourceChanges) {
        changes.lexicalPaths = []; changes.structuralPaths = []
    }
    private struct Chunk: Sendable { let changes: SourceChanges; let diagnostics: [String]? }
    private final class Ingress: Sendable {
        private struct State {
            var pages: [UInt64: [Chunk]] = [:]
            var head: UInt64 = 0, tail: UInt64 = 0
            var running = false, closed = false
            #if DEBUG
            var aggregating = 0
            #endif
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var isClosed: Bool { state.withLock { $0.closed } }
        func append(_ changes: SourceChanges, diagnostics: [String]?) -> Bool {
            state.withLock { value in
                guard !value.closed else { return false }
                if value.pages[value.tail]?.count == 128 { value.tail &+= 1 }
                value.pages[value.tail, default: []].append(.init(changes: changes, diagnostics: diagnostics))
                guard !value.running else { return false }
                value.running = true; return true
            }
        }
        func take() -> [Chunk]? {
            state.withLock { value in
                guard !value.closed, let page = value.pages.removeValue(forKey: value.head) else {
                    value.running = false; return nil
                }
                if value.head == value.tail { value.tail &+= 1 }
                value.head &+= 1
                #if DEBUG
                value.aggregating = page.count
                #endif
                return page
            }
        }
        #if DEBUG
        func didAggregate() { state.withLock { $0.aggregating = 0 } }
        var queuedForTesting: Int { state.withLock { $0.aggregating + $0.pages.values.reduce(0) { $0 + $1.count } } }
        #endif
        func close() {
            let retired = state.withLock { value in
                value.closed = true
                let pages = value.pages; value.pages = [:]; return pages
            }
            withExtendedLifetime(retired) {}
        }
    }
    private actor Coalescer {
        private struct Group {
            var value: Prepared
            var callbacks = 1
            var diagnostics: [String]?
            var inputCount: Int { Self.count(value.changes) }
            func canMerge(_ other: Prepared) -> Bool {
                callbacks < 128 && inputCount + Self.count(other.changes) <= 128
                    && value.changes.checkpointReservations.isEmpty == other.changes.checkpointReservations.isEmpty
                    && (!value.changes.checkpointReservations.isEmpty || value.changes.watermarks.isEmpty == other.changes.watermarks.isEmpty)
            }
            static func count(_ changes: SourceChanges) -> Int {
                changes.paths.count + changes.reconciliationPaths.count + changes.lexicalPaths.count + changes.structuralPaths.count
            }
        }
        /// Partition all path roles; controls and the complete obligation remain
        /// boundary-owned and never acquire invented intermediate watermarks.
        private struct Fragments {
            let original: SourceChanges
            let values: [String]
            let ends: [Int]
            let count: Int
            init(_ changes: SourceChanges) {
                original = changes
                if Group.count(changes) <= 128 { values = []; ends = []; count = 1; return }
                let sets = [changes.paths, changes.reconciliationPaths, changes.lexicalPaths, changes.structuralPaths]
                var values: [String] = [], ends: [Int] = []
                for set in sets { values.append(contentsOf: set); ends.append(values.count) }
                self.values = values; self.ends = ends; count = (values.count + 127) / 128
            }
            func value(from index: Int, suffix: Bool = false) -> SourceChanges {
                guard !values.isEmpty else { return original }
                let lower = index * 128, upper = suffix ? values.count : min(lower + 128, values.count)
                var changes = original
                func part(_ role: Int) -> Set<String> {
                    let start = role == 0 ? 0 : ends[role - 1]
                    let from = min(ends[role], max(start, lower)), through = max(from, min(ends[role], upper))
                    return Set(values[from..<through])
                }
                changes.paths = part(0); changes.reconciliationPaths = part(1)
                changes.lexicalPaths = part(2); changes.structuralPaths = part(3)
                return changes
            }
        }
        private var groups: [UInt64: Group] = [:]
        private var head: UInt64 = 0, tail: UInt64 = 0
        private var deliveryTask: Task<Void, Never>?
        private let ingress: Ingress
        private let prepare: @Sendable (SourceChanges) -> Prepared
        private let receive: @MainActor @Sendable (Delivery) async -> Transfer
        private let retire: @MainActor @Sendable (SourceChanges) async -> Void
        init(ingress: Ingress, prepare: @escaping @Sendable (SourceChanges) -> Prepared,
             receive: @escaping @MainActor @Sendable (Delivery) async -> Transfer,
             retire: @escaping @MainActor @Sendable (SourceChanges) async -> Void) {
            self.ingress = ingress; self.prepare = prepare; self.receive = receive; self.retire = retire
        }
        func include(_ chunks: [Chunk]) {
            guard !ingress.isClosed else { return }
            for chunk in chunks {
                let value = prepare(chunk.changes)
                let canMerge = groups[tail]?.canMerge(value) ?? false
                if canMerge {
                    var group = groups.removeValue(forKey: tail)!
                    group.value.merge(value); group.callbacks += 1
                    if let diagnostic = chunk.diagnostics { group.diagnostics = diagnostic }
                    groups[tail] = group
                } else {
                    if groups[tail] != nil { tail &+= 1 }
                    groups[tail] = .init(value: value, diagnostics: chunk.diagnostics)
                }
            }
            if deliveryTask == nil { deliveryTask = Task { await deliver() } }
        }
        private func deliver() async {
            defer { deliveryTask = nil }
            while !ingress.isClosed, let group = groups.removeValue(forKey: head) {
                if head == tail { tail &+= 1 }
                head &+= 1
                let boundary = Boundary(group.value), fragments = Fragments(group.value.changes)
                var next = 0
                fragmentLoop: while next < fragments.count, !ingress.isClosed {
                    let outcome = await receive(.init(boundary: boundary, changes: fragments.value(from: next),
                        startsBoundary: next == 0, endsBoundary: next == fragments.count - 1,
                        diagnostics: next == 0 ? group.diagnostics : nil))
                    switch outcome {
                    case .rejected: break fragmentLoop
                    case .ordinaryTransferred: next += 1
                    case .recoveryTransferred, .retired: next = fragments.count
                    }
                    // Complete transfer is recorded before any suspension.
                    if next < fragments.count { await Task.yield() }
                }
                if next < fragments.count, let work = boundary.takeUndeliveredWork() {
                    var remainder = fragments.value(from: next, suffix: true)
                    remainder.checkpointReservations = work.checkpoints
                    remainder.navigationWork = work.navigation
                    await retire(remainder)
                }
            }
            if ingress.isClosed { groups.removeAll() }
        }
        func close() async {
            // The receiver owns its in-flight transfer until it returns. Closure
            // cannot guess that outcome or re-send accepted work.
            await deliveryTask?.value
            groups.removeAll()
        }
        #if DEBUG
        func snapshotForTesting() -> (queued: Int, pending: Bool, paths: Int, delivering: Bool) {
            (ingress.queuedForTesting, !groups.isEmpty, groups.values.reduce(0) { $0 + $1.value.changes.paths.count }, deliveryTask != nil)
        }
        #endif
    }
    private let ingress: Ingress
    private let coalescer: Coalescer
    init(prepare: @escaping @Sendable (SourceChanges) -> Prepared,
         receivePrepared: @escaping @MainActor @Sendable (Delivery) async -> Transfer,
         retire: @escaping @MainActor @Sendable (SourceChanges) async -> Void) {
        let ingress = Ingress()
        self.ingress = ingress
        coalescer = Coalescer(ingress: ingress, prepare: prepare, receive: { delivery in
            guard !ingress.isClosed else { return .rejected }
            return await receivePrepared(delivery)
        }, retire: retire)
    }
    func enqueue(_ changes: SourceChanges, diagnostics: [String]? = nil) {
        guard ingress.append(changes, diagnostics: diagnostics) else { return }
        let ingress = ingress, coalescer = coalescer
        Task.detached {
            while let chunks = ingress.take() {
                await coalescer.include(chunks)
                #if DEBUG
                ingress.didAggregate()
                #endif
                await Task.yield()
            }
        }
    }
    func close() {
        ingress.close()
        let coalescer = coalescer
        Task { await coalescer.close() }
    }
    deinit { close() }
    #if DEBUG
    func snapshotForTesting() async -> (queued: Int, pending: Bool, paths: Int, delivering: Bool) {
        await coalescer.snapshotForTesting()
    }
    func observationForTesting() -> @Sendable () async -> (queued: Int, pending: Bool, paths: Int, delivering: Bool) {
        let coalescer = coalescer
        return { await coalescer.snapshotForTesting() }
    }
    #endif
}

@MainActor
enum ModelPublicationBatch {
    private static var depth = 0
    private static var flushing = false
    private static var order: [ObjectIdentifier] = []
    private static var deliveries: [ObjectIdentifier: () -> Void] = [:]
    private static var notified: Set<ObjectIdentifier> = []

    static func perform<Result>(_ changes: () throws -> Result) rethrows -> Result {
        depth += 1
        defer { depth -= 1; flush() }
        return try changes()
    }

    static func enqueue(_ owner: AnyObject, delivery: @escaping () -> Void) {
        let key = ObjectIdentifier(owner)
        if deliveries[key] == nil { order.append(key) }
        deliveries[key] = delivery
        flush()
    }

    static func notify<Object: ObservableObject>(_ object: Object)
        where Object.ObjectWillChangePublisher == ObservableObjectPublisher {
        if notified.insert(ObjectIdentifier(object)).inserted { object.objectWillChange.send() }
    }

    private static func flush() {
        guard depth == 0, !flushing else { return }
        flushing = true
        defer { flushing = false; notified.removeAll(keepingCapacity: true) }
        while !order.isEmpty {
            let key = order.removeFirst()
            deliveries.removeValue(forKey: key)?()
        }
    }
}

@MainActor
final class CommittedModelState<Value: Sendable> {
    private let storage: OSAllocatedUnfairLock<Value>
    private let changes = CurrentValueSubject<UInt64, Never>(0)
    var value: Value { storage.withLock { $0 } }
    func read<Member: Sendable>(_ keyPath: KeyPath<Value, Member> & Sendable) -> Member {
        storage.withLock { $0[keyPath: keyPath] }
    }
    private var revision: UInt64 = 0
    private var delivering = false
    private var pending = false
    var publisher: AnyPublisher<Value, Never> {
        let storage = storage
        return changes.map { @Sendable [storage] _ in
            storage.withLock { $0 }
        }.eraseToAnyPublisher()
    }

    init(_ value: Value) {
        storage = .init(initialState: value)
    }

    func stage(_ value: Value) {
        storage.withLock { $0 = value }
        revision &+= 1
        pending = true
    }

    func commit(_ value: Value, notify: @escaping () -> Void) {
        stage(value)
        publish(notify: notify)
    }

    func publish(notify: @escaping () -> Void) {
        ModelPublicationBatch.enqueue(self) { self.deliver(notify: notify) }
    }

    private func deliver(notify: () -> Void) {
        guard !delivering else { return }
        delivering = true
        defer { delivering = false }
        while pending {
            pending = false
            let deliveredRevision = revision
            notify()
            guard revision == deliveredRevision else { continue }
            changes.send(deliveredRevision)
        }
    }
}

@MainActor
final class TraceModel: ObservableObject {
    enum GlobalSearchSurface: Hashable { case popover, launcher }
    private enum ProjectReconciliationMode: Equatable {
        case ongoing
        case completed
        case terminalRetaining

        var globalMissingProjectPolicy: SessionSearchModel.MissingProjectPolicy {
            switch self {
            case .ongoing: .keepResolving
            case .completed: .clear
            case .terminalRetaining: .retain
            }
        }

        var mainMissingProjectPolicy: SessionSearchModel.MissingProjectPolicy {
            switch self {
            case .ongoing: .keepResolving
            case .completed, .terminalRetaining: .retain
            }
        }
    }

    private struct IndexProgressDisposition {
        let passTerminal: Bool
        let workflowTerminal: Bool
        let supersededTerminal: Bool
        let projectReconciliation: ProjectReconciliationMode
    }

    private struct IndexWorkflowState {
        private struct Replacement {
            var displacedPassIDs: Set<UUID>
        }

        private(set) var activePassID: UUID?
        private(set) var terminalPhase: IndexProgress.Phase?
        private(set) var generation = UUID()
        private var replacement: Replacement?

        var isActive: Bool { activePassID != nil || replacement != nil }

        mutating func beginReplacement() {
            generation = UUID()
            terminalPhase = nil
            if replacement == nil {
                replacement = .init(displacedPassIDs: [])
            }
            if let activePassID { replacement?.displacedPassIDs.insert(activePassID) }
        }

        mutating func retireActivePass() { activePassID = nil }

        mutating func receive(_ update: IndexProgress) -> IndexProgressDisposition {
            let previousPassID = activePassID
            let passTerminal = [.complete, .failed, .cancelled].contains(update.phase)
            let supersededTerminal: Bool
            if passTerminal, let replacement {
                supersededTerminal = replacement.displacedPassIDs.contains(update.passID)
            } else {
                supersededTerminal = false
            }

            if passTerminal {
                if activePassID == update.passID || !supersededTerminal {
                    activePassID = nil
                }
                if supersededTerminal {
                    replacement?.displacedPassIDs.remove(update.passID)
                } else {
                    replacement = nil
                }
            } else {
                activePassID = update.passID
                if replacement?.displacedPassIDs.contains(update.passID) != true {
                    replacement = nil
                }
            }

            let workflowTerminal = passTerminal && !supersededTerminal
            if workflowTerminal || (!passTerminal && previousPassID != update.passID) { generation = UUID() }
            if workflowTerminal { terminalPhase = update.phase }
            else if !passTerminal { terminalPhase = nil }
            let projectReconciliation: ProjectReconciliationMode
            if !workflowTerminal {
                projectReconciliation = .ongoing
            } else if update.phase == .complete {
                projectReconciliation = .completed
            } else {
                projectReconciliation = .terminalRetaining
            }
            return .init(
                passTerminal: passTerminal,
                workflowTerminal: workflowTerminal,
                supersededTerminal: supersededTerminal,
                projectReconciliation: projectReconciliation
            )
        }
    }
    let settings: AppSettings
    let globalSearch: SessionSearchModel
    let mainSearch: SessionSearchModel
    private let clock: AnyClock<Duration>
    let diagnostics: DiagnosticsStore

    private let progressState = CommittedModelState(IndexProgress(phase: .waiting))
    private(set) var progress: IndexProgress {
        get { progressState.value }
        set {
            if newValue.rollupError == nil { rollupFailure = nil }
            else if let database,
                    rollupFailure?.database !== database || rollupFailure?.passID != newValue.passID {
                rollupFailure = .init(database: database, passID: newValue.passID)
            }
            progressState.commit(newValue) { ModelPublicationBatch.notify(self) }
        }
    }
    var progressChanges: AnyPublisher<IndexProgress, Never> { progressState.publisher }
    struct SidebarState: Sendable {
        var startupError: String?
        var scrollRequest: UUID = UUID()
        var monitoringWarnings: [String] = []
        var initialAttachmentFailure: String? = nil
        var rebuildAttachmentReady: Bool = false
        var sourceReloadRecovery: SourceReloadRecoveryState = .normal
        var projects: [ProjectSummary] = []
        var recentSessions: [SessionSummary] = []
        var sourceHealth: [SourceHealth] = []
        var statistics: IndexStatistics? = nil
        var selectedProjectID: Int64? = nil
        var selectedProjectCanonicalKey: String? = nil
        var selectedProjectDisplayName: String? = nil
        var sidebarRevealRequest: SidebarRevealRequest? = nil
        var hasSearchReturnContext: Bool = false
        var sidebarSummaryError: String? = nil
        var isRetryingSidebarSummary: Bool = false
        var preparingRebuild = false
        var rebuildPendingRecovery = false
    }
    private let sidebarState = CommittedModelState(SidebarState())
    var sidebarChanges: AnyPublisher<SidebarState, Never> { sidebarState.publisher }
    private func updateSidebar(_ update: (inout SidebarState) -> Void) {
        var next = sidebarState.value
        update(&next)
        sidebarState.commit(next) { ModelPublicationBatch.notify(self) }
    }
    private(set) var sourceReloadRecovery: SourceReloadRecoveryState {
        get { sidebarState.read(\.sourceReloadRecovery) }
        set { updateSidebar { $0.sourceReloadRecovery = newValue } }
    }
    private(set) var projects: [ProjectSummary] {
        get { sidebarState.read(\.projects) }
        set { updateSidebar { $0.projects = newValue } }
    }
    struct SessionPageState: Sendable {
        var sessions: [SessionSummary] = []
        var totalCount = 0
        var isLoading = false
        var error: String?
        fileprivate var projectKey: String?
        fileprivate var pageCount = 1
        fileprivate var requestedDepth = 1
        fileprivate var cursor: SessionCursor?
        fileprivate var contentGeneration: IndexContentGeneration?
        fileprivate var retry: SessionListRetry?
        var hasMore: Bool { cursor != nil }
    }
    private let pageState = CommittedModelState(SessionPageState())
    var sessionPageChanges: AnyPublisher<SessionPageState, Never> { pageState.publisher }
    var sessions: [SessionSummary] { pageState.read(\.sessions) }
    var totalSessionCount: Int { pageState.read(\.totalCount) }
    var hasMoreSessions: Bool { pageState.read(\.hasMore) }
    private(set) var isLoadingSessions: Bool {
        get { pageState.read(\.isLoading) }
        set { updateSessionPage { $0.isLoading = newValue } }
    }
    var sessionListError: String? { pageState.read(\.error) }

    private func updateSessionPage(_ update: (inout SessionPageState) -> Void) {
        var next = pageState.value
        update(&next)
        #if DEBUG
        if next.isLoading != pageState.read(\.isLoading) {
            TraceTestHooks.appendLine(next.isLoading ? "loading" : "idle", pathKey: "TRACE_TEST_SESSION_LOADING_AUDIT_PATH")
        }
        #endif
        pageState.commit(next) { ModelPublicationBatch.notify(self) }
    }
    private(set) var sidebarSummaryError: String? {
        get { sidebarState.read(\.sidebarSummaryError) }
        set { updateSidebar { $0.sidebarSummaryError = newValue } }
    }
    private(set) var isRetryingSidebarSummary: Bool {
        get { sidebarState.read(\.isRetryingSidebarSummary) }
        set { updateSidebar { $0.isRetryingSidebarSummary = newValue } }
    }
    private(set) var hasSearchReturnContext: Bool {
        get { sidebarState.read(\.hasSearchReturnContext) }
        set { updateSidebar { $0.hasSearchReturnContext = newValue } }
    }
    var mainSearchReturnAnchor: SearchResultAnchor?
    private var mainSearchReturnReference: SessionNavigationReference?
    private struct MainSearchReturnContext {
        let projectID: Int64?
        let canonicalKey: String?
        let displayName: String?
    }
    private var mainSearchReturnContext: MainSearchReturnContext?
    private var sessionListProjectKey: String? { pageState.read(\.projectKey) }
    private var loadedSessionPageCount: Int { pageState.read(\.pageCount) }
    private var nextSessionCursor: SessionCursor? { pageState.read(\.cursor) }
    private typealias LoadedSessionPages = SessionListSnapshot
    private var sessionListTask: Task<Void, Never>?
    fileprivate enum SessionListRetry: Sendable {
        case reload(pageCount: Int)
        case nextPage(pageCount: Int)
    }
    private struct SidebarSummaryFailure {
        let database: IndexDatabase
        let workflow: UUID
        let configuration: UInt64
        let reconciliation: ProjectReconciliationMode
        let startedAt: AnyClock<Duration>.Instant
    }
    private var sidebarSummaryFailure: SidebarSummaryFailure?
    private var sidebarSummaryRetryTask: Task<Void, Never>?
    private var sidebarSummaryRetryOwner: SummaryRefreshOwner?
    private var pendingSidebarSummaryRetry = false
    private var sessionListRetry: SessionListRetry? { pageState.read(\.retry) }
    private var backgroundSidebarRequest: UUID?
    private enum PendingSidebarAction { case loadMore, retry(SessionListRetry) }
    private var pendingSidebarAction: (project: String?, action: PendingSidebarAction)?
    private(set) var recentSessions: [SessionSummary] {
        get { sidebarState.read(\.recentSessions) }
        set { updateSidebar { $0.recentSessions = newValue } }
    }
    struct TranscriptState: Sendable {
        var sessionID: Int64?
        var session: SessionSummary?
        var messages: [MessageSummary] = []
        var hydrated: [Int64: HydratedMessage] = [:]
        var failures: [Int64: String] = [:]
        var expanded: Set<Int64> = []
        fileprivate var readError: String?
        fileprivate var targetLookupFailed = false
        fileprivate var absence: TranscriptAbsence?
        var messageRevision = 0
        var contentRevision = 0
    }
    private let transcriptState = CommittedModelState(TranscriptState())
    var transcriptChanges: AnyPublisher<TranscriptState, Never> { transcriptState.publisher }
    var transcriptSnapshot: TranscriptState { transcriptState.value }
    var messages: [MessageSummary] { transcriptState.read(\.messages) }
    private(set) var hydratedMessages: [Int64: HydratedMessage] {
        get { transcriptState.read(\.hydrated) }
        set { updateTranscript { $0.hydrated = newValue; $0.contentRevision &+= 1 } }
    }
    private(set) var hydrationFailures: [Int64: String] {
        get { transcriptState.read(\.failures) }
        set { updateTranscript { $0.failures = newValue; $0.contentRevision &+= 1 } }
    }
    private func updateTranscript(replacingRows: Bool = false, _ update: (inout TranscriptState) -> Void) {
        var next = transcriptState.value
        update(&next)
        if transcriptState.read(\.sessionID) != next.sessionID { missingSelectionAttempt = nil }
        if knownSelectionProject?.sessionID != next.sessionID { knownSelectionProject = nil }
        if replacingRows {
            messageIdentities = Dictionary(uniqueKeysWithValues: next.messages.map { ($0.id, MessageIdentity($0)) })
            messageNavigationIdentities = Dictionary(uniqueKeysWithValues: next.messages.compactMap { row in
                row.navigationIdentity.map { (row.id, $0) }
            })
        }
        transcriptState.commit(next) { ModelPublicationBatch.notify(self) }
    }
    private func resetTranscriptValues(sessionID: Int64? = nil, session: SessionSummary? = nil) {
        hydrationOrder.removeAll(keepingCapacity: true)
        hydrationEpoch = UUID()
        hydratingMessageIDs.removeAll(keepingCapacity: true)
        updateTranscript(replacingRows: true) {
            $0.sessionID = sessionID
            $0.session = session
            $0.messages = []
            $0.hydrated = [:]
            $0.failures = [:]
            $0.expanded = []
            $0.readError = nil
            $0.absence = nil
            $0.messageRevision &+= 1
            $0.contentRevision &+= 3
        }
    }
    @Published var projectFilter = ""
    var selectedSession: SessionSummary? { transcriptState.read(\.session) }
    private(set) var sourceHealth: [SourceHealth] {
        get { sidebarState.read(\.sourceHealth) }
        set { updateSidebar { $0.sourceHealth = newValue } }
    }
    struct CostsState: Sendable {
        fileprivate var completed: [UsageRollup] = []
        var usage: [UsageRollup] = []
        var usagePublicationRevision: UInt64 = 0
        var error: String?
        var updating = false
        var canRetry = false
    }
    private let costsState = CommittedModelState(CostsState())
    var costsChanges: AnyPublisher<CostsState, Never> { costsState.publisher }
    var usage: [UsageRollup] { costsState.read(\.usage) }
    var costsTotalsUpdating: Bool { costsState.read(\.updating) }
    var canRetryCosts: Bool { costsState.read(\.canRetry) }
    private func costsPresentation(_ value: CostsState) -> CostsState {
        var next = value
        let currentWork = database.map { database in
            usageWork.worker?.database === database
                || (usageWork.pending?.database === database && !indexingPassActive && pendingAttachment == nil)
        } ?? false
        next.updating = !terminating && (indexingPassActive || currentWork)
        next.canRetry = next.error != nil && usageRetryEligible
        return next
    }
    private func updateCosts(_ update: (inout CostsState) -> Void, onCommit: () -> Void = {}) {
        var next = costsState.value
        update(&next)
        costsState.stage(costsPresentation(next))
        onCommit()
        costsState.publish { ModelPublicationBatch.notify(self) }
    }
    private(set) var statistics: IndexStatistics? {
        get { sidebarState.read(\.statistics) }
        set { updateSidebar { $0.statistics = newValue } }
    }
    @Published private(set) var diagnosticsSnapshot = DiagnosticsSnapshot()
    @Published private(set) var pricing: PricingCatalog?
    @Published private(set) var pricingError: String?
    private(set) var costsError: String? {
        get { costsState.read(\.error) }
        set { updateCosts { $0.error = newValue } }
    }
    private(set) var selectedProjectID: Int64? {
        get { sidebarState.read(\.selectedProjectID) }
        set { updateSidebar { $0.selectedProjectID = newValue } }
    }
    private(set) var selectedProjectCanonicalKey: String? {
        get { sidebarState.read(\.selectedProjectCanonicalKey) }
        set { updateSidebar { $0.selectedProjectCanonicalKey = newValue } }
    }
    private(set) var selectedProjectDisplayName: String? {
        get { sidebarState.read(\.selectedProjectDisplayName) }
        set { updateSidebar { $0.selectedProjectDisplayName = newValue } }
    }
    private(set) var sidebarRevealRequest: SidebarRevealRequest? {
        get { sidebarState.read(\.sidebarRevealRequest) }
        set { updateSidebar { $0.sidebarRevealRequest = newValue } }
    }
    private(set) var selectedSessionID: Int64? {
        get { transcriptState.read(\.sessionID) }
        set { updateTranscript { $0.sessionID = newValue } }
    }
    @Published var customCostStart = Calendar.current.date(byAdding: .day, value: -29, to: Date()) ?? Date()
    @Published var customCostEnd = Date()
    var expandedReasoningIDs: Set<Int64> {
        get { transcriptState.read(\.expanded) }
        set { updateTranscript { $0.expanded = newValue; $0.contentRevision &+= 1 } }
    }
    var startupError: String? {
        get { sidebarState.read(\.startupError) }
        set {
            sourceReloadAlertError = nil
            updateSidebar { $0.startupError = newValue }
        }
    }
    private var sourceReloadAlertError: String?
    private(set) var monitoringWarnings: [String] {
        get { sidebarState.read(\.monitoringWarnings) }
        set { updateSidebar { $0.monitoringWarnings = newValue } }
    }
    private var metadataMonitoringWarnings: [String] = []
    private var schedulerPausedCheckpointStreams: Set<String> = []
    private var sourceIngressMailboxes: [SourceIngressMailbox] = []
    private var sourceMonitoringWarnings: [String] = []
    private var checkpointMonitoringWarnings: [String] {
        (checkpointReadFailures.isEmpty && schedulerPausedCheckpointStreams.isEmpty) ? [] : ["Some source checkpoints could not be loaded. Live updates continue; checkpointing will resume after source monitoring restarts."]
    }
    var transcriptMessageRevision: Int { transcriptState.read(\.messageRevision) }
    var transcriptContentRevision: Int { transcriptState.read(\.contentRevision) }

    private var database: IndexDatabase?
    private var coordinator: IndexCoordinator?
    private var rebuildAttachmentReady: Bool {
        get { sidebarState.read(\.rebuildAttachmentReady) }
        set { updateSidebar { $0.rebuildAttachmentReady = newValue } }
    }
    private var initialAttachmentFailure: String? {
        get { sidebarState.read(\.initialAttachmentFailure) }
        set { updateSidebar { $0.initialAttachmentFailure = newValue } }
    }
    var canRebuildIndex: Bool { rebuildAttachmentReady && settings.onboardingComplete && !terminating }
    var rebuildUnavailableReason: String? {
        if !rebuildAttachmentReady {
            if initialAttachmentFailure != nil {
                return "Rebuild is unavailable because index startup failed. Resolve the startup error and restart Trace."
            }
            return "Rebuild is available after the index finishes opening."
        }
        if !settings.onboardingComplete { return "Complete onboarding to rebuild the index." }
        return nil
    }
    private var watchers: [FSEventsWatcher] = []
    private var metadataWatcher: CodexMetadataWatcher?
    private var watcherTeardownTask: Task<Void, Never>?
    private struct WatcherOwner: Equatable, Sendable {
        let database: IndexDatabase
        let attachment: UUID
        let revision: UInt64
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.database === rhs.database && lhs.attachment == rhs.attachment && lhs.revision == rhs.revision
        }
    }
    private struct WatcherReceipt: Equatable, Sendable {
        let owner: WatcherOwner
        let attempt: UUID
        let generation: UInt64
    }
    private enum WatcherStartOutcome: Sendable {
        case started(WatcherReceipt)
        case deferredByOnboarding(WatcherReceipt)
        case superseded
    }
    private final class WatcherStartup {
        enum Phase { case preparing, ready, deferred }
        let owner: WatcherOwner
        let attempt = UUID()
        let generation: UInt64
        var forceRootReconciliation: Bool
        var phase = Phase.preparing
        var hasTranscriptRoots = false
        var ready: Bool { phase == .ready }
        var receipt: WatcherReceipt { .init(owner: owner, attempt: attempt, generation: generation) }
        var task: Task<WatcherStartOutcome, Never>?
        init(owner: WatcherOwner, generation: UInt64, forceRootReconciliation: Bool) {
            self.owner = owner
            self.generation = generation
            self.forceRootReconciliation = forceRootReconciliation
        }
    }
    private var watcherStartup: WatcherStartup?
    private var sourceReloadActivation: WatcherOwner?
    private var scheduler: IndexScheduler?
    private final class SchedulerScopeEnrollment {
        let attachment: UUID
        var committed: IndexScope
        var accepted: IndexScope
        var transition: IndexScope?
        var work: [IndexNavigationWork] = []
        var resetOwner: UUID?
        init(attachment: UUID, committed: IndexScope, accepted: IndexScope) {
            self.attachment = attachment; self.committed = committed; self.accepted = accepted
        }
    }
    private var schedulerScopeEnrollment: SchedulerScopeEnrollment?
    private func navigationWorkForScope(_ scope: IndexScope, hasIndexWork: Bool = true,
                                        resetWork: [IndexNavigationWork] = [], resetOwner: UUID? = nil) -> [IndexNavigationWork] {
        guard let owner = schedulerScopeEnrollment, owner.attachment == attachmentGeneration,
              hasIndexWork || owner.accepted != scope else { return [] }
        let changed = owner.accepted != scope || owner.committed != scope
        owner.accepted = scope
        guard changed else { return [] }
        if owner.transition != scope || owner.work.isEmpty {
            owner.transition = scope
            owner.work = resetWork.isEmpty
                ? navigationWorkLedger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)) : resetWork
            owner.resetOwner = resetOwner
        }
        return owner.work
    }
    private var checkpointLedger = IndexCheckpointLedger()
    // These streams cannot enroll new checkpoint obligations until a successful
    // persisted read. Already-reserved work keeps its original ledger ownership.
    private var unavailableCheckpointStreams: Set<String> = []
    private var initializingCheckpointStreams: (attempt: UUID, streams: Set<String>)?
    private var checkpointReadFailures: [String: Set<DatabaseFailureDiagnostic>] = [:]
    private var attachmentGeneration = UUID()
    private var schedulerTeardownTask: Task<Void, Never>?
    private enum AttachmentIntent { case installation, sourceReload }
    private struct PendingAttachment {
        let token = UUID()
        let database: IndexDatabase
        let configurationRevision: UInt64
        let intent: AttachmentIntent
        var rootRefresh: RootSummaryRefresh?
        let usageEvent: UInt64
    }
    private var pendingAttachment: PendingAttachment?
    private final class RebuildResetReceipt: Sendable {
        private enum State { case unsubmitted, active(UUID), deferred(UUID), committed }
        private let state = OSAllocatedUnfairLock(initialState: State.unsubmitted)
        var isCommitted: Bool { state.withLock { if case .committed = $0 { true } else { false } } }
        var isDeferred: Bool { state.withLock { if case .deferred = $0 { true } else { false } } }
        func enroll(_ id: UUID) {
            state.withLock { if case .committed = $0 { return }; $0 = .active(id) }
        }
        func commit() { state.withLock { $0 = .committed } }
        func deferEnrollment(_ id: UUID) -> Bool {
            state.withLock {
                guard case .active(let current) = $0, current == id else { return false }
                $0 = .deferred(id)
                return true
            }
        }
        func abandon(_ id: UUID, wasRecovery: Bool) {
            state.withLock {
                guard case .active(let current) = $0, current == id else { return }
                $0 = wasRecovery ? .deferred(id) : .unsubmitted
            }
        }
    }
    private struct RebuildSubmissionOwner {
        // Attachment generations uniquely identify scheduler installations.
        let attachment: UUID
        let configuration: UInt64
    }
    private struct RebuildRecoveryDemand {
        var changes = SourceChanges()
        var safety = false
    }
    @MainActor
    private final class RecoveryEnrollment {
        enum Outcome { case queued, ordinaryQueued, delivered, ordinaryDelivered, retired }
        let latch = OneShotLatch()
        private(set) var outcome = Outcome.queued
        func finish(_ outcome: Outcome) {
            guard self.outcome == .queued || self.outcome == .ordinaryQueued else { return }
            if self.outcome == .ordinaryQueued && outcome == .retired { return }
            self.outcome = outcome
            if outcome != .ordinaryQueued { latch.release() }
        }
        func retire() {
            guard outcome == .queued || outcome == .ordinaryQueued else { return }
            outcome = .retired; latch.release()
        }
        func waitForDelivery() async -> Bool {
            await latch.wait(); return outcome == .delivered || outcome == .ordinaryDelivered
        }
    }

    private struct SavedResetBookmark {
        let reference: SessionNavigationReference
        let bookmark: TranscriptBookmark?
        var revision: UInt64 = 0
    }
    private var pendingBookmarkResolver: UUID?
    private var pendingBookmarkUserDemand: UUID?
    private var pendingBookmarkRefreshDemand: UUID?
    private struct BookmarkSlot {
        let generation: IndexContentGeneration
        let reference: SessionNavigationReference?
    }
    private var bookmarkSlots: [Int64: BookmarkSlot] = [:]
    private func storeBookmark(_ id: Int64, _ bookmark: TranscriptBookmark?, reference: SessionNavigationReference? = nil,
                               generation: IndexContentGeneration? = nil) {
        scrollPositions[id] = bookmark
        if bookmark != nil, let generation = generation ?? database?.contentGeneration {
            bookmarkSlots[id] = .init(generation: generation, reference: reference?.unanchored)
        } else { bookmarkSlots[id] = nil }
    }

    private var messageNavigationIdentities: [Int64: MessageNavigationIdentity] = [:]
    private var bookmarkRevision: UInt64 = 0
    private var bookmarkRevisions: [Int64: UInt64] = [:]
    private var bookmarkIntents: [SessionNavigationReference: SavedResetBookmark] = [:]

    private func removeObsoleteBookmark(_ id: Int64, captured: BookmarkSlot?, database: IndexDatabase,
                                        replacingSourceRow: Bool = false) {
        guard let captured, let current = bookmarkSlots[id], current.generation == captured.generation,
              current.reference == captured.reference,
              captured.generation != database.contentGeneration || (replacingSourceRow && captured.reference != nil) else { return }
        storeBookmark(id, nil)
    }

    struct TranscriptRestoreOwner {
        fileprivate let session: Int64
        fileprivate let request: UUID
        fileprivate let generation: IndexContentGeneration
        fileprivate let source: SessionTranscriptIdentity
        fileprivate let revision: UInt64
    }
    enum BookmarkSaveOrigin { case user, restoration(TranscriptRestoreOwner?) }
    func transcriptRestoreOwner(sessionID: Int64) -> TranscriptRestoreOwner? {
        guard selectedSessionID == sessionID, let generation = database?.contentGeneration,
              selectionSourceIdentity?.generation == generation, let source = selectedSession?.transcriptIdentity else { return nil }
        return .init(session: sessionID, request: sessionRequestID, generation: generation, source: source,
            revision: bookmarkRevisions[sessionID] ?? 0)
    }

    func transcriptRestoreOwnerIsCurrent(_ owner: TranscriptRestoreOwner?) -> Bool {
        guard let owner else { return false }
        return !terminating && owner.session == selectedSessionID && owner.request == sessionRequestID
            && owner.generation == database?.contentGeneration && owner.source == selectedSession?.transcriptIdentity
            && owner.revision == (bookmarkRevisions[owner.session] ?? 0)
    }
    func transcriptRestoreOwnerMayRefreshSource(_ owner: TranscriptRestoreOwner?) -> Bool {
        guard let owner, transcriptRestoreOwner(sessionID: owner.session) != nil else { return false }
        return !terminating && owner.session == selectedSessionID && owner.request == sessionRequestID
            && owner.generation == database?.contentGeneration
            && owner.revision == (bookmarkRevisions[owner.session] ?? 0)
    }


    /// Renderer persistence is not a new user navigation command. Its captured
    /// owner also prevents an old renderer from saving into a replacement slot.
    func updateTranscriptBookmark(sessionID: Int64, bookmark: TranscriptBookmark?, origin: BookmarkSaveOrigin = .user) {
        let userSave: Bool
        switch origin {
        case .user: userSave = true
        case .restoration(let owner):
            guard owner?.session == sessionID, transcriptRestoreOwnerIsCurrent(owner) else { return }
            userSave = false
        }
        let source = selectionSourceIdentity.flatMap { $0.sessionID == sessionID ? $0.reference : nil }
            ?? visitedNavigationReferences[sessionID]
        let intent = source.flatMap { bookmarkIntents[$0.unanchored] }
        let pending = source.flatMap { pendingResetBookmarks?.references[$0.unanchored] }
        let needsClear = bookmark == nil && (intent?.bookmark != nil || (intent == nil && pending?.bookmark != nil))
        let previous = scrollPositions[sessionID]
        let supersedesTarget = userSave && selectedSessionID == sessionID && currentAutomaticMessageIntent() != nil
        if !supersedesTarget, !needsClear, previous?.messageID == bookmark?.messageID, previous?.offset == bookmark?.offset,
           previous?.index == bookmark?.index { return }
        if supersedesTarget {
            setRequestedMessage(nil)
        }
        if userSave {
            bookmarkRevision &+= 1
            bookmarkRevisions[sessionID] = bookmarkRevision
        }
        storeBookmark(sessionID, bookmark, reference: source, generation: selectionSourceIdentity.flatMap { $0.sessionID == sessionID ? $0.generation : nil })
        guard var reference = source else { return }
        if let bookmark, let identity = messageNavigationIdentities[bookmark.messageID],
           selectedSessionID == sessionID { reference = reference.anchored(at: identity) }
        if bookmark == nil { reference = reference.unanchored }
        bookmarkIntents[reference.unanchored] = .init(reference: reference, bookmark: bookmark, revision: bookmarkRevisions[sessionID] ?? 0)
        if selectedSessionID == sessionID { saveCurrentNavigationReference() }
        if let pending = pendingResetBookmarks, pending.references[reference.unanchored] != nil,
           reference.unanchored != automaticNavigation?.reference?.unanchored {
            pendingBookmarkUserDemand = pending.id
            schedulePendingBookmarkIntent()
        }
    }

    private func schedulePendingBookmarkIntent() {
        guard let pending = pendingResetBookmarks, pendingBookmarkUserDemand == pending.id || pendingBookmarkRefreshDemand == pending.id,
              pendingBookmarkResolver != pending.id, !indexWorkflow.isActive, !terminating,
              database === pending.database else { return }
        let owner = SummaryRefreshOwner(database: pending.database, attachment: attachmentGeneration,
            configuration: sourceConfigurationRevision)
        Task { [weak self] in await self?.restorePendingResetBookmarks(owner: owner) }
    }

    private func mergedResetBookmarks(_ snapshots: [[SavedResetBookmark]]) -> [SavedResetBookmark] {
        var entries: [SessionNavigationReference: SavedResetBookmark] = [:]
        var order: [SessionNavigationReference: Int] = [:]
        var nextOrder = 0
        for snapshot in snapshots + [Array(bookmarkIntents.values)] {
            for entry in snapshot where entries[entry.reference.unanchored].map({ $0.revision <= entry.revision }) ?? true {
                entries[entry.reference.unanchored] = entry
                order[entry.reference.unanchored] = nextOrder
                nextOrder += 1
            }
        }
        return entries.values.sorted {
            if $0.revision != $1.revision { return $0.revision < $1.revision }
            return order[$0.reference.unanchored, default: 0] < order[$1.reference.unanchored, default: 0]
        }
    }
    private struct AutomaticMessageIntent {
        let token: UUID
        let reference: SessionNavigationReference?
        let bookmarkRevision: UInt64
    }
    @MainActor
    private final class AutomaticNavigation {
        let database: IndexDatabase
        let reset: RebuildResetReceipt
        let reference: SessionNavigationReference?
        let sessionID: Int64?
        var request: UUID
        let bookmark: TranscriptBookmark?
        let messageIntent: AutomaticMessageIntent?
        let savedBookmarks: [SavedResetBookmark]
        let searchAnchor: SearchResultAnchor?
        let searchReference: SessionNavigationReference?
        let depth: Int
        let replacesSourceRow: Bool
        var committed = false
        var lastResolutionEvent: UUID?
        var resolutionDemand: UInt64 = 0
        var resolutionRunning = false
        init(database: IndexDatabase, reset: RebuildResetReceipt, reference: SessionNavigationReference?,
             sessionID: Int64?, request: UUID, bookmark: TranscriptBookmark?,
             savedBookmarks: [SavedResetBookmark], searchAnchor: SearchResultAnchor?, searchReference: SessionNavigationReference?, depth: Int,
             messageIntent: AutomaticMessageIntent? = nil, replacesSourceRow: Bool = false) {
            self.replacesSourceRow = replacesSourceRow
            self.database = database; self.reset = reset; self.reference = reference
            self.sessionID = sessionID; self.request = request; self.bookmark = bookmark; self.depth = depth
            self.savedBookmarks = savedBookmarks; self.messageIntent = messageIntent
            self.searchAnchor = searchAnchor; self.searchReference = searchReference
        }
    }
    private var navigationWorkLedger = IndexNavigationWorkLedger()
    private var navigationCoverage: IndexNavigationCoverage?
    private var navigationCoverageConfiguration: UInt64?
    private final class PendingMessageRestore {
        let database: IndexDatabase
        let generation: IndexContentGeneration
        let sessionID: Int64
        let request: UUID
        var intent: AutomaticMessageIntent
        var running = false
        var lastEvent: UUID?
        var demand: UInt64 = 0
        init(database: IndexDatabase, generation: IndexContentGeneration, sessionID: Int64,
             request: UUID, intent: AutomaticMessageIntent) {
            self.database = database; self.generation = generation; self.sessionID = sessionID
            self.request = request; self.intent = intent
        }
    }
    private var pendingMessageRestore: PendingMessageRestore?

    private func navigationSourceCovered(_ reference: SessionNavigationReference?, database: IndexDatabase) -> Bool {
        guard self.database === database, let reference, let coverage = navigationCoverage,
              coverage.contentGeneration == database.contentGeneration,
              navigationCoverageConfiguration == sourceConfigurationRevision else { return false }
        return navigationWorkLedger.permitsAbsence(reference, coverage: coverage)
    }
    private var observedContentGeneration: IndexContentGeneration?
    private struct SelectionSourceIdentity {
        let sessionID: Int64
        let generation: IndexContentGeneration
        let reference: SessionNavigationReference?
        static func from(_ session: SessionSummary) -> Self? {
            session.contentGeneration.map { .init(sessionID: session.id, generation: $0, reference: session.navigationReference) }
        }
    }
    private var selectionSourceIdentity: SelectionSourceIdentity?
    private var visitedNavigationReferences: [Int64: SessionNavigationReference] = [:]
    private func refreshNavigationReference(sessionID: Int64, current: SessionNavigationReference) {
        if let pending = pendingMessageRestore, pending.database === database,
           pending.sessionID == sessionID, pending.request == sessionRequestID,
           pending.generation == database?.contentGeneration, pending.intent.token == requestedMessageIntentID,
           let reference = pending.intent.reference {
            // Callers have generation/source-validated this metadata. Refresh
            // mutable location before a rewrite can retire relocation lineage.
            let refreshed = current.unanchored.preservingAnchor(from: reference)
            pending.intent = .init(token: pending.intent.token, reference: refreshed,
                bookmarkRevision: pending.intent.bookmarkRevision)
            requestedMessageReference = refreshed
        }
        let source = selectionSourceIdentity.flatMap { $0.sessionID == sessionID ? $0.reference : nil }
        let old = [visitedNavigationReferences[sessionID], source].compactMap { $0 }
        for reference in old where reference.unanchored != current.unanchored {
            if let entry = bookmarkIntents.removeValue(forKey: reference.unanchored) {
                let moved = SavedResetBookmark(reference: current.unanchored.preservingAnchor(from: entry.reference),
                    bookmark: entry.bookmark, revision: entry.revision)
                if bookmarkIntents[current.unanchored].map({ $0.revision <= moved.revision }) ?? true {
                    bookmarkIntents[current.unanchored] = moved
                }
            }
        }
        if let previous = visitedNavigationReferences[sessionID] {
            visitedNavigationReferences[sessionID] = current.unanchored.preservingAnchor(from: previous)
        }
        if let identity = selectionSourceIdentity, identity.sessionID == sessionID {
            selectionSourceIdentity = .init(sessionID: sessionID, generation: identity.generation,
                reference: identity.reference.map { current.unanchored.preservingAnchor(from: $0) } ?? current)
        }
    }

    private func saveCurrentNavigationReference() {
        guard let id = selectedSessionID, let source = selectionSourceIdentity, source.sessionID == id,
              var reference = source.reference else { return }
        if let bookmark = scrollPositions[id], let identity = messageNavigationIdentities[bookmark.messageID] {
            reference = reference.anchored(at: identity)
        }
        if scrollPositions[id] != nil { visitedNavigationReferences[id] = reference }
        else { visitedNavigationReferences.removeValue(forKey: id) }
    }
    private struct BufferedOrdinaryWork {
        let completion: @Sendable () -> Void
        let delivery: RecoveryEnrollment?
        let safety: Bool
    }
    private struct BufferedSourceWork {
        var database: IndexDatabase?
        var changes = SourceChanges()
        var obligations: [BufferedOrdinaryWork] = []
    }
    private final class BufferedCompletion: Sendable {
        let callback: @Sendable () -> Void
        let completed = OSAllocatedUnfairLock(initialState: false)
        init(_ callback: @escaping @Sendable () -> Void) { self.callback = callback }
        func complete() {
            if completed.withLock({ value in
                if value { return false }; value = true; return true
            }) { callback() }
        }
    }
    private var bufferedSourceWork = BufferedSourceWork()
    private var preparedResetNavigation: AutomaticNavigation?

    private func takeBufferedSourceWork() -> BufferedSourceWork {
        let work = bufferedSourceWork
        bufferedSourceWork = .init(database: database)
        return work
    }

    private func retainBufferedSourceWork(_ work: BufferedSourceWork) {
        guard !terminating, work.database === database else {
            work.obligations.forEach { $0.delivery?.retire() }; return
        }
        bufferedSourceWork.database = database
        bufferedSourceWork.changes.merge(work.changes)
        bufferedSourceWork.obligations.append(contentsOf: work.obligations)
    }

    private func discardBufferedSourceWork(nextDatabase: IndexDatabase? = nil) {
        bufferedSourceWork.obligations.forEach { $0.delivery?.retire() }
        bufferedSourceWork = .init(database: nextDatabase ?? database)
    }

    private func routeBufferedSourceWork(_ work: BufferedSourceWork) async {
        guard !terminating, work.database === database else {
            work.obligations.forEach { $0.delivery?.retire() }; return
        }
        if watcherStartupPending { retainBufferedSourceWork(work); return }
        guard let scheduler = self.scheduler else { retainBufferedSourceWork(work); return }
        guard work.changes.hasIndexWork || !work.changes.watermarks.isEmpty
                || !work.changes.checkpointReservations.isEmpty || !work.obligations.isEmpty else { return }
        let completion: (@Sendable () -> Void)?
        if work.obligations.isEmpty { completion = nil }
        else { completion = { for obligation in work.obligations { obligation.completion() } } }
        let safety = work.obligations.contains { $0.safety }
        await submitSourceChanges(work.changes, completion: completion, safety: safety)
        guard self.scheduler === scheduler, work.database === database else {
            retainBufferedSourceWork(work); return
        }
        work.obligations.forEach { $0.delivery?.finish(.ordinaryDelivered) }
    }
    private var automaticNavigation: AutomaticNavigation?
    private struct PendingResetBookmarks {
        let id = UUID()
        let database: IndexDatabase
        var references: [SessionNavigationReference: SavedResetBookmark]
    }
    private var pendingResetBookmarks: PendingResetBookmarks?
    private var automaticNavigationIsCommitted: Bool {
        automaticNavigation.map { $0.reset.isCommitted && $0.database === database
            && $0.sessionID == selectedSessionID && $0.request == sessionRequestID } == true
    }

    private struct RebuildRequest {
        let id = UUID()
        let database: IndexDatabase
        var claimant: RebuildClaim?
        let reset = RebuildResetReceipt()
        var acceptedBy: RebuildSubmissionOwner?
        var recoveryInputs = RebuildRecoveryDemand()
        var recoveryRevision: UInt64 = 0
        var recoveryTriggered = false
        var recoveryEnrollment: RecoveryEnrollment?
        #if DEBUG
        var explicitGate: RebuildTestGate?
        var uiSubmissionDelay: Int?
        #endif
    }
    private var rebuildRequest: RebuildRequest?
    private var pendingRebuild: Bool { rebuildRequest != nil }
    private func retireUncommittedNavigation(reset: RebuildResetReceipt, navigation: AutomaticNavigation? = nil) {
        guard !reset.isCommitted else { return }
        if let current = automaticNavigation, current.reset === reset,
           navigation == nil || current === navigation { automaticNavigation = nil }
        if let current = preparedResetNavigation, current.reset === reset,
           navigation == nil || current === navigation { preparedResetNavigation = nil }
    }

    private func discardRebuildRequest() {
        if let request = rebuildRequest { retireUncommittedNavigation(reset: request.reset) }
        if let request = rebuildRequest, !terminating, request.database === database, !request.reset.isCommitted,
           request.recoveryInputs.changes.hasIndexWork || !request.recoveryInputs.changes.watermarks.isEmpty || request.recoveryInputs.safety {
            let obligations: [BufferedOrdinaryWork] = request.recoveryInputs.safety
                ? [.init(completion: {}, delivery: nil, safety: true)] : []
            retainBufferedSourceWork(.init(database: request.database, changes: request.recoveryInputs.changes, obligations: obligations))
        }
        #if DEBUG
        rebuildRequest?.explicitGate?.release()
        #endif
        rebuildRequest?.recoveryEnrollment?.retire()
        rebuildRequest = nil
        updateRebuildPresentation()
    }

    @MainActor
    private final class OneShotLatch {
        private(set) var open = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        func wait() async {
            guard !open, !Task.isCancelled else { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if open || Task.isCancelled { continuation.resume() }
                    else { waiters[id] = continuation }
                }
            } onCancel: {
                Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume() }
            }
        }
        func release() {
            guard !open else { return }
            open = true
            let pending = waiters.values; waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    /// Closed before reset notification, opened only after scheduler cancellation
    /// has been admitted. Waiters never hold up the scheduler's request method.
    @MainActor
    private final class RebuildAdmission {
        let id = UUID()
        let database: IndexDatabase
        let attachment: UUID
        let configuration: UInt64
        let workflow: UUID
        let requestID: UUID
        let latch = OneShotLatch()
        var open: Bool { latch.open }
        var scheduledSubmissionID: UUID?
        var accepted = false
        #if DEBUG
        var submissionGate: RebuildTestGate?
        var waitingForSubmission = false
        #endif

        init(database: IndexDatabase, attachment: UUID, configuration: UInt64, workflow: UUID, requestID: UUID) {
            self.database = database; self.attachment = attachment
            self.configuration = configuration; self.workflow = workflow; self.requestID = requestID
        }
        func wait() async { await latch.wait() }
        func release() { latch.release() }
    }
    @MainActor
    private final class RebuildClaim {
        enum Phase { case claimed, submitting, submitted, acknowledged }
        let id = UUID()
        let admission: RebuildAdmission
        let scheduler: IndexScheduler
        var phase = Phase.claimed
        var finalized = false
        let reset: RebuildResetReceipt
        let recovery: RebuildRecoveryDemand?
        let automaticallyRetryReset: Bool
        let enrollment: RecoveryEnrollment?
        let inputRevision: UInt64
        var navigation: AutomaticNavigation?
        var ordinaryFallbackSubmitted = false
        var navigationWork: [IndexNavigationWork] = []
        #if DEBUG
        var acknowledgmentGate: Task<Void, Never>?
        #endif

        init(admission: RebuildAdmission, scheduler: IndexScheduler, reset: RebuildResetReceipt,
             recovery: RebuildRecoveryDemand?, automaticallyRetryReset: Bool,
             enrollment: RecoveryEnrollment?, inputRevision: UInt64) {
            self.admission = admission; self.scheduler = scheduler; self.reset = reset
            self.recovery = recovery; self.automaticallyRetryReset = automaticallyRetryReset
            self.enrollment = enrollment; self.inputRevision = inputRevision
        }
    }

    #if DEBUG
    /// Each invocation owns its waiters; retiring it does not cancel an injected shared task.
    @MainActor
    private final class RebuildTestGate {
        private let operation: @MainActor () async -> Void
        private var task: Task<Void, Never>?
        private let latch = OneShotLatch()
        var open: Bool { latch.open }
        init(operation: @escaping @MainActor () async -> Void) { self.operation = operation }
        convenience init(task: Task<Void, Never>) { self.init { await task.value } }
        func wait() async {
            guard !latch.open, !Task.isCancelled else { return }
            if task == nil {
                let operation = operation
                task = Task { [weak self] in await operation(); self?.release() }
            }
            await latch.wait()
        }
        func release() {
            latch.release()
            task?.cancel(); task = nil
        }
    }
    #endif
    private var rebuildAdmission: RebuildAdmission?
    var isPreparingRebuild: Bool { sidebarState.read(\.preparingRebuild) }
    var isRebuildPendingRecovery: Bool { sidebarState.read(\.rebuildPendingRecovery) }
    private func updateRebuildPresentation() {
        let pending = !terminating && rebuildRequest?.database === database
            && rebuildRequest?.reset.isDeferred == true
        if isRebuildPendingRecovery != pending { updateSidebar { $0.rebuildPendingRecovery = pending } }
    }
    private func retireRebuildAdmission(_ expected: RebuildAdmission? = nil) {
        let receipt = expected ?? rebuildAdmission
        receipt?.release()
        #if DEBUG
        receipt?.submissionGate?.release()
        #endif
        if let expected, rebuildAdmission !== expected { return }
        rebuildAdmission = nil
        if isPreparingRebuild { updateSidebar { $0.preparingRebuild = false } }
    }

    /// Replacement retires producers without settling the workflow it immediately replaces.
    private func retireRebuildForReplacement() {
        guard let receipt = rebuildAdmission else { return }
        retireRebuildAdmission(receipt)
    }

    private func settleIdleIndexWorkflow(resetProgress: Bool = false) {
        guard !terminating, pendingAttachment == nil else { return }
        if indexWorkflow.activePassID == nil {
            indexWorkflow = .init()
            if resetProgress { progress = waitingProgressPreservingFailures() }
        }
        reconcileUsageWork()
        settleTranscriptFeedback()
    }

    private func waitingProgressPreservingFailures() -> IndexProgress {
        var next = IndexProgress(phase: .waiting)
        next.unresolvedFailedFiles = progress.unresolvedFailedFiles
        next.unresolvedDiscoveryFailures = progress.unresolvedDiscoveryFailures
        next.passID = progress.passID
        next.rollupError = progress.rollupError
        return next
    }

    private func rebuildSchedulerIsCurrent(_ claim: RebuildClaim) -> Bool {
        let receipt = claim.admission
        return scheduler === claim.scheduler && watcherOwnerIsCurrent(.init(database: receipt.database,
            attachment: receipt.attachment, revision: receipt.configuration))
    }

    private func retireAbandonedRebuildAdmission(_ receipt: RebuildAdmission) {
        let ownsPreparation = rebuildAdmission === receipt
        retireRebuildAdmission(receipt)
        if ownsPreparation { settleIdleIndexWorkflow() }
    }

    private var rebuildAcceptedByCurrentScheduler: Bool {
        guard let owner = rebuildRequest?.acceptedBy else { return false }
        return scheduler != nil && attachmentGeneration == owner.attachment
            && sourceConfigurationRevision == owner.configuration
    }

    private var rebuildSubmissionIsEligible: Bool {
        guard let request = rebuildRequest else { return false }
        return !rebuildAcceptedByCurrentScheduler || (request.reset.isDeferred && request.recoveryTriggered)
    }

    /// Only live event ingress (never startup replay) calls this method.
    @discardableResult
    private func enrollDeferredRebuildRecovery(changes: SourceChanges, safety: Bool = false) -> RecoveryEnrollment? {
        guard !terminating, settings.onboardingComplete, pendingAttachment == nil,
              let startup = watcherStartup, watcherReadyIsCurrent(startup.receipt),
              let request = rebuildRequest, request.database === database,
              request.reset.isDeferred, request.claimant == nil,
              changes.hasIndexWork || safety else { return nil }
        let enrollment = request.recoveryEnrollment ?? RecoveryEnrollment()
        rebuildRequest?.recoveryInputs.changes.merge(changes)
        rebuildRequest?.recoveryInputs.safety = request.recoveryInputs.safety || safety
        rebuildRequest?.recoveryRevision &+= 1
        rebuildRequest?.recoveryTriggered = true
        rebuildRequest?.recoveryEnrollment = enrollment
        reconcileIndexHandoffs()
        return enrollment
    }

    /// Raw safety/fallback inputs use the same background preparation as live
    /// ingress. Enrollment follows the owner check, so stale work creates no debt.
    private func prepareSourceWork(_ changes: SourceChanges) async -> SourceChanges? {
        let filtered = SourceIngressMailbox.checkpointable(changes, excluding: unavailableCheckpointStreams)
        guard filtered.navigationWork.isEmpty || (!filtered.watermarks.isEmpty && filtered.checkpointReservations.isEmpty) else { return filtered }
        guard let owner = database, !terminating else { return nil }
        let navigationRoots: [TraceFileIO.CanonicalPath]? = watcherRootsByAgent.isEmpty ? nil : Array(watcherRootsByAgent.values.joined())
        let (canonical, navigationInputs) = await Task.detached {
            let prepared = SourceIngressMailbox.Prepared(changes: filtered, recoveryEligible: false, navigationRoots: navigationRoots)
            return (prepared, prepared.navigationInputs)
        }.value
        var prepared = canonical
        #if DEBUG
        if let gate = sourcePreparationGateForTesting {
            sourcePreparationGateForTesting = nil
            sourcePreparationWaitingForTesting = true
            await gate.value
            sourcePreparationWaitingForTesting = false
        }
        #endif
        guard !terminating, database === owner else { return nil }
        prepared.changes = SourceIngressMailbox.checkpointable(prepared.changes, excluding: unavailableCheckpointStreams)
        var changes = prepared.changes
        if changes.navigationWork.isEmpty { changes.navigationWork = navigationWorkLedger.reserve(navigationInputs) }
        if !changes.watermarks.isEmpty, changes.checkpointReservations.isEmpty {
            changes.checkpointReservations = prepared.checkpointInputs.map { [checkpointLedger.reserve($0)] } ?? []
        }
        return changes
    }

    /// Callers normalize/filter live input before this common routing boundary.
    /// Replay uses routeSourceChanges directly and can never enroll reset work.
    @discardableResult
    private func routeLiveSourceChanges(_ changes: SourceChanges, acceptsCheckpoints: Bool,
                                        recoveryEligible: Bool, safety: Bool = false) async -> RecoveryEnrollment? {
        let attachment = attachmentGeneration, configuration = sourceConfigurationRevision
        let watcher = watcherGeneration
        guard let changes = await prepareSourceWork(changes) else { return nil }
        // Compatible ordinary work survives preparation across replacement, but
        // an old ingress episode cannot enroll a new reset for its successor.
        if recoveryEligible, attachment == attachmentGeneration,
           configuration == sourceConfigurationRevision, watcher == watcherGeneration,
           let enrollment = enrollDeferredRebuildRecovery(changes: changes, safety: safety) {
            return enrollment
        }
        if safety {
            await routeSourceChanges(changes, acceptsCheckpoints: false, safety: true)
        } else { await routeSourceChanges(changes, acceptsCheckpoints: acceptsCheckpoints) }
        return nil
    }

    private func ordinaryRecoveryCompleted(_ claim: RebuildClaim) -> @Sendable () -> Void {
        let request = claim.admission.requestID, revision = claim.inputRevision
        let ownerDatabase = claim.admission.database, attachment = claim.admission.attachment
        let configuration = claim.admission.configuration
        return { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.terminating,
                      self.database === ownerDatabase, self.attachmentGeneration == attachment,
                      self.sourceConfigurationRevision == configuration else { return }
                if self.rebuildRequest?.id == request, self.rebuildRequest?.recoveryRevision == revision {
                    self.rebuildRequest?.recoveryInputs = .init()
                }
                if self.pendingMessageRestore != nil {
                    await self.restorePendingMessageIntent(event: UUID())
                }
                if let navigation = self.automaticNavigation, self.automaticNavigationIsCurrent(navigation), navigation.reset.isCommitted {
                    // The terminal notification precedes accepted scheduler coverage.
                    // Revisit provisional absence, but do not retry a failed read.
                    if self.transientTranscriptAbsence != nil || self.pendingMessageRestore != nil, self.transcriptReadError == nil {
                        await self.restoreAutomaticNavigation(after: self.progress, event: UUID())
                    }
                }
            }
        }
    }

    private func automaticNavigationIsCurrent(_ navigation: AutomaticNavigation) -> Bool {
        !terminating && automaticNavigation === navigation && database === navigation.database
            && selectedSessionID == navigation.sessionID && sessionRequestID == navigation.request
    }

    private func captureAutomaticNavigation(_ claim: RebuildClaim) async -> Bool {
        let sessionID = selectedSessionID, database = claim.admission.database, request = sessionRequestID
        let content = observedContentGeneration ?? database.contentGeneration
        let bookmarks = scrollPositions
        let revisions = bookmarkRevisions
        let bookmark = sessionID.flatMap { bookmarks[$0] }
        let messageIntent = currentAutomaticMessageIntent()
        let targetMessageID = requestedMessageID
        let searchAnchor = hasSearchReturnContext ? mainSearchReturnAnchor : nil
        func isCurrent() -> Bool {
            rebuildClaimIsCurrent(claim) && selectedSessionID == sessionID && sessionRequestID == request
                && database.contentGeneration == content
        }
        do {
            var anchors: [Int64: Int64?] = bookmarks.mapValues { $0.messageID }
            if let sessionID { anchors.updateValue(bookmark?.messageID, forKey: sessionID) }
            var expected = visitedNavigationReferences
            if let source = selectionSourceIdentity, let reference = source.reference { expected[source.sessionID] = reference }
            let ids = anchors.keys.sorted()
            var requests = ids.map { id in
                NavigationCaptureRequest(sessionID: id, anchorMessageID: anchors[id] ?? nil,
                    expectedReference: expected[id],
                    stableAnchor: expected[id].flatMap { reference in
                        bookmarkIntents[reference.unanchored].flatMap {
                            $0.bookmark?.messageID == bookmarks[id]?.messageID
                                && $0.revision == (revisions[id] ?? 0) ? $0.reference : nil
                        }
                    } ?? (bookmarkSlots[id].map { $0.generation != content } == true ? expected[id] : nil),
                    anchorGeneration: bookmarkSlots[id]?.generation ?? content)
            }
            let intentIndex = requests.count
            if let sessionID, messageIntent != nil {
                requests.append(.init(sessionID: sessionID, anchorMessageID: targetMessageID,
                    expectedReference: expected[sessionID], stableAnchor: messageIntent?.reference,
                    anchorGeneration: selectionSourceIdentity?.generation ?? content))
            }
            let results = try await database.captureNavigationReferences(requests, expectedGeneration: content)
            guard isCurrent() else { return false }
            let captured = Dictionary(ids.indices.compactMap { index in results[index].map { (ids[index], $0) } },
                uniquingKeysWith: { _, last in last })
            var capturedIntent = messageIntent
            if let messageIntent, results.indices.contains(intentIndex) {
                capturedIntent = .init(token: messageIntent.token,
                    reference: results[intentIndex] ?? messageIntent.reference,
                    bookmarkRevision: messageIntent.bookmarkRevision)
            }
            if capturedIntent?.reference?.hasStableAnchor != true {
                if capturedIntent?.token == requestedMessageIntentID { setRequestedMessage(nil) }
                capturedIntent = nil
            }
            for (id, reference) in captured { refreshNavigationReference(sessionID: id, current: reference) }
            saveCurrentNavigationReference()
            let cachedReference = sessionID.flatMap { visitedNavigationReferences[$0] }
                ?? selectionSourceIdentity.flatMap { $0.sessionID == sessionID ? $0.reference : nil }
            let reference = sessionID.flatMap { captured[$0] }.map { current in
                cachedReference.map { current.preservingAnchor(from: $0) } ?? current
            } ?? cachedReference
            let saved = bookmarks.compactMap { id, position in
                (captured[id] ?? visitedNavigationReferences[id]).map { SavedResetBookmark(reference: $0, bookmark: position, revision: revisions[id] ?? 0) }
            }
            let searchReference = mainSearchReturnReference
            #if DEBUG
            if let gate = automaticNavigationCaptureGateForTesting {
                automaticNavigationCaptureWaitingForTesting = true
                await gate.value
                automaticNavigationCaptureWaitingForTesting = false
            }
            #endif
            guard isCurrent() else { return false }
            let navigation = AutomaticNavigation(database: database, reset: claim.reset, reference: reference,
                sessionID: sessionID, request: request, bookmark: bookmark, savedBookmarks: saved,
                searchAnchor: searchAnchor, searchReference: searchReference,
                depth: max(loadedSessionPageCount, pageState.read(\.requestedDepth)), messageIntent: capturedIntent)
            claim.navigation = navigation
            preparedResetNavigation = navigation
            settings.preparedNavigationRecovery = .init(owner: claim.id, generation: database.contentGeneration, reference: reference)
            settings.pendingNavigationReference = reference
            automaticNavigation = navigation
            return true
        } catch {
            guard isCurrent() else { return false }
            recordSummaryReadFailure(error, operation: .restoration)
            return false
        }
    }

    private func submitOrdinaryInputsAfterAbortedCapture(_ claim: RebuildClaim) async {
        guard !claim.ordinaryFallbackSubmitted, settings.onboardingComplete,
              rebuildSchedulerIsCurrent(claim), let inputs = claim.recovery else { return }
        claim.ordinaryFallbackSubmitted = true
        claim.enrollment?.finish(.ordinaryQueued)
        await routeSourceChanges(inputs.changes, acceptsCheckpoints: true,
            completion: ordinaryRecoveryCompleted(claim), delivery: claim.enrollment,
            safety: inputs.safety)
    }

    /// This can run from commit delivery or the first admitted progress update.
    /// The synchronous receipt already fences transcript reads before this hop.
    private func stageAutomaticNavigationCommit() {
        guard !terminating, let database, observedContentGeneration != database.contentGeneration else { return }
        let currentGeneration = database.contentGeneration
        observedContentGeneration = currentGeneration
        navigationCoverage = nil
        if transcriptState.read(\.targetLookupFailed) { updateTranscript { $0.targetLookupFailed = false } }
        // Selection may have changed after delivery. Global cursor/read invalidation
        // still commits, then restoration follows only the latest selection.
        let reset = automaticNavigation?.reset ?? RebuildResetReceipt()
        reset.commit()
        let old = automaticNavigation
        let captured = preparedResetNavigation.flatMap { $0.database === database && $0.reset.isCommitted ? $0 : nil }
        let source = selectionSourceIdentity
        saveCurrentNavigationReference()
        let current = scrollPositions.compactMap { id, position in
            visitedNavigationReferences[id].map { SavedResetBookmark(reference: $0, bookmark: position,
                revision: bookmarkRevisions[id] ?? 0) }
        }
        let saved = mergedResetBookmarks([captured?.savedBookmarks ?? [], old?.savedBookmarks ?? [], current])
        let selectedReference = selectedSessionID.flatMap { visitedNavigationReferences[$0] }
            ?? source.flatMap { $0.sessionID == selectedSessionID ? $0.reference : nil }
        let navigation = AutomaticNavigation(database: database, reset: reset,
            reference: selectedReference ?? (old?.sessionID == selectedSessionID ? old?.reference : nil),
            sessionID: selectedSessionID, request: sessionRequestID,
            bookmark: selectedSessionID.flatMap { scrollPositions[$0] },
            savedBookmarks: saved, searchAnchor: hasSearchReturnContext ? mainSearchReturnAnchor : nil,
            searchReference: hasSearchReturnContext ? mainSearchReturnReference : nil,
            depth: max(loadedSessionPageCount, pageState.read(\.requestedDepth)),
            messageIntent: currentAutomaticMessageIntent(previous: [captured?.messageIntent, old?.messageIntent]))
        if navigation.messageIntent == nil,
           [captured?.messageIntent, old?.messageIntent].contains(where: { $0?.token == requestedMessageIntentID }) {
            setRequestedMessage(nil)
        }
        automaticNavigation = navigation
        pendingMessageRestore = nil
        preparedResetNavigation = nil
        settings.lastSessionID = nil
        settings.pendingNavigationReference = navigation.reference
        settings.preparedNavigationRecovery = nil
        navigation.committed = true
        var references = pendingResetBookmarks.flatMap { $0.database === navigation.database ? $0.references : nil } ?? [:]
        for saved in mergedResetBookmarks([Array(references.values), navigation.savedBookmarks]) {
            references[saved.reference.unanchored] = saved
        }
        pendingResetBookmarks = .init(database: navigation.database, references: references)
        visitedNavigationReferences = [:]
        // Keep only the visible cached bookmark under an old ID. All other
        // bookmarks are owned by stable references until their IDs are resolved.
        if let id = navigation.sessionID, let bookmark = navigation.bookmark { scrollPositions = [id: bookmark] }
        else { scrollPositions = [:] }
        bookmarkSlots = bookmarkSlots.filter { scrollPositions[$0.key] != nil }
        let completion = pendingSelectionCompletion
        navigation.request = UUID()
        sessionRequestID = navigation.request
        if let completion, let sessionID = navigation.sessionID, completion.sessionID == sessionID {
            pendingSelectionCompletion = .init(database: navigation.database, sessionID: sessionID,
                requestID: navigation.request, showWindow: completion.showWindow,
                preservingMainSearch: completion.preservingMainSearch)
        }
        projectRequestID = UUID(); summaryRequestID = UUID(); sidebarDataGeneration = UUID()
        cancelPendingSelectionTranscriptRead()
        invalidateTranscriptSettlement()
        hydrationEpoch = UUID(); hydratingMessageIDs.removeAll(); hydrationOrder.removeAll()
        missingSelectionAttempt = nil
        resetSessionPagination()
        updateSessionPage { $0.requestedDepth = navigation.depth }
        recentSessions = []
        cancelAutomaticSearch()
        globalSearch.resetForIndexReset(awaitsProjectResolution: true)
        mainSearch.resetForIndexReset(awaitsProjectResolution: true)
        globalSearchNeedsRefresh = !globalSearch.query.isEmpty
        mainSearchNeedsRefresh = !mainSearch.query.isEmpty
        mainSearchNeedsResetAfterAutomaticCommit = !mainSearch.query.isEmpty
        if let sessionID = navigation.sessionID {
            updateTranscript {
                $0.absence = .init(database: navigation.database, sessionID: sessionID,
                                  requestID: navigation.request)
            }
        }
    }

    private func restoreAutomaticNavigation(after update: IndexProgress, event: UUID? = nil) async {
        guard let navigation = automaticNavigation, automaticNavigationIsCurrent(navigation),
              navigation.reset.isCommitted else {
            await restorePendingMessageIntent(event: event ?? indexWorkflow.generation)
            return
        }
        let attachment = attachmentGeneration, configuration = sourceConfigurationRevision
        let workflow = indexWorkflow.generation
        func isCurrent() -> Bool {
            automaticNavigationIsCurrent(navigation) && attachmentGeneration == attachment
                && sourceConfigurationRevision == configuration && indexWorkflow.generation == workflow
                && !indexWorkflow.isActive
        }
        let event = event ?? workflow
        guard isCurrent(), navigation.lastResolutionEvent != event else { return }
        navigation.lastResolutionEvent = event
        navigation.resolutionDemand &+= 1
        guard !navigation.resolutionRunning else { return }
        let demand = navigation.resolutionDemand
        navigation.resolutionRunning = true
        defer {
            navigation.resolutionRunning = false
            #if DEBUG
            automaticNavigationRestoreCompletionsForTesting += 1
            #endif
            if automaticNavigationIsCurrent(navigation), attachmentGeneration == attachment,
               sourceConfigurationRevision == configuration, !indexWorkflow.isActive,
               navigation.resolutionDemand != demand {
                Task { [weak self, weak navigation] in
                    guard let self, let navigation, self.automaticNavigation === navigation else { return }
                    await self.restoreAutomaticNavigation(after: self.progress, event: UUID())
                }
            }
        }
        do {
            let oldBookmarkSlot = navigation.sessionID.flatMap { bookmarkSlots[$0] }
            var saved: [SavedResetBookmark] = []
            var mappedBookmarks: [SessionNavigationReference: (session: SessionSummary, anchorMessageID: Int64?, anchorMessageIndex: Int?)] = [:]
            saved = mergedResetBookmarks([navigation.reference.flatMap { reference in navigation.bookmark.map { [SavedResetBookmark(reference: reference, bookmark: $0)] } } ?? [], navigation.savedBookmarks])
            var references = Dictionary(saved.map { ($0.reference, $0.bookmark?.index) }, uniquingKeysWith: { _, last in last })
            if let reference = navigation.reference { references.updateValue(navigation.bookmark?.index, forKey: reference) }
            if let reference = navigation.searchReference { references.updateValue(nil, forKey: reference) }
            if let reference = navigation.messageIntent?.reference { references.updateValue(nil, forKey: reference) }
            mappedBookmarks = try await navigation.database.resolveNavigationReferences(references)
            guard isCurrent() else { return }
            let resolved = navigation.reference.flatMap { mappedBookmarks[$0] }
            var bookmarks: [Int64: TranscriptBookmark] = [:]
            for entry in saved {
                if let mapped = mappedBookmarks[entry.reference] {
                    if let bookmark = entry.bookmark, let message = mapped.anchorMessageID, let index = mapped.anchorMessageIndex {
                        bookmarks[mapped.session.id] = .init(messageID: message, offset: bookmark.offset, index: index)
                    } else { bookmarks.removeValue(forKey: mapped.session.id) }
                }
            }
            #if DEBUG
            if let gate = automaticNavigationRestoreGateForTesting {
                automaticNavigationRestoreWaitingForTesting = true
                await gate.value
                automaticNavigationRestoreWaitingForTesting = false
            }
            #endif
            guard isCurrent() else { return }
            bookmarks = [:]
            for entry in saved where (bookmarkIntents[entry.reference.unanchored]?.revision ?? entry.revision) <= entry.revision {
                if let mapped = mappedBookmarks[entry.reference], let bookmark = entry.bookmark,
                   let message = mapped.anchorMessageID, let index = mapped.anchorMessageIndex {
                    bookmarks[mapped.session.id] = .init(messageID: message, offset: bookmark.offset, index: index)
                }
            }
            if navigation.sessionID == nil {
                for (id, bookmark) in bookmarks { storeBookmark(id, bookmark) }
                automaticNavigation = nil
                return
            }
            guard let oldSessionID = navigation.sessionID else { return }
            guard let resolved else {
                showPendingSelectionWindow(restoration: navigation)
                guard isCurrent() else { return }
                for (id, bookmark) in bookmarks { storeBookmark(id, bookmark) }
                updateTranscript {
                    $0.absence = .init(database: navigation.database, sessionID: oldSessionID,
                        requestID: navigation.request, paused: true)
                }
                guard isCurrent() else { return }
                if navigationSourceCovered(navigation.reference, database: navigation.database) {
                    automaticNavigation = nil
                    returnFromSession()
                }
                return
            }
            let searchMessage = navigation.searchReference.flatMap { mappedBookmarks[$0]?.anchorMessageID }
            guard isCurrent() else { return }
            let snapshot = try await navigation.database.transcriptSnapshot(sessionID: resolved.session.id,
                expectedGeneration: resolved.session.contentGeneration, expectedReference: navigation.reference)
            #if DEBUG
            if let held = automaticNavigationTranscriptGateForTesting {
                automaticNavigationTranscriptGateForTesting = nil
                automaticNavigationTranscriptWaitingForTesting = true
                await held.value
                automaticNavigationTranscriptWaitingForTesting = false
            }
            #endif
            guard isCurrent() else { return }
            guard snapshot.session != nil else {
                showPendingSelectionWindow(restoration: navigation)
                return
            }
            guard acceptTranscript(snapshot) == .accepted else { return }
            let rows = snapshot.messages ?? []
            // No suspension follows this snapshot of intent. Resolve the active
            // anchor against the accepted rows, not an older awaited bookmark.
            saved = mergedResetBookmarks([navigation.reference.flatMap { reference in navigation.bookmark.map { [SavedResetBookmark(reference: reference, bookmark: $0)] } } ?? [], navigation.savedBookmarks])
            let sources = Dictionary(mappedBookmarks.map { ($0.key.unanchored, $0.value) }, uniquingKeysWith: { _, last in last })
            var bookmarkReferences: [Int64: SessionNavigationReference] = [:]
            bookmarks = [:]
            var clearedBookmarks: Set<Int64> = []
            for entry in saved {
                guard let mapped = sources[entry.reference.unanchored] else { continue }
                guard let bookmark = entry.bookmark else { clearedBookmarks.insert(mapped.session.id); continue }
                bookmarkReferences[mapped.session.id] = mapped.session.navigationReference
                if mapped.session.id == resolved.session.id, !rows.isEmpty {
                    let index = rows.firstIndex { row in
                        row.navigationIdentity.map { entry.reference.matchesAnchor($0) } == true
                    } ?? max(0, min(bookmark.index, rows.count - 1))
                    bookmarks[mapped.session.id] = .init(messageID: rows[index].id, offset: bookmark.offset, index: index)
                } else if let exact = mappedBookmarks[entry.reference],
                          let message = exact.anchorMessageID, let index = exact.anchorMessageIndex {
                    bookmarks[mapped.session.id] = .init(messageID: message, offset: bookmark.offset, index: index)
                }
            }
            let pendingIntent = navigation.messageIntent.map { intent in
                AutomaticMessageIntent(token: intent.token,
                    reference: intent.reference.map { saved in
                        resolved.session.navigationReference?.unanchored.preservingAnchor(from: saved) ?? saved
                    }, bookmarkRevision: intent.bookmarkRevision)
            }
            let intentIsCurrent = pendingIntent.map {
                $0.token == requestedMessageIntentID && $0.reference?.hasStableAnchor == true
                    && $0.bookmarkRevision == (bookmarkRevisions[oldSessionID] ?? 0)
            } ?? false
            let targetMessage = intentIsCurrent ? pendingIntent?.reference.flatMap { reference in
                rows.first { $0.navigationIdentity.map(reference.matchesAnchor) == true }?.id
            } : nil
            let authoritative = navigationSourceCovered(resolved.session.navigationReference ?? pendingIntent?.reference ?? navigation.reference, database: navigation.database)
            let retainTarget = intentIsCurrent && targetMessage == nil && !authoritative
            let id = resolved.session.id, nextRequest = UUID()
            let completion = pendingSelectionCompletion
            ModelPublicationBatch.perform {
                automaticNavigation = nil
                sessionRequestID = nextRequest
                if let completion, completion.sessionID == oldSessionID {
                    pendingSelectionCompletion = .init(database: navigation.database, sessionID: id,
                        requestID: nextRequest, showWindow: completion.showWindow,
                        preservingMainSearch: completion.preservingMainSearch)
                }
                if let anchor = navigation.searchAnchor {
                    mainSearchReturnAnchor = .init(id: searchMessage, offset: anchor.offset,
                        oldOrder: searchMessage.map { [$0] } ?? [])
                }
                hydrationEpoch = UUID(); hydratingMessageIDs.removeAll(); hydrationOrder.removeAll()
                if oldSessionID != id { removeObsoleteBookmark(oldSessionID, captured: oldBookmarkSlot, database: navigation.database,
                    replacingSourceRow: navigation.replacesSourceRow) }
                for id in clearedBookmarks { storeBookmark(id, nil) }
                for (id, bookmark) in bookmarks {
                    var reference = bookmarkReferences[id]
                    if id == resolved.session.id, let row = rows.first(where: { $0.id == bookmark.messageID }), let identity = row.navigationIdentity {
                        reference = reference?.anchored(at: identity)
                    }
                    storeBookmark(id, bookmark, reference: reference, generation: snapshot.contentGeneration)
                    if let reference {
                        let revision = bookmarkIntents[reference.unanchored]?.revision ?? bookmarkRevisions[id] ?? 0
                        bookmarkRevisions[id] = revision
                        bookmarkIntents[reference.unanchored] = .init(reference: reference, bookmark: bookmark, revision: revision)
                    }
                }
                for entry in saved {
                    if let mapped = mappedBookmarks[entry.reference], entry.bookmark != nil { visitedNavigationReferences[mapped.session.id] = entry.reference }
                }
                settings.pendingNavigationReference = nil
                settings.lastSessionID = id
                selectionSourceIdentity = snapshot.session.flatMap(SelectionSourceIdentity.from)
                pendingMessageRestore = nil
                if let targetMessage {
                    requestedMessageID = targetMessage
                    requestedMessageReference = pendingIntent?.reference
                } else if retainTarget, let pendingIntent {
                    // Reader availability and target adjudication have separate
                    // lifetimes. A nil UI row ID does not consume stable intent.
                    requestedMessageID = nil
                    requestedMessageReference = pendingIntent.reference
                    pendingMessageRestore = .init(database: navigation.database,
                        generation: navigation.database.contentGeneration, sessionID: id,
                        request: nextRequest, intent: .init(token: pendingIntent.token,
                            reference: pendingIntent.reference, bookmarkRevision: bookmarkRevisions[id] ?? 0))
                } else if pendingIntent?.token == requestedMessageIntentID {
                    setRequestedMessage(nil)
                }
                scrollRequest = UUID()
                updateTranscript {
                    $0.sessionID = id
                    $0.targetLookupFailed = false
                    $0.hydrated = [:]; $0.failures = [:]; $0.expanded = []
                    $0.contentRevision &+= 1
                }
                applyTranscript(snapshot)
                if selectedProjectCanonicalKey == resolved.session.projectCanonicalKey {
                    selectedProjectID = resolved.session.projectID
                }
                rememberSelectionProject(resolved.session.projectCanonicalKey, sessionID: id)
            }
            guard !terminating, database === navigation.database, selectedSessionID == id,
                  sessionRequestID == nextRequest, attachmentGeneration == attachment,
                  sourceConfigurationRevision == configuration else { return }
            guard !terminating, selectedSessionID == id, sessionRequestID == nextRequest else { return }
            loadProjectSessions(ensuring: id, requestedPageCount: navigation.depth)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            recordSummaryReadFailure(error, operation: .restoration)
            guard isCurrent() else { return }
            updateTranscript {
                $0.readError = "Could not refresh this session. Try again."
                $0.absence = nil
            }
            guard isCurrent() else { return }
            showPendingSelectionWindow(restoration: navigation)
        }
    }

    private func pendingMessageIsCurrent(_ pending: PendingMessageRestore) -> Bool {
        !terminating && pendingMessageRestore === pending && database === pending.database
            && pending.generation == pending.database.contentGeneration
            && selectedSessionID == pending.sessionID && sessionRequestID == pending.request
            && requestedMessageIntentID == pending.intent.token
            && pending.intent.reference?.hasStableAnchor == true
            && (bookmarkRevisions[pending.sessionID] ?? 0) == pending.intent.bookmarkRevision
    }

    private func restorePendingMessageIntent(event: UUID) async {
        guard let pending = pendingMessageRestore, pendingMessageIsCurrent(pending), pending.lastEvent != event else { return }
        pending.lastEvent = event
        pending.demand &+= 1
        #if DEBUG
        if indexWorkflow.isActive { pendingMessageIndexingDemandForTesting &+= 1 }
        #endif
        guard !pending.running, !indexWorkflow.isActive else { return }
        let demand = pending.demand
        pending.running = true
        let attachment = attachmentGeneration, configuration = sourceConfigurationRevision
        func isCurrent() -> Bool {
            pendingMessageIsCurrent(pending) && attachment == attachmentGeneration
                && configuration == sourceConfigurationRevision && !indexWorkflow.isActive
        }
        defer {
            pending.running = false
            // Only demand received during this read schedules a successor. A
            // missing target or transient read error alone never retries itself.
            if isCurrent(), pending.demand != demand {
                Task { [weak self] in await self?.restorePendingMessageIntent(event: UUID()) }
            }
        }
        var readingTranscript = false
        do {
            let resolved = try await pending.database.resolveNavigationReference(pending.intent.reference!)
            #if DEBUG
            if let gate = pendingMessageResolutionGateForTesting {
                pendingMessageResolutionGateForTesting = nil
                pendingMessageResolutionWaitingForTesting = true
                await gate.value
                pendingMessageResolutionWaitingForTesting = false
            }
            #endif
            guard isCurrent(), pending.demand == demand else { return }
            if transcriptState.read(\.targetLookupFailed) { updateTranscript { $0.targetLookupFailed = false } }
            guard isCurrent(), pending.demand == demand else { return }
            guard let resolved else {
                if navigationSourceCovered(pending.intent.reference, database: pending.database) { setRequestedMessage(nil) }
                return
            }
            guard resolved.session.id == pending.sessionID else { return }
            let savedReference = pending.intent.reference!
            let reference = resolved.session.navigationReference?.unanchored.preservingAnchor(from: savedReference) ?? savedReference
            if reference != savedReference {
                refreshNavigationReference(sessionID: resolved.session.id, current: reference)
            }
            // The coherent, complete reader can satisfy target-only adjudication
            // without re-reading/re-publishing its locator rows.
            let sameReader = selectedSession?.transcriptIdentity == resolved.session.transcriptIdentity
                && selectedSession?.messageCount == resolved.session.messageCount
                && messages.count == resolved.session.messageCount
                && selectedSession?.contentGeneration == pending.generation
            let cachedTarget = sameReader ? resolved.anchorMessageID.flatMap { id in
                messages.first { $0.id == id && $0.navigationIdentity.map(reference.matchesAnchor) == true }?.id
            } : nil
            let cached = sameReader && (resolved.anchorMessageID == nil || cachedTarget != nil)
            if cached {
                if let target = cachedTarget {
                    pendingMessageRestore = nil
                    requestedMessageID = target; requestedMessageReference = reference
                    scrollRequest = UUID()
                } else if navigationSourceCovered(reference, database: pending.database) { setRequestedMessage(nil) }
                return
            }
            readingTranscript = true
            let snapshot = try await pending.database.transcriptSnapshot(sessionID: resolved.session.id,
                expectedGeneration: pending.generation, expectedReference: reference)
            guard isCurrent(), pending.demand == demand, snapshot.session != nil, acceptTranscript(snapshot) == .accepted else { return }
            let target = snapshot.messages?.first { $0.navigationIdentity.map(reference.matchesAnchor) == true }?.id
            ModelPublicationBatch.perform {
                if let target {
                    pendingMessageRestore = nil
                    requestedMessageID = target; requestedMessageReference = reference
                    scrollRequest = UUID()
                } else if navigationSourceCovered(reference, database: pending.database) {
                    setRequestedMessage(nil)
                }
                applyTranscript(snapshot)
            }
        } catch is CancellationError { return }
        catch {
            guard isCurrent(), pending.demand == demand else { return }
            recordSummaryReadFailure(error, operation: .restoration)
            if readingTranscript {
                updateTranscript { $0.readError = "Could not refresh this session. Try again." }
            } else {
                updateTranscript { $0.targetLookupFailed = true }
            }
        }
    }

    /// Missing inactive sources keep their stable bookmarks until a later full
    /// event can resolve them. A new user bookmark always takes precedence.
    private func restorePendingResetBookmarks(owner: SummaryRefreshOwner) async {
        guard !indexWorkflow.isActive, let pending = pendingResetBookmarks,
              pending.database === owner.database else { return }
        if pendingBookmarkResolver == pending.id {
            pendingBookmarkRefreshDemand = pending.id
            return
        }
        let resolver = pending.id, workflow = indexWorkflow.generation
        let content = owner.database.contentGeneration
        pendingBookmarkResolver = resolver
        if pendingBookmarkUserDemand == resolver { pendingBookmarkUserDemand = nil }
        if pendingBookmarkRefreshDemand == resolver { pendingBookmarkRefreshDemand = nil }
        defer {
            if pendingBookmarkResolver == resolver { pendingBookmarkResolver = nil }
            schedulePendingBookmarkIntent()
        }
        func isCurrent() -> Bool {
            !terminating && database === owner.database && attachmentGeneration == owner.attachment
                && sourceConfigurationRevision == owner.configuration && pendingResetBookmarks?.id == pending.id
                && owner.database.contentGeneration == content
                && !indexWorkflow.isActive && indexWorkflow.generation == workflow
        }
        #if DEBUG
        var gate = pendingBookmarkResolutionGateForTesting
        pendingBookmarkResolutionGateForTesting = nil
        #endif
        do {
            var entries: [SavedResetBookmark] = []
            var resolved: [SessionNavigationReference: (session: SessionSummary, anchorMessageID: Int64?, anchorMessageIndex: Int?)] = [:]
            entries = mergedResetBookmarks([Array(pending.references.values)])
            resolved = try await pending.database.resolveNavigationReferences(Dictionary(entries.map { ($0.reference, $0.bookmark?.index) }, uniquingKeysWith: { _, last in last }))
            #if DEBUG
            if let held = gate {
                gate = nil
                pendingBookmarkResolutionWaitingForTesting = true
                await held.value
                pendingBookmarkResolutionWaitingForTesting = false
            }
            #endif
            guard isCurrent() else { return }
            let changed = entries.compactMap { entry in
                bookmarkIntents[entry.reference.unanchored].flatMap { $0.revision > entry.revision ? $0 : nil }
            }
            if !changed.isEmpty {
                let newer = try await pending.database.resolveNavigationReferences(Dictionary(changed.map { ($0.reference, $0.bookmark?.index) }, uniquingKeysWith: { _, last in last }))
                guard isCurrent() else { return }
                resolved.merge(newer, uniquingKeysWith: { _, last in last })
                let replacements = Dictionary(changed.map { ($0.reference.unanchored, $0) }, uniquingKeysWith: { _, last in last })
                entries = entries.map { replacements[$0.reference.unanchored] ?? $0 }
            }
            for entry in entries {
                let reference = entry.reference
                if let newest = bookmarkIntents[reference.unanchored], newest.revision > entry.revision {
                    pendingResetBookmarks?.references[reference.unanchored] = newest
                    continue
                }
                if reference.unanchored == automaticNavigation?.reference?.unanchored { continue }
                if let mapped = resolved[reference] {
                    if let bookmark = entry.bookmark, let message = mapped.anchorMessageID, let index = mapped.anchorMessageIndex {
                        storeBookmark(mapped.session.id, .init(messageID: message, offset: bookmark.offset, index: index), reference: reference)
                        visitedNavigationReferences[mapped.session.id] = reference
                    } else {
                        storeBookmark(mapped.session.id, nil)
                        visitedNavigationReferences.removeValue(forKey: mapped.session.id)
                    }
                    pendingResetBookmarks?.references.removeValue(forKey: reference.unanchored)
                } else if navigationSourceCovered(reference, database: owner.database) { pendingResetBookmarks?.references.removeValue(forKey: reference.unanchored) }
            }
        } catch {
            guard isCurrent() else { return }
            recordSummaryReadFailure(error, operation: .restoration)
        }
        if isCurrent(), pendingResetBookmarks?.references.isEmpty == true {
            pendingResetBookmarks = nil; pendingBookmarkRefreshDemand = nil; pendingBookmarkUserDemand = nil
        }
    }

    private func rebuildDeferredCallback(_ claim: RebuildClaim) -> @Sendable () -> Void {
        let reset = claim.reset, enrollment = claim.id, admission = claim.admission
        // Preserve exact reset-only identities; coalesced work is an execution
        // ceiling and cannot identify which admissions deferral must retire.
        let resetWork = claim.navigationWork, navigation = claim.navigation
        let requestID = admission.requestID
        return { [weak self] in
            guard reset.deferEnrollment(enrollment) else { return }
            resetWork.forEach { $0.retire() }
            #if DEBUG
            TraceTestHooks.appendLine("request=\(requestID),claim=\(enrollment)", pathKey: "TRACE_TEST_REBUILD_DEFERRED_PATH")
            #endif
            Task { @MainActor [weak self] in
                guard let self, !self.terminating else { return }
                if self.schedulerScopeEnrollment?.resetOwner == enrollment {
                    self.schedulerScopeEnrollment?.work = []
                    self.schedulerScopeEnrollment?.resetOwner = nil
                }
                self.settings.retirePreparedNavigation(owner: enrollment, committed: false)
                guard self.rebuildRequest?.id == requestID, reset.isDeferred else { return }
                ModelPublicationBatch.perform {
                    self.retireUncommittedNavigation(reset: reset, navigation: navigation)
                    self.retireRebuildAdmission(admission)
                    self.updateRebuildPresentation()
                    self.updateCostsTotalsUpdating()
                }
                self.reconcileIndexHandoffs()
            }
        }
    }

    private func fulfillCommittedRebuild() {
        guard rebuildRequest?.reset.isCommitted == true else { return }
        rebuildRequest?.recoveryEnrollment?.finish(.delivered)
        discardRebuildRequest()
    }

    private func rebuildResetCallback(_ claim: RebuildClaim) -> @Sendable () -> Void {
        let reset = claim.reset, requestID = claim.admission.requestID, ownerDatabase = claim.admission.database
        #if DEBUG
        let claimID = claim.id
        let deliveryGate = rebuildResetDeliveryGateForTesting
        rebuildResetDeliveryGateForTesting = nil
        #endif
        return { [weak self] in
            reset.commit()
            #if DEBUG
            TraceTestHooks.appendLine("request=\(requestID),claim=\(claimID)", pathKey: "TRACE_TEST_REBUILD_RESET_COMMITTED_PATH")
            #endif
            Task { @MainActor [weak self] in
                #if DEBUG
                if let deliveryGate {
                    self?.rebuildResetDeliveryWaitingForTesting = true
                    await deliveryGate.value
                    self?.rebuildResetDeliveryWaitingForTesting = false
                }
                #endif
                guard let self, !self.terminating, self.database === ownerDatabase else { return }
                ModelPublicationBatch.perform {
                    self.stageAutomaticNavigationCommit()
                    self.fulfillCommittedRebuild()
                }
                self.reconcileIndexHandoffs()
            }
        }
    }

    /// Admission is accepted before startup settlement; only committed reset fulfills intent.
    private func acknowledgeRebuildSubmission(_ claim: RebuildClaim) {
        guard claim.phase == .submitted, rebuildSchedulerIsCurrent(claim) else { return }
        claim.phase = .acknowledged
        claim.admission.accepted = true
        #if DEBUG
        TraceTestHooks.appendLine("request=\(claim.admission.requestID),claim=\(claim.id)", pathKey: "TRACE_TEST_REBUILD_ACCEPTED_PATH")
        #endif
        if rebuildRequest?.id == claim.admission.requestID, rebuildRequest?.claimant === claim {
            rebuildRequest?.acceptedBy = .init(attachment: claim.admission.attachment, configuration: claim.admission.configuration)
            fulfillCommittedRebuild()
        }
        claim.admission.release()
    }

    private func finishRebuildSubmission(_ claim: RebuildClaim) {
        guard !claim.finalized else { return }
        claim.finalized = true
        if claim.phase == .claimed { for work in claim.navigationWork { work.retire() } }
        let receipt = claim.admission
        let ownsClaim = rebuildRequest?.id == receipt.requestID && rebuildRequest?.claimant === claim
        claim.enrollment?.finish(.retired)
        if ownsClaim {
            rebuildRequest?.claimant = nil
            if rebuildRequest?.recoveryEnrollment === claim.enrollment { rebuildRequest?.recoveryEnrollment = nil }
            if claim.phase == .claimed {
                claim.reset.abandon(claim.id, wasRecovery: !claim.automaticallyRetryReset)
                if !settings.onboardingComplete, claim.enrollment != nil { rebuildRequest?.recoveryTriggered = true }
                if !claim.reset.isCommitted {
                    settings.retirePreparedNavigation(owner: claim.id, committed: false)
                    if automaticNavigation === claim.navigation { automaticNavigation = nil }
                    if preparedResetNavigation === claim.navigation { preparedResetNavigation = nil }
                }
            }
        }
        updateRebuildPresentation()
        if claim.phase != .acknowledged, ownsClaim || rebuildAdmission !== receipt {
            retireAbandonedRebuildAdmission(receipt)
        }
    }

    private func finishUnclaimedRebuildSubmission(_ receipt: RebuildAdmission) {
        // A valid admission may already be claimed or acknowledged by startup.
        guard rebuildAdmission !== receipt || (rebuildRequest?.id == receipt.requestID
            && rebuildRequest?.claimant == nil && receipt.scheduledSubmissionID == nil
            && !receipt.accepted) else { return }
        if rebuildAdmission === receipt, rebuildRequest?.id == receipt.requestID,
           rebuildRequest?.claimant == nil {
            rebuildRequest?.recoveryEnrollment?.finish(.retired)
            rebuildRequest?.recoveryEnrollment = nil
        }
        retireAbandonedRebuildAdmission(receipt)
    }

    private func capturedNavigationIsCurrent(_ claim: RebuildClaim) -> Bool {
        claim.automaticallyRetryReset || claim.navigation.map(automaticNavigationIsCurrent) == true
    }

    private func rebuildClaimIsCurrent(_ claim: RebuildClaim) -> Bool {
        !Task.isCancelled && settings.onboardingComplete && !claim.finalized && claim.phase == .claimed
            && rebuildSchedulerIsCurrent(claim) && rebuildAdmissionIsCurrent(claim.admission)
            && rebuildRequest?.id == claim.admission.requestID && rebuildRequest?.claimant === claim
    }

    private func admitRebuild() -> RebuildAdmission? {
        guard let database, !terminating, pendingAttachment == nil,
              let request = rebuildRequest, request.database === database else { return nil }
        if let receipt = rebuildAdmission {
            guard receipt.requestID == request.id, rebuildAdmissionIsCurrent(receipt) else { return nil }
            return receipt
        }
        let receipt = RebuildAdmission(database: database, attachment: attachmentGeneration,
            configuration: sourceConfigurationRevision, workflow: indexWorkflow.generation, requestID: request.id)
        #if DEBUG
        if let gate = rebuildSubmissionGateForTesting {
            receipt.submissionGate = RebuildTestGate(task: gate)
            rebuildSubmissionGateForTesting = nil
        } else if let delay = request.uiSubmissionDelay {
            receipt.submissionGate = RebuildTestGate {
                try? await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_REBUILD_HANDOFF_RELEASE_PATH", timeoutMilliseconds: delay)
            }
        }
        rebuildRequest?.uiSubmissionDelay = nil
        #endif
        rebuildAdmission = receipt
        updateSidebar { $0.preparingRebuild = true }
        return receipt
    }
    private func rebuildAdmissionIsCurrent(_ receipt: RebuildAdmission) -> Bool {
        !terminating && rebuildAdmission === receipt && database === receipt.database
            && attachmentGeneration == receipt.attachment && sourceConfigurationRevision == receipt.configuration
            && indexWorkflow.generation == receipt.workflow && pendingAttachment == nil
    }
    private func waitForRebuildSubmission(_ claim: RebuildClaim) async -> Bool {
        guard rebuildClaimIsCurrent(claim) else { return false }
        if !claim.automaticallyRetryReset {
            guard await captureAutomaticNavigation(claim), rebuildClaimIsCurrent(claim) else {
                await submitOrdinaryInputsAfterAbortedCapture(claim)
                return false
            }
        }
        #if DEBUG
        let receipt = claim.admission
        if let gate = receipt.submissionGate {
            receipt.waitingForSubmission = true
            TraceTestHooks.appendLine(receipt.id.uuidString, pathKey: "TRACE_TEST_REBUILD_HANDOFF_STARTED_PATH")
            await gate.wait()
            receipt.waitingForSubmission = false
        }
        #endif
        guard rebuildClaimIsCurrent(claim), capturedNavigationIsCurrent(claim) else {
            if !claim.automaticallyRetryReset { await submitOrdinaryInputsAfterAbortedCapture(claim) }
            return false
        }
        return true
    }
    #if DEBUG
    private func holdRebuildHandoffForTesting() async {
        guard let gate = rebuildHandoffGateForTesting else { return }
        rebuildHandoffGateForTesting = nil
        rebuildHandoffWaitingForTesting = true
        await gate.value
        rebuildHandoffWaitingForTesting = false
    }
    #endif
    private func waitForRebuildAcknowledgment(_ claim: RebuildClaim) async {
        #if DEBUG
        if let gate = claim.acknowledgmentGate {
            rebuildAcknowledgmentWaitingForTesting = true
            await gate.value
            rebuildAcknowledgmentWaitingForTesting = false
        }
        #endif
    }

    private var terminating = false
    private var bufferedSourceChanges: SourceChanges {
        get { bufferedSourceWork.changes }
        set { bufferedSourceWork.database = database; bufferedSourceWork.changes = newValue }
    }
    private var watcherStartupPending = true
    private var startupReconciliationPaths: Set<String> = []
    private var startupActivity = IndexActivity.cachedLaunch
    private var pendingStartupRecovery = IndexRecoveryWork()
    private var watcherRootsByAgent: [AgentKind: [TraceFileIO.CanonicalPath]] = [:]
    private var watchedSourceRoots: [URL] = []
    private var watcherGeneration: UInt64 = 0
    private var safetyVerificationTask: Task<Void, Never>?
    private var hydrationOrder: [Int64] = []
    private struct MessageIdentity: Equatable {
        let id: Int64
        let path: String
        let format: String
        let locator: RecordLocator

        init(_ message: MessageSummary) {
            id = message.id
            path = message.sourcePath
            format = message.sourceFormat.rawValue
            locator = message.locator
        }
    }
    private var messageIdentities: [Int64: MessageIdentity] = [:]
    private var hydrationEpoch = UUID()
    private struct HydrationRequest {
        let token = UUID()
        let epoch: UUID
        let identity: MessageIdentity
    }
    private var hydratingMessageIDs: [Int64: HydrationRequest] = [:]
    private let hydrationCacheLimit = 512
    private var sourceChangeTask: Task<Void, Never>?
    private var sourceConfigurationRevision: UInt64 = 0
    private var startupSetupComplete = false
    private var lastSummaryRefresh: AnyClock<Duration>.Instant
    private var incrementalProgressTask: Task<Void, Never>?
    private var pendingIncrementalProgress: IndexProgress?
    private var incrementalProgressVisible = false
    private var automaticSearchTask: Task<Void, Never>?
    private var searchVisibilityTask: Task<Void, Never>?
    private var automaticSearchTaskID: UUID?
    private var globalSearchNeedsRefresh = false
    private var mainSearchNeedsRefresh = false
    private var mainSearchNeedsResetAfterAutomaticCommit = false
    private var globalSearchSurfaces: Set<GlobalSearchSurface> = []
    private var mainWindowVisible = false
    private var mainSearchPanelVisible = false
    private var completedUsage: [UsageRollup] { costsState.read(\.completed) }
    private var completedUsageRevision = 0
    private enum UsageUrgency { case automatic, immediate }
    private struct UsageRefreshRequest {
        #if DEBUG
        let id = UUID()
        #endif
        let database: IndexDatabase
        let revision: UInt64
        let repair: Bool
        var urgency: UsageUrgency
    }
    private struct UsageRefreshWorker {
        enum Phase {
            case waiting(UsageUrgency)
            case running(UsageRefreshRequest, epoch: UUID)
        }
        let id = UUID()
        let database: IndexDatabase
        var phase: Phase
        var isWaiting: Bool { if case .waiting = phase { true } else { false } }
        var runningRequest: UsageRefreshRequest? {
            if case .running(let request, _) = phase { request } else { nil }
        }
        var acceptanceEpoch: UUID? {
            if case .running(_, let epoch) = phase { epoch } else { nil }
        }
        var urgency: UsageUrgency {
            switch phase {
            case .waiting(let urgency): urgency
            case .running(let request, _): request.urgency
            }
        }
    }
    private struct UsageWorkState {
        var revision: UInt64 = 0
        var epoch = UUID()
        var owed = false
        var repair = false
        var consumedEvent: UInt64 = 0
        var pending: UsageRefreshRequest?
        var worker: UsageRefreshWorker?
        var task: Task<Void, Never>?
    }
    private var usageWork = UsageWorkState()
    private struct RollupFailureReceipt {
        let id = UUID()
        let database: IndexDatabase
        let passID: UUID
    }
    private var rollupFailure: RollupFailureReceipt?
    // Enrollment survives same-database resets and includes failed repair attempts.
    private var startupUsageRepairEnrolled = false
    private var usageRecoverySequence: UInt64 = 0
    private var installedUsageEvent: UInt64?
    #if DEBUG
    private var usageDatabaseGeneration = UUID()
    #endif

    private func newUsageRecoveryEvent() -> UInt64 {
        usageRecoverySequence &+= 1
        return usageRecoverySequence
    }
    private var indexWorkflow = IndexWorkflowState()
    private var indexingPassActive: Bool { indexWorkflow.isActive }
    private var lastAutomaticSearchRefresh: AnyClock<Duration>.Instant?
    private var lastObservedPassID: UUID?
    private var lastObservedMutationRevision = 0
    private var lastSearchedPassID: UUID?
    private var lastSearchedMutationRevision = 0
    private var timeZoneObserver: NSObjectProtocol?
    private var sessionRequestID = UUID()
    private struct KnownSelectionProject {
        let database: IndexDatabase
        let sessionID: Int64
        let canonicalKey: String
    }
    private struct MissingSelectionAttempt {
        let database: IndexDatabase
        let session: Int64
        let request: UUID
        let project: String?
        let configuration: UInt64
        let dataGeneration: UUID
    }
    private var sidebarDataGeneration = UUID()
    private var missingSelectionAttempt: MissingSelectionAttempt?

    private func alreadyEnsuredMissingSelection(_ id: Int64) -> Bool {
        guard let attempt = missingSelectionAttempt else { return false }
        return attempt.database === database && attempt.session == id && attempt.request == sessionRequestID
            && attempt.project == selectedProjectCanonicalKey && attempt.configuration == sourceConfigurationRevision
            && attempt.dataGeneration == sidebarDataGeneration
    }

    private var knownSelectionProject: KnownSelectionProject?
    // During synchronous page notification, a selection can refer to a row
    // removed by this commit. Retain its already-known project until delivery ends.
    private var publishingPageSelectionMetadata: (database: IndexDatabase, sessions: [SessionSummary])?

    private func knownProject(for sessionID: Int64) -> String? {
        if let knownSelectionProject, knownSelectionProject.database === database,
           knownSelectionProject.sessionID == sessionID { return knownSelectionProject.canonicalKey }
        if let session = selectedSession, session.id == sessionID { return session.projectCanonicalKey }
        if let session = sessions.first(where: { $0.id == sessionID })
            ?? recentSessions.first(where: { $0.id == sessionID }) {
            return session.projectCanonicalKey
        }
        if let metadata = publishingPageSelectionMetadata, metadata.database === database,
           let session = metadata.sessions.first(where: { $0.id == sessionID }) { return session.projectCanonicalKey }
        if let reveal = sidebarRevealRequest, reveal.sessionID == sessionID { return reveal.projectCanonicalKey }
        return nil
    }

    private func rememberSelectionProject(_ canonicalKey: String?, sessionID: Int64) {
        knownSelectionProject = database.flatMap { database in
            canonicalKey.map { .init(database: database, sessionID: sessionID, canonicalKey: $0) }
        }
    }
    private enum TranscriptReadOutcome {
        case snapshot(SessionTranscriptSnapshot)
        case failed(String)
        case superseded
    }
    private struct PendingSelectionTranscriptRead {
        let requestID: UUID
        let task: Task<TranscriptReadOutcome, Never>
    }
    private var pendingSelectionTranscriptRead: PendingSelectionTranscriptRead?
    private struct SelectionCompletion {
        let database: IndexDatabase
        let sessionID: Int64
        let requestID: UUID
        var showWindow: Bool
        let preservingMainSearch: Bool
    }
    private var pendingSelectionCompletion: SelectionCompletion?
    private var transcriptRecoveryTask: Task<Void, Never>?
    private struct TranscriptRecoveryEpisode {
        enum Phase {
            case running
            case exhausted(String)
        }
        let id = UUID()
        let database: IndexDatabase
        let sessionID: Int64
        let requestID: UUID
        var phase: Phase = .running
    }
    private var transcriptRecoveryEpisode: TranscriptRecoveryEpisode?
    fileprivate struct TranscriptAbsence: Sendable {
        let database: IndexDatabase
        let sessionID: Int64
        let requestID: UUID
        var paused = false
    }
    private var transientTranscriptAbsence: TranscriptAbsence? {
        get { transcriptState.value.absence }
        set { updateTranscript { $0.absence = newValue } }
    }
    // Selection preservation outlives the visible absence banner when recovery fails.
    private var pausedTranscriptPreservation: TranscriptAbsence?
    private var transcriptReadError: String? {
        get { transcriptState.value.readError }
        set { updateTranscript { $0.readError = newValue } }
    }
    enum TranscriptFeedback: Equatable {
        case updating, paused, readError

        var message: String {
            switch self {
            case .updating: "This session is temporarily unavailable while the index updates. Retry now or wait for indexing to finish."
            case .paused: "This session is unavailable because index updates are paused. Retry now or resume indexing to check again."
            case .readError: "Could not refresh this session. Try again."
            }
        }
    }
    struct TranscriptBannerPresentation: Equatable {
        let feedback: TranscriptFeedback
        let details: String

        var message: String { feedback.message }
    }
    var transcriptBanner: TranscriptBannerPresentation? {
        let error = transcriptReadError
        if let absence = transientTranscriptAbsence,
           database === absence.database, selectedSessionID == absence.sessionID, sessionRequestID == absence.requestID {
            let feedback: TranscriptFeedback = absence.paused ? .paused : .updating
            return .init(feedback: feedback, details: error.map { feedback.message + "\n" + $0 } ?? feedback.message)
        }
        guard let error else { return nil }
        return .init(feedback: .readError, details: error)
    }
    private struct TranscriptSettlement {
        let id = UUID()
        let database: IndexDatabase
        let attachment: UUID
        let configuration: UInt64
        let workflow: UUID
        let sessionID: Int64?
        let requestID: UUID
        let summaryID: UUID
        let revalidateAbsence: Bool
    }
    private var transcriptSettlement: TranscriptSettlement?
    private var transcriptSettlementTask: Task<Void, Never>?
    private struct SummaryRefreshOwner {
        let id = UUID()
        let database: IndexDatabase
        let attachment: UUID
        let configuration: UInt64
        #if DEBUG
        var holdsSidebarForUITesting = false
        var sidebarGateForTesting: Task<Void, Never>?
        var failsSidebarForTesting = false
        #endif
    }
    private struct TerminalSummaryReceipt {
        let id = UUID()
        let database: IndexDatabase
        let attachment: UUID
        let configuration: UInt64
        let workflow: UUID
        let reconciliation: ProjectReconciliationMode
        let usageEvent: UInt64
    }
    private struct ConfiguredRootIdentity: Hashable {
        let agent: AgentKind
        let path: String
    }
    private struct RootSummaryRefresh {
        let id = UUID()
        let database: IndexDatabase
        var projects = true
        var sessions = true
        var statistics = true
        var usage = true
        var metadataPending: Bool { projects || sessions || statistics }
    }
    private var pendingRootSummaryRefresh: RootSummaryRefresh?
    private var rootSynchronizationTask: Task<Bool, Error>?
    private var rootSynchronizationID: UUID?
    private enum SidebarReadContext { case ordinary, startup }
    private var pendingFullSummaryRefresh: TerminalSummaryReceipt?
    private var terminalSummaryTaskID: UUID?
    private var terminalSummaryTask: Task<Void, Never>?
    // Includes current reads awaiting row recovery or selection reconciliation.
    private var highestObservedTranscriptReadRevision: UInt64 = 0
    private var lastAppliedTranscriptReadRevision: UInt64 = 0
    private var projectRequestID = UUID()
    private var summaryRequestID = UUID()
    var scrollPositions: [Int64: TranscriptBookmark] = [:]
    private(set) var scrollRequest: UUID {
        get { sidebarState.read(\.scrollRequest) }
        set { updateSidebar { $0.scrollRequest = newValue } }
    }
    private(set) var requestedMessageID: Int64?
    private var requestedMessageIntentID = UUID()
    private var requestedMessageReference: SessionNavigationReference?
    private func setRequestedMessage(_ messageID: Int64?, reference: SessionNavigationReference? = nil) {
        pendingMessageRestore = nil
        requestedMessageIntentID = UUID()
        requestedMessageReference = messageID == nil ? nil : reference
        requestedMessageID = messageID
        if transcriptState.read(\.targetLookupFailed) { updateTranscript { $0.targetLookupFailed = false } }
    }
    private static func preferredMessageIntent(_ candidates: [AutomaticMessageIntent?], token: UUID) -> AutomaticMessageIntent? {
        candidates.compactMap { $0 }.first { $0.token == token }
    }
    private func currentAutomaticMessageIntent(previous: [AutomaticMessageIntent?] = []) -> AutomaticMessageIntent? {
        let revision = selectedSessionID.flatMap { bookmarkRevisions[$0] } ?? 0
        let captured = Self.preferredMessageIntent(previous.filter { $0?.bookmarkRevision == revision }, token: requestedMessageIntentID)
        guard requestedMessageID != nil || pendingMessageRestore?.intent.token == requestedMessageIntentID || captured != nil else { return nil }
        if let captured { return captured }
        return .init(token: requestedMessageIntentID, reference: requestedMessageReference, bookmarkRevision: revision)
    }
    private var mayRestoreSession = true
    enum SummaryReadOperation: String, Hashable { case sidebar, restoration, sourceHealth, statistics, sessionList, sessionPage, indexStatus, sourceReload }
    private struct DatabaseFailureDiagnostic: Hashable {
        let primary: Int32?
        let extended: Int32?
        let message: String

        init(_ error: Error) {
            let sqlite = error as? DatabaseError
            primary = sqlite?.resultCode.rawValue
            extended = sqlite?.extendedResultCode.rawValue
            // Descriptions may include SQL and arguments. Even the underlying
            // message is private; it is never part of visible recovery state.
            message = sqlite.map { $0.message ?? "SQLite operation failed" } ?? error.localizedDescription
        }

        func log(to logger: Logger, operation: String) {
            logger.error("\(operation, privacy: .public) failed; SQLite primary=\(primary.map(String.init) ?? "n/a", privacy: .public) extended=\(extended.map(String.init) ?? "n/a", privacy: .public); \(message, privacy: .private)")
        }
    }
    private var summaryReadFailures: [SummaryReadOperation: Set<DatabaseFailureDiagnostic>] = [:]
    private static let summaryReadLog = Logger(subsystem: "me.haroldmartin.Trace", category: "Summary reads")
    enum CostsFailureOperation: String, Hashable { case cachedUsage, usageRefresh }
    private var costsFailures: [CostsFailureOperation: Set<DatabaseFailureDiagnostic>] = [:]
    private static let costsLog = Logger(subsystem: "me.haroldmartin.Trace", category: "Costs")
    private var started = false
    private struct StartupOwner: Equatable {
        let scheduler: IndexScheduler
        let watcher: WatcherReceipt
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.scheduler === rhs.scheduler && lhs.watcher == rhs.watcher
        }
    }
    private struct StartupDemand {
        let id = UUID()
        let owner: StartupOwner
        let sources: [any SessionSource]
        #if DEBUG
        let databaseGeneration: UUID
        var settlementGate: Task<Void, Never>?
        var uiSettlementHold: Int?
        var submissionRecordingGate: Task<Void, Never>?
        var payloadGate: Task<Void, Never>?
        #endif
    }
    private var pendingStartupHandoff: StartupDemand?
    private var startupHandoff: StartupDemand?
    private var settledStartupOwner: StartupOwner?
    private var reconcilingIndexHandoffs = false
    private var indexHandoffReconciliationPending = false
    private var sidebarProjectRevealAcknowledged = false
    private var sidebarProjectMaterializedToken: UUID?
    private var sidebarSessionRevealAcknowledged = false
    private var sidebarRevealFallbackTask: Task<Void, Never>?
    private let watcherGroupingPolicy: WatcherGroupingPolicy
    private let startupActivityObserver: (IndexActivity) -> Void

    init(
        settings: AppSettings = AppSettings(),
        clock: any Clock<Duration> = ContinuousClock(),
        diagnostics: DiagnosticsStore? = nil,
        watcherGroupingPolicy: WatcherGroupingPolicy = .byVolume,
        startupActivityObserver: @escaping (IndexActivity) -> Void = { _ in },
        diagnosticsURL: URL? = nil
    ) {
        self.settings = settings
        let clock = AnyClock(clock)
        self.clock = clock
        lastSummaryRefresh = clock.now
        globalSearch = SessionSearchModel(clock: clock)
        mainSearch = SessionSearchModel(clock: clock)
        self.watcherGroupingPolicy = watcherGroupingPolicy
        self.startupActivityObserver = startupActivityObserver
        self.diagnostics = diagnostics ?? DiagnosticsStore(url: diagnosticsURL ?? TraceRuntime.testDirectory?.appendingPathComponent("diagnostics.json") ?? DiagnosticsStore.defaultURL())
    }

    #if DEBUG
    func attachForTesting(database: IndexDatabase, sources: [any SessionSource]) async {
        let coordinator = IndexCoordinator(database: database, sources: sources, clock: clock)
        await attach(database: database, coordinator: coordinator)
    }

    // This flag controls project reconciliation, not the indexing workflow.
    // Tests of terminal passes must deliver terminal progress through receiveProgress.
    func refreshSummariesForTesting(terminalProjectReconciliation: Bool = true, lightweight: Bool = true) async {
        await reloadSummaries(lightweight: lightweight,
                              projectReconciliation: terminalProjectReconciliation ? .terminalRetaining : .ongoing,
                              usageEvent: lightweight ? nil : newUsageRecoveryEvent())
    }

    func setUnresolvedSelectionForTesting(_ id: Int64) {
        updateTranscript { $0.sessionID = id; $0.session = nil; $0.messages = [] }
    }
    func queueMainSearchRefreshForTesting() { mainSearchNeedsRefresh = true }
    var selectionTranscriptReadGateForTesting: Task<Void, Never>?
    var selectionTranscriptGateForTesting: Task<Void, Never>?
    var summaryTranscriptGateForTesting: Task<Void, Never>?
    var summaryTranscriptFailureGateForTesting: Task<Void, Never>?
    private(set) var summaryTranscriptFailureWaitingForTesting = false
    var summaryRestorationGateForTesting: Task<Void, Never>?
    private(set) var summaryRestorationWaitingForTesting = false
    var usageSnapshotGateForTesting: Task<Void, Never>?
    private(set) var usageSnapshotWaitingForTesting = false
    var usageFailureGateForTesting: Task<Void, Never>?
    private(set) var usageFailureWaitingForTesting = false
    var cachedUsageFailureGateForTesting: Task<Void, Never>?
    private(set) var cachedUsageFailureWaitingForTesting = false
    struct SummaryReadFailure: Equatable {
        let operation: SummaryReadOperation
        let primaryCode: Int32?
        let extendedCode: Int32?
    }
    var summaryReadFailureForTesting: ((SummaryReadFailure) -> Void)?
    private(set) var sidebarTestControlFailuresForTesting: [UUID] = []
    var sidebarMarkerPathForTesting: String?
    var summaryMetadataGateForTesting: Task<Void, Never>?
    private(set) var summaryMetadataWaitingForTesting = false
    struct FullSummaryCompletion: Codable {
        let summaryID: UUID
        let terminalWorkflowID: UUID?
        let storedSessionID: Int64?
        let mayRestoreSession: Bool
        let selectedSessionID: Int64?
        let selectedProjectCanonicalKey: String?
        let loadedSessionPageCount: Int
    }
    private(set) var fullSummaryCompletionForTesting: FullSummaryCompletion?
    var launchRestorationEligibleForTesting: Bool { mayRestoreSession }
    var terminationStartedForTesting: Bool { terminating }
    var rootSummaryRefreshPendingForTesting: Bool { pendingRootSummaryRefresh != nil }
    var rootSessionRefreshPendingForTesting: Bool { pendingRootSummaryRefresh?.sessions == true }
    var rootMetadataRefreshPendingForTesting: Bool { pendingRootSummaryRefresh?.metadataPending == true }
    var pendingAttachmentRootRefreshForTesting: Bool { pendingAttachment?.rootRefresh != nil }
    var sessionPageDepthForTesting: Int { pageState.read(\.pageCount) }
    var requestedPageDepthForTesting: Int { pageState.read(\.requestedDepth) }
    var sessionCursorIDForTesting: Int64? { pageState.read(\.cursor)?.sessionID }
    var usageRefreshWaitingForTesting: Bool { usageWork.worker?.isWaiting == true }
    var usageRefreshRunningForTesting: Bool { usageWork.worker?.runningRequest != nil }
    var usageDemandOwedForTesting: Bool { usageWork.owed }
    var startupUsageRepairEnrolledForTesting: Bool { database != nil && startupUsageRepairEnrolled }
    var usagePendingForTesting: Bool { usageWork.pending != nil }
    var usageDemandRevisionForTesting: UInt64 { usageWork.revision }
    func publishProgressForTesting(_ update: IndexProgress) { progress = update }
    func loadCachedUsageForTesting() async { await loadCachedUsageAtStartup() }
    func finalizeStartupUsageForTesting() async { await refreshStartupUsage() }
    struct CostsFailure: Equatable {
        let operation: CostsFailureOperation
        let primaryCode: Int32?
        let extendedCode: Int32?
    }
    var costsFailureForTesting: ((CostsFailure) -> Void)?
    struct UsageAttemptReceipt: Codable, Equatable {
        enum Outcome: String, Codable { case success, failure }
        let databaseGeneration: UUID
        let workerID: UUID
        let requestID: UUID
        let outcome: Outcome
    }
    private var usageHoldRequestForUITesting: UUID?
    private var usageHoldWasConsumedForUITesting = false
    var usageControlErrorForTesting: Error?
    private(set) var usageControlFailuresForTesting: [UUID] = []
    private(set) var usageAttemptReceiptsForTesting: [UsageAttemptReceipt] = []
    private(set) var usageWorkerStartsForTesting = 0
    func requestUsageRefreshForTesting(repair: Bool, immediately: Bool) {
        registerUsageDemand(repair: repair, urgency: immediately ? .immediate : .automatic)
        reconcileUsageWork()
    }
    func synchronizeRootsForTesting(_ roots: [SourceRoot], database: IndexDatabase) async throws {
        _ = try await synchronizeConfiguredRoots(roots, database: database, configuration: sourceConfigurationRevision)
    }
    func failSidebarSummaryForUITesting() {
        failSidebarReadForUITesting = true
        Task {
            await reloadSummaries()
        }
    }
    private var failListReadForUITesting = false
    private var failPageReadForUITesting = false
    func failNextSessionReadForUITesting(pagination: Bool) {
        if pagination { failPageReadForUITesting = true }
        else { failListReadForUITesting = true }
    }
    @discardableResult
    func refreshSidebarForUITesting(launchGate: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard let database else { return nil }
        var owner = SummaryRefreshOwner(database: database, attachment: attachmentGeneration,
                                        configuration: sourceConfigurationRevision)
        owner.holdsSidebarForUITesting = true
        summaryRequestID = owner.id
        TraceTestHooks.appendLine(owner.id.uuidString, pathKey: "TRACE_TEST_SUMMARY_PAGE_REQUESTED_PATH")
        return Task { [weak self] in
            await launchGate?.value
            guard let self, !Task.isCancelled, summaryRefreshIsCurrent(owner) else { return }
            await reloadSummaries(owner: owner)
        }
    }
    private(set) var heldSidebarSummaryIDsForTesting: [UUID] = []
    func refreshHeldSummaryForTesting(gate: Task<Void, Never>, failRead: Bool = false) async {
        guard let database else { return }
        var owner = SummaryRefreshOwner(database: database, attachment: attachmentGeneration,
                                        configuration: sourceConfigurationRevision)
        owner.sidebarGateForTesting = gate
        owner.failsSidebarForTesting = failRead
        await reloadSummaries(owner: owner)
    }
    private func checkSessionReadFailureForUITesting(pagination: Bool) throws {
        guard pagination ? failPageReadForUITesting : failListReadForUITesting else { return }
        if pagination { failPageReadForUITesting = false }
        else { failListReadForUITesting = false }
        throw DatabaseError(resultCode: .SQLITE_BUSY, message: "private-page-message",
            sql: "SELECT 'private-page-sql'", arguments: ["private-page-argument"], publicStatementArguments: true)
    }
    private var failSidebarReadForUITesting = false
    var rootSynchronizationBookkeepingGateForTesting: Task<Void, Never>?
    private(set) var rootSynchronizationBookkeepingWaitingForTesting = false
    var summarySidebarGateForTesting: Task<Void, Never>?
    private(set) var summarySidebarWaitingForTesting = false
    var sidebarSummaryRetryPendingForTesting: Bool { sidebarSummaryRetryOwner != nil || pendingSidebarSummaryRetry }
    var configuredRootsPublicationGateForTesting: Task<Void, Never>?
    private(set) var configuredRootsPublicationWaitingForTesting = false
    var transcriptRecoveryReadGateForTesting: Task<Void, Never>?
    var transcriptRecoveryStartGateForTesting: Task<Void, Never>?
    private(set) var transcriptRecoveryStartWaitingForTesting = false
    var transcriptRecoveryPublicationGateForTesting: Task<Void, Never>?
    var transcriptSettlementGateForTesting: Task<Void, Never>?
    private(set) var transcriptSettlementWaitingForTesting = false
    var transcriptSettlementPendingForTesting: Bool { transcriptSettlementTask != nil }
    var fullSummaryRefreshPendingForTesting: Bool { pendingFullSummaryRefresh != nil }
    var terminalSummaryPendingForTesting: Bool { terminalSummaryTask != nil }
    var hydrationPublicationGateForTesting: Task<Void, Never>?
    var summaryTailGateForTesting: Task<Void, Never>?
    var schedulerProgressGateForTesting: Task<Void, Never>?
    var schedulerCompletionGateForTesting: Task<Void, Never>?
    var sourceChangeAttachmentGateForTesting: Task<Void, Never>?
    var watcherPreparationGateForTesting: Task<Void, Never>?
    var watcherReadinessGateForTesting: Task<Void, Never>?
    var watcherOutcomeGateForTesting: Task<Void, Never>?
    private(set) var watcherOutcomeWaitingForTesting = false
    var failsWatcherStartForTesting = false
    var initialIndexOpenErrorForTesting: String?
    var initialDatabaseForTesting: IndexDatabase?
    var recoveryLoadErrorForTesting: Error?
    @discardableResult
    func resetIndexForTesting() -> Bool { prepareForIndexReset() }
    func beginTerminationForTesting() { terminating = true; discardStartupHandoffs(); discardRebuildRequest(); retireRebuildAdmission() }
    var rebuildSubmissionGateForTesting: Task<Void, Never>?
    var rebuildClaimGateForTesting: Task<Void, Never>?
    private var rebuildHandoffHeldForUITesting = false
    var rebuildAcknowledgmentGateForTesting: Task<Void, Never>?
    private(set) var rebuildAcknowledgmentWaitingForTesting = false
    private(set) var completedStartupHandoffsForTesting: Set<UUID> = []
    struct StartupHandoffReceipt: Codable {
        enum Phase: String, Codable { case submitted, settled }
        let handoffID: UUID
        let databaseGeneration: UUID
        let attachmentGeneration: UUID
        let configurationRevision: UInt64
        let watcherGeneration: UInt64
        let watcherAttempt: UUID
        let phase: Phase
        let rebuild: Bool
        let rebuildRequestID: UUID?
        let rebuildClaimID: UUID?
        let paths: Set<String>
        let reconciliationPaths: Set<String>
        let watermarks: [String: UInt64]
        let streamRoots: [String: Set<String>]
        let bufferedPaths: Set<String>
        let bufferedReconciliationPaths: Set<String>
        let bufferedWatermarks: [String: UInt64]
        let bufferedStreamRoots: [String: Set<String>]
        let recoveryPaths: Set<String>
        let recoveryReconciliationPaths: Set<String>
    }
    var collectsStartupHandoffsForTesting = false
    private(set) var startupHandoffReceiptsForTesting: [StartupHandoffReceipt] = []
    var startupSettlementGateForTesting: Task<Void, Never>?
    private(set) var startupSettlementWaitingForTesting: Set<UUID> = []
    private var startupSettlementHeldForUITesting = false
    private var startupActivityHeldForUITesting = false
    var startupActivityHoldConfigurationForTesting: (delay: Int, releasePath: String?)?
    var startupSubmissionRecordingGateForTesting: Task<Void, Never>?
    var startupPayloadGateForTesting: Task<Void, Never>?
    private(set) var startupSubmissionRecordingWaitingForTesting = false
    var suppressLiveWatcherIngressForTesting = TraceTestHooks.isUITesting
        && TraceTestHooks.environment["TRACE_TEST_SUPPRESS_LIVE_WATCHER_INGRESS"] == "1"
    var automaticNavigationCaptureGateForTesting: Task<Void, Never>?
    private(set) var automaticNavigationCaptureWaitingForTesting = false
    var automaticNavigationTranscriptGateForTesting: Task<Void, Never>?
    private(set) var automaticNavigationTranscriptWaitingForTesting = false
    private var retainedSearchResultForUITesting: SearchResult?
    func resetAgainForNavigationUITesting() {
        guard TraceTestHooks.isUITesting, TraceTestHooks.environment["TRACE_TEST_NAVIGATION_INTENT_CONTROL"] == "1", let scheduler else { return }
        let work = navigationWorkLedger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true))
        Task { await scheduler.request(rebuild: true, checkpointReservations: [], navigationWork: work) }
    }
    func failTargetLookupForUITesting() {
        guard TraceTestHooks.isUITesting, TraceTestHooks.environment["TRACE_TEST_NAVIGATION_INTENT_CONTROL"] == "1", let database else { return }
        Task {
            await database.failTargetResolutionForUITesting()
            await restorePendingMessageIntent(event: UUID())
        }
    }
    func retryReaderDuringIndexingForUITesting() {
        guard TraceTestHooks.isUITesting, TraceTestHooks.environment["TRACE_TEST_NAVIGATION_INTENT_CONTROL"] == "1" else { return }
        retrySelectedTranscript()
    }
    func retainSearchResultForUITesting() {
        guard TraceTestHooks.isUITesting else { return }
        retainedSearchResultForUITesting = mainSearch.results.first ?? globalSearch.results.first
    }
    func openRetainedSearchResultForUITesting() {
        guard TraceTestHooks.isUITesting, let result = retainedSearchResultForUITesting else { return }
        openSearchResult(result)
    }
    static func preferredCapturedMessageReferenceForTesting(captured: SessionNavigationReference,
            prior: SessionNavigationReference, capturedIsCurrent: Bool) -> SessionNavigationReference? {
        let token = UUID(), obsolete = UUID()
        let captured = AutomaticMessageIntent(token: capturedIsCurrent ? token : obsolete,
            reference: captured, bookmarkRevision: 17)
        let prior = AutomaticMessageIntent(token: capturedIsCurrent ? obsolete : token,
            reference: prior, bookmarkRevision: 23)
        return preferredMessageIntent([captured, prior], token: token)?.reference
    }
    var navigationWorkCountsForTesting: [String: Int] { navigationWorkLedger.countsForTesting }
    func discardNavigationCoverageCacheForTesting() { navigationCoverage = nil }
    func navigationSourceCoveredForTesting(_ reference: SessionNavigationReference) -> Bool {
        database.map { navigationSourceCovered(reference, database: $0) } ?? false
    }
    var pendingMessageIntentForTesting: Bool { pendingMessageRestore != nil }
    var pendingMessageResolutionGateForTesting: Task<Void, Never>?
    private(set) var pendingMessageResolutionWaitingForTesting = false
    func requestPendingMessageResolutionForTesting() async { await restorePendingMessageIntent(event: UUID()) }
    /// Seeds only the prerequisite for publication-reentry invariant tests.
    /// Actual SQLite lookup failure and Retry behavior have separate regressions.
    func primeCurrentTargetFailureForTesting() -> Bool {
        guard let pending = pendingMessageRestore, pendingMessageIsCurrent(pending) else { return false }
        updateTranscript { $0.targetLookupFailed = true }
        return true
    }
    var automaticNavigationRestoreGateForTesting: Task<Void, Never>?
    private(set) var automaticNavigationRestoreWaitingForTesting = false
    private(set) var automaticNavigationRestoreCompletionsForTesting = 0
    var retainedRebuildPathCountForTesting: Int { rebuildRequest?.recoveryInputs.changes.paths.count ?? 0 }
    func admitSafetyRecoveryForTesting() async -> Bool {
        var changes = SourceChanges()
        changes.reconciliationPaths = Set(watchedSourceRoots.map(\.path))
        guard let enrollment = await routeLiveSourceChanges(changes, acceptsCheckpoints: false,
            recoveryEligible: true, safety: true) else { return false }
        return await enrollment.waitForDelivery()
    }
    var rebuildResetDeliveryGateForTesting: Task<Void, Never>?
    private(set) var rebuildResetDeliveryWaitingForTesting = false
    var rebuildPreHandoffGateForTesting: Task<Void, Never>?
    private(set) var rebuildPreHandoffWaitingForTesting = false
    var rebuildHandoffGateForTesting: Task<Void, Never>?
    private(set) var rebuildHandoffWaitingForTesting = false
    private(set) var startupTestControlFailuresForTesting: [String] = []
    struct StartupActivityHold: Equatable {
        let delay: Int
        let releasePath: String
    }
    func takeStartupActivityHoldForTesting() -> StartupActivityHold? {
        guard !startupActivityHeldForUITesting else { return nil }
        let delay = startupActivityHoldConfigurationForTesting?.delay
            ?? TraceTestHooks.delayMilliseconds(for: "TRACE_TEST_STARTUP_ACTIVITY_HOLD_MS", cappedAt: 120_000)
        guard let delay else { return nil }
        startupActivityHeldForUITesting = true
        let releasePath = startupActivityHoldConfigurationForTesting.map { $0.releasePath }
            ?? TraceTestHooks.environment["TRACE_TEST_STARTUP_ACTIVITY_RELEASE_PATH"]
        guard let releasePath, !releasePath.isEmpty else {
            startupTestControlFailuresForTesting.append("Missing startup activity release path")
            TraceTestHooks.appendLine("Missing startup activity release path", pathKey: "TRACE_TEST_CONTROL_FAILURES_PATH")
            return nil
        }
        return .init(delay: delay, releasePath: releasePath)
    }
    func waitForStartupActivityHoldForTesting(_ hold: StartupActivityHold) async throws {
        try await TraceTestHooks.waitForRelease(path: hold.releasePath, timeoutMilliseconds: hold.delay)
    }

    var pendingStartupHandoffIDForTesting: UUID? { pendingStartupHandoff?.id }

    private func recordStartupHandoff(_ demand: StartupDemand, payload: StartupHandoff,
                                      buffered: SourceChanges, recovery: IndexRecoveryWork,
                                      claim: RebuildClaim?, phase: StartupHandoffReceipt.Phase) {
        guard collectsStartupHandoffsForTesting || (TraceTestHooks.isUITesting
            && TraceTestHooks.environment["TRACE_TEST_STARTUP_HANDOFF_RECEIPTS_PATH"] != nil) else { return }
        let receipt = StartupHandoffReceipt(handoffID: demand.id, databaseGeneration: demand.databaseGeneration,
            attachmentGeneration: demand.owner.watcher.owner.attachment,
            configurationRevision: demand.owner.watcher.owner.revision,
            watcherGeneration: demand.owner.watcher.generation, watcherAttempt: demand.owner.watcher.attempt,
            phase: phase, rebuild: payload.rebuild,
            rebuildRequestID: payload.rebuild ? claim?.admission.requestID : nil,
            rebuildClaimID: payload.rebuild ? claim?.id : nil,
            paths: payload.paths, reconciliationPaths: payload.reconciliationPaths,
            watermarks: payload.watermarks, streamRoots: payload.streamRoots,
            bufferedPaths: buffered.paths, bufferedReconciliationPaths: buffered.reconciliationPaths,
            bufferedWatermarks: buffered.watermarks, bufferedStreamRoots: buffered.streamRoots,
            recoveryPaths: recovery.filePaths, recoveryReconciliationPaths: recovery.reconciliationPaths)
        if collectsStartupHandoffsForTesting { startupHandoffReceiptsForTesting.append(receipt) }
        if TraceTestHooks.isUITesting,
           TraceTestHooks.environment["TRACE_TEST_STARTUP_HANDOFF_RECEIPTS_PATH"] != nil,
           let data = try? JSONEncoder().encode(receipt), let line = String(data: data, encoding: .utf8) {
            TraceTestHooks.appendLine(line, pathKey: "TRACE_TEST_STARTUP_HANDOFF_RECEIPTS_PATH")
        }
    }
    var startupHandoffIDForTesting: UUID? { startupHandoff?.id }
    struct StartupReceiptScope {
        let database: UUID
        let attachment: UUID
        let configuration: UInt64
        var watcherAttempt: UUID?
    }
    enum StartupEvidenceError: Error { case collectionDisabled }
    func startupReceiptScopeForTesting(watcherAttempt: UUID? = nil) -> StartupReceiptScope {
        .init(database: usageDatabaseGeneration, attachment: attachmentGeneration, configuration: sourceConfigurationRevision, watcherAttempt: watcherAttempt)
    }
    func startupSubmissionsForTesting(in scope: StartupReceiptScope) throws -> [StartupHandoffReceipt] {
        guard collectsStartupHandoffsForTesting else { throw StartupEvidenceError.collectionDisabled }
        return startupHandoffReceiptsForTesting.filter {
            $0.phase == .submitted && $0.databaseGeneration == scope.database
                && $0.attachmentGeneration == scope.attachment && $0.configurationRevision == scope.configuration
                && (scope.watcherAttempt == nil || $0.watcherAttempt == scope.watcherAttempt)
        }
    }
    func startReadyStartupForTesting(sources: [any SessionSource]) {
        guard let receipt = watcherStartup?.receipt else { return }
        startIndexing(sources: sources, receipt: receipt)
    }
    func captureReadyStartupForTesting(sources: [any SessionSource]) -> (() -> Void)? {
        guard let receipt = watcherStartup?.receipt, watcherReadyIsCurrent(receipt) else { return nil }
        return { [weak self] in self?.startIndexing(sources: sources, receipt: receipt) }
    }
    func queueRebuildForTesting() {
        guard let database else { return }
        rebuildRequest = RebuildRequest(database: database)
    }
    var hasExplicitRebuildGateForTesting: Bool { rebuildClaimGateForTesting != nil }
    private(set) var rebuildClaimWaitingForTesting = false
    var watcherStartupPendingForTesting: Bool { watcherStartupPending }
    var bufferedWorkHasCurrentDatabaseForTesting: Bool { bufferedSourceWork.database === database }
    func queueStartupRecoveryForTesting(_ work: IndexRecoveryWork) { pendingStartupRecovery = work }
    func queueStartupWorkForTesting(_ changes: SourceChanges, recovery: IndexRecoveryWork = .init()) {
        bufferedSourceChanges.merge(changes)
        pendingStartupRecovery = .init(filePaths: pendingStartupRecovery.filePaths.union(recovery.filePaths),
            reconciliationPaths: pendingStartupRecovery.reconciliationPaths.union(recovery.reconciliationPaths))
    }
    func bufferSourceChangesForTesting(_ changes: SourceChanges) async {
        await routeSourceChanges(changes, acceptsCheckpoints: true)
    }
    func bufferOrdinaryWorkForTesting(_ changes: SourceChanges, safety: Bool,
        completion: @escaping @Sendable () -> Void) async -> Task<Bool, Never> {
        let delivery = RecoveryEnrollment()
        await routeSourceChanges(changes, acceptsCheckpoints: true, completion: completion,
            delivery: delivery, safety: safety)
        return Task { await delivery.waitForDelivery() }
    }
    private(set) var pendingMessageIndexingDemandForTesting: UInt64 = 0
    var sourcePreparationGateForTesting: Task<Void, Never>?
    private(set) var sourcePreparationWaitingForTesting = false
    var checkpointReadGateForTesting: Task<Void, Never>?
    private(set) var checkpointReadWaitingForTesting = false
    func capturedBookmarkCleanupForTesting(_ id: Int64) -> () -> Void {
        let slot = bookmarkSlots[id], owner = database
        return { [weak self] in
            guard let self, let owner, self.database === owner, !self.terminating else { return }
            self.removeObsoleteBookmark(id, captured: slot, database: owner)
        }
    }
    func bookmarkIntentForTesting(_ reference: SessionNavigationReference?) -> TranscriptBookmark? {
        reference.flatMap { bookmarkIntents[$0.unanchored]?.bookmark }
    }
    func restoreBookmarkSlotForTesting(_ session: SessionSummary, bookmark: TranscriptBookmark) {
        storeBookmark(session.id, bookmark, reference: session.navigationReference, generation: session.contentGeneration)
    }
    var pendingBookmarkResolutionGateForTesting: Task<Void, Never>?
    private(set) var pendingBookmarkResolutionWaitingForTesting = false
    var pendingBookmarkCountForTesting: Int { pendingResetBookmarks?.references.count ?? 0 }
    var unavailableCheckpointStreamsForTesting: Set<String> { unavailableCheckpointStreams }
    func checkpointStreamForTesting(root: URL) -> String {
        watcherGroupingPolicy.groupIdentifier(for: root, volumeIdentifier: Self.volumeIdentifier(for: root))
    }
    var checkpointReadFailureForTesting: ((Int32?, Int32?) -> Void)?
    var checkpointLedgerForTesting: IndexCheckpointLedger { checkpointLedger }
    var copyReadGateForTesting: Task<Void, Never>?
    private(set) var copyReadWaitingForTesting = false
    private(set) var copyReadFinishedForTesting = false
    var pageBeforeReadGateForTesting: Task<Void, Never>?
    private(set) var pageBeforeReadWaitingForTesting = false
    var rebuildAdmissionIDForTesting: UUID? { rebuildAdmission?.id }
    var rebuildClaimedForTesting: Bool { rebuildRequest?.claimant != nil }
    var rebuildRequestIDForTesting: UUID? { rebuildRequest?.id }
    var rebuildAcceptedForTesting: Bool { rebuildAcceptedByCurrentScheduler }
    var bufferedStartupInputsForTesting: SourceChanges { bufferedSourceChanges }
    var sourceChangeSubmissionCountForTesting: Int?
    var rebuildRecoveryPathsForTesting: Set<String> { rebuildRequest?.recoveryInputs.changes.paths ?? [] }
    func closedSourceIngressObservationForTesting(database: IndexDatabase) -> @Sendable () async -> (queued: Int, pending: Bool, paths: Int, delivering: Bool) {
        let mailbox = makeSourceIngress(database: database, generation: watcherGeneration,
            kind: .metadata, rootsByAgent: watcherRootsByAgent, unavailableStreams: [])
        let observe = mailbox.observationForTesting(); mailbox.close(); return observe
    }
    private weak var currentMetadataIngressForTesting: SourceIngressMailbox?
    func enqueueCurrentMetadataForTesting(_ changes: SourceChanges) -> Bool {
        guard let mailbox = currentMetadataIngressForTesting else { return false }
        mailbox.enqueue(changes); return true
    }
    var sourceIngressAfterTransferGateForTesting: Task<Void, Never>?
    private(set) var sourceIngressAfterTransferWaitingForTesting = false
    var sourceIngressTransfersForTesting: [SourceIngressMailbox.Transfer]?
    enum SourceIngressTestError: Error { case unavailableDatabase, timedOut, missingDelivery }
    var sourceIngressTerminalGateForTesting: Task<Void, Never>?
    private(set) var sourceIngressTerminalWaitingForTesting = false
    func deliverSourceChangesForTesting(_ changes: SourceChanges, safety: Bool = false,
                                        metadata: Bool = false, diagnostics: [String]? = nil,
                                        respectSuppression: Bool = false,
                                        timeout: Duration = .seconds(10)) async throws -> SourceIngressMailbox.Transfer {
        guard let database else { throw SourceIngressTestError.unavailableDatabase }
        try Task.checkCancellation()
        if sourceIngressTransfersForTesting == nil { sourceIngressTransfersForTesting = [] }
        var terminal: Result<SourceIngressMailbox.Transfer, Error>?
        let (events, completion) = AsyncThrowingStream<SourceIngressMailbox.Transfer, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        func finish(_ result: Result<SourceIngressMailbox.Transfer, Error>) {
            guard terminal == nil else { return }
            terminal = result
            switch result {
            case .success(let outcome): completion.yield(outcome); completion.finish()
            case .failure(let error): completion.finish(throwing: error)
            }
        }
        let mailbox = makeSourceIngress(database: database, generation: watcherGeneration,
            kind: metadata ? .metadata : .transcript(safety: safety), rootsByAgent: watcherRootsByAgent,
            unavailableStreams: unavailableCheckpointStreams, testingInjection: !respectSuppression,
            observe: { delivery, outcome in
                if outcome != .ordinaryTransferred || delivery.endsBoundary { finish(.success(outcome)) }
            })
        sourceIngressMailboxes.append(mailbox)
        defer { mailbox.close(); sourceIngressMailboxes.removeAll { $0 === mailbox }; completion.finish() }
        mailbox.enqueue(changes, diagnostics: diagnostics)
        let deadline = Task {
            do { try await Task.sleep(for: timeout) }
            catch { return }
            finish(.failure(SourceIngressTestError.timedOut))
        }
        defer { deadline.cancel() }
        do {
            for try await _ in events {
                if let gate = sourceIngressTerminalGateForTesting {
                    sourceIngressTerminalWaitingForTesting = true
                    await gate.value
                    sourceIngressTerminalWaitingForTesting = false
                }
                if let terminal { return try terminal.get() }
            }
        } catch {
            if let terminal { return try terminal.get() }
            throw error
        }
        if let terminal { return try terminal.get() }
        try Task.checkCancellation()
        throw SourceIngressTestError.missingDelivery
    }

    var explicitRebuildGateOpenForTesting: Bool? { rebuildRequest?.explicitGate?.open }
    private(set) var completedRebuildSubmissionsForTesting: Set<UUID> = []
    var rebuildSubmissionWaitingForTesting: Bool { rebuildAdmission?.waitingForSubmission == true }
    private(set) var admissionWaitingPassesForTesting: Set<UUID> = []
    private(set) var schedulerProgressPassForTesting: UUID?
    func receiveProgress(_ update: IndexProgress) async {
        guard let database else { return }
        await acceptSchedulerProgress(update, database: database, generation: attachmentGeneration)
    }
    var sidebarDataGenerationForTesting: UUID { sidebarDataGeneration }

    var workflowGenerationForTesting: UUID { indexWorkflow.generation }
    var usageRecoveryEventForTesting: UInt64 { usageRecoverySequence }
    var activeWatcherCountForTesting: Int { watchers.count }
    var metadataWatcherAttachedForTesting: Bool { metadataWatcher != nil }
    var safetyVerificationActiveForTesting: Bool { safetyVerificationTask != nil }
    private(set) var watcherPreparationWaitingForTesting = false
    private(set) var watcherReadinessWaitingForTesting = false
    private(set) var watcherStartCountForTesting = 0
    var watcherReadyForTesting: Bool { watcherStartup?.ready == true }
    var watcherRequiresRootReconciliationForTesting: Bool { watcherStartup?.forceRootReconciliation == true }
    var watcherGenerationForTesting: UInt64 { watcherGeneration }
    var startupReconciliationPathsForTesting: Set<String> { startupReconciliationPaths }
    struct WatcherRestartOutcome: Codable, Sendable {
        enum Phase: String, Codable, Sendable { case started, deferred, superseded, aborted }
        let invocation: UUID
        let attachment: UUID
        let configuration: UInt64
        var watcherAttempt: UUID?
        var watcherGeneration: UInt64?
        var phase: Phase = .aborted
        var reason: String? = "Restart did not reach watcher configuration"
    }
    private(set) var watcherRestartOutcomesForTesting: [WatcherRestartOutcome] = []
    private func recordWatcherRestartOutcome(_ outcome: WatcherRestartOutcome) {
        if collectsStartupHandoffsForTesting { watcherRestartOutcomesForTesting.append(outcome) }
        if TraceTestHooks.isUITesting,
           TraceTestHooks.environment["TRACE_TEST_WATCHER_RESTART_COMPLETED_PATH"] != nil,
           let data = try? JSONEncoder().encode(outcome), let line = String(data: data, encoding: .utf8) {
            TraceTestHooks.appendLine(line, pathKey: "TRACE_TEST_WATCHER_RESTART_COMPLETED_PATH")
        }
    }
    @discardableResult
    func restartStartupWatchersForUITesting() -> UUID {
        let invocation = UUID(), attachment = attachmentGeneration, revision = sourceConfigurationRevision
        Task { [weak self] in
            guard let self else { return }
            var outcome = WatcherRestartOutcome(invocation: invocation, attachment: attachment, configuration: revision)
            defer { recordWatcherRestartOutcome(outcome) }
            guard !terminating else { outcome.reason = "Terminating"; return }
            let sources = await makeSources()
            guard revision == sourceConfigurationRevision, attachment == attachmentGeneration,
                  !terminating else { outcome.reason = "Owner changed before watcher configuration"; return }
            let result: WatcherStartOutcome
            if settings.onboardingComplete, let database {
                result = await startReplacementWatchers(sources,
                    owner: .init(database: database, attachment: attachment, revision: revision),
                    forceRootReconciliation: true)
            } else {
                result = await startWatching(sources, forceRootReconciliation: true)
            }
            guard revision == sourceConfigurationRevision, attachment == attachmentGeneration,
                  !terminating else { outcome.phase = .superseded; outcome.reason = "Owner replaced"; return }
            switch result {
            case .started(let receipt):
                guard watcherReadyIsCurrent(receipt) else { outcome.phase = .superseded; outcome.reason = "Owner replaced"; return }
                startIndexing(sources: sources, receipt: receipt)
                guard watcherReadyIsCurrent(receipt) else { outcome.phase = .superseded; outcome.reason = "Owner replaced"; return }
                outcome.phase = .started
                outcome.watcherAttempt = receipt.attempt; outcome.watcherGeneration = receipt.generation
            case .deferredByOnboarding(let receipt):
                settleDeferredWatcherStartup(receipt: receipt)
                guard watcherDeferralIsCurrent(receipt) else { outcome.phase = .superseded; outcome.reason = "Owner replaced"; return }
                outcome.phase = .deferred
                outcome.watcherAttempt = receipt.attempt; outcome.watcherGeneration = receipt.generation
            case .superseded: outcome.phase = .superseded; outcome.reason = "Owner replaced"
            }
            if outcome.phase != .superseded { outcome.reason = nil }
        }
        return invocation
    }
    func restartWatchingForTesting(_ sources: [any SessionSource], force: Bool = true) async -> Bool {
        guard !terminating, let database else { return false }
        guard settings.onboardingComplete else { return await startWatchingForTesting(sources, force: force) }
        let outcome = await startReplacementWatchers(sources,
            owner: .init(database: database, attachment: attachmentGeneration, revision: sourceConfigurationRevision),
            forceRootReconciliation: force)
        guard case .started(let receipt) = outcome else { return false }
        return watcherReadyIsCurrent(receipt)
    }
    func startWatchingForTesting(_ sources: [any SessionSource], force: Bool = false) async -> Bool {
        switch await startWatching(sources, forceRootReconciliation: force) {
        case .started(let receipt): return watcherReadyIsCurrent(receipt)
        case .deferredByOnboarding(let receipt): settleDeferredSourceReload(receipt: receipt); return false
        case .superseded: return false
        }
    }
    private(set) var schedulerProgressWaitingForTesting = false
    private(set) var schedulerCompletionWaitingForTesting = false
    private(set) var sourceChangeAttachmentWaitingForTesting = false
    var schedulerForTesting: IndexScheduler? { scheduler }
    var coordinatorForTesting: IndexCoordinator? { coordinator }
    var databaseForTesting: IndexDatabase? { database }
    var pendingDatabaseForTesting: IndexDatabase? { pendingAttachment?.database }
    var pendingAttachmentTokenForTesting: UUID? { pendingAttachment?.token }
    var indexingPassActiveForTesting: Bool { indexingPassActive }
    var activeIndexPassIDForTesting: UUID? { indexWorkflow.activePassID }
    var pendingRebuildForTesting: Bool { pendingRebuild }
    private(set) var rebuildSubmissionCountForTesting = 0
    var sourceReloadSourcesForTesting: [any SessionSource]?
    var failSourceConfigurationForTesting = false
    var transcriptCopyForTesting: ((String) -> Void)?
    var isTerminatingForTesting: Bool { terminating }
    var transcriptRecoveryPendingForTesting: Bool { transcriptRecoveryTask != nil }
    func failSelectedTranscriptForTesting(_ error: String) {
        guard let database, let sessionID = selectedSessionID else { return }
        scheduleTranscriptRecovery(error: error, database: database, sessionID: sessionID, request: sessionRequestID)
    }
    func setPublishedProgressForTesting(_ update: IndexProgress) { publishProgress(update) }
    private(set) var selectionTranscriptReadWaitingForTesting = false
    private(set) var selectionTranscriptWaitingForTesting = false
    private(set) var summaryTranscriptWaitingForTesting = false
    private(set) var missingSummarySelectionReadWaitingForTesting = false
    private(set) var transcriptRecoveryReadWaitingForTesting = false
    private(set) var transcriptRecoveryPublicationWaitingForTesting = false
    private(set) var hydrationPublicationWaitingForTesting = false
    private(set) var summaryTailWaitingForTesting = false
    private var sessionPageReadGateForTesting: Task<Void, Never>?
    func gateSessionPagesForTesting(_ gate: Task<Void, Never>?) { sessionPageReadGateForTesting = gate }
    #endif

    func start() {
        guard !started else { return }
        started = true
        if TraceTestHooks.isUITesting, let error = TraceTestHooks.environment["TRACE_TEST_SEED_STARTUP_ERROR"] {
            startupError = error
        }
        Task {
            do {
                try await diagnostics.markLaunchStarted()
                #if DEBUG
                if let error = initialIndexOpenErrorForTesting { throw SessionSourceError.unreadableFile(error) }
                #endif
                if TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_INDEX_OPEN_ONCE") {
                    throw SessionSourceError.unreadableFile("Synthetic index startup failure")
                }
                let isolatedURL = TraceRuntime.testDirectory?.appendingPathComponent("index.sqlite")
                #if DEBUG
                let injectedDatabase = initialDatabaseForTesting
                #else
                let injectedDatabase: IndexDatabase? = nil
                #endif
                let database = try await Task.detached(priority: .userInitiated) {
                    if let injectedDatabase { return injectedDatabase }
                    if isolatedURL != nil,
                       let delay = TraceTestHooks.delayMilliseconds(
                        for: "TRACE_TEST_INDEX_OPEN_DELAY_MS", cappedAt: 5_000
                       ) {
                        try await Task.sleep(for: .milliseconds(delay))
                    }
                    let url = try isolatedURL ?? IndexDatabase.defaultURL()
                    return try IndexDatabase(url: url)
                }.value
                guard installDatabase(database) else { return }
                if database.contentWasResetOnOpen { prepareForIndexReset() }
                var sources: [any SessionSource] = []
                var configuredRevision = sourceConfigurationRevision
                while true {
                    let revision = sourceConfigurationRevision
                    let latestSources = await makeSources()
                    guard revision == sourceConfigurationRevision else { continue }
                    _ = try await synchronizeConfiguredRoots(latestSources.flatMap(\.roots),
                        database: database, configuration: revision)
                    guard revision == sourceConfigurationRevision else { continue }
                    var recovery = IndexRecoveryWork()
                    var recoveryLoadError: Error?
                    do {
                        if let delay = TraceTestHooks.delayMilliseconds(
                            for: "TRACE_TEST_RECOVERY_LOAD_DELAY_MS", cappedAt: 5_000
                        ) {
                            TraceTestHooks.touch(pathKey: "TRACE_TEST_RECOVERY_LOAD_STARTED_PATH")
                            try await Task.sleep(for: .milliseconds(delay))
                        }
                        if TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_RECOVERY_LOAD_ONCE") {
                            throw SessionSourceError.unreadableFile("synthetic recovery metadata")
                        }
                        #if DEBUG
                        if let error = recoveryLoadErrorForTesting { recoveryLoadErrorForTesting = nil; throw error }
                        #endif
                        recovery = try await database.unresolvedRecoveryWork()
                        if let delay = TraceTestHooks.delayMilliseconds(
                            for: "TRACE_TEST_RECOVERY_LOADED_DELAY_MS", cappedAt: 10_000,
                            marker: .touch(pathKey: "TRACE_TEST_RECOVERY_LOADED_PATH")
                        ) {
                            try await Task.sleep(for: .milliseconds(delay))
                        }
                    } catch {
                        recoveryLoadError = error
                    }
                    guard revision == sourceConfigurationRevision else { continue }
                    if let delay = TraceTestHooks.delayMilliseconds(
                        for: "TRACE_TEST_FAILURE_COUNTS_HOLD_MS", cappedAt: 30_000,
                        marker: .touch(pathKey: "TRACE_TEST_FAILURE_COUNTS_STARTED_PATH")
                    ) {
                        try await TraceTestHooks.waitForRelease(
                            pathKey: "TRACE_TEST_FAILURE_COUNTS_RELEASE_PATH",
                            timeoutMilliseconds: delay
                        )
                    }
                    let counts = try? await database.unresolvedSourceFailureCounts()
                    guard revision == sourceConfigurationRevision else { continue }
                    sources = latestSources
                    configuredRevision = revision
                    if let counts {
                        progress.unresolvedFailedFiles = counts.fileFailures
                        progress.unresolvedDiscoveryFailures = counts.discoveryFailures
                    }
                    if let recoveryLoadError {
                        startupError = "Could not load pending index recovery; a safe root scan was queued. " + indexErrorMessage(recoveryLoadError)
                        pendingStartupRecovery = .init(
                            reconciliationPaths: Set(
                                sources.flatMap(\.roots).map { $0.scanURL.path }
                            )
                        )
                    } else {
                        pendingStartupRecovery = recovery
                    }
                    break
                }
                let coordinator = IndexCoordinator(database: database, sources: sources, clock: clock)
                guard await attach(database: database, coordinator: coordinator,
                                   configurationRevision: configuredRevision) else { return }
                timeZoneObserver = NotificationCenter.default.addObserver(
                    forName: Notification.Name.NSSystemTimeZoneDidChange,
                    object: nil, queue: .main
                ) { [weak self] _ in
                    tzset()
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.refreshCompletedUsage(repairIfDirty: true)
                    }
                }
                loadPricing()
                await reloadSummaries(loadCosts: false, sidebarReadContext: .startup)
                await loadCachedUsageAtStartup()
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_STARTUP_FINALIZATION_DELAY_MS", cappedAt: 120_000,
                    marker: .touch(pathKey: "TRACE_TEST_STARTUP_FINALIZATION_PATH")
                ) {
                    try await TraceTestHooks.waitForRelease(
                        pathKey: "TRACE_TEST_STARTUP_FINALIZATION_RELEASE_PATH",
                        timeoutMilliseconds: delay
                    )
                }
                #if DEBUG
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_STARTUP_POST_RELEASE_HOLD_MS", cappedAt: 30_000,
                    marker: .touch(pathKey: "TRACE_TEST_STARTUP_POST_RELEASE_STARTED_PATH")) {
                    try await TraceTestHooks.waitForRelease(
                        pathKey: "TRACE_TEST_STARTUP_POST_RELEASE_RELEASE_PATH", timeoutMilliseconds: delay)
                }
                #endif
                guard configuredRevision == sourceConfigurationRevision else { return }
                startupSetupComplete = true
                if settings.onboardingComplete {
                    guard case .started(let owner) = await startWatching(sources),
                          watcherReadyIsCurrent(owner) else { return }
                    guard configuredRevision == sourceConfigurationRevision else { return }
                    if ProcessInfo.processInfo.arguments.contains("--index-smoke"), TraceRuntime.testDirectory != nil {
                        await scheduler?.request(reconcile: true, scope: settings.indexScope)
                        await scheduler?.waitUntilIdle()
                        let snapshot = try await database.statistics()
                        let report: [String: Any] = ["messages": snapshot.messageCount, "sessions": snapshot.sessionCount,
                            "indexedFiles": progress.indexedFiles, "unchangedFiles": progress.unchangedFiles,
                            "failedFiles": progress.failedFiles, "phase": progress.phase.rawValue, "pricingLoaded": pricing != nil]
                        let data = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
                        FileHandle.standardOutput.write(data + Data("\n".utf8))
                        await prepareToTerminate()
                        exit(progress.phase == .complete && progress.failedFiles == 0 ? 0 : 1)
                    } else {
                        Task { [weak self] in
                            guard let self else { return }
                            self.startIndexing(sources: sources, receipt: owner)
                        }
                    }
                } else {
                    Task { [weak self] in
                        guard let self else { return }
                        if !self.settings.onboardingComplete {
                            await self.refreshStartupUsage()
                        }
                    }
                }
            } catch {
                guard !terminating, coordinator == nil else { return }
                let message = indexErrorMessage(error)
                initialAttachmentFailure = message
                startupError = message
                progress = .init(phase: .failed, error: message)
            }
        }
    }

    func completeOnboarding(enableLoginItem: Bool) {
        do {
            if TraceRuntime.testDirectory == nil { try settings.setLaunchAtLogin(enableLoginItem) }
        } catch {
            startupError = "Could not update the login item: \(error.localizedDescription)"
        }
        settings.onboardingComplete = true
        if startupSetupComplete, coordinator != nil {
            Task { [weak self] in
                guard let self else { return }
                let revision = self.sourceConfigurationRevision
                let sources = await self.makeSources()
                guard revision == self.sourceConfigurationRevision else { return }
                guard case .started(let owner) = await self.startWatching(sources),
                      self.watcherReadyIsCurrent(owner) else { return }
                guard revision == self.sourceConfigurationRevision else { return }
                self.startIndexing(sources: sources, receipt: owner)
            }
        }
    }

    private func makeScheduler(_ coordinator: IndexCoordinator, database: IndexDatabase,
                               generation: UUID) -> IndexScheduler {
        IndexScheduler(
            coordinator: coordinator, scope: settings.indexScope,
            progress: { [weak self] update in
                await self?.receiveSchedulerProgress(update, database: database, generation: generation)
            },
            clock: clock,
            didSatisfySafetyReconciliation: { [weak self] in
                guard await self?.attachmentIsCurrent(database: database, generation: generation) == true else { return }
                try? await database.markSafetyReconciliationComplete()
            },
            checkpointLedger: checkpointLedger,
            didCompleteCheckpoints: { [weak self] updates in
                await self?.completeQualifiedCheckpoint(updates, database: database)
            },
            didChangePausedCheckpointStreams: { [weak self] streams in
                await self?.publishPausedCheckpointStreams(streams, database: database, generation: generation)
            }
        )
    }

    private func publishPausedCheckpointStreams(_ streams: Set<String>, database: IndexDatabase, generation: UUID) {
        guard attachmentIsCurrent(database: database, generation: generation) else { return }
        ModelPublicationBatch.perform {
            schedulerPausedCheckpointStreams = streams
            updateMonitoringWarnings()
        }
    }

    private func attachmentIsCurrent(database: IndexDatabase, generation: UUID) -> Bool {
        !terminating && self.database === database && attachmentGeneration == generation
    }

    private func receiveSchedulerProgress(_ update: IndexProgress, database: IndexDatabase,
                                          generation: UUID) async {
        guard !Task.isCancelled, attachmentIsCurrent(database: database, generation: generation) else { return }
        #if DEBUG
        schedulerProgressPassForTesting = update.passID
        if let gate = schedulerProgressGateForTesting {
            schedulerProgressWaitingForTesting = true
            await gate.value
            schedulerProgressWaitingForTesting = false
        }
        if update.activity == .rebuild, update.phase == .discovering,
           let delay = TraceTestHooks.delayMilliseconds(
               for: "TRACE_TEST_REBUILD_PROGRESS_HOLD_MS", cappedAt: 120_000,
               marker: .touch(pathKey: "TRACE_TEST_REBUILD_PROGRESS_STARTED_PATH")) {
            try? await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_REBUILD_PROGRESS_RELEASE_PATH",
                                                  timeoutMilliseconds: delay)
        }
        #endif
        guard !Task.isCancelled, attachmentIsCurrent(database: database, generation: generation) else { return }
        await acceptSchedulerProgress(update, database: database, generation: generation)
    }

    private func acceptSchedulerProgress(_ update: IndexProgress, database: IndexDatabase, generation: UUID) async {
        while let receipt = rebuildAdmission, !receipt.open {
            guard !Task.isCancelled, attachmentIsCurrent(database: database, generation: generation) else { return }
            #if DEBUG
            admissionWaitingPassesForTesting.insert(update.passID)
            #endif
            await receipt.wait()
            #if DEBUG
            admissionWaitingPassesForTesting.remove(update.passID)
            #endif
        }
        guard !Task.isCancelled, attachmentIsCurrent(database: database, generation: generation) else { return }
        if update.phase == .complete, let coverage = update.navigationCoverage,
           coverage.contentGeneration == database.contentGeneration, let owner = schedulerScopeEnrollment,
           owner.attachment == generation {
            owner.committed = coverage.scope
            if owner.transition == coverage.scope { owner.work = []; owner.transition = nil; owner.resetOwner = nil }
        }
        await receiveAdmittedProgress(update)
    }

    private func completeQualifiedCheckpoint(_ updates: [String: IndexEventCheckpoint], database: IndexDatabase) async {
        #if DEBUG
        if let gate = schedulerCompletionGateForTesting {
            schedulerCompletionWaitingForTesting = true
            await gate.value
            schedulerCompletionWaitingForTesting = false
        }
        #endif
        guard !terminating, self.database === database,
              pendingAttachment == nil || pendingAttachment?.database === database else { return }
        try? await database.saveQualifiedEventCheckpoints(updates)
    }

    /// Installs an already-open index after retiring displaced producers.
    @discardableResult
    func attach(database: IndexDatabase, coordinator: IndexCoordinator,
                configurationRevision: UInt64? = nil) async -> Bool {
        guard !terminating, !Task.isCancelled,
              configurationRevision == nil || configurationRevision == sourceConfigurationRevision else { return false }
        if pendingAttachment == nil, self.database === database, self.coordinator === coordinator,
           scheduler != nil { return true }
        if configurationRevision == nil, self.coordinator != nil || pendingAttachment != nil {
            sourceConfigurationRevision &+= 1
            sourceChangeTask?.cancel()
            sourceChangeTask = nil
        }
        let pending = beginAttachment(database: database, intent: .installation)
        return await finishAttachment(pending, coordinator: coordinator)
    }

    private func beginAttachment(database: IndexDatabase, intent: AttachmentIntent) -> PendingAttachment {
        ModelPublicationBatch.perform {
            discardStartupHandoffs()
            invalidateTranscriptSettlement()
            invalidateTerminalSummaryRefresh()
            retireRebuildForReplacement()
            let alreadyRetiring = pendingAttachment != nil
            let inheritedRootRefresh = pendingAttachment.flatMap { $0.database === database ? $0.rootRefresh : nil }
            let pending = PendingAttachment(database: database, configurationRevision: sourceConfigurationRevision,
                                            intent: intent, rootRefresh: inheritedRootRefresh,
                                            usageEvent: newUsageRecoveryEvent())
            pendingAttachment = pending
            resetSidebarSummaryRecovery(clearFailure: false)
            if case .failed(let error) = sourceReloadRecovery { sourceReloadRecovery = .retrying(error) }
            // Fence producers immediately, but keep the installed read dependencies usable.
            attachmentGeneration = UUID()
            incrementalProgressTask?.cancel()
            incrementalProgressTask = nil
            pendingIncrementalProgress = nil
            incrementalProgressVisible = false
            summaryRequestID = UUID()
            invalidateUsageSnapshot()
            if !alreadyRetiring, coordinator != nil { invalidateWatchers() }
            if let previousScheduler = scheduler {
                scheduler = nil
                let previousTeardown = schedulerTeardownTask
                schedulerTeardownTask = Task {
                    await previousTeardown?.value
                    await previousScheduler.stop()
                }
            }
            sourceReloadActivation = intent == .sourceReload
                ? WatcherOwner(database: database, attachment: pending.token, revision: pending.configurationRevision) : nil
            reconcileUsageWork()
            return pending
        }
    }

    private func pendingAttachmentIsCurrent(_ pending: PendingAttachment) -> Bool {
        !terminating && pendingAttachment?.token == pending.token
            && pending.configurationRevision == sourceConfigurationRevision
    }

    private func waitForAttachmentRetirement(_ pending: PendingAttachment) async -> Bool {
        await schedulerTeardownTask?.value
        guard pendingAttachmentIsCurrent(pending) else { return false }
        guard !Task.isCancelled else {
            failAttachment(pending, phase: .cancelled)
            return false
        }
        return true
    }

    private func failAttachment(_ pending: PendingAttachment, phase: IndexProgress.Phase = .failed,
                                error: String? = nil) {
        guard pendingAttachmentIsCurrent(pending) else { return }
        let error = error.map { message in
            pending.intent == .sourceReload && pendingRebuild && rebuildRequest?.reset.isCommitted != true
                ? message + "\nThe queued index rebuild was cancelled. Retry resumes updates without rebuilding. Choose Rebuild Index again to rebuild."
                : message
        }
        ModelPublicationBatch.perform {
            retireRebuildAdmission()
            sourceReloadActivation = nil
            if coordinator == nil, phase == .failed, let error { initialAttachmentFailure = error }
            if pending.intent == .sourceReload, let error {
                sourceReloadRecovery = .failed(error)
            } else if let previousError = sourceReloadRecovery.error {
                sourceReloadRecovery = .failed(previousError)
            }
            pendingAttachment = nil
            discardRebuildRequest()
            indexWorkflow = .init()
            progress.phase = phase
            progress.error = error
            if let error {
                startupError = error
                if pending.intent == .sourceReload { sourceReloadAlertError = error }
            }
            reconcileUsageWork(event: pending.usageEvent)
            settleTranscriptFeedback()
        }
    }

    private func finishAttachment(_ pending: PendingAttachment, coordinator: IndexCoordinator) async -> Bool {
        guard await waitForAttachmentRetirement(pending) else { return false }
        fulfillCommittedRebuild()
        let database = pending.database
        let sameDatabase = self.database === database
        let committedScope: IndexScope
        do {
            if sameDatabase { committedScope = database.committedIndexScope }
            else { committedScope = try await database.storedIndexScope() }
        }
        catch {
            failAttachment(pending, error: indexErrorMessage(error, sourceReload: pending.intent == .sourceReload,
                                                            prefix: "Could not load index scope: "))
            return false
        }
        var counts = SourceFailureCounts(fileFailures: progress.unresolvedFailedFiles,
                                         discoveryFailures: progress.unresolvedDiscoveryFailures)
        if !sameDatabase {
            do { counts = try await database.unresolvedSourceFailureCounts() }
            catch {
                failAttachment(pending, error: indexErrorMessage(error, sourceReload: pending.intent == .sourceReload,
                                                                prefix: "Could not load source failures: "))
                return false
            }
        }
        guard pendingAttachmentIsCurrent(pending), !Task.isCancelled else {
            if Task.isCancelled { failAttachment(pending, phase: .cancelled) }
            return false
        }
        let installed = ModelPublicationBatch.perform { () -> Bool in
            // No suspension during the commit: all readers switch databases together.
            let rootRefresh = pendingAttachment?.rootRefresh
            guard installDatabase(database) else {
                failAttachment(pending, phase: .cancelled)
                return false
            }
            if let rootRefresh {
                pendingRootSummaryRefresh = rootRefresh
                if rootRefresh.usage { registerUsageDemand(repair: true, urgency: .immediate) }
            }
            if sameDatabase, pending.intent == .sourceReload {
                indexWorkflow.retireActivePass()
            } else {
                indexWorkflow = .init()
                progress = .init(phase: .waiting)
                progress.unresolvedFailedFiles = counts.fileFailures
                progress.unresolvedDiscoveryFailures = counts.discoveryFailures
            }
            attachmentGeneration = pending.token
            schedulerTeardownTask = nil
            self.coordinator = coordinator
            globalSearch.attach(database: database, coordinator: coordinator, diagnostics: diagnostics)
            mainSearch.attach(database: database, coordinator: coordinator, diagnostics: diagnostics)
            schedulerScopeEnrollment = .init(attachment: pending.token, committed: committedScope, accepted: settings.indexScope)
            scheduler = makeScheduler(coordinator, database: database, generation: pending.token)
            pendingAttachment = nil
            if pending.intent == .installation { sourceReloadRecovery = .normal }
            if let ownedError = sourceReloadAlertError, startupError == ownedError {
                startupError = nil
            }
            installedUsageEvent = pending.usageEvent
            if pending.intent == .sourceReload { summaryReadFailures[.sourceReload] = nil }
            if !sameDatabase, costsError != nil { costsError = nil }
            reconcileUsageWork(event: pending.usageEvent)
            initialAttachmentFailure = nil
            if !rebuildAttachmentReady { rebuildAttachmentReady = true }
            if pending.intent == .installation, pendingRebuild { reconcileIndexHandoffs() }
            settleTranscriptFeedback()
            return true
        }
        return installed && !terminating && self.database === database && self.coordinator === coordinator
            && attachmentGeneration == pending.token && pendingAttachment == nil
    }

    private func installDatabase(_ database: IndexDatabase) -> Bool {
        guard !terminating else { return false }
        guard self.database !== database else { return true }
        ModelPublicationBatch.perform {
            // A first installation must retain the saved session for startup restoration.
            if rebuildRequest?.database !== database { discardRebuildRequest() }
            checkpointLedger = IndexCheckpointLedger()
            navigationWorkLedger = IndexNavigationWorkLedger()
            resetCheckpointRecovery()
            discardBufferedSourceWork(nextDatabase: database)
            pendingStartupRecovery = .init()
            automaticNavigation = nil
            pendingMessageRestore = nil
            preparedResetNavigation = nil
            observedContentGeneration = database.contentGeneration
            navigationCoverage = nil
            selectionSourceIdentity = nil
            visitedNavigationReferences = [:]
            bookmarkIntents = [:]; bookmarkRevisions = [:]; bookmarkRevision = 0
            settings.reconcilePreparedNavigation(generation: database.contentGeneration)
            if self.database != nil {
                _ = prepareForIndexReset(clearSidebarFailure: true)
            } else { resetSidebarSummaryRecovery(clearFailure: true) }
            resetUsageRefreshWork()
            rollupFailure = nil
            if pendingRootSummaryRefresh?.database !== database { pendingRootSummaryRefresh = nil }
            startupUsageRepairEnrolled = false
            #if DEBUG
            usageDatabaseGeneration = UUID()
            #endif
            costsFailures = [:]
            summaryReadFailures = [:]
            highestObservedTranscriptReadRevision = 0
            lastAppliedTranscriptReadRevision = 0
            knownSelectionProject = nil
            sidebarDataGeneration = UUID()
            missingSelectionAttempt = nil
            self.database = database
        }
        return !terminating && self.database === database
    }

    private func receiveAdmittedProgress(_ update: IndexProgress) async {
        // Reentry may retire this callback after it records durable search demand.
        // Reconcile against the current model, even when the continuation is stale.
        defer { reconcileAutomaticSearch(); schedulePendingBookmarkIntent() }
        let attachment = attachmentGeneration, configuration = sourceConfigurationRevision
        let workflow = indexWorkflow.generation
        let disposition = indexWorkflow.receive(update)
        let receivedWorkflow = indexWorkflow.generation
        func isCurrent() -> Bool {
            !terminating && attachment == attachmentGeneration && configuration == sourceConfigurationRevision
                && receivedWorkflow == indexWorkflow.generation
        }
        var mutationAdvanced = false
        ModelPublicationBatch.perform {
            stageAutomaticNavigationCommit()
            if update.phase == .complete, let coverage = update.navigationCoverage, coverage.contentGeneration == database?.contentGeneration {
                navigationCoverage = navigationCoverageConfiguration == sourceConfigurationRevision
                    ? navigationCoverage.map { $0.merging(coverage) } ?? coverage : coverage
                navigationCoverageConfiguration = sourceConfigurationRevision
            }
            mutationAdvanced = recordSearchMutation(update)
            retireRebuildAdmission()
            if workflow != indexWorkflow.generation { invalidateTranscriptSettlement() }
            if !disposition.passTerminal { resumePausedTranscriptFeedback() }
            if !disposition.passTerminal { invalidateUsageSnapshot() }
            if disposition.passTerminal {
                TraceTestHooks.touch(pathKey: "TRACE_TEST_INDEX_PASS_COMPLETED_PATH")
                TraceTestHooks.appendLine(
                    update.activity.rawValue,
                    pathKey: "TRACE_TEST_INDEX_ACTIVITY_AUDIT_PATH"
                )
            }
            if update.incremental {
                if disposition.passTerminal {
                    incrementalProgressTask?.cancel()
                    incrementalProgressTask = nil
                    pendingIncrementalProgress = nil
                    if !disposition.supersededTerminal,
                       IndexProgress.shouldPublishIncrementalTerminal(
                        update, after: progress, wasVisible: incrementalProgressVisible
                       ) {
                        publishProgress(update)
                    }
                    incrementalProgressVisible = false
                } else {
                    pendingIncrementalProgress = update
                    if incrementalProgressTask == nil {
                        let clock = clock
                        incrementalProgressTask = Task { [weak self] in
                            do { try await clock.sleep(for: .milliseconds(300)) }
                            catch { return }
                            guard let self, !Task.isCancelled, let pending = self.pendingIncrementalProgress else { return }
                            self.publishProgress(pending)
                            guard !Task.isCancelled else { return }
                            self.incrementalProgressVisible = true
                            self.incrementalProgressTask = nil
                        }
                    }
                }
            } else if !disposition.supersededTerminal {
                publishProgress(update)
            }
        }

        if disposition.passTerminal { await restoreAutomaticNavigation(after: update) }
        guard isCurrent() else { return }
        let usageEvent = disposition.workflowTerminal ? newUsageRecoveryEvent() : nil
        if disposition.passTerminal {
            handleTerminalUsageProgress(update, event: usageEvent)
        }
        else { reconcileUsageWork() }
        guard isCurrent() else { return }
        observeSearchMutation(update, terminal: disposition.workflowTerminal, mutationAdvanced: mutationAdvanced)

        let shouldRefresh = disposition.passTerminal
            || ((!update.incremental || incrementalProgressVisible)
                && lastSummaryRefresh.duration(to: clock.now) >= .milliseconds(250))
        if shouldRefresh {
            guard isCurrent() else { return }
            lastSummaryRefresh = clock.now
            if let usageEvent {
                await refreshTerminalSummaries(disposition.projectReconciliation, usageEvent: usageEvent)?.value
            } else {
                await reloadSummaries(lightweight: true, projectReconciliation: disposition.projectReconciliation)
            }
        }
    }

    private func publishProgress(_ update: IndexProgress) {
        let generation = attachmentGeneration
        let activation = sourceReloadActivation
        if update.phase == .complete, update.error == nil { summaryReadFailures[.indexStatus] = nil }
        progress = update
        guard !terminating, generation == attachmentGeneration else { return }
        guard let activation, activation == sourceReloadActivation,
              watcherOwnerIsCurrent(activation), let startup = watcherStartup,
              startup.owner == activation, startup.ready, watcherStartupIsCurrent(startup) else { return }
        sourceReloadActivation = nil
        if sourceReloadRecovery.isRetrying { sourceReloadRecovery = .normal }
    }

    private func handleTerminalUsageProgress(_ update: IndexProgress, event: UInt64?) {
        let database = database
        let workflow = indexWorkflow.generation
        func isCurrent() -> Bool {
            !terminating && self.database === database && workflow == indexWorkflow.generation
        }
        if update.rollupError != nil || update.indexChanged || update.rollupsChanged {
            let repair = usageWork.repair || update.rollupError != nil
                || (update.phase != .complete && (update.indexChanged || update.rollupsChanged))
            registerUsageDemand(repair: repair, urgency: .automatic)
        }
        if update.rollupError != nil {
            costsError = "Could not update token totals."
            guard isCurrent() else { return }
        }
        reconcileUsageWork(event: event, urgency: .automatic)
    }

    private func recordSearchMutation(_ update: IndexProgress) -> Bool {
        if lastObservedPassID != update.passID {
            lastObservedPassID = update.passID
            lastObservedMutationRevision = 0
        }
        if update.mutationRevision > lastObservedMutationRevision {
            sidebarDataGeneration = UUID()
            lastObservedMutationRevision = update.mutationRevision
            if !globalSearch.query.isEmpty {
                if globalSearch.protectsPagination { globalSearch.markResultsStale() }
                else { globalSearchNeedsRefresh = true }
            }
            if !mainSearch.query.isEmpty {
                if hasSearchReturnContext { mainSearch.markResultsStale() }
                else if mainSearch.protectsPagination { mainSearch.markResultsStale() }
                else { mainSearchNeedsRefresh = true }
            }
            return true
        }
        return false
    }

    private func observeSearchMutation(_ update: IndexProgress, terminal: Bool, mutationAdvanced: Bool) {
        if mutationAdvanced { scheduleAutomaticSearch() }
        if terminal && update.indexChanged
            && (lastSearchedPassID != update.passID
                || lastSearchedMutationRevision < update.mutationRevision) {
            cancelAutomaticSearch()
            performAutomaticSearch()
        }
    }

    private var mainSearchIsVisible: Bool {
        mainWindowVisible && mainSearchPanelVisible && selectedSessionID == nil
    }

    private var hasVisibleAutomaticSearch: Bool {
        (globalSearchNeedsRefresh && !globalSearchSurfaces.isEmpty
            && !globalSearch.query.isEmpty && !globalSearch.protectsPagination
            && !globalSearch.isResolvingProjectFilter)
        || (mainSearchNeedsRefresh && mainSearchIsVisible
            && !mainSearch.query.isEmpty && !mainSearch.protectsPagination
            && !mainSearch.isResolvingProjectFilter)
    }

    func setGlobalSearchSurface(_ surface: GlobalSearchSurface, visible: Bool) {
        guard globalSearchSurfaces.contains(surface) != visible else { return }
        if visible { globalSearchSurfaces.insert(surface) }
        else { globalSearchSurfaces.remove(surface) }
        if !visible && globalSearchSurfaces.isEmpty {
            var changed = false
            if settings.clearGlobalSearchOnClose && !globalSearch.query.isEmpty {
                globalSearch.query = ""
                changed = true
            }
            if settings.clearGlobalFiltersOnClose {
                changed = changed || globalSearch.hasActiveFilters
                globalSearch.clearFilters()
            }
            if changed {
                globalSearch.search(sort: settings.searchSort)
                globalSearchNeedsRefresh = false
            }
        }
        searchVisibilityChanged()
    }

    func clearGlobalSearchFilters() {
        guard globalSearch.hasActiveFilters else { return }
        globalSearch.clearFilters()
        globalSearchNeedsRefresh = false
        globalSearch.search(sort: settings.searchSort)
    }

    func setMainWindowVisible(_ visible: Bool) {
        mainWindowVisible = visible
        searchVisibilityChanged()
    }

    func setMainSearchPanelVisible(_ visible: Bool) {
        mainSearchPanelVisible = visible
        searchVisibilityChanged()
    }

    private func searchVisibilityChanged() {
        searchVisibilityTask?.cancel()
        searchVisibilityTask = nil
        if !hasVisibleAutomaticSearch {
            cancelAutomaticSearch()
            return
        }
        let clock = clock
        searchVisibilityTask = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: .milliseconds(20)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.searchVisibilityTask = nil
            self.scheduleAutomaticSearch()
        }
    }

    private func cancelAutomaticSearch() {
        automaticSearchTaskID = nil
        automaticSearchTask?.cancel()
        automaticSearchTask = nil
    }

    private func scheduleAutomaticSearch() {
        guard hasVisibleAutomaticSearch else { return }
        guard automaticSearchTask == nil else { return }
        let elapsed = lastAutomaticSearchRefresh?.duration(to: clock.now) ?? .seconds(1)
        if elapsed >= .seconds(1) { performAutomaticSearch(); return }
        let id = UUID()
        automaticSearchTaskID = id
        let clock = clock
        automaticSearchTask = Task { [weak self] in
            do { try await clock.sleep(for: .seconds(1) - elapsed) }
            catch { return }
            guard let self, !Task.isCancelled, self.automaticSearchTaskID == id else { return }
            self.automaticSearchTaskID = nil
            self.automaticSearchTask = nil
            self.performAutomaticSearch()
        }
    }

    private func reconcileAutomaticSearch() {
        guard !terminating else { return }
        scheduleAutomaticSearch()
    }

    private func performAutomaticSearch() {
        guard hasVisibleAutomaticSearch else { return }
        lastAutomaticSearchRefresh = clock.now
        lastSearchedPassID = lastObservedPassID
        lastSearchedMutationRevision = lastObservedMutationRevision
        if globalSearchNeedsRefresh, !globalSearchSurfaces.isEmpty,
           !globalSearch.query.isEmpty, !globalSearch.protectsPagination,
           !globalSearch.isResolvingProjectFilter {
            globalSearchNeedsRefresh = false
            globalSearch.search(sort: settings.searchSort, trigger: .automatic)
        }
        if mainSearchNeedsRefresh, mainSearchIsVisible,
           !mainSearch.query.isEmpty, !mainSearch.protectsPagination,
           !mainSearch.isResolvingProjectFilter {
            mainSearchNeedsRefresh = false
            syncMainSearchProjectFilter()
            mainSearch.search(sort: settings.searchSort, trigger: .automatic)
        }
    }

    private struct StartupHandoff {
        let paths: Set<String>
        let reconciliationPaths: Set<String>
        let rebuild: Bool
        let scope: IndexScope
        let activity: IndexActivity
        let satisfiesSafetyReconciliation: Bool
        let watermarks: [String: UInt64]
        let streamRoots: [String: Set<String>]
        let checkpointReservations: [IndexCheckpointReservation]
        let navigationWork: [IndexNavigationWork]
    }

    private func startupOwnerIsCurrent(_ owner: StartupOwner) -> Bool {
        scheduler === owner.scheduler && watcherReadyIsCurrent(owner.watcher)
    }

    private func startIndexing(sources: [any SessionSource], receipt: WatcherReceipt) {
        guard settings.onboardingComplete, watcherReadyIsCurrent(receipt), let scheduler else { return }
        let owner = StartupOwner(scheduler: scheduler, watcher: receipt)
        if settledStartupOwner != owner, startupHandoff?.owner != owner, pendingStartupHandoff?.owner != owner {
            #if DEBUG
            var demand = StartupDemand(owner: owner, sources: sources, databaseGeneration: usageDatabaseGeneration)
            demand.payloadGate = startupPayloadGateForTesting
            startupPayloadGateForTesting = nil
            demand.submissionRecordingGate = startupSubmissionRecordingGateForTesting
            startupSubmissionRecordingGateForTesting = nil
            demand.settlementGate = startupSettlementGateForTesting
            startupSettlementGateForTesting = nil
            if !startupSettlementHeldForUITesting, TraceTestHooks.isUITesting,
               let delay = TraceTestHooks.delayMilliseconds(for: "TRACE_TEST_STARTUP_SETTLEMENT_HOLD_MS", cappedAt: 120_000) {
                startupSettlementHeldForUITesting = true
                demand.uiSettlementHold = delay
            }
            #else
            let demand = StartupDemand(owner: owner, sources: sources)
            #endif
            pendingStartupHandoff = demand
            #if DEBUG
            TraceTestHooks.appendLine(demand.id.uuidString, pathKey: "TRACE_TEST_STARTUP_HANDOFF_REQUESTED_PATH")
            #endif
        }
        reconcileIndexHandoffs()
    }

    /// Readiness arriving during another handoff remains pending until its owner releases it.
    private func reconcileIndexHandoffs() {
        indexHandoffReconciliationPending = true
        guard !reconcilingIndexHandoffs else { return }
        reconcilingIndexHandoffs = true
        defer { reconcilingIndexHandoffs = false }
        // One transition per iteration; only reentry or stale-owner cleanup requests another.
        while indexHandoffReconciliationPending {
            indexHandoffReconciliationPending = false
            guard !terminating, settings.onboardingComplete, pendingAttachment == nil else { continue }
            ModelPublicationBatch.perform {
                fulfillCommittedRebuild()
                updateRebuildPresentation()
            }
            guard !terminating, settings.onboardingComplete, pendingAttachment == nil else { continue }
            if let obsolete = rebuildAdmission,
               !rebuildAdmissionIsCurrent(obsolete) {
                ModelPublicationBatch.perform {
                    retireAbandonedRebuildAdmission(obsolete)
                    updateCostsTotalsUpdating()
                }
                indexHandoffReconciliationPending = true
                continue
            }
            if let pending = pendingStartupHandoff, !startupOwnerIsCurrent(pending.owner) {
                pendingStartupHandoff = nil
            }
            if startupHandoff == nil, let pending = pendingStartupHandoff {
                // Replacement startup combines retained rebuild intent after its displaced claim settles.
                if rebuildRequest?.claimant != nil
                    || (rebuildAcceptedByCurrentScheduler && rebuildRequest?.reset.isDeferred != true) { continue }
                pendingStartupHandoff = nil
                startupHandoff = pending
                launchStartupHandoff(pending)
                continue
            }
            guard pendingStartupHandoff == nil,
                  rebuildRequest?.database === database, rebuildRequest?.claimant == nil,
                  rebuildSubmissionIsEligible,
                  let scheduler else { continue }
            let receipt = rebuildAdmission ?? beginIndexReplacement(preparingRebuild: true)
            guard let receipt, rebuildAdmissionIsCurrent(receipt) else { continue }
            launchRebuildSubmission(receipt, scheduler: scheduler)
        }
    }

    private func discardStartupHandoffs() {
        pendingStartupHandoff = nil
        startupHandoff = nil
        settledStartupOwner = nil
    }

    private func launchStartupHandoff(_ demand: StartupDemand, claimedRebuild: RebuildClaim? = nil) {
        let owner = demand.owner
        let scheduler = owner.scheduler
        Task { [weak self] in
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.settings.onboardingComplete
                    && self.startupOwnerIsCurrent(owner) && self.startupHandoff?.id == demand.id
            }
            var rebuild = claimedRebuild
            var handedOffWork: BufferedSourceWork?
            var delivered = false
            var settled = false
            defer {
                if !settled, let work = handedOffWork, !delivered || self.scheduler !== scheduler {
                    self.retainBufferedSourceWork(work)
                }
                ModelPublicationBatch.perform {
                    if let rebuild { self.finishRebuildSubmission(rebuild) }
                    if self.startupHandoff?.id == demand.id { self.startupHandoff = nil }
                    #if DEBUG
                    self.completedStartupHandoffsForTesting.insert(demand.id)
                    #endif
                    self.updateCostsTotalsUpdating()
                }
                if let rebuild, rebuild.phase == .claimed, !rebuild.automaticallyRetryReset {
                    Task { await self.submitOrdinaryInputsAfterAbortedCapture(rebuild) }
                }
                self.reconcileIndexHandoffs()
            }
            guard isCurrent() else { return }
            if rebuild == nil {
                rebuild = self.takePendingRebuild(generation: owner.watcher.owner.attachment,
                    revision: owner.watcher.owner.revision, scheduler: scheduler)
            }
            guard isCurrent() else { return }
            var includesRebuild = false
            if let rebuild { includesRebuild = await self.waitForRebuildSubmission(rebuild) }
            guard isCurrent() else { return }
            #if DEBUG
            if let gate = demand.payloadGate { await gate.value }
            guard isCurrent() else { return }
            if includesRebuild, let gate = self.rebuildPreHandoffGateForTesting {
                self.rebuildPreHandoffGateForTesting = nil
                self.rebuildPreHandoffWaitingForTesting = true
                await gate.value
                self.rebuildPreHandoffWaitingForTesting = false
            }
            guard isCurrent() else { return }
            #endif
            var preparedStartup: IndexNavigationInputs
            while true {
                let recovery = self.pendingStartupRecovery
                let paths = recovery.filePaths
                let reconciliation = self.startupReconciliationPaths.union(recovery.reconciliationPaths)
                preparedStartup = await Task.detached {
                    IndexNavigationInputs(canonicalPaths: Set(paths.map(TraceFileIO.canonicalPath)),
                        canonicalReconciliationPaths: Set(reconciliation.map(TraceFileIO.canonicalPath)))
                }.value
                guard isCurrent() else { return }
                if paths == self.pendingStartupRecovery.filePaths,
                   reconciliation == self.startupReconciliationPaths.union(self.pendingStartupRecovery.reconciliationPaths) { break }
            }
            if includesRebuild, let rebuild {
                includesRebuild = self.rebuildClaimIsCurrent(rebuild) && self.capturedNavigationIsCurrent(rebuild)
            }
            var buffered = self.bufferedSourceChanges
            if includesRebuild, let changes = rebuild?.recovery?.changes { buffered.merge(changes) }
            let recovery = self.pendingStartupRecovery
            let recoveryActivity = recovery.isEmpty ? nil : Self.recoveryActivity(for: recovery, sources: demand.sources)
            let baseActivity = self.startupReconciliationPaths.isEmpty
                ? (buffered.paths.isEmpty && buffered.reconciliationPaths.isEmpty
                    ? self.startupActivity : self.activity(for: buffered))
                : self.startupActivity
            let startupWork = self.navigationWorkLedger.reserve(preparedStartup)
            let usesCommittedScope = !includesRebuild && self.rebuildRequest?.database === self.database
                && self.rebuildRequest?.reset.isCommitted == false
            let scopeWork = usesCommittedScope ? [] : self.navigationWorkForScope(self.settings.indexScope,
                resetWork: includesRebuild ? rebuild?.navigationWork ?? [] : [],
                resetOwner: includesRebuild ? rebuild?.id : nil)
            let payload = StartupHandoff(
                paths: buffered.paths.union(recovery.filePaths),
                reconciliationPaths: self.startupReconciliationPaths
                    .union(buffered.reconciliationPaths).union(recovery.reconciliationPaths),
                rebuild: includesRebuild, scope: self.settings.indexScope,
                activity: includesRebuild ? .rebuild
                    : recoveryActivity.map { IndexActivity.moreSignificant(baseActivity, $0) } ?? baseActivity,
                satisfiesSafetyReconciliation: baseActivity.satisfiesSafetyReconciliation
                    || (recoveryActivity?.satisfiesSafetyReconciliation ?? false)
                    || (includesRebuild && rebuild?.recovery?.safety == true)
                    || self.bufferedSourceWork.obligations.contains { $0.safety },
                watermarks: buffered.watermarks, streamRoots: buffered.streamRoots,
                checkpointReservations: buffered.checkpointReservations,
                navigationWork: IndexNavigationWork.coalesced(buffered.navigationWork + startupWork + scopeWork + (includesRebuild ? rebuild?.navigationWork ?? [] : [])))
            let onReset: @Sendable () -> Void
            let onDeferred: @Sendable () -> Void
            let onOrdinary: @Sendable () -> Void
            if includesRebuild, let rebuild {
                onReset = self.rebuildResetCallback(rebuild)
                onDeferred = self.rebuildDeferredCallback(rebuild)
                onOrdinary = self.ordinaryRecoveryCompleted(rebuild)
            } else {
                onReset = {}; onDeferred = {}; onOrdinary = {}
            }
            let consumed = self.takeBufferedSourceWork()
            var retained = consumed
            retained.changes.paths = payload.paths
            retained.changes.reconciliationPaths = payload.reconciliationPaths
            retained.changes.watermarks = payload.watermarks
            retained.changes.streamRoots = payload.streamRoots
            retained.changes.checkpointReservations = payload.checkpointReservations
            retained.changes.navigationWork = payload.navigationWork
            if payload.satisfiesSafetyReconciliation, !retained.obligations.contains(where: { $0.safety }) {
                retained.obligations.append(.init(completion: {}, delivery: nil, safety: true))
            }
            handedOffWork = retained
            let bufferedOrdinary = consumed.obligations
            let completed: @Sendable () -> Void = {
                onOrdinary()
                for work in bufferedOrdinary { work.completion() }
            }
            if includesRebuild { rebuild?.phase = .submitting }
            // No callbacks between consuming buffered intent and scheduler handoff.
            self.pendingStartupRecovery = .init()
            if usesCommittedScope {
                await scheduler.requestOrdinaryRecovery(paths: payload.paths,
                    reconciliationPaths: payload.reconciliationPaths, activity: payload.activity,
                    satisfiesSafetyReconciliation: payload.satisfiesSafetyReconciliation,
                    watermarks: payload.watermarks, streamRoots: payload.streamRoots,
                    onOrdinaryWorkCompleted: completed, checkpointReservations: payload.checkpointReservations, navigationWork: payload.navigationWork)
            } else {
            await scheduler.request(paths: payload.paths, reconciliationPaths: payload.reconciliationPaths,
                rebuild: payload.rebuild, scope: payload.scope, activity: payload.activity,
                satisfiesSafetyReconciliation: payload.satisfiesSafetyReconciliation,
                watermarks: payload.watermarks, streamRoots: payload.streamRoots, onRebuildReset: onReset,
                onRebuildDeferred: onDeferred, automaticallyRetryReset: rebuild?.automaticallyRetryReset ?? true,
                onOrdinaryWorkCompleted: completed, checkpointReservations: payload.checkpointReservations, navigationWork: payload.navigationWork)
            }
            delivered = true
            for work in bufferedOrdinary { work.delivery?.finish(.ordinaryDelivered) }
            if includesRebuild { rebuild?.enrollment?.finish(.delivered) }
            #if DEBUG
            if includesRebuild { await self.holdRebuildHandoffForTesting() }
            #endif
            if includesRebuild { rebuild?.phase = .submitted }
            #if DEBUG
            if let gate = demand.submissionRecordingGate {
                self.startupSubmissionRecordingWaitingForTesting = true
                await gate.value
                self.startupSubmissionRecordingWaitingForTesting = false
            }
            self.recordStartupHandoff(demand, payload: payload, buffered: buffered, recovery: recovery, claim: rebuild, phase: .submitted)
            #endif
            if let rebuild, payload.rebuild {
                await self.waitForRebuildAcknowledgment(rebuild)
                ModelPublicationBatch.perform {
                    self.acknowledgeRebuildSubmission(rebuild)
                }
            }
            guard isCurrent() else { return }
            #if DEBUG
            if let gate = demand.settlementGate {
                self.startupSettlementWaitingForTesting.insert(demand.id)
                await gate.value
                self.startupSettlementWaitingForTesting.remove(demand.id)
            }
            if let delay = demand.uiSettlementHold {
                TraceTestHooks.appendLine(demand.id.uuidString, pathKey: "TRACE_TEST_STARTUP_SETTLEMENT_STARTED_PATH")
                try? await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_STARTUP_SETTLEMENT_RELEASE_PATH", timeoutMilliseconds: delay)
            }
            #endif
            var arrivedDuringSubmission = BufferedSourceWork()
            ModelPublicationBatch.perform {
                guard isCurrent() else { return }
                self.settledStartupOwner = owner
                self.watcherStartupPending = false
                arrivedDuringSubmission = self.takeBufferedSourceWork()
                settled = true
                #if DEBUG
                self.recordStartupHandoff(demand, payload: payload, buffered: buffered, recovery: recovery, claim: rebuild, phase: .settled)
                #endif
            }
            guard isCurrent() else {
                settled = false
                self.retainBufferedSourceWork(arrivedDuringSubmission); return
            }
            #if DEBUG
            if let hold = self.takeStartupActivityHoldForTesting() {
                TraceTestHooks.appendLine(demand.id.uuidString, pathKey: "TRACE_TEST_STARTUP_ACTIVITY_HELD_PATH")
                try? await self.waitForStartupActivityHoldForTesting(hold)
            }
            #endif
            guard isCurrent() else { settled = false; self.retainBufferedSourceWork(arrivedDuringSubmission); return }
            self.startupActivityObserver(payload.activity)
            guard isCurrent() else { settled = false; self.retainBufferedSourceWork(arrivedDuringSubmission); return }
            await self.routeBufferedSourceWork(arrivedDuringSubmission)
            guard isCurrent() else { return }
            self.startSafetyVerificationLoop()
        }
    }

    func rebuildIndex() {
        ModelPublicationBatch.perform {
            // Startup's first pass already uses the latest scope. Do not reset its
            // saved navigation before the first coordinator is installed.
            guard !terminating, settings.onboardingComplete, coordinator != nil else { return }
            guard let target = pendingAttachment?.database ?? database else { return }
            var request = RebuildRequest(database: target)
            if let old = rebuildRequest, old.database === target {
                request.recoveryInputs = old.recoveryInputs
                old.recoveryEnrollment?.retire()
            }
            #if DEBUG
            rebuildRequest?.explicitGate?.release()
            if let gate = rebuildClaimGateForTesting {
                request.explicitGate = RebuildTestGate(task: gate)
                rebuildClaimGateForTesting = nil
            }
            if !rebuildHandoffHeldForUITesting, TraceTestHooks.isUITesting,
               let delay = TraceTestHooks.delayMilliseconds(for: "TRACE_TEST_REBUILD_HANDOFF_HOLD_MS", cappedAt: 120_000) {
                rebuildHandoffHeldForUITesting = true
                request.uiSubmissionDelay = delay
                if request.explicitGate == nil {
                    request.explicitGate = RebuildTestGate {
                        try? await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_EXPLICIT_REBUILD_RELEASE_PATH", timeoutMilliseconds: delay)
                    }
                }
            }
            #endif
            rebuildRequest = request
            updateRebuildPresentation()
            if pendingAttachment != nil {
                beginIndexReplacement()
                return
            }
            guard scheduler != nil else {
                // A manual rebuild also retries a failed source configuration.
                reloadSourcesAndRebuild()
                return
            }
            guard beginIndexReplacement(preparingRebuild: true) != nil else { return }
            reconcileIndexHandoffs()
        }
    }

    private func launchRebuildSubmission(_ receipt: RebuildAdmission, scheduler: IndexScheduler) {
        guard receipt.scheduledSubmissionID == nil, rebuildAdmissionIsCurrent(receipt) else { return }
        let submissionID = UUID()
        receipt.scheduledSubmissionID = submissionID
        #if DEBUG
        let claimGate = rebuildRequest?.explicitGate
        #endif
        Task {
            var claim: RebuildClaim?
            defer {
                ModelPublicationBatch.perform {
                    if receipt.scheduledSubmissionID == submissionID { receipt.scheduledSubmissionID = nil }
                    if let claim { finishRebuildSubmission(claim) }
                    else { finishUnclaimedRebuildSubmission(receipt) }
                    #if DEBUG
                    if claim != nil { completedRebuildSubmissionsForTesting.insert(receipt.id) }
                    #endif
                    updateCostsTotalsUpdating()
                }
                if let claim, claim.phase == .claimed, !claim.automaticallyRetryReset {
                    Task { await submitOrdinaryInputsAfterAbortedCapture(claim) }
                }
                reconcileIndexHandoffs()
            }
            guard !Task.isCancelled, settings.onboardingComplete, rebuildAdmissionIsCurrent(receipt) else { return }
            #if DEBUG
            if let claimGate {
                rebuildClaimWaitingForTesting = true
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await claimGate.wait() }
                    group.addTask { await receipt.wait() }
                    await group.next()
                    group.cancelAll()
                }
                rebuildClaimWaitingForTesting = false
            }
            #endif
            guard !Task.isCancelled, settings.onboardingComplete, rebuildAdmissionIsCurrent(receipt) else { return }
            claim = takePendingRebuild(generation: receipt.attachment, revision: receipt.configuration, scheduler: scheduler)
            guard let ownedClaim = claim, await waitForRebuildSubmission(ownedClaim) else { return }
            guard rebuildClaimIsCurrent(ownedClaim), capturedNavigationIsCurrent(ownedClaim) else { return }
            if startupHandoff == nil, let pending = pendingStartupHandoff,
               startupOwnerIsCurrent(pending.owner) {
                pendingStartupHandoff = nil
                startupHandoff = pending
                claim = nil // The startup task becomes the sole cleanup owner.
                launchStartupHandoff(pending, claimedRebuild: ownedClaim)
                return
            }
            ownedClaim.phase = .submitting
            let recovery = ownedClaim.recovery
            let scopeWork = navigationWorkForScope(settings.indexScope, resetWork: ownedClaim.navigationWork, resetOwner: ownedClaim.id)
            await ownedClaim.scheduler.request(paths: recovery?.changes.paths ?? [],
                reconciliationPaths: recovery?.changes.reconciliationPaths ?? [],
                rebuild: true, scope: settings.indexScope,
                satisfiesSafetyReconciliation: recovery?.safety == true,
                watermarks: recovery?.changes.watermarks ?? [:], streamRoots: recovery?.changes.streamRoots ?? [:],
                onRebuildReset: rebuildResetCallback(ownedClaim),
                onRebuildDeferred: rebuildDeferredCallback(ownedClaim),
                automaticallyRetryReset: ownedClaim.automaticallyRetryReset,
                onOrdinaryWorkCompleted: ordinaryRecoveryCompleted(ownedClaim),
                checkpointReservations: recovery?.changes.checkpointReservations ?? [],
                navigationWork: IndexNavigationWork.coalesced((recovery?.changes.navigationWork ?? []) + ownedClaim.navigationWork + scopeWork))
            ownedClaim.enrollment?.finish(.delivered)
            #if DEBUG
            await holdRebuildHandoffForTesting()
            #endif
            ownedClaim.phase = .submitted
            await waitForRebuildAcknowledgment(ownedClaim)
            ModelPublicationBatch.perform { acknowledgeRebuildSubmission(ownedClaim) }
        }
    }

    /// Each submitter owns a distinct claim, independently of the shared barrier.
    private func takePendingRebuild(generation: UUID, revision: UInt64,
                                    scheduler: IndexScheduler) -> RebuildClaim? {
        guard !terminating, settings.onboardingComplete, pendingAttachment == nil,
              self.scheduler === scheduler, let request = rebuildRequest,
              request.database === database, request.claimant == nil, rebuildSubmissionIsEligible,
              generation == attachmentGeneration, revision == sourceConfigurationRevision else { return nil }
        var claim: RebuildClaim?
        let inputs = request.recoveryInputs
        let hasInputs = inputs.changes.hasIndexWork || !inputs.changes.watermarks.isEmpty || inputs.safety
        ModelPublicationBatch.perform {
            guard let receipt = admitRebuild() else { return }
            #if DEBUG
            claim = RebuildClaim(admission: receipt, scheduler: scheduler, reset: request.reset,
                recovery: hasInputs ? inputs : nil, automaticallyRetryReset: request.recoveryRevision == 0,
                enrollment: request.recoveryEnrollment, inputRevision: request.recoveryRevision)
            claim?.acknowledgmentGate = rebuildAcknowledgmentGateForTesting
            rebuildAcknowledgmentGateForTesting = nil
            #else
            claim = RebuildClaim(admission: receipt, scheduler: scheduler, reset: request.reset,
                recovery: hasInputs ? inputs : nil, automaticallyRetryReset: request.recoveryRevision == 0,
                enrollment: request.recoveryEnrollment, inputRevision: request.recoveryRevision)
            #endif
            if let claim {
                claim.navigationWork = navigationWorkLedger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true))
                rebuildRequest?.claimant = claim
                rebuildRequest?.recoveryTriggered = false
                claim.reset.enroll(claim.id)
                updateRebuildPresentation()
            }
            if claim?.automaticallyRetryReset == true { _ = prepareForIndexReset() }
        }
        guard let claim else { return nil }
        #if DEBUG
        if rebuildClaimIsCurrent(claim) {
            rebuildSubmissionCountForTesting += 1
        }
        #endif
        // Even an invalidated claim belongs to the caller's scoped finalizer.
        return claim
    }

    private func settleDeferredSourceReload(receipt: WatcherReceipt) {
        guard watcherDeferralIsCurrent(receipt) else { return }
        ModelPublicationBatch.perform {
            sourceReloadRecovery = .normal
            settleDeferredWatcherStartup(receipt: receipt)
        }
    }

    private func settleDeferredWatcherStartup(receipt: WatcherReceipt) {
        guard watcherDeferralIsCurrent(receipt) else { return }
        let admission = rebuildAdmission
        ModelPublicationBatch.perform {
            if let admission { retireRebuildAdmission(admission) }
            // Keep the root scan requirement until onboarding eventually submits it.
            // An independently running pass keeps its workflow and presentation.
            settleIdleIndexWorkflow(resetProgress: true)
        }
        reconcileAutomaticSearch()
    }

    func retrySourceConfiguration() {
        guard !terminating, settings.onboardingComplete, pendingAttachment == nil,
              case .failed(let error) = sourceReloadRecovery else { return }
        sourceReloadRecovery = .retrying(error)
        reloadSourcesAndRebuild()
    }

    private func synchronizeConfiguredRoots(_ roots: [SourceRoot], database: IndexDatabase,
                                            configuration: UInt64) async throws -> Bool {
        let previous = rootSynchronizationTask
        let id = UUID()
        let task = Task { @MainActor [weak self] () throws -> Bool in
            _ = try? await previous?.value
            guard let self, !terminating, !Task.isCancelled,
                  sourceConfigurationRevision == configuration,
                  self.database === database || pendingAttachment?.database === database else { return false }
            let changed = try await database.synchronizeConfiguredRoots(roots)
            #if DEBUG
            if let gate = rootSynchronizationBookkeepingGateForTesting {
                rootSynchronizationBookkeepingWaitingForTesting = true
                await gate.value
                rootSynchronizationBookkeepingWaitingForTesting = false
            }
            #endif
            // The write can finish after its caller loses ownership. Register the
            // debt before a successor is allowed to observe unchanged roots.
            if changed, !terminating,
               self.database === database || pendingAttachment?.database === database {
                if self.database === database { sidebarDataGeneration = UUID() }
                let refresh = RootSummaryRefresh(database: database)
                if self.database === database {
                    pendingRootSummaryRefresh = refresh
                    completedUsageRevision += 1
                    registerUsageDemand(repair: true, urgency: .immediate)
                } else {
                    pendingAttachment?.rootRefresh = refresh
                }
            }
            return changed
        }
        rootSynchronizationTask = task
        rootSynchronizationID = id
        defer {
            if rootSynchronizationID == id {
                rootSynchronizationTask = nil
                rootSynchronizationID = nil
            }
        }
        return try await task.value
    }

    private func acknowledgeRootSummary(_ receipt: RootSummaryRefresh?, projects: Bool = false, sessions: Bool = false,
                                        statistics: Bool = false, usage: Bool = false) {
        guard let receipt, pendingRootSummaryRefresh?.id == receipt.id else { return }
        if projects { pendingRootSummaryRefresh?.projects = false }
        if sessions { pendingRootSummaryRefresh?.sessions = false }
        if statistics { pendingRootSummaryRefresh?.statistics = false }
        if usage { pendingRootSummaryRefresh?.usage = false }
        if pendingRootSummaryRefresh?.projects == false, pendingRootSummaryRefresh?.sessions == false,
           pendingRootSummaryRefresh?.statistics == false,
           pendingRootSummaryRefresh?.usage == false {
            pendingRootSummaryRefresh = nil
        }
    }

    func reloadSourcesAndRebuild() {
        guard !terminating else { return }
        sourceConfigurationRevision &+= 1
        let revision = sourceConfigurationRevision
        // During initial setup the startup loop owns source configuration.
        guard coordinator != nil || pendingAttachment != nil,
              let database = pendingAttachment?.database ?? database else { return }
        sourceChangeTask?.cancel()
        beginIndexReplacement()
        let pending = beginAttachment(database: database, intent: .sourceReload)
        guard pendingAttachmentIsCurrent(pending) else { return }
        sourceChangeTask = Task {
            guard await waitForAttachmentRetirement(pending) else { return }
            if let delay = TraceTestHooks.delayMilliseconds(
                for: "TRACE_TEST_SOURCE_RELOAD_PREPARATION_HOLD_MS", cappedAt: 30_000,
                marker: .touch(pathKey: "TRACE_TEST_SOURCE_RELOAD_PREPARATION_ENTERED_PATH")
            ) {
                try? await TraceTestHooks.waitForRelease(
                    pathKey: "TRACE_TEST_SOURCE_RELOAD_PREPARATION_RELEASE_PATH", timeoutMilliseconds: delay)
            }
            guard !Task.isCancelled, pendingAttachmentIsCurrent(pending) else { return }
            let sources = await makeSources()
            guard !Task.isCancelled, pendingAttachmentIsCurrent(pending) else { return }
            do {
                if TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_SOURCE_RELOAD_ONCE") {
                    throw SessionSourceError.unreadableFile("Synthetic source configuration failure")
                }
                #if DEBUG
                if failSourceConfigurationForTesting {
                    throw SessionSourceError.unreadableFile("Synthetic source configuration failure")
                }
                #endif
                let roots = sources.flatMap(\.roots)
                _ = try await synchronizeConfiguredRoots(roots, database: database, configuration: revision)
                #if DEBUG
                if let gate = configuredRootsPublicationGateForTesting {
                    configuredRootsPublicationWaitingForTesting = true
                    await gate.value
                    configuredRootsPublicationWaitingForTesting = false
                }
                #endif
                guard !Task.isCancelled, pendingAttachmentIsCurrent(pending) else { return }
                if self.database === database {
                    let configured = Set(roots.map { ConfiguredRootIdentity(agent: $0.agent, path: $0.url.path) })
                    let retained = sourceHealth.filter { configured.contains(.init(agent: $0.agent, path: $0.rootPath)) }
                    if retained.count != sourceHealth.count { sourceHealth = retained }
                }
                guard !Task.isCancelled, pendingAttachmentIsCurrent(pending) else { return }
                if pendingRootSummaryRefresh?.database === database,
                   pendingRootSummaryRefresh?.metadataPending == true, self.database === database {
                    await reloadSummaries(
                        loadCosts: false, projectReconciliation: .completed
                    )
                }
            } catch {
                failAttachment(pending, error: indexErrorMessage(error, sourceReload: true,
                                                                prefix: "Could not update source folders: "))
                return
            }
            guard !Task.isCancelled, pendingAttachmentIsCurrent(pending) else { return }
            let coordinator = IndexCoordinator(database: database, sources: sources, clock: clock)
            #if DEBUG
            if let gate = sourceChangeAttachmentGateForTesting {
                sourceChangeAttachmentWaitingForTesting = true
                await gate.value
                sourceChangeAttachmentWaitingForTesting = false
            }
            #endif
            guard await finishAttachment(pending, coordinator: coordinator) else { return }
            startupSetupComplete = true
            let readyReceipt: WatcherReceipt
            switch await startWatching(sources, forceRootReconciliation: true) {
            case .deferredByOnboarding(let owner):
                settleDeferredSourceReload(receipt: owner)
                guard watcherDeferralIsCurrent(owner) else { return }
                #if DEBUG
                TraceTestHooks.touch(pathKey: "TRACE_TEST_SOURCE_RELOAD_DEFERRED_PATH")
                #endif
                return
            case .superseded:
                return
            case .started(let owner):
                guard watcherReadyIsCurrent(owner) else { return }
                readyReceipt = owner
            }
            guard !Task.isCancelled, revision == sourceConfigurationRevision else { return }
            // Root changes reconcile existing files; unchanged sources retain their index.
            startIndexing(sources: sources, receipt: readyReceipt)
        }
    }

    func search(reset: Bool = true) {
        if reset { globalSearchNeedsRefresh = false }
        globalSearch.search(sort: settings.searchSort, reset: reset)
    }

    // Only explicit UI intent ends launch restoration. Background search and
    // reconciliation may use the same search methods without taking navigation.
    func cancelLaunchRestorationForUserIntent() {
        mayRestoreSession = false
        if automaticNavigation == nil { settings.pendingNavigationReference = nil }
    }
    func searchMain() {
        guard !hasSearchReturnContext else { mainSearch.markResultsStale(); return }
        if !mainSearch.isResolvingProjectFilter { mainSearchNeedsResetAfterAutomaticCommit = false }
        mainSearchNeedsRefresh = false
        syncMainSearchProjectFilter()
        mainSearch.search(sort: settings.searchSort)
    }

    private func deferMainSearchForSessionNavigation() {
        mainSearch.suspendForNavigation()
        syncMainSearchProjectFilter()
        mainSearch.markResultsStale()
        mainSearchNeedsRefresh = true
    }

    private func syncMainSearchProjectFilter() {
        guard !hasSearchReturnContext else { return }
        mainSearch.setProjectFilter(
            canonicalKey: selectedProjectCanonicalKey,
            displayName: selectedProjectDisplayName
        )
    }
    var filteredProjects: [ProjectSummary] {
        if TraceTestHooks.isUITesting, let reveal = sidebarRevealRequest,
           let gate = TraceTestHooks.environment["TRACE_TEST_PROJECT_AVAILABILITY_RELEASE_PATH"],
           !FileManager.default.fileExists(atPath: gate) {
            return projects.filter { $0.canonicalKey != reveal.projectCanonicalKey }
        }
        let query = projectFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? projects : projects.filter { $0.displayName.localizedCaseInsensitiveContains(query) }
    }
    var sidebarSelectedSessionID: Int64? {
        guard selectionSourceIdentity?.generation == database?.contentGeneration else { return nil }
        return selectedSessionID
    }
    var sidebarSelectedProjectID: Int64? {
        guard let selectedProjectID, let selectedProjectCanonicalKey,
              projects.contains(where: {
                  $0.id == selectedProjectID && $0.canonicalKey == selectedProjectCanonicalKey
              }) else { return nil }
        return selectedProjectID
    }

    func sessionErrorText(_ session: SessionSummary) async -> String {
        if TraceRuntime.testDirectory != nil,
           let delay = TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_ERROR_LOAD_DELAY_MS", cappedAt: 5_000
           ) {
            try? await Task.sleep(for: .milliseconds(delay))
        }
        guard let coordinator else {
            return "Error details are unavailable while the index is starting."
        }
        do {
            let failures = try await coordinator.failures(for: session)
            try Task.checkCancellation()
            return failures.isEmpty
                ? "\(session.agent.displayName) recorded an error without a detailed explanation."
                : failures.map { failure in
                    let header = [session.agent.displayName, failure.kind.capitalized,
                        failure.timestampMilliseconds.traceDate, failure.toolName].compactMap { $0 }.joined(separator: " · ")
                    return header + "\n" + (failure.detail.isEmpty
                        ? "The source did not provide an error message."
                        : String(failure.detail.prefix(4_000)))
                }.joined(separator: "\n\n")
        } catch is CancellationError {
            return "Loading error details was cancelled."
        } catch {
            return "Could not read error details from \(session.sourcePath): \(error.localizedDescription)"
        }
    }

    var detailTitle: String {
        if let selectedSession, selectedSession.id == selectedSessionID { return selectedSession.title }
        return selectedProjectDisplayName ?? "Trace"
    }

    func returnFromSession() {
        let resetSearch = mainSearchNeedsResetAfterAutomaticCommit
        let context = mainSearchReturnContext
        let anchor = mainSearchReturnAnchor
        let reference = mainSearchReturnReference
        guard clearSession() else { return }
        if let context {
            mainSearchReturnAnchor = anchor
            mainSearchReturnReference = reference
            let project = projects.first { $0.canonicalKey == context.canonicalKey }
            selectedProjectID = project?.id ?? context.projectID
            selectedProjectCanonicalKey = context.canonicalKey
            selectedProjectDisplayName = project?.displayName ?? context.displayName
            if mainSearchNeedsRefresh { mainSearch.markResultsStale() }
            mainSearchNeedsRefresh = false
            loadProjectSessions()
        } else if mainSearchNeedsRefresh {
            if mainSearch.protectsPagination,
               mainSearch.matchesCurrentCriteria(sort: settings.searchSort) {
                mainSearch.markResultsStale()
                mainSearchNeedsRefresh = false
            } else { searchMain() }
        }
        if resetSearch, selectedSessionID == nil, !terminating { searchMain() }
    }

    @discardableResult
    func clearSession() -> Bool {
        saveCurrentNavigationReference()
        selectionSourceIdentity = nil
        automaticNavigation = nil
        settings.pendingNavigationReference = nil
        let request = UUID(), ownerDatabase = database
        sessionRequestID = request
        func isCurrent() -> Bool { !terminating && database === ownerDatabase && sessionRequestID == request }
        knownSelectionProject = nil
        invalidateTranscriptSettlement()
        pausedTranscriptPreservation = nil
        pendingSelectionCompletion = nil
        mainSearchReturnContext = nil
        mainSearchReturnAnchor = nil
        mainSearchReturnReference = nil
        mayRestoreSession = false
        cancelTranscriptRecovery(clearPresentation: false)
        cancelPendingSelectionTranscriptRead()
        settings.lastSessionID = nil
        setRequestedMessage(nil)
        resetTranscriptValues()
        guard isCurrent() else { return false }
        hasSearchReturnContext = false
        guard isCurrent() else { return false }
        invalidateSidebarRevealRequest()
        return isCurrent()
    }

    func consumeRequestedMessageID(_ messageID: Int64) {
        if requestedMessageID == messageID { setRequestedMessage(nil) }
    }

    @discardableResult
    func consumeRequestedMessageID(_ messageID: Int64, restorationOwner: TranscriptRestoreOwner?) -> Bool {
        guard transcriptRestoreOwnerIsCurrent(restorationOwner), requestedMessageID == messageID else { return false }
        setRequestedMessage(nil)
        return true
    }

    @discardableResult
    private func prepareForIndexReset(clearSidebarFailure: Bool = false) -> Bool {
        guard !terminating else { return false }
        automaticNavigation = nil
        pendingResetBookmarks = nil
        pendingBookmarkRefreshDemand = nil
        pendingBookmarkUserDemand = nil
        visitedNavigationReferences = [:]
        bookmarkIntents = [:]; bookmarkRevisions = [:]; bookmarkRevision = 0
        settings.pendingNavigationReference = nil
        settings.preparedNavigationRecovery = nil
        let ownerDatabase = database, attachment = attachmentGeneration
        let configuration = sourceConfigurationRevision, workflow = indexWorkflow.generation
        ModelPublicationBatch.perform {
            sessionRequestID = UUID()
            projectRequestID = UUID()
            summaryRequestID = UUID()
            let context = mainSearchReturnContext
            sidebarDataGeneration = UUID()
            missingSelectionAttempt = nil
            knownSelectionProject = nil
            invalidateTranscriptSettlement()
            invalidateTerminalSummaryRefresh()
            pausedTranscriptPreservation = nil
            pendingSelectionCompletion = nil
            mainSearchReturnContext = nil
            mainSearchReturnAnchor = nil
            cancelAutomaticSearch()
            retireUsageRefreshWorker()
            completedUsageRevision += 1
            invalidateUsageSnapshot()
            globalSearchNeedsRefresh = false
            mainSearchNeedsRefresh = false
            lastObservedPassID = nil
            lastSearchedPassID = nil
            lastObservedMutationRevision = 0
            lastSearchedMutationRevision = 0
            mayRestoreSession = false
            cancelTranscriptRecovery(clearPresentation: false)
            cancelPendingSelectionTranscriptRead()
            settings.lastSessionID = nil
            scrollPositions = [:]
            bookmarkSlots = [:]
            setRequestedMessage(nil)
            resetTranscriptValues()
            if let context {
                selectedProjectCanonicalKey = context.canonicalKey
                selectedProjectDisplayName = context.displayName
            }
            hasSearchReturnContext = false
            resetSessionPagination()
            resetSidebarSummaryRecovery(clearFailure: clearSidebarFailure)
            updateCostsTotalsUpdating()
            selectedProjectID = nil
            invalidateSidebarRevealRequest()
            projects = []
            recentSessions = []
            sourceHealth = []
            statistics = nil
            globalSearch.resetForIndexReset(awaitsProjectResolution: true)
            mainSearch.resetForIndexReset(awaitsProjectResolution: true)
        }
        return !terminating && database === ownerDatabase && attachmentGeneration == attachment
            && sourceConfigurationRevision == configuration && indexWorkflow.generation == workflow
    }

    @discardableResult
    private func beginIndexReplacement(preparingRebuild: Bool = false) -> RebuildAdmission? {
        ModelPublicationBatch.perform {
            retireRebuildForReplacement()
            invalidateTranscriptSettlement()
            indexWorkflow.beginReplacement()
            incrementalProgressTask?.cancel()
            incrementalProgressTask = nil
            pendingIncrementalProgress = nil
            incrementalProgressVisible = false
            let receipt = preparingRebuild ? admitRebuild() : nil
            if receipt != nil {
                var preparing = waitingProgressPreservingFailures()
                preparing.activity = .rebuild
                progress = preparing
            }
            resetSidebarSummaryRecovery(clearFailure: false)
            resumePausedTranscriptFeedback()
            invalidateUsageSnapshot()
            reconcileUsageWork()
            return receipt
        }
    }

    func selectProject(_ projectID: Int64?) {
        if let projectID {
            guard let project = projects.first(where: { $0.id == projectID }) else { return }
            guard selectedProjectID != project.id
                    || selectedProjectCanonicalKey != project.canonicalKey else { return }
            guard clearSession() else { return }
            selectedProjectID = project.id
            selectedProjectCanonicalKey = project.canonicalKey
            selectedProjectDisplayName = project.displayName
            searchMain()
            loadProjectSessions()
            return
        }
        // SwiftUI writes nil when a selected row temporarily disappears. Treat nil as
        // deliberate only while the selected row is still visible.
        guard let selectedProjectID, let selectedCanonicalKey = selectedProjectCanonicalKey,
              filteredProjects.contains(where: {
                  $0.id == selectedProjectID
                      && $0.canonicalKey == selectedCanonicalKey
              }) else { return }
        guard clearSession() else { return }
        self.selectedProjectID = nil
        selectedProjectCanonicalKey = nil
        selectedProjectDisplayName = nil
        searchMain()
        loadProjectSessions()
    }

    private var currentSidebarSummaryFailure: SidebarSummaryFailure? {
        guard let failure = sidebarSummaryFailure, database === failure.database else { return nil }
        return failure
    }

    private func sidebarRecoveryReconciliation() -> ProjectReconciliationMode {
        indexWorkflow.isActive ? .ongoing : savedSidebarReconciliation() ?? .terminalRetaining
    }

    private func savedSidebarReconciliation() -> ProjectReconciliationMode? {
        guard !indexWorkflow.isActive else { return nil }
        if let failure = currentSidebarSummaryFailure,
           failure.workflow == indexWorkflow.generation,
           failure.configuration == sourceConfigurationRevision,
           failure.reconciliation != .ongoing { return failure.reconciliation }
        return nil
    }

    private func clearSidebarSummaryFailure() {
        sidebarSummaryFailure = nil
        summaryReadFailures[.sidebar] = nil
        if sidebarSummaryError != nil { sidebarSummaryError = nil }
    }

    private func resetSidebarSummaryRecovery(clearFailure: Bool) {
        sidebarSummaryRetryTask?.cancel()
        sidebarSummaryRetryTask = nil
        sidebarSummaryRetryOwner = nil
        pendingSidebarSummaryRetry = false
        if isRetryingSidebarSummary { isRetryingSidebarSummary = false }
        if clearFailure { clearSidebarSummaryFailure() }
    }

    func retrySidebarSummary() {
        guard !terminating, let database, currentSidebarSummaryFailure != nil else { return }
        if let owner = sidebarSummaryRetryOwner, summaryRefreshIsCurrent(owner) { return }
        if backgroundSidebarRequest != nil || isLoadingSessions {
            pendingSidebarSummaryRetry = true
            isRetryingSidebarSummary = true
            return
        }
        let owner = SummaryRefreshOwner(database: database, attachment: attachmentGeneration,
                                        configuration: sourceConfigurationRevision)
        summaryRequestID = owner.id
        sidebarSummaryRetryTask?.cancel()
        sidebarSummaryRetryOwner = owner
        let usageEvent = newUsageRecoveryEvent()
        sidebarSummaryRetryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if sidebarSummaryRetryOwner?.id == owner.id {
                    sidebarSummaryRetryOwner = nil
                    sidebarSummaryRetryTask = nil
                    isRetryingSidebarSummary = pendingSidebarSummaryRetry
                }
            }
            guard !Task.isCancelled, summaryRefreshIsCurrent(owner) else { return }
            await reloadSummaries(projectReconciliation: sidebarRecoveryReconciliation(), owner: owner, usageEvent: usageEvent)
        }
        isRetryingSidebarSummary = true
    }

    private func loadProjectSessions(ensuring ensuringSessionID: Int64? = nil, requestedPageCount: Int? = nil) {
        if sessionListProjectKey != selectedProjectCanonicalKey { resetSessionPagination() }
        let request = UUID()
        projectRequestID = request
        sessionListTask?.cancel()
        let key = selectedProjectCanonicalKey
        let pageCount = max(requestedPageCount ?? loadedSessionPageCount, pageState.read(\.requestedDepth))
        guard let database else { isLoadingSessions = false; sessionListTask = nil; return }
        let configuration = sourceConfigurationRevision
        let rootReceipt = rootReceipt(for: database)
        let dataGeneration = sidebarDataGeneration
        func isCurrent() -> Bool {
            !terminating && !Task.isCancelled && self.database === database
                && sourceConfigurationRevision == configuration
                && projectRequestID == request && selectedProjectCanonicalKey == key
        }
        sessionListTask = Task {
            defer {
                finishSessionListRequest(request, database: database, project: key,
                                         configuration: configuration, pageCount: pageCount)
            }
            do {
                #if DEBUG
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_PROJECT_PAGE_HOLD_MS", cappedAt: 30_000,
                    marker: .touch(pathKey: "TRACE_TEST_PROJECT_PAGE_STARTED_PATH")) {
                    try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_PROJECT_PAGE_RELEASE_PATH",
                                                          timeoutMilliseconds: delay)
                }
                try checkSessionReadFailureForUITesting(pagination: false)
                #endif
                let page = try await database.sessionListSnapshot(
                    projectCanonicalKey: key, pageCount: pageCount, ensuringSessionID: ensuringSessionID)
                guard isCurrent() else { return }
                acceptSessionPages(page, attempted: ensuringSessionID, depth: pageCount,
                                   rootReceipt: rootReceipt, dataGeneration: dataGeneration, isCurrent: isCurrent)
            } catch is CancellationError { }
            catch {
                guard isCurrent() else { return }
                recordSummaryReadFailure(error, operation: .sessionList)
                guard isCurrent() else { return }
                updateSessionPage {
                    $0.error = "Could not load sessions. Try again."
                    $0.retry = .reload(pageCount: pageCount)
                }
            }
        }
        updateSessionPage {
            $0.projectKey = key
            $0.requestedDepth = pageCount
            $0.isLoading = true
            $0.error = nil
            $0.retry = nil
        }
    }

    private func finishSessionListRequest(_ request: UUID, database: IndexDatabase,
                                          project: String?, configuration: UInt64, pageCount: Int) {
        guard projectRequestID == request else { return }
        sessionListTask = nil
        if !terminating, !Task.isCancelled, self.database === database,
           selectedProjectCanonicalKey == project, sourceConfigurationRevision != configuration {
            loadProjectSessions(ensuring: selectedSessionID, requestedPageCount: pageCount)
            return
        }
        isLoadingSessions = false
        guard projectRequestID == request else { return }
        drainPendingSidebarAction()
    }

    private func finishBackgroundSidebarRequest(_ request: UUID) {
        guard backgroundSidebarRequest == request else { return }
        backgroundSidebarRequest = nil
        drainPendingSidebarAction()
    }

    private func drainPendingSidebarAction() {
        guard backgroundSidebarRequest == nil, !isLoadingSessions else { return }
        if pendingSidebarSummaryRetry {
            pendingSidebarSummaryRetry = false
            if currentSidebarSummaryFailure != nil { retrySidebarSummary() }
            else if sidebarSummaryRetryOwner == nil { isRetryingSidebarSummary = false }
        }
        guard let pending = pendingSidebarAction else { return }
        pendingSidebarAction = nil
        guard pending.project == selectedProjectCanonicalKey else { return }
        switch pending.action {
        case .loadMore: loadMoreSessions()
        case .retry(.reload(let pageCount)):
            // A successful background read satisfies the Retry only when it
            // accepted the requested depth, including a reissued extra page.
            if let retry = sessionListRetry { performSidebarRetry(retry) }
            else if !pageCoverageSatisfies(pageCount) {
                loadProjectSessions(ensuring: selectedSessionID, requestedPageCount: pageCount)
            }
        case .retry(.nextPage(let pageCount)):
            if let retry = sessionListRetry { performSidebarRetry(retry) }
            else if !pageCoverageSatisfies(pageCount) { loadMoreSessions() }
        }
    }

    private func resetSessionPagination() {
        projectRequestID = UUID()
        backgroundSidebarRequest = nil
        pendingSidebarAction = nil
        sessionListTask?.cancel()
        sessionListTask = nil
        updateSessionPage {
            $0 = .init()
            $0.projectKey = selectedProjectCanonicalKey
        }
    }

    private func pageCoverageSatisfies(_ requestedDepth: Int) -> Bool {
        loadedSessionPageCount >= requestedDepth || !hasMoreSessions
    }

    /// A selection made while the read or its synchronous publications were in
    /// flight gets one replacement attempt. Missing ensured IDs cannot loop.
    private func replacePageForLatestSelection(_ page: LoadedSessionPages, attempted: Int64?, depth: Int,
                                              isCurrent: () -> Bool) -> Bool {
        guard isCurrent(), !automaticNavigationIsCommitted,
              (selectionSourceIdentity?.generation ?? observedContentGeneration) == database?.contentGeneration,
              let selectedSessionID, selectedSessionID != attempted,
              !alreadyEnsuredMissingSelection(selectedSessionID),
              !page.sessions.contains(where: { $0.id == selectedSessionID }) else { return false }
        // An unresolved selection may still belong to another project. Its
        // existing transcript read establishes ownership without a speculative page.
        if let project = selectedProjectCanonicalKey, knownProject(for: selectedSessionID) != project { return false }
        loadProjectSessions(ensuring: selectedSessionID,
                            requestedPageCount: max(depth, pageState.read(\.requestedDepth)))
        return true
    }

    private func acceptSessionPages(_ page: LoadedSessionPages, attempted: Int64?, depth: Int,
                                    rootReceipt: RootSummaryRefresh?, dataGeneration: UUID, isCurrent: () -> Bool) {
        guard page.contentGeneration == nil || page.contentGeneration == database?.contentGeneration else { return }
        if replacePageForLatestSelection(page, attempted: attempted, depth: depth, isCurrent: isCurrent) { return }
        applySessionPages(page, attempted: attempted, rootReceipt: rootReceipt, dataGeneration: dataGeneration, isCurrent: isCurrent)
        guard isCurrent() else { return }
        _ = replacePageForLatestSelection(page, attempted: attempted, depth: depth, isCurrent: isCurrent)
    }

    private func applySessionPages(_ page: LoadedSessionPages, attempted: Int64?, rootReceipt: RootSummaryRefresh?,
                                   dataGeneration: UUID, isCurrent: () -> Bool) {
        guard isCurrent(), let database else { return }
        if let attempted, attempted == selectedSessionID, dataGeneration == sidebarDataGeneration,
           !page.sessions.contains(where: { $0.id == attempted }) {
            missingSelectionAttempt = .init(database: database, session: attempted, request: sessionRequestID,
                project: selectedProjectCanonicalKey, configuration: sourceConfigurationRevision,
                dataGeneration: dataGeneration)
        }
        let previous = publishingPageSelectionMetadata
        publishingPageSelectionMetadata = (database, sessions)
        defer { publishingPageSelectionMetadata = previous }
        let fulfilled = page.pageCount >= pageState.read(\.requestedDepth) || page.nextCursor == nil
        acknowledgeRootSummary(rootReceipt, sessions: true)
        summaryReadFailures[.sessionList] = nil
        if fulfilled { summaryReadFailures[.sessionPage] = nil }
        updateSessionPage {
            $0.sessions = page.sessions
            $0.totalCount = page.totalCount
            $0.cursor = page.nextCursor
            $0.contentGeneration = page.contentGeneration
            $0.pageCount = page.pageCount
            if fulfilled {
                $0.requestedDepth = page.pageCount
                $0.error = nil
                $0.retry = nil
            }
        }
    }

    func retrySessionLoad() {
        guard !terminating, let retry = sessionListRetry else { return }
        if backgroundSidebarRequest != nil {
            pendingSidebarAction = (selectedProjectCanonicalKey, .retry(retry))
            return
        }
        guard !isLoadingSessions else { return }
        performSidebarRetry(retry)
    }

    private func performSidebarRetry(_ retry: SessionListRetry) {
        switch retry {
        case .reload(let pageCount):
            loadProjectSessions(ensuring: selectedSessionID, requestedPageCount: pageCount)
        case .nextPage(let pageCount):
            if !pageCoverageSatisfies(pageCount) { loadMoreSessions() }
        }
    }

    func loadMoreSessions() {
        if let database, observedContentGeneration != database.contentGeneration {
            let depth = max(loadedSessionPageCount + 1, pageState.read(\.requestedDepth))
            ModelPublicationBatch.perform {
                stageAutomaticNavigationCommit()
                if !terminating, self.database === database { loadProjectSessions(requestedPageCount: depth) }
            }
            return
        }
        if backgroundSidebarRequest != nil {
            if pendingSidebarAction == nil {
                pendingSidebarAction = (selectedProjectCanonicalKey, .loadMore)
            }
            return
        }
        guard !isLoadingSessions, let cursor = nextSessionCursor, let database else { return }
        let key = selectedProjectCanonicalKey
        let request = UUID()
        let configuration = sourceConfigurationRevision
        let pageCount = loadedSessionPageCount + 1
        let cursorGeneration = pageState.read(\.contentGeneration)
        func isCurrent() -> Bool {
            !terminating && !Task.isCancelled && self.database === database
                && sourceConfigurationRevision == configuration
                && projectRequestID == request && selectedProjectCanonicalKey == key
        }
        projectRequestID = request
        sessionListTask = Task {
            defer {
                finishSessionListRequest(request, database: database, project: key,
                                         configuration: configuration, pageCount: pageCount)
            }
            do {
                #if DEBUG
                try checkSessionReadFailureForUITesting(pagination: true)
                if let gate = pageBeforeReadGateForTesting {
                    pageBeforeReadWaitingForTesting = true
                    await gate.value
                    pageBeforeReadWaitingForTesting = false
                }
                #endif
                let page = try await database.sessionsPage(projectCanonicalKey: key, cursor: cursor)
                #if DEBUG
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_NEXT_PAGE_HOLD_MS", cappedAt: 30_000,
                    marker: .touch(pathKey: "TRACE_TEST_NEXT_PAGE_STARTED_PATH")) {
                    try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_NEXT_PAGE_RELEASE_PATH",
                                                          timeoutMilliseconds: delay)
                }
                if let gate = sessionPageReadGateForTesting { await gate.value }
                #endif
                try Task.checkCancellation()
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_SESSION_PAGE_DELAY_MS", cappedAt: 5_000,
                    marker: .touch(pathKey: "TRACE_TEST_SESSION_PAGE_STARTED_PATH")
                ) {
                    try await Task.sleep(for: .milliseconds(delay))
                }
                guard isCurrent() else { return }
                guard page.contentGeneration == cursorGeneration, cursorGeneration == database.contentGeneration else {
                    ModelPublicationBatch.perform {
                        stageAutomaticNavigationCommit()
                        guard !terminating, self.database === database, selectedProjectCanonicalKey == key,
                              sourceConfigurationRevision == configuration else { return }
                        loadProjectSessions(requestedPageCount: pageCount)
                    }
                    return
                }
                summaryReadFailures[.sessionPage] = nil
                updateSessionPage {
                    let existing = Set($0.sessions.map(\.id))
                    $0.sessions.append(contentsOf: page.sessions.filter { !existing.contains($0.id) })
                    $0.sessions.sort { ($0.lastActivityMilliseconds, $0.id) > ($1.lastActivityMilliseconds, $1.id) }
                    $0.totalCount = page.totalCount
                    $0.cursor = page.nextCursor
                    $0.contentGeneration = page.contentGeneration
                    $0.pageCount = pageCount
                    $0.requestedDepth = pageCount
                    $0.error = nil
                    $0.retry = nil
                }
                guard isCurrent() else { return }
                if let selectedSessionID, !alreadyEnsuredMissingSelection(selectedSessionID),
                   !sessions.contains(where: { $0.id == selectedSessionID }),
                   key == nil || knownProject(for: selectedSessionID) == key {
                    loadProjectSessions(ensuring: selectedSessionID, requestedPageCount: pageCount)
                }
            } catch is CancellationError {
                TraceTestHooks.touch(pathKey: "TRACE_TEST_SESSION_PAGE_CANCELLED_PATH")
            }
            catch {
                guard isCurrent() else { return }
                recordSummaryReadFailure(error, operation: .sessionPage)
                guard isCurrent() else { return }
                updateSessionPage {
                    $0.error = "Could not load more sessions. Try again."
                    $0.retry = .nextPage(pageCount: pageCount)
                }
            }
        }
        updateSessionPage {
            $0.isLoading = true
            $0.requestedDepth = max($0.requestedDepth, pageCount)
            $0.error = nil
            $0.retry = nil
        }
    }

    func selectSidebarSession(_ session: SessionSummary) {
        selectSession(session.id, source: SelectionSourceIdentity.from(session), cachedSession: session)
    }

    func selectSession(_ sessionID: Int64, showWindow: Bool = false, messageID: Int64? = nil, preservingMainSearch: Bool = false) {
        let row = sessions.first { $0.id == sessionID } ?? recentSessions.first { $0.id == sessionID }
        selectSession(sessionID, showWindow: showWindow, messageID: messageID,
            preservingMainSearch: preservingMainSearch, source: row.flatMap(SelectionSourceIdentity.from), cachedSession: row)
    }

    private func selectSession(_ sessionID: Int64, showWindow: Bool = false, messageID: Int64? = nil,
                               preservingMainSearch: Bool = false, source: SelectionSourceIdentity?, cachedSession: SessionSummary? = nil) {
        if let source, let database, !source.generation.belongsToSameDatabase(as: database.contentGeneration) { return }
        let matchesSource = source?.reference.map { reference in
            selectionSourceIdentity?.reference.map { reference.representsSameSession(as: $0) } ?? false
        } ?? (source == nil)
        if selectedSessionID == sessionID, selectedSession != nil, messageID == nil, matchesSource,
           selectionSourceIdentity?.generation == database?.contentGeneration,
           source == nil || source?.generation == selectionSourceIdentity?.generation {
            if pendingSelectionCompletion != nil {
                if showWindow { pendingSelectionCompletion?.showWindow = true }
                if transcriptBanner != nil { showPendingSelectionWindow() }
            } else if showWindow {
                NotificationCenter.default.post(name: .traceShowMainWindow, object: nil)
            }
            return
        }
        saveCurrentNavigationReference()
        automaticNavigation = nil
        pendingMessageRestore = nil
        settings.pendingNavigationReference = nil
        let request = UUID(), ownerDatabase = database
        sessionRequestID = request
        func isCurrent() -> Bool {
            !terminating && database === ownerDatabase && sessionRequestID == request
        }
        ModelPublicationBatch.perform {
            selectionSourceIdentity = source ?? cachedSession.flatMap(SelectionSourceIdentity.from) ?? ownerDatabase.map { .init(sessionID: sessionID, generation: $0.contentGeneration, reference: nil) }
            if let prepared = settings.preparedNavigationRecovery {
                let reference = selectionSourceIdentity?.reference
                settings.preparedNavigationRecovery = .init(owner: prepared.owner, generation: prepared.generation, reference: reference)
                settings.pendingNavigationReference = reference
            }
            rememberSelectionProject(knownProject(for: sessionID), sessionID: sessionID)
            invalidateTranscriptSettlement()
            pausedTranscriptPreservation = nil
            cancelTranscriptRecovery(clearPresentation: false)
            cancelPendingSelectionTranscriptRead()
            if !preservingMainSearch { mainSearchReturnContext = nil; mainSearchReturnAnchor = nil; mainSearchReturnReference = nil }
            pendingSelectionCompletion = nil
            mayRestoreSession = false
            settings.lastSessionID = selectionSourceIdentity?.generation == database?.contentGeneration ? sessionID : nil
            guard isCurrent() else { return }
            lastAppliedTranscriptReadRevision = 0
            setRequestedMessage(messageID, reference: selectionSourceIdentity?.reference)
            if let database {
                pendingSelectionCompletion = .init(database: database, sessionID: sessionID, requestID: request,
                                                   showWindow: showWindow, preservingMainSearch: preservingMainSearch)
            }
            resetTranscriptValues(sessionID: sessionID, session: cachedSession)
        }
        guard isCurrent() else { return }
        if let database, let source = selectionSourceIdentity, source.generation != database.contentGeneration {
            let reset = RebuildResetReceipt(); reset.commit()
            let navigation = AutomaticNavigation(database: database, reset: reset, reference: source.reference,
                sessionID: sessionID, request: request, bookmark: scrollPositions[sessionID], savedBookmarks: [],
                searchAnchor: mainSearchReturnAnchor, searchReference: nil,
                depth: max(loadedSessionPageCount, pageState.read(\.requestedDepth)),
                messageIntent: currentAutomaticMessageIntent())
            automaticNavigation = navigation
            settings.lastSessionID = nil
            guard isCurrent() else { return }
            settings.pendingNavigationReference = source.reference
            updateTranscript { $0.absence = .init(database: database, sessionID: sessionID, requestID: request, paused: true) }
            guard isCurrent() else { return }
            if !indexWorkflow.isActive { Task { await restoreAutomaticNavigation(after: progress, event: UUID()) } }
            return
        }
        if !preservingMainSearch {
            hasSearchReturnContext = false
            guard isCurrent() else { return }
        }
        if sidebarRevealRequest?.sessionID != sessionID {
            invalidateSidebarRevealRequest()
            guard isCurrent() else { return }
        }
        if let cachedSession {
            let changedProject = adoptProjectIdentity(from: cachedSession)
            guard isCurrent() else { return }
            if changedProject { loadProjectSessions(ensuring: sessionID) }
            guard isCurrent() else { return }
        }
        if !preservingMainSearch { deferMainSearchForSessionNavigation() }
        guard isCurrent(), let database else { return }
        // Summaries can await the database result independently of the UI callback.
        let readTask = Task { () -> TranscriptReadOutcome in
            guard !Task.isCancelled,
                  transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request) else { return .superseded }
            if let delay = TraceTestHooks.delayMilliseconds(
                for: "TRACE_TEST_SELECTION_READ_HOLD_MS", cappedAt: 30_000,
                marker: .touch(pathKey: "TRACE_TEST_SELECTION_READ_ENTERED_PATH")
            ) {
                do {
                    try await TraceTestHooks.waitForRelease(
                        pathKey: "TRACE_TEST_SELECTION_READ_RELEASE_PATH", timeoutMilliseconds: delay
                    )
                } catch { return .superseded }
                guard !Task.isCancelled,
                      transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request) else { return .superseded }
            }
            #if DEBUG
            if let gate = selectionTranscriptReadGateForTesting {
                selectionTranscriptReadWaitingForTesting = true
                await gate.value
                selectionTranscriptReadWaitingForTesting = false
            }
            guard !Task.isCancelled,
                  transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request) else { return .superseded }
            #endif
            return await readTranscript(database: database, sessionID: sessionID, request: request)
        }
        pendingSelectionTranscriptRead = .init(requestID: request, task: readTask)
        Task {
            defer {
                if pendingSelectionTranscriptRead?.requestID == request { pendingSelectionTranscriptRead = nil }
            }
            let outcome = await readTask.value
            #if DEBUG
            if case .snapshot = outcome, let gate = selectionTranscriptGateForTesting {
                selectionTranscriptWaitingForTesting = true
                await gate.value
                selectionTranscriptWaitingForTesting = false
            }
            #endif
            guard transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request) else { return }
            guard let snapshot = recoverableSnapshot(outcome, database: database, sessionID: sessionID, request: request) else { return }
            let acceptance = acceptTranscript(snapshot)
            assert(acceptance != .requiresRows, "Selection reads always contain complete rows")
            if acceptance == .accepted {
                applyTranscript(snapshot, deletionIsConfirmed: false)
            }
        }
    }

    func openSession(_ session: SessionSummary) {
        let source = SelectionSourceIdentity.from(session)
        guard prepareExternalSessionSelection(
            projectID: session.projectID,
            projectCanonicalKey: session.projectCanonicalKey,
            projectDisplayName: nil,
            sessionID: session.id
        ) else { return }
        selectSession(session.id, showWindow: true, source: source, cachedSession: session)
    }

    func openSearchResult(_ result: SearchResult, fromMainSearch: Bool = false, anchor: SearchResultAnchor? = nil) {
        let source = result.contentGeneration.map { SelectionSourceIdentity(sessionID: result.sessionID, generation: $0, reference: result.navigationReference) }
        if fromMainSearch {
            cancelAutomaticSearch()
            if mainSearchNeedsRefresh { mainSearch.markResultsStale() }
            mainSearch.suspendForNavigation()
            mainSearchReturnContext = .init(projectID: selectedProjectID,
                                           canonicalKey: selectedProjectCanonicalKey,
                                           displayName: selectedProjectDisplayName)
            hasSearchReturnContext = true
            mainSearchReturnAnchor = anchor
            mainSearchReturnReference = result.navigationReference
        }
        guard prepareExternalSessionSelection(
            projectID: result.projectID,
            projectCanonicalKey: result.projectCanonicalKey,
            projectDisplayName: result.projectName,
            sessionID: result.sessionID
        ) else { return }
        let cached = (sessions + recentSessions).first {
            $0.id == result.sessionID && $0.contentGeneration == result.contentGeneration
                && $0.navigationReference?.unanchored == result.navigationReference?.unanchored
        }
        selectSession(result.sessionID, showWindow: true, messageID: result.id,
            preservingMainSearch: fromMainSearch, source: source, cachedSession: cached)
    }

    private func prepareExternalSessionSelection(
        projectID: Int64,
        projectCanonicalKey: String,
        projectDisplayName: String?,
        sessionID: Int64
    ) -> Bool {
        let owner = database, request = sessionRequestID, attachment = attachmentGeneration
        ModelPublicationBatch.perform {
            rememberSelectionProject(projectCanonicalKey, sessionID: sessionID)
            let project = projects.first { $0.canonicalKey == projectCanonicalKey }
            let resolvedDisplayName = project?.displayName ?? projectDisplayName
            selectedProjectID = project?.id ?? projectID
            selectedProjectCanonicalKey = projectCanonicalKey
            selectedProjectDisplayName = resolvedDisplayName

            let filter = projectFilter.trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty,
               resolvedDisplayName?.localizedCaseInsensitiveContains(filter) != true {
                projectFilter = ""
            }
            setSidebarRevealRequest(
                .init(projectCanonicalKey: projectCanonicalKey, sessionID: sessionID)
            )
            loadProjectSessions(ensuring: sessionID)
        }
        return !terminating && database === owner && sessionRequestID == request && attachmentGeneration == attachment
    }

    @discardableResult
    private func adoptProjectIdentity(from session: SessionSummary) -> Bool {
        let previousCanonicalKey = selectedProjectCanonicalKey
        let previousDisplayName = selectedProjectDisplayName
        let project = projects.first { $0.canonicalKey == session.projectCanonicalKey }
        selectedProjectCanonicalKey = session.projectCanonicalKey
        selectedProjectID = project?.id ?? session.projectID
        selectedProjectDisplayName = project?.displayName ?? (
            previousCanonicalKey == session.projectCanonicalKey
                ? previousDisplayName
                : nil
        )
        return previousCanonicalKey != session.projectCanonicalKey
    }

    private func setSidebarRevealRequest(_ request: SidebarRevealRequest) {
        sidebarRevealFallbackTask?.cancel()
        sidebarProjectRevealAcknowledged = false
        sidebarSessionRevealAcknowledged = false
        sidebarRevealRequest = request
        let delay = TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_SIDEBAR_REVEAL_FALLBACK_DELAY_MS", cappedAt: 5_000
        ) ?? 5_000
        let clock = clock
        if TraceTestHooks.isUITesting, TraceTestHooks.environment["TRACE_TEST_PROJECT_AVAILABILITY_RELEASE_PATH"] != nil {
            TraceTestHooks.touch(pathKey: "TRACE_TEST_PROJECT_AVAILABILITY_ENTERED_PATH")
            Task { @MainActor [weak self] in
                try? await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_PROJECT_AVAILABILITY_RELEASE_PATH", timeoutMilliseconds: 15_000)
                guard let self, self.sidebarRevealRequest?.token == request.token else { return }
                self.objectWillChange.send()
            }
        }
        sidebarRevealFallbackTask = Task { [weak self] in
            do {
                if TraceTestHooks.isUITesting {
                    for key in ["TRACE_TEST_SIDEBAR_PROJECT_REVEAL_RELEASE_PATH", "TRACE_TEST_PROJECT_AVAILABILITY_RELEASE_PATH"]
                        where TraceTestHooks.environment[key] != nil {
                        try await TraceTestHooks.waitForRelease(pathKey: key, timeoutMilliseconds: 15_000)
                    }
                }
                try await clock.sleep(for: .milliseconds(delay))
            }
            catch { return }
            guard let self, self.sidebarRevealRequest?.token == request.token else { return }
            TraceTestHooks.touch(pathKey: "TRACE_TEST_SIDEBAR_REVEAL_FALLBACK_PATH")
            self.invalidateSidebarRevealRequest(token: request.token)
        }
    }

    private func invalidateSidebarRevealRequest(token: UUID? = nil) {
        if let token, sidebarRevealRequest?.token != token { return }
        sidebarRevealFallbackTask?.cancel()
        sidebarRevealFallbackTask = nil
        sidebarRevealRequest = nil
        sidebarProjectRevealAcknowledged = false
        sidebarProjectMaterializedToken = nil
        sidebarSessionRevealAcknowledged = false
    }

    func claimSidebarProjectMaterialization(token: UUID) -> Bool {
        guard sidebarRevealRequest?.token == token, sidebarProjectMaterializedToken != token else { return false }
        sidebarProjectMaterializedToken = token
        return true
    }

    func acknowledgeSidebarProjectReveal(token: UUID) {
        guard sidebarRevealRequest?.token == token else { return }
        sidebarProjectRevealAcknowledged = true
        TraceTestHooks.touch(pathKey: "TRACE_TEST_SIDEBAR_PROJECT_REVEAL_ACK_PATH")
        finishSidebarRevealIfAcknowledged()
    }

    func cancelSidebarReveal(token: UUID) {
        guard sidebarRevealRequest?.token == token else { return }
        TraceTestHooks.touch(pathKey: "TRACE_TEST_SIDEBAR_REVEAL_CANCELLED_PATH")
        invalidateSidebarRevealRequest(token: token)
    }

    func acknowledgeSidebarSessionReveal(token: UUID) {
        guard sidebarRevealRequest?.token == token else { return }
        sidebarSessionRevealAcknowledged = true
        finishSidebarRevealIfAcknowledged()
    }

    private func finishSidebarRevealIfAcknowledged() {
        guard sidebarProjectRevealAcknowledged,
              sidebarSessionRevealAcknowledged else { return }
        invalidateSidebarRevealRequest()
    }

    func copyMessage(id: Int64) {
        if automaticNavigationIsCommitted || selectionSourceIdentity?.generation != database?.contentGeneration {
            guard let cached = hydratedMessages[id] else { return }
            writeMessageToPasteboard(cached)
            return
        }
        guard let coordinator else { return }
        let ownerDatabase = database, request = sessionRequestID
        let generation = selectionSourceIdentity?.generation
        #if DEBUG
        copyReadFinishedForTesting = false
        #endif
        Task {
            #if DEBUG
            defer { copyReadFinishedForTesting = true }
            #endif
            do {
                #if DEBUG
                if let gate = copyReadGateForTesting {
                    copyReadGateForTesting = nil
                    copyReadWaitingForTesting = true
                    await gate.value
                    copyReadWaitingForTesting = false
                }
                #endif
                let message = try await coordinator.hydrate(messageID: id, expectedGeneration: generation)
                guard !terminating, database === ownerDatabase, sessionRequestID == request,
                      !automaticNavigationIsCommitted else { return }
                writeMessageToPasteboard(message)
            } catch is CancellationError {
                return
            } catch {
                guard !terminating, database === ownerDatabase, sessionRequestID == request,
                      generation == database?.contentGeneration else { return }
                startupError = "Could not copy message: \(error.localizedDescription)"
            }
        }
    }

    private func writeMessageToPasteboard(_ message: HydratedMessage) {
        let sections = message.sections
        let text = [sections.prose, sections.toolInvocation, sections.toolOutput, sections.reasoning]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func hydrate(_ message: MessageSummary) {
        guard !automaticNavigationIsCommitted,
              selectionSourceIdentity?.generation == database?.contentGeneration else { return }
        let identity = MessageIdentity(message)
        guard messageIdentities[message.id] == identity else { return }
        if hydratedMessages[message.id] != nil {
            hydrationOrder.removeAll { $0 == message.id }
            hydrationOrder.append(message.id)
            return
        }
        guard hydrationFailures[message.id] == nil, let coordinator else { return }
        if let active = hydratingMessageIDs[message.id],
           active.epoch == hydrationEpoch, active.identity == identity { return }
        let active = HydrationRequest(epoch: hydrationEpoch, identity: identity)
        hydratingMessageIDs[message.id] = active
        Task {
            defer {
                if hydratingMessageIDs[message.id]?.token == active.token {
                    hydratingMessageIDs.removeValue(forKey: message.id)
                }
            }
            let start = ContinuousClock.now
            do {
                TraceTestHooks.appendLine(String(message.id), pathKey: "TRACE_TEST_HYDRATION_REQUESTS_PATH")
                let failureIndex = TraceTestHooks.environment["TRACE_TEST_FAIL_HYDRATION_MESSAGE_INDEX"].flatMap(Int.init)
                if (failureIndex == nil || messages.firstIndex(where: { $0.id == message.id }) == failureIndex),
                   TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_HYDRATION_ONCE") {
                    throw SessionSourceError.unreadableFile("Synthetic read failure")
                }
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_TRANSCRIPT_HYDRATION_DELAY_MS",
                    marker: .line(String(message.id), pathKey: "TRACE_TEST_TRANSCRIPT_HYDRATION_STARTED_PATH")
                ) {
                    try await TraceTestHooks.waitForRelease(
                        pathKey: "TRACE_TEST_TRANSCRIPT_HYDRATION_RELEASE_PATH", timeoutMilliseconds: delay
                    )
                }
                let hydrated = try await coordinator.hydrate(message)
                #if DEBUG
                if let gate = hydrationPublicationGateForTesting {
                    hydrationPublicationWaitingForTesting = true
                    await gate.value
                    hydrationPublicationWaitingForTesting = false
                }
                #endif
                if TraceTestHooks.isUITesting,
                   TraceTestHooks.environment["TRACE_TEST_HYDRATION_RESULT_RELEASE_PATH"] != nil {
                    TraceTestHooks.appendLine(String(message.id), pathKey: "TRACE_TEST_HYDRATION_RESULT_ENTERED_PATH")
                    try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_HYDRATION_RESULT_RELEASE_PATH",
                                                           timeoutMilliseconds: 30_000)
                }
                guard hydrationIsCurrent(active) else { return }
                TraceTestHooks.appendLine(String(message.id), pathKey: "TRACE_TEST_TRANSCRIPT_HYDRATION_COMPLETED_PATH")
                var cache = hydratedMessages
                cache[message.id] = hydrated
                hydrationOrder.removeAll { $0 == message.id }
                hydrationOrder.append(message.id)
                if hydrationOrder.count > hydrationCacheLimit {
                    let evicted = hydrationOrder.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                hydratedMessages = cache
                guard hydrationIsCurrent(active) else { return }
                let elapsed = start.duration(to: .now)
                let milliseconds = Double(elapsed.components.seconds) * 1_000
                    + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000
                try? await diagnostics.recordOpen(hydrationMilliseconds: milliseconds)
            } catch {
                guard hydrationIsCurrent(active) else { return }
                hydrationFailures[message.id] = error.localizedDescription
            }
        }
    }

    private func hydrationIsCurrent(_ request: HydrationRequest) -> Bool {
        selectionSourceIdentity?.generation == database?.contentGeneration && hydrationEpoch == request.epoch
            && messageIdentities[request.identity.id] == request.identity
            && hydratingMessageIDs[request.identity.id]?.token == request.token
    }

    private enum TranscriptAcceptanceResult: Equatable {
        case accepted
        case stale
        case requiresRows
    }

    private func transcriptRequestIsCurrent(
        database: IndexDatabase, sessionID: Int64, request: UUID, summary: UUID? = nil
    ) -> Bool {
        !automaticNavigationIsCommitted && self.database === database
            && (selectionSourceIdentity?.generation ?? observedContentGeneration) == database.contentGeneration
            && selectedSessionID == sessionID
            && sessionRequestID == request && (summary == nil || summaryRequestID == summary)
    }

    private func cancelPendingSelectionTranscriptRead() {
        let read = pendingSelectionTranscriptRead
        pendingSelectionTranscriptRead = nil
        read?.task.cancel()
    }

    private enum RecreatedSourceSelection { case unchanged, handled, failed(String) }

    /// A committed source replacement can recreate a session row without a
    /// database reset. Numeric absence must first be checked against the owned
    /// stable source identity; reuse the existing coherent restoration handoff.
    private func restoreRecreatedSourceSelection(database: IndexDatabase, sessionID: Int64,
            request: UUID, summary: UUID?, terminal: TerminalSummaryReceipt?) async -> RecreatedSourceSelection {
        guard !indexWorkflow.isActive,
              let source = selectionSourceIdentity, source.sessionID == sessionID,
              source.generation == database.contentGeneration, let reference = source.reference else { return .unchanged }
        if let navigation = automaticNavigation, automaticNavigationIsCurrent(navigation), !navigation.reset.isDeferred {
            // A current unsent rebuild owns its captured navigation too. Its
            // eventual restoration uses the same stable source reference.
            return .handled
        }
        let attachment = attachmentGeneration, configuration = sourceConfigurationRevision
        let generation = database.contentGeneration, workflow = indexWorkflow.generation
        func contextIsCurrent() -> Bool {
            !indexWorkflow.isActive && indexWorkflow.generation == workflow
                && attachmentGeneration == attachment && sourceConfigurationRevision == configuration
                && database.contentGeneration == generation && terminalSummaryTranscriptIsCurrent(terminal)
        }
        func isCurrent() -> Bool {
            !Task.isCancelled && contextIsCurrent()
                && transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary)
        }
        do {
            let resolved = try await database.resolveNavigationReference(reference.unanchored)
            guard isCurrent() else { return .handled }
            guard let resolved, resolved.session.id != sessionID else { return .unchanged }
            saveCurrentNavigationReference()
            let ownedReference = visitedNavigationReferences[sessionID] ?? reference
            let bookmark = scrollPositions[sessionID]
            let saved = SavedResetBookmark(reference: ownedReference, bookmark: bookmark,
                revision: bookmarkRevisions[sessionID] ?? 0)
            // This receipt describes the already-committed source replacement;
            // it is independent of every retained rebuild request's reset debt.
            let committedSource = RebuildResetReceipt(); committedSource.commit()
            let navigation = AutomaticNavigation(database: database, reset: committedSource, reference: ownedReference,
                sessionID: sessionID, request: request, bookmark: bookmark, savedBookmarks: [saved],
                searchAnchor: hasSearchReturnContext ? mainSearchReturnAnchor : nil,
                searchReference: hasSearchReturnContext ? mainSearchReturnReference : nil,
                depth: max(loadedSessionPageCount, pageState.read(\.requestedDepth)),
                messageIntent: currentAutomaticMessageIntent(), replacesSourceRow: true)
            navigation.committed = true
            automaticNavigation = navigation
            settings.pendingNavigationReference = ownedReference
            guard contextIsCurrent(), automaticNavigationIsCurrent(navigation) else { return .handled }
            settings.lastSessionID = nil
            guard contextIsCurrent(), automaticNavigationIsCurrent(navigation) else { return .handled }
            await restoreAutomaticNavigation(after: progress, event: UUID())
            return .handled
        } catch is CancellationError { return .handled }
        catch {
            guard isCurrent() else { return .handled }
            recordSummaryReadFailure(error, operation: .restoration)
            return .failed("Could not refresh this session. Try again.")
        }
    }

    private func readTranscript(database: IndexDatabase, sessionID: Int64, request: UUID,
                                summary: UUID? = nil, terminal: TerminalSummaryReceipt? = nil) async -> TranscriptReadOutcome {
        let outcome: TranscriptReadOutcome
        do { outcome = .snapshot(try await database.transcriptSnapshot(sessionID: sessionID,
            expectedGeneration: selectionSourceIdentity?.generation ?? observedContentGeneration,
            expectedReference: selectionSourceIdentity?.reference)) }
        catch is CancellationError { return .superseded }
        catch { outcome = .failed(error.localizedDescription) }
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return .superseded }
        if case .snapshot(let snapshot) = outcome, snapshot.session == nil {
            switch await restoreRecreatedSourceSelection(database: database, sessionID: sessionID,
                    request: request, summary: summary, terminal: terminal) {
            case .unchanged: break
            case .handled: return .superseded
            case .failed(let error): return .failed(error)
            }
        }
        return outcome
    }

    private func completeTranscriptRead(
        database: IndexDatabase, sessionID: Int64, request: UUID, summary: UUID? = nil,
        terminal: TerminalSummaryReceipt? = nil
    ) async -> TranscriptReadOutcome {
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return .superseded }
        #if DEBUG
        if let gate = transcriptRecoveryReadGateForTesting {
            transcriptRecoveryReadWaitingForTesting = true
            await gate.value
            transcriptRecoveryReadWaitingForTesting = false
        }
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return .superseded }
        #endif
        let outcome = await readTranscript(database: database, sessionID: sessionID, request: request, summary: summary, terminal: terminal)
        #if DEBUG
        if let gate = transcriptRecoveryPublicationGateForTesting {
            transcriptRecoveryPublicationWaitingForTesting = true
            await gate.value
            transcriptRecoveryPublicationWaitingForTesting = false
        }
        #endif
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return .superseded }
        return outcome
    }

    private func cancelTranscriptRecovery(clearPresentation: Bool = true) {
        transcriptRecoveryEpisode = nil
        transcriptRecoveryTask?.cancel()
        transcriptRecoveryTask = nil
        if clearPresentation { transcriptReadError = nil }
    }

    var targetLookupFailureIsVisible: Bool {
        transcriptState.read(\.targetLookupFailed) && pendingMessageRestore.map(pendingMessageIsCurrent) == true
            && transcriptBanner == nil
    }
    func retrySearchTarget() {
        Task { await restorePendingMessageIntent(event: UUID()) }
    }

    func retrySelectedTranscript() {
        if pendingMessageRestore != nil {
            Task { await restorePendingMessageIntent(event: UUID()) }
            // Explicit Retry refreshes readable content even during indexing.
        }
        if automaticNavigationIsCommitted {
            let event = UUID()
            Task { await restoreAutomaticNavigation(after: progress, event: event) }
            return
        }
        guard let database, let sessionID = selectedSessionID, !terminating else { return }
        cancelTranscriptRecovery(clearPresentation: false)
        scheduleTranscriptRecovery(error: "Could not read the selected session.", database: database,
                                   sessionID: sessionID, request: sessionRequestID, immediately: true)
    }

    private func transcriptRecoveryIsCurrent(_ episode: TranscriptRecoveryEpisode, summary: UUID? = nil) -> Bool {
        !terminating && transcriptRecoveryEpisode?.id == episode.id
            && transcriptRequestIsCurrent(database: episode.database, sessionID: episode.sessionID,
                                          request: episode.requestID, summary: summary)
    }

    private func publishExhaustedTranscriptReadError(_ episode: TranscriptRecoveryEpisode, summary: UUID? = nil) {
        guard let current = transcriptRecoveryEpisode, case .exhausted(let error) = current.phase,
              transcriptRecoveryIsCurrent(episode, summary: summary) else { return }
        transcriptReadError = error
        // Publications can synchronously replace the selection or start another workflow.
        guard transcriptRecoveryIsCurrent(episode, summary: summary) else { return }
        if !indexWorkflow.isActive, let absence = transientTranscriptAbsence,
           absence.database === episode.database, absence.sessionID == episode.sessionID,
           absence.requestID == episode.requestID {
            transientTranscriptAbsence = nil
        }
        guard transcriptRecoveryIsCurrent(episode, summary: summary) else { return }
        TraceTestHooks.touch(pathKey: "TRACE_TEST_TRANSCRIPT_RECOVERY_EXHAUSTED_PATH")
        showPendingSelectionWindow()
    }

    private func invalidateTranscriptSettlement() {
        transcriptSettlement = nil
        transcriptSettlementTask?.cancel()
        transcriptSettlementTask = nil
    }

    private func transcriptSettlementIsCurrent(_ owner: TranscriptSettlement) -> Bool {
        guard let current = transcriptSettlement, current.id == owner.id else { return false }
        return !terminating && database === owner.database
            && attachmentGeneration == owner.attachment && sourceConfigurationRevision == owner.configuration
            && indexWorkflow.generation == owner.workflow && !indexWorkflow.isActive && pendingAttachment == nil
            && selectedSessionID == owner.sessionID && sessionRequestID == owner.requestID
            && summaryRequestID == owner.summaryID
    }

    private func resumePausedTranscriptFeedback() {
        guard indexWorkflow.isActive, let absence = pausedTranscriptPreservation,
              transcriptRequestIsCurrent(database: absence.database, sessionID: absence.sessionID, request: absence.requestID) else { return }
        if transientTranscriptAbsence == nil || transientTranscriptAbsence?.paused == true {
            var updating = absence
            updating.paused = false
            transientTranscriptAbsence = updating
        }
    }

    @discardableResult
    private func settleTranscriptFeedback() -> Task<Void, Never>? {
        // This is workflow-owned work; the delivery task may already be cancelled.
        guard !terminating, !indexWorkflow.isActive, pendingAttachment == nil, let database else { return nil }
        guard transientTranscriptAbsence != nil || pausedTranscriptPreservation != nil || transcriptRecoveryEpisode != nil else { return nil }
        if let current = transcriptSettlement,
           current.database === database, current.attachment == attachmentGeneration,
           current.configuration == sourceConfigurationRevision, current.workflow == indexWorkflow.generation,
           current.sessionID == selectedSessionID, current.requestID == sessionRequestID,
           current.summaryID == summaryRequestID { return transcriptSettlementTask }
        invalidateTranscriptSettlement()
        let owner = TranscriptSettlement(database: database, attachment: attachmentGeneration,
            configuration: sourceConfigurationRevision, workflow: indexWorkflow.generation,
            sessionID: selectedSessionID, requestID: sessionRequestID, summaryID: summaryRequestID,
            revalidateAbsence: transcriptRecoveryEpisode == nil)
        transcriptSettlement = owner
        if let absence = transientTranscriptAbsence,
           transcriptRequestIsCurrent(database: absence.database, sessionID: absence.sessionID, request: absence.requestID) {
            var paused = absence
            paused.paused = true
            pausedTranscriptPreservation = paused
            // Keep selection protection without an intermediate paused banner
            // when the current episode already has exhausted read-error feedback.
            let exhausted: Bool
            if let episode = transcriptRecoveryEpisode, transcriptRecoveryIsCurrent(episode),
               case .exhausted = episode.phase { exhausted = true }
            else { exhausted = false }
            if !absence.paused && !exhausted { transientTranscriptAbsence = paused }
        }
        guard transcriptSettlementIsCurrent(owner) else { return nil }
        transcriptSettlementTask = Task { [weak self] in
            guard let self else { return }
            defer { if transcriptSettlement?.id == owner.id { transcriptSettlementTask = nil } }
            #if DEBUG
            if let gate = transcriptSettlementGateForTesting {
                transcriptSettlementWaitingForTesting = true
                await gate.value
                transcriptSettlementWaitingForTesting = false
            }
            #endif
            guard !Task.isCancelled, transcriptSettlementIsCurrent(owner) else { return }
            if let episode = transcriptRecoveryEpisode, transcriptRecoveryIsCurrent(episode) {
                if case .exhausted = episode.phase { publishExhaustedTranscriptReadError(episode) }
                return // Running recovery owns its existing bounded budget.
            }
            // A recovery that finished while settlement waited has already
            // revalidated the absence; its completion must not admit another read.
            guard owner.revalidateAbsence, let sessionID = owner.sessionID, let absence = pausedTranscriptPreservation,
                  absence.database === database, absence.sessionID == sessionID, absence.requestID == owner.requestID else { return }
            let outcome = await completeTranscriptRead(database: database, sessionID: sessionID, request: owner.requestID,
                                                      summary: owner.summaryID)
            guard !Task.isCancelled, transcriptSettlementIsCurrent(owner) else { return }
            guard let snapshot = recoverableSnapshot(outcome, database: database, sessionID: sessionID,
                                                     request: owner.requestID, summary: owner.summaryID),
                  acceptTranscript(snapshot) == .accepted else { return }
            applyTranscript(snapshot, reconcilingProject: true)
        }
        return transcriptSettlementTask
    }

    private func scheduleTranscriptRecovery(error: String, database: IndexDatabase, sessionID: Int64,
                                            request: UUID, immediately: Bool = false, summary: UUID? = nil) {
        guard !terminating, !Task.isCancelled,
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return }
        if var episode = transcriptRecoveryEpisode {
            guard transcriptRecoveryIsCurrent(episode, summary: summary) else { return }
            if case .exhausted = episode.phase {
                episode.phase = .exhausted(error)
                transcriptRecoveryEpisode = episode
                publishExhaustedTranscriptReadError(episode, summary: summary)
            }
            return
        }
        let episode = TranscriptRecoveryEpisode(database: database, sessionID: sessionID, requestID: request)
        transcriptRecoveryEpisode = episode
        transcriptRecoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if transcriptRecoveryEpisode?.id == episode.id { transcriptRecoveryTask = nil }
            }
            #if DEBUG
            if let gate = transcriptRecoveryStartGateForTesting {
                transcriptRecoveryStartGateForTesting = nil
                transcriptRecoveryStartWaitingForTesting = true
                await gate.value
                transcriptRecoveryStartWaitingForTesting = false
            }
            #endif
            var lastError = error
            let delays: [Duration] = immediately ? [.zero, .milliseconds(250), .seconds(1), .seconds(4)]
                                                 : [.milliseconds(250), .seconds(1), .seconds(4)]
            for delay in delays {
                do { try await clock.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, transcriptRecoveryIsCurrent(episode) else { return }
                let outcome = await completeTranscriptRead(database: database, sessionID: sessionID, request: request)
                guard !Task.isCancelled, transcriptRecoveryIsCurrent(episode) else { return }
                switch outcome {
                case .superseded: return
                case .failed(let error): lastError = error
                case .snapshot(let snapshot):
                    guard acceptTranscript(snapshot) == .accepted else { continue }
                    applyTranscript(snapshot, reconcilingProject: true)
                    if immediately { TraceTestHooks.touch(pathKey: "TRACE_TEST_READER_RETRY_COMPLETED_PATH") }
                    return
                }
            }
            guard !Task.isCancelled, transcriptRecoveryIsCurrent(episode) else { return }
            var exhausted = episode
            exhausted.phase = .exhausted(lastError)
            transcriptRecoveryEpisode = exhausted
            publishExhaustedTranscriptReadError(exhausted)
        }
    }

    private func recoverableSnapshot(_ outcome: TranscriptReadOutcome, database: IndexDatabase,
                                     sessionID: Int64, request: UUID, summary: UUID? = nil,
                                     terminal: TerminalSummaryReceipt? = nil) -> SessionTranscriptSnapshot? {
        guard terminalSummaryTranscriptIsCurrent(terminal) else { return nil }
        switch outcome {
        case .snapshot(let snapshot): return snapshot
        case .failed(let error):
            scheduleTranscriptRecovery(error: error, database: database, sessionID: sessionID, request: request, summary: summary)
            return nil
        case .superseded: return nil
        }
    }

    private func reconcileMissingTranscript(
        _ snapshot: SessionTranscriptSnapshot, database: IndexDatabase,
        sessionID: Int64, request: UUID, summary: UUID, terminal: TerminalSummaryReceipt? = nil
    ) async -> SessionTranscriptSnapshot? {
        guard snapshot.readRevision > highestObservedTranscriptReadRevision else { return nil }
        guard let pending = pendingSelectionTranscriptRead,
              pending.requestID == request else { return snapshot }
        // Observe deletion without invalidating a newer selection awaiting publication.
        highestObservedTranscriptReadRevision = snapshot.readRevision
        #if DEBUG
        missingSummarySelectionReadWaitingForTesting = true
        #endif
        let selectionOutcome = await pending.task.value
        #if DEBUG
        missingSummarySelectionReadWaitingForTesting = false
        #endif
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary),
              let selectionSnapshot = recoverableSnapshot(selectionOutcome, database: database,
                                                           sessionID: sessionID, request: request, summary: summary, terminal: terminal) else { return nil }
        if selectionSnapshot.readRevision > snapshot.readRevision {
            return selectionSnapshot.session == nil ? selectionSnapshot : nil
        }
        let outcome = await completeTranscriptRead(database: database, sessionID: sessionID, request: request, summary: summary, terminal: terminal)
        return recoverableSnapshot(outcome, database: database, sessionID: sessionID, request: request, summary: summary, terminal: terminal)
    }

    private func finishPreviouslyAppliedMissingTranscript(_ snapshot: SessionTranscriptSnapshot) -> Bool {
        guard snapshot.session == nil, selectedSession == nil,
              lastAppliedTranscriptReadRevision >= snapshot.readRevision,
              lastAppliedTranscriptReadRevision == highestObservedTranscriptReadRevision else { return false }
        returnFromSession()
        return true
    }

    private func reconcileSidebarReveal(with snapshot: SessionTranscriptSnapshot) {
        guard let session = snapshot.session, let reveal = sidebarRevealRequest,
              reveal.sessionID == session.id, reveal.projectCanonicalKey != session.projectCanonicalKey else { return }
        invalidateSidebarRevealRequest(token: reveal.token)
    }

    private func refreshSelectedTranscript(
        _ loaded: SessionTranscriptSnapshot, database: IndexDatabase,
        sessionID: Int64, request: UUID, summary: UUID, terminal: TerminalSummaryReceipt? = nil
    ) async {
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return }
        if loaded.session == nil {
            switch await restoreRecreatedSourceSelection(database: database, sessionID: sessionID,
                    request: request, summary: summary, terminal: terminal) {
            case .unchanged: break
            case .handled: return
            case .failed(let error):
                scheduleTranscriptRecovery(error: error, database: database, sessionID: sessionID,
                    request: request, summary: summary)
                return
            }
        }
        if finishPreviouslyAppliedMissingTranscript(loaded) { return }
        var snapshot = loaded
        if snapshot.session == nil {
            guard let reconciled = await reconcileMissingTranscript(snapshot, database: database,
                                                                   sessionID: sessionID, request: request, summary: summary, terminal: terminal) else { return }
            snapshot = reconciled
        }
        guard !Task.isCancelled, terminalSummaryTranscriptIsCurrent(terminal),
              transcriptRequestIsCurrent(database: database, sessionID: sessionID, request: request, summary: summary) else { return }
        if finishPreviouslyAppliedMissingTranscript(snapshot) { return }
        var acceptance = acceptTranscript(snapshot)
        if acceptance == .requiresRows {
            let outcome = await completeTranscriptRead(database: database, sessionID: sessionID, request: request, summary: summary, terminal: terminal)
            guard let recovered = recoverableSnapshot(outcome, database: database, sessionID: sessionID, request: request, summary: summary, terminal: terminal) else { return }
            snapshot = recovered
            acceptance = acceptTranscript(recovered)
        }
        guard acceptance == .accepted else { return }
        applyTranscript(snapshot)
    }

    /// After acceptance, apply the snapshot or navigate back without suspension.
    private func acceptTranscript(_ snapshot: SessionTranscriptSnapshot) -> TranscriptAcceptanceResult {
        guard snapshot.contentGeneration == nil || snapshot.contentGeneration == database?.contentGeneration,
              snapshot.readRevision > highestObservedTranscriptReadRevision else { return .stale }
        // Even an unusable omission establishes that older reads are obsolete.
        // The caller recovers with a newer snapshot containing complete rows.
        highestObservedTranscriptReadRevision = snapshot.readRevision
        // Omitted rows may only reuse a transcript matching the state the
        // database read actually described, even if another read published first.
        if snapshot.messages == nil {
            guard let session = snapshot.session,
                  selectedSession?.transcriptIdentity == session.transcriptIdentity,
                  messages.count == session.messageCount else { return .requiresRows }
        }
        return .accepted
    }

    /// Called on the main actor without suspension: no hydration request can
    /// observe new source metadata paired with the old locator rows.
    private func applyTranscript(_ snapshot: SessionTranscriptSnapshot, deletionIsConfirmed: Bool = true,
                                 reconcilingProject: Bool = false) {
        let ownerDatabase = database, ownerSessionID = selectedSessionID, ownerRequest = sessionRequestID
        func isCurrent() -> Bool {
            !terminating && database === ownerDatabase && selectedSessionID == ownerSessionID && sessionRequestID == ownerRequest
        }
        let preservingPausedSelection = pausedTranscriptPreservation.map {
            transcriptRequestIsCurrent(database: $0.database, sessionID: $0.sessionID, request: $0.requestID)
        } == true && indexWorkflow.terminalPhase == nil
        if snapshot.session == nil, indexWorkflow.isActive || preservingPausedSelection,
           let database, let sessionID = selectedSessionID {
            // All publishers share this policy. Accept the revision, preserve the
            // cached view, and end an older read-error episode without applying absence.
            cancelTranscriptRecovery(clearPresentation: false)
            let absence = TranscriptAbsence(database: database, sessionID: sessionID, requestID: sessionRequestID,
                                            paused: !indexWorkflow.isActive)
            updateTranscript { $0.readError = nil; $0.absence = absence }
            guard isCurrent() else { return }
            if !indexWorkflow.isActive { TraceTestHooks.touch(pathKey: "TRACE_TEST_TRANSCRIPT_PAUSED_PATH") }
            showPendingSelectionWindow()
            return
        }
        cancelTranscriptRecovery(clearPresentation: false)
        pausedTranscriptPreservation = nil
        if snapshot.session == nil, deletionIsConfirmed || pendingSelectionCompletion != nil {
            let showWindow = pendingSelectionCompletion?.showWindow == true
            returnFromSession()
            if showWindow, selectedSessionID == nil { NotificationCenter.default.post(name: .traceShowMainWindow, object: nil) }
            return
        }
        lastAppliedTranscriptReadRevision = snapshot.readRevision
        let changed = selectedSession?.transcriptIdentity != snapshot.session?.transcriptIdentity
        let identities = changed ? nil : snapshot.messages.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.id, MessageIdentity($0)) }) }
        let stale = identities.map { next in Set(messageIdentities.keys.filter { messageIdentities[$0] != next[$0] }) } ?? []
        if changed {
            hydrationEpoch = UUID()
            hydratingMessageIDs.removeAll(keepingCapacity: true)
            hydrationOrder.removeAll(keepingCapacity: true)
        } else {
            for id in stale { hydratingMessageIDs.removeValue(forKey: id) }
            hydrationOrder.removeAll { stale.contains($0) }
        }
        if let session = snapshot.session, let generation = session.contentGeneration {
            if let current = session.navigationReference { refreshNavigationReference(sessionID: session.id, current: current) }
            let reference = session.navigationReference.map { current in
                selectionSourceIdentity.flatMap { $0.sessionID == session.id ? $0.reference : nil }
                    .map { current.preservingAnchor(from: $0) } ?? current
            }
            selectionSourceIdentity = .init(sessionID: session.id, generation: generation, reference: reference)
            if let old = visitedNavigationReferences[session.id], let current = session.navigationReference {
                visitedNavigationReferences[session.id] = current.preservingAnchor(from: old)
            }
        }
        let resolvedUnknownProject = snapshot.session.map { knownProject(for: $0.id) == nil } ?? false
        if let session = snapshot.session, missingSelectionAttempt?.session == session.id { missingSelectionAttempt = nil }
        if let session = snapshot.session { rememberSelectionProject(session.projectCanonicalKey, sessionID: session.id) }
        updateTranscript(replacingRows: snapshot.messages != nil) {
            $0.session = snapshot.session
            $0.readError = nil
            $0.absence = nil
            if changed {
                $0.hydrated.removeAll(keepingCapacity: true)
                $0.failures.removeAll(keepingCapacity: true)
                $0.contentRevision &+= 2
            } else {
                for id in stale {
                    $0.hydrated.removeValue(forKey: id)
                    $0.failures.removeValue(forKey: id)
                    $0.contentRevision &+= 2
                }
            }
            if let rows = snapshot.messages { $0.messages = rows; $0.messageRevision &+= 1 }
        }
        guard isCurrent() else { return }
        // Evaluate background navigation at publication, after any read/retry
        // suspension. Explicit selections reconcile regardless of a running pass.
        let completingSelection = pendingSelectionCompletion != nil
        if completingSelection || !indexingPassActive { reconcileSidebarReveal(with: snapshot) }
        guard isCurrent() else { return }
        // Ordinary summaries update the transcript without changing the project
        // being browsed. Selection completion and recovery retain their navigation.
        if completingSelection || reconcilingProject, let session = snapshot.session {
            let changedProject = adoptProjectIdentity(from: session)
            guard isCurrent() else { return }
            let needsSelectedRow = completingSelection && resolvedUnknownProject && sessionListError == nil
                && !isLoadingSessions && backgroundSidebarRequest == nil
                && !sessions.contains(where: { $0.id == session.id })
            if changedProject {
                let preservingSearch = pendingSelectionCompletion?.preservingMainSearch ?? hasSearchReturnContext
                if !preservingSearch { deferMainSearchForSessionNavigation() }
                guard isCurrent() else { return }
            }
            if changedProject || needsSelectedRow { loadProjectSessions(ensuring: session.id) }
            guard isCurrent() else { return }
        }
        completeSelectionIfPending(snapshot)
    }

    private func showPendingSelectionWindow(restoration: AutomaticNavigation? = nil) {
        guard let completion = pendingSelectionCompletion, completion.showWindow else { return }
        if let restoration {
            guard automaticNavigationIsCurrent(restoration), restoration.reset.isCommitted,
                  completion.database === restoration.database, completion.sessionID == restoration.sessionID,
                  completion.requestID == restoration.request else { return }
        } else {
            guard transcriptRequestIsCurrent(database: completion.database, sessionID: completion.sessionID,
                                             request: completion.requestID) else { return }
        }
        // Consume only window visibility; a later successful read still completes
        // scrolling and diagnostics exactly once.
        pendingSelectionCompletion?.showWindow = false
        NotificationCenter.default.post(name: .traceShowMainWindow, object: nil)
    }

    private func completeSelectionIfPending(_ snapshot: SessionTranscriptSnapshot) {
        guard let completion = pendingSelectionCompletion,
              transcriptRequestIsCurrent(database: completion.database, sessionID: completion.sessionID,
                                         request: completion.requestID),
              let session = snapshot.session, session.id == completion.sessionID else { return }
        // Consume before publishing actions, including notifications that can reenter the model.
        pendingSelectionCompletion = nil
        scrollRequest = UUID()
        guard transcriptRequestIsCurrent(database: completion.database, sessionID: completion.sessionID,
                                         request: completion.requestID) else { return }
        if completion.showWindow { NotificationCenter.default.post(name: .traceShowMainWindow, object: nil) }
        Task { [diagnostics] in try? await diagnostics.recordOpen() }
    }

    func retryHydration(_ message: MessageSummary) {
        guard messageIdentities[message.id] == MessageIdentity(message) else { return }
        hydrationFailures.removeValue(forKey: message.id)
        hydrate(message)
    }

    func revealSelectedSession() {
        guard let session = (sessions + recentSessions).first(where: { $0.id == selectedSessionID }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.sourcePath)])
    }

    func copyTranscript() {
        guard let coordinator else { return }
        let summaries = messages
        let expanded = expandedReasoningIDs
        let visibility = settings.transcriptVisibility
        Task {
            var blocks: [String] = []
            for summary in summaries where visibility.includes(summary) {
                guard let hydrated = try? await coordinator.hydrate(summary) else { continue }
                let body = visibility.text(hydrated, expandedReasoning: expanded.contains(summary.id))
                if !body.isEmpty { blocks.append("## \(hydrated.role.rawValue)\n\n\(body)") }
            }
            let transcript = blocks.joined(separator: "\n\n")
            #if DEBUG
            if let transcriptCopyForTesting { transcriptCopyForTesting(transcript); return }
            #endif
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(transcript, forType: .string)
        }
    }

    private func filteredUsage(_ completed: [UsageRollup]) -> [UsageRollup] {
        let dates = costDateBounds()
        return completed.filter { row in
            (dates.from.map { row.day >= $0 } ?? true)
                && (dates.through.map { row.day <= $0 } ?? true)
                && (settings.includeSidechains || !row.isSidechain)
        }
    }

    func reloadCosts() {
        publishCosts(.filterOnly)
    }

    private var usageRetryEligible: Bool {
        !terminating && database != nil && usageWork.owed && !indexingPassActive
            && pendingAttachment == nil && usageWork.pending == nil && usageWork.worker == nil
    }

    func retryCosts() {
        // Inspect ownership directly: a synchronous observer can invoke Retry
        // before the disabled presentation has reached every subscriber.
        guard costsError != nil, usageRetryEligible else { return }
        ModelPublicationBatch.perform {
            reconcileUsageWork(event: newUsageRecoveryEvent(), urgency: .immediate)
            #if DEBUG
            if !usageHoldWasConsumedForUITesting,
               TraceTestHooks.delayMilliseconds(for: "TRACE_TEST_USAGE_ATTEMPT_HOLD_MS", cappedAt: 30_000) != nil,
               let path = TraceTestHooks.environment["TRACE_TEST_USAGE_ATTEMPT_RELEASE_PATH"],
               !FileManager.default.fileExists(atPath: path) {
                usageHoldRequestForUITesting = usageWork.pending?.id
                usageHoldWasConsumedForUITesting = usageHoldRequestForUITesting != nil
            }
            #endif
        }
    }

    private enum CostsPublication {
        case filterOnly
        case cachedRead([UsageRollup])
        case acceptedRefresh([UsageRollup])
    }

    private func publishCosts(_ publication: CostsPublication, recovering receipt: RollupFailureReceipt? = nil,
                              onCommit: () -> Void = {}) {
        let completed: [UsageRollup]
        let clearsError: Bool
        switch publication {
        case .filterOnly: completed = completedUsage; clearsError = false
        case .cachedRead(let snapshot): completed = snapshot; clearsError = false
        case .acceptedRefresh(let snapshot): completed = snapshot; clearsError = true
        }
        let filtered = filteredUsage(completed)
        var stagedProgress = false
        updateCosts({
            $0.completed = completed
            $0.usage = filtered
            $0.usagePublicationRevision &+= 1
            if clearsError { $0.error = nil }
        }, onCommit: {
            if let receipt, receipt.id == rollupFailure?.id, receipt.database === database,
               receipt.passID == progress.passID {
                rollupFailure = nil
                var recovered = progress
                recovered.rollupError = nil
                progressState.stage(recovered)
                stagedProgress = true
            }
            onCommit()
        })
        if stagedProgress { progressState.publish { ModelPublicationBatch.notify(self) } }
    }

    private func loadCachedUsageAtStartup() async {
        guard let database else { return }
        let revision = completedUsageRevision
        do {
            #if DEBUG
            if TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_CACHED_USAGE_ONCE") {
                throw DatabaseError(resultCode: .SQLITE_BUSY, message: "private-cost-message",
                    sql: "SELECT 'private-cost-sql'", arguments: ["private-cost-argument"], publicStatementArguments: true)
            }
            #endif
            let snapshot = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
            guard !terminating, self.database === database, completedUsageRevision == revision else { return }
            costsFailures[.cachedUsage] = nil
            publishCosts(.cachedRead(snapshot))
        } catch {
            #if DEBUG
            if let gate = cachedUsageFailureGateForTesting {
                cachedUsageFailureWaitingForTesting = true
                await gate.value
                cachedUsageFailureWaitingForTesting = false
            }
            #endif
            guard !terminating, self.database === database, completedUsageRevision == revision,
                  !(error is CancellationError) else { return }
            // Record debt without enrolling another attempt. An already enrolled
            // repair covers this read, including its current acceptance fences.
            if !usageWork.owed {
                usageWork.revision &+= 1
                usageWork.owed = true
                usageWork.repair = rootUsageOwed
            }
            recordCostsFailure(error, operation: .cachedUsage)
            guard !terminating, self.database === database, completedUsageRevision == revision else { return }
            costsError = "Could not load cached token totals."
        }
    }

    private func rootReceipt(for database: IndexDatabase) -> RootSummaryRefresh? {
        pendingRootSummaryRefresh.flatMap { $0.database === database ? $0 : nil }
    }

    private var rootUsageOwed: Bool {
        database.flatMap { rootReceipt(for: $0) }?.usage == true
    }

    private func registerUsageDemand(repair: Bool, urgency: UsageUrgency) {
        guard !terminating, database != nil else { return }
        let wasImmediate = usageWork.pending?.urgency == .immediate
        usageWork.revision &+= 1
        usageWork.owed = true
        usageWork.repair = repair || usageWork.repair || rootUsageOwed
        if usageWork.repair { startupUsageRepairEnrolled = true }
        queueCurrentUsageDemand(urgency: wasImmediate ? .immediate : urgency)
    }

    private func queueCurrentUsageDemand(urgency: UsageUrgency) {
        guard let database, usageWork.owed else { return }
        usageWork.pending = .init(database: database, revision: usageWork.revision,
                                  repair: usageWork.repair || rootUsageOwed, urgency: urgency)
    }

    private func invalidateUsageSnapshot() {
        usageWork.epoch = UUID()
        pauseUsageRefreshWaiting()
        if usageWork.owed, usageWork.pending == nil,
           let running = usageWork.worker?.runningRequest {
            queueCurrentUsageDemand(urgency: running.urgency)
        }
    }

    /// Lifecycle events resume pending demand. Recovery events may enroll unpaid
    /// debt once, and observing debt never invents a newer demand revision.
    private func reconcileUsageWork(event: UInt64? = nil, urgency: UsageUrgency = .immediate) {
        guard !terminating else { return }
        let freshEvent = event.map { $0 > usageWork.consumedEvent } ?? false
        if let event { usageWork.consumedEvent = max(usageWork.consumedEvent, event) }
        if freshEvent, usageWork.owed {
            let covered = usageWork.worker?.runningRequest?.revision == usageWork.revision
                && usageWork.worker?.acceptanceEpoch == usageWork.epoch
            if usageWork.pending == nil, !covered { queueCurrentUsageDemand(urgency: urgency) }
            else if urgency == .immediate, usageWork.pending != nil { usageWork.pending?.urgency = .immediate }
        }
        if usageWork.pending?.urgency == .immediate, usageWork.worker?.isWaiting == true,
           usageWork.worker?.urgency == .automatic {
            pauseUsageRefreshWaiting()
        }
        startUsageRefreshWorker()
        updateCostsTotalsUpdating()
    }

    private func pauseUsageRefreshWaiting() {
        guard usageWork.worker?.isWaiting == true else { return }
        usageWork.task?.cancel()
        usageWork.task = nil
        usageWork.worker = nil
    }

    private func resetUsageRefreshWork() {
        usageWork.task?.cancel()
        usageWork = .init()
    }

    private func retireUsageRefreshWorker() {
        // Preserve intent already covering unfinished work, but never rearm
        // dormant failure debt without a new recovery event.
        if usageWork.owed, usageWork.pending == nil, let request = usageWork.worker?.runningRequest {
            queueCurrentUsageDemand(urgency: request.urgency)
        }
        usageWork.task?.cancel()
        usageWork.task = nil
        usageWork.worker = nil
        usageWork.epoch = UUID()
    }

    private func startUsageRefreshWorker() {
        guard !terminating, !indexingPassActive, pendingAttachment == nil,
              usageWork.worker == nil, let request = usageWork.pending,
              database === request.database else { return }
        let worker = UsageRefreshWorker(database: request.database, phase: .waiting(request.urgency))
        #if DEBUG
        usageWorkerStartsForTesting += 1
        #endif
        usageWork.worker = worker
        usageWork.task = Task { [weak self] in
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !terminating && database === worker.database
                    && usageWork.worker?.id == worker.id
            }
            defer {
                if usageWork.worker?.id == worker.id {
                    usageWork.worker = nil
                    usageWork.task = nil
                    reconcileUsageWork()
                }
            }
            var waitedForRepairQuietPeriod = false
            while isCurrent() {
                await scheduler?.waitUntilIdle()
                guard isCurrent(), !indexingPassActive, pendingAttachment == nil,
                      let request = usageWork.pending, request.database === worker.database else { return }
                if request.repair, request.urgency == .automatic, !waitedForRepairQuietPeriod {
                    TraceTestHooks.touch(pathKey: "TRACE_TEST_USAGE_REPAIR_QUIET_PERIOD_STARTED_PATH")
                    let delay = TraceTestHooks.delayMilliseconds(
                        for: "TRACE_TEST_USAGE_REPAIR_QUIET_DELAY_MS", cappedAt: 5_000) ?? 1_000
                    do { try await clock.sleep(for: .milliseconds(delay)) }
                    catch { return }
                    waitedForRepairQuietPeriod = true
                    continue
                }
                usageWork.pending = nil
                let epoch = usageWork.epoch
                usageWork.worker?.phase = .running(request, epoch: epoch)
                #if DEBUG
                if TraceTestHooks.isUITesting {
                    let identity = ["databaseGeneration": usageDatabaseGeneration.uuidString,
                        "workerID": worker.id.uuidString, "requestID": request.id.uuidString]
                    if let data = try? JSONSerialization.data(withJSONObject: identity),
                       let line = String(data: data, encoding: .utf8) {
                        TraceTestHooks.appendLine(line, pathKey: "TRACE_TEST_USAGE_ATTEMPT_STARTED_PATH")
                    }
                }
                #endif
                await performUsageRefresh(request, worker: worker.id, epoch: epoch)
                return
            }
        }
    }

    private func refreshCompletedUsage(repairIfDirty: Bool) async {
        guard let database else { return }
        registerUsageDemand(repair: repairIfDirty, urgency: .immediate)
        reconcileUsageWork()
        await waitForUsageRefresh(database: database)
    }

    private func refreshStartupUsage() async {
        guard let database, !terminating else { return }
        if !startupUsageRepairEnrolled {
            registerUsageDemand(repair: true, urgency: .immediate)
        }
        reconcileUsageWork(event: installedUsageEvent)
        await waitForUsageRefresh(database: database)
    }

    private func waitForUsageRefresh(database: IndexDatabase) async {
        while let task = usageWork.task {
            await task.value
            guard !terminating, self.database === database, !indexingPassActive else { return }
        }
    }

    private func performUsageRefresh(_ request: UsageRefreshRequest, worker: UUID, epoch: UUID) async {
        let database = request.database
        #if DEBUG
        let databaseGeneration = usageDatabaseGeneration
        #endif
        let rootReceipt = rootReceipt(for: database)
        let repairedFailure = request.repair ? rollupFailure : nil
        var readingSnapshot = false
        func isCurrent() -> Bool {
            !Task.isCancelled && !terminating && self.database === database
                && usageWork.worker?.id == worker && usageWork.epoch == epoch
                && usageWork.revision == request.revision && !indexingPassActive
                && pendingAttachment == nil && usageWork.pending == nil
        }
        #if DEBUG
        do {
            if let error = usageControlErrorForTesting { usageControlErrorForTesting = nil; throw error }
            if usageHoldRequestForUITesting == request.id,
               let delay = TraceTestHooks.delayMilliseconds(for: "TRACE_TEST_USAGE_ATTEMPT_HOLD_MS", cappedAt: 30_000) {
                usageHoldRequestForUITesting = nil
                try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_USAGE_ATTEMPT_RELEASE_PATH",
                                                       timeoutMilliseconds: delay)
            }
        } catch is CancellationError { return }
        catch {
            guard isCurrent() else { return }
            usageControlFailuresForTesting.append(request.id)
            let identity = ["databaseGeneration": databaseGeneration.uuidString,
                "workerID": worker.uuidString, "requestID": request.id.uuidString]
            if let data = try? JSONSerialization.data(withJSONObject: identity),
               let line = String(data: data, encoding: .utf8) {
                TraceTestHooks.appendLine(line, pathKey: "TRACE_TEST_USAGE_CONTROL_FAILURE_PATH")
            }
            return
        }
        #endif
        do {
            if let delay = TraceTestHooks.delayMilliseconds(
                for: "TRACE_TEST_USAGE_SNAPSHOT_DELAY_MS", cappedAt: 5_000,
                marker: .line("started", pathKey: "TRACE_TEST_USAGE_SNAPSHOT_STARTED_PATH")) {
                try await Task.sleep(for: .milliseconds(delay))
            }
            guard isCurrent() else { return }
            if request.repair { try await database.rebuildUsageRollupsIfDirty() }
            readingSnapshot = true
            let snapshot = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
            #if DEBUG
            if let gate = usageSnapshotGateForTesting {
                usageSnapshotWaitingForTesting = true
                await gate.value
                usageSnapshotWaitingForTesting = false
            }
            #endif
            guard isCurrent() else { return }
            completedUsageRevision += 1
            acknowledgeRootSummary(rootReceipt, usage: true)
            usageWork.repair = false
            usageWork.owed = false
            costsFailures = [:]
            publishCosts(.acceptedRefresh(snapshot), recovering: repairedFailure, onCommit: {
                #if DEBUG
                recordUsageAttempt(.init(databaseGeneration: databaseGeneration, workerID: worker,
                    requestID: request.id, outcome: .success))
                #endif
            })
        } catch is CancellationError {
            // Unaccepted debt remains; only pending demand or a new event resumes it.
        } catch {
            #if DEBUG
            if let gate = usageFailureGateForTesting {
                usageFailureWaitingForTesting = true
                await gate.value
                usageFailureWaitingForTesting = false
            }
            #endif
            guard isCurrent() else { return }
            // The database owns repair diagnostics; this layer owns snapshot reads.
            if readingSnapshot { recordCostsFailure(error, operation: .usageRefresh) }
            guard isCurrent() else { return }
            updateCosts({ $0.error = "Could not update token totals." }, onCommit: {
                #if DEBUG
                recordUsageAttempt(.init(databaseGeneration: databaseGeneration, workerID: worker,
                    requestID: request.id, outcome: .failure))
                #endif
            })
        }
    }

    #if DEBUG
    private func recordUsageAttempt(_ receipt: UsageAttemptReceipt) {
        usageAttemptReceiptsForTesting.append(receipt)
        if TraceTestHooks.isUITesting,
           let data = try? JSONEncoder().encode(receipt), let line = String(data: data, encoding: .utf8) {
            TraceTestHooks.appendLine(line, pathKey: "TRACE_TEST_ACCEPTED_USAGE_ATTEMPTS_PATH")
        }
    }
    #endif

    private func updateCostsTotalsUpdating() {
        let next = costsPresentation(costsState.value)
        if costsTotalsUpdating != next.updating || canRetryCosts != next.canRetry {
            updateCosts { _ in }
        }
    }

    func refreshDiagnostics() {
        Task { diagnosticsSnapshot = await diagnostics.value() }
    }

    func resetDiagnostics() {
        Task {
            try? await diagnostics.reset()
            diagnosticsSnapshot = await diagnostics.value()
        }
    }

    func exportDiagnostics(to url: URL) {
        Task { try? await diagnostics.export(to: url) }
    }

    func prepareToTerminate() async {
        terminating = true
        navigationWorkLedger = IndexNavigationWorkLedger()
        setRequestedMessage(nil)
        discardBufferedSourceWork()
        automaticNavigation = nil
        preparedResetNavigation = nil
        pendingResetBookmarks = nil
        pendingBookmarkRefreshDemand = nil
        pendingBookmarkUserDemand = nil
        resetCheckpointRecovery()
        discardStartupHandoffs()
        discardRebuildRequest()
        retireRebuildAdmission()
        updateCostsTotalsUpdating()
        knownSelectionProject = nil
        rollupFailure = nil
        invalidateTranscriptSettlement()
        invalidateTerminalSummaryRefresh()
        pendingRootSummaryRefresh = nil
        rootSynchronizationTask?.cancel()
        resetSidebarSummaryRecovery(clearFailure: true)
        summaryReadFailures = [:]
        costsFailures = [:]
        startupUsageRepairEnrolled = false
        pausedTranscriptPreservation = nil
        rebuildAttachmentReady = false
        sourceReloadAlertError = nil
        sourceReloadRecovery = .normal
        pendingAttachment = nil
        pendingSelectionCompletion = nil
        attachmentGeneration = UUID()
        transientTranscriptAbsence = nil
        cancelTranscriptRecovery()
        cancelPendingSelectionTranscriptRead()
        sessionRequestID = UUID()
        summaryRequestID = UUID()
        invalidateWatchers()
        sourceChangeTask?.cancel()
        sessionListTask?.cancel()
        sessionListTask = nil
        backgroundSidebarRequest = nil
        pendingSidebarAction = nil
        searchVisibilityTask?.cancel()
        searchVisibilityTask = nil
        incrementalProgressTask?.cancel()
        incrementalProgressTask = nil
        pendingIncrementalProgress = nil
        resetUsageRefreshWork()
        globalSearchSurfaces.removeAll()
        mainWindowVisible = false
        mainSearchPanelVisible = false
        globalSearch.suspendForNavigation()
        mainSearch.suspendForNavigation()
        cancelAutomaticSearch()
        invalidateSidebarRevealRequest()
        if let timeZoneObserver {
            NotificationCenter.default.removeObserver(timeZoneObserver)
            self.timeZoneObserver = nil
        }
        _ = try? await rootSynchronizationTask?.value
        rootSynchronizationTask = nil
        rootSynchronizationID = nil
        await watcherTeardownTask?.value
        await schedulerTeardownTask?.value
        schedulerTeardownTask = nil
        await scheduler?.stop()
        try? await diagnostics.markCleanShutdown()
    }

    private func makeSources() async -> [any SessionSource] {
        #if DEBUG
        if let sources = sourceReloadSourcesForTesting { return sources }
        #endif
        let testDirectory = TraceRuntime.testDirectory
        let additionalClaudeRoots = settings.additionalClaudeRoots
        let useConfiguredTestRoots = ProcessInfo.processInfo.environment[
            "TRACE_TEST_DYNAMIC_CLAUDE_ROOTS"
        ] == "1"
        return await Task.detached(priority: .userInitiated) { () -> [any SessionSource] in
            if let directory = testDirectory {
                let roots = directory.appendingPathComponent("Sources")
                let claudeRoots = [roots.appendingPathComponent("Claude")]
                    + (useConfiguredTestRoots
                        ? additionalClaudeRoots.map { URL(fileURLWithPath: $0) } : [])
                return [ClaudeCodeSource(roots: claudeRoots),
                        CodexSource(root: roots.appendingPathComponent("Codex")),
                        GeminiSource(root: roots.appendingPathComponent("Gemini"))]
            }
            let defaultClaude = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/projects")
            let custom = additionalClaudeRoots.map { URL(fileURLWithPath: $0) }
            return [ClaudeCodeSource(roots: [defaultClaude] + custom),
                    CodexSource(), GeminiSource()]
        }.value
    }

    private func watcherOwnerIsCurrent(_ owner: WatcherOwner) -> Bool {
        attachmentIsCurrent(database: owner.database, generation: owner.attachment)
            && owner.revision == sourceConfigurationRevision && pendingAttachment == nil
    }

    private func watcherStartupIsCurrent(_ startup: WatcherStartup) -> Bool {
        watcherStartup === startup && startup.generation == watcherGeneration
            && watcherOwnerIsCurrent(startup.owner)
    }

    private func watcherReadyIsCurrent(_ receipt: WatcherReceipt) -> Bool {
        guard let startup = watcherStartup, startup.receipt == receipt, startup.ready else { return false }
        return watcherStartupIsCurrent(startup)
    }

    private func watcherDeferralIsCurrent(_ receipt: WatcherReceipt) -> Bool {
        guard !settings.onboardingComplete, let startup = watcherStartup,
              startup.receipt == receipt, startup.phase == .deferred else { return false }
        return watcherStartupIsCurrent(startup)
    }

    private func deferWatcherStartup(_ startup: WatcherStartup) -> WatcherStartOutcome {
        guard watcherStartupIsCurrent(startup), !settings.onboardingComplete else { return .superseded }
        let generation = beginWatcherConfiguration()
        guard watcherOwnerIsCurrent(startup.owner), generation == watcherGeneration,
              !settings.onboardingComplete else { return .superseded }
        let deferred = WatcherStartup(owner: startup.owner, generation: generation, forceRootReconciliation: true)
        deferred.phase = .deferred
        watcherStartup = deferred
        watcherStartupPending = true
        TraceTestHooks.touch(pathKey: "TRACE_TEST_WATCHER_DEFERRED_PATH")
        return .deferredByOnboarding(deferred.receipt)
    }

    private func checkedWatcherOutcome(_ outcome: WatcherStartOutcome) async -> WatcherStartOutcome {
        #if DEBUG
        if let gate = watcherOutcomeGateForTesting {
            watcherOutcomeWaitingForTesting = true
            await gate.value
            watcherOutcomeWaitingForTesting = false
        }
        #endif
        guard !Task.isCancelled else { return .superseded }
        switch outcome {
        case .started(let receipt):
            guard watcherReadyIsCurrent(receipt) else { return .superseded }
            if !settings.onboardingComplete, let startup = watcherStartup { return deferWatcherStartup(startup) }
        case .deferredByOnboarding(let receipt):
            guard watcherDeferralIsCurrent(receipt) else { return .superseded }
        case .superseded: break
        }
        return outcome
    }

    private func startWatching(
        _ sources: [any SessionSource], forceRootReconciliation: Bool = false
    ) async -> WatcherStartOutcome {
        guard !terminating, !Task.isCancelled, let database else { return .superseded }
        let owner = WatcherOwner(database: database, attachment: attachmentGeneration,
                                 revision: sourceConfigurationRevision)
        guard watcherOwnerIsCurrent(owner) else { return .superseded }
        let current = watcherStartup.flatMap { watcherStartupIsCurrent($0) ? $0 : nil }
        guard settings.onboardingComplete else {
            if let current {
                if current.phase == .deferred { return .deferredByOnboarding(current.receipt) }
                return deferWatcherStartup(current)
            }
            let deferred = WatcherStartup(owner: owner, generation: watcherGeneration, forceRootReconciliation: true)
            deferred.phase = .deferred
            watcherStartup = deferred
            return .deferredByOnboarding(deferred.receipt)
        }
        let retryFailedMonitoring = current.map { $0.ready && $0.hasTranscriptRoots && watchers.isEmpty } ?? false
        let force = forceRootReconciliation || sourceReloadActivation == owner
            || retryFailedMonitoring || current?.phase == .deferred
        if let startup = current {
            if startup.ready, !retryFailedMonitoring, !force || startup.forceRootReconciliation {
                return .started(startup.receipt)
            }
            if startup.phase == .preparing, let task = startup.task {
                startup.forceRootReconciliation = startup.forceRootReconciliation || force
                return await checkedWatcherOutcome(await task.value)
            }
        }
        return await startReplacementWatchers(sources, owner: owner, forceRootReconciliation: force)
    }

    private func startReplacementWatchers(_ sources: [any SessionSource], owner: WatcherOwner,
                                          forceRootReconciliation: Bool) async -> WatcherStartOutcome {
        guard !Task.isCancelled, watcherOwnerIsCurrent(owner) else { return .superseded }
        guard settings.onboardingComplete else {
            return await startWatching(sources, forceRootReconciliation: forceRootReconciliation)
        }
        let startup = WatcherStartup(owner: owner, generation: beginWatcherConfiguration(),
                                     forceRootReconciliation: forceRootReconciliation)
        guard watcherOwnerIsCurrent(owner), startup.generation == watcherGeneration else { return .superseded }
        watcherStartup = startup
        let task = Task { [weak self] in
            defer { startup.task = nil }
            guard let self else { return WatcherStartOutcome.superseded }
            return await self.configureWatchers(sources, startup: startup)
        }
        startup.task = task
        return await checkedWatcherOutcome(await task.value)
    }

    private func configureWatchers(_ sources: [any SessionSource], startup: WatcherStartup) async -> WatcherStartOutcome {
        let database = startup.owner.database
        let generation = startup.generation
        #if DEBUG
        watcherStartCountForTesting += 1
        if let gate = watcherPreparationGateForTesting {
            watcherPreparationWaitingForTesting = true
            await gate.value
            watcherPreparationWaitingForTesting = false
        }
        #endif
        await watcherTeardownTask?.value
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        let roots = sources.flatMap(\.roots).map(\.scanURL)
        startup.hasTranscriptRoots = !roots.isEmpty
        let metadataRoots = sources.filter { $0.agent == .codex }
            .flatMap(\.roots).map { $0.url.deletingLastPathComponent() }
        let (sidecarMapping, rootsByAgent) = await Task.detached(priority: .utility) {
            let grouped = Dictionary(grouping: sources, by: \.agent).mapValues { sources in
                sources.flatMap(\.roots).map { TraceFileIO.canonicalPath($0.scanURL.path) }
            }
            return (CodexMetadataSidecarMapping(metadataDirectories: metadataRoots), grouped)
        }.value
        let canonicalRoots = rootsByAgent.values.flatMap { $0 }
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        var reconciliationPaths = startup.forceRootReconciliation
            ? Set(canonicalRoots.map(\.path))
            : []

        let statistics = try? await database.statistics()
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        let hasCachedIndex = (statistics?.sourceFileCount ?? 0) > 0
        var grouped: [String: [URL]] = [:]
        for root in roots {
            let volumeID = Self.volumeIdentifier(for: root)
            let groupingID = watcherGroupingPolicy.groupIdentifier(
                for: root, volumeIdentifier: volumeID
            )
            grouped[groupingID, default: []].append(root)
        }
        let configuredStreams = Set(grouped.keys)
        checkpointReadFailures = checkpointReadFailures.filter { configuredStreams.contains($0.key) }
        unavailableCheckpointStreams = Set(checkpointReadFailures.keys)
        unavailableCheckpointStreams.formUnion(configuredStreams)
        initializingCheckpointStreams = (startup.attempt, configuredStreams)
        defer {
            retireCheckpointPreparation(attempt: startup.attempt)
            if watcherStartupIsCurrent(startup) {
                if Task.isCancelled, !startup.ready { startup.phase = .deferred }
                updateMonitoringWarnings()
            }
        }
        var configurations: [(id: String, roots: [URL], checkpoint: UInt64?, tracksWatermarks: Bool)] = []
        for (groupingID, groupRoots) in grouped.sorted(by: { $0.key < $1.key }) {
            let read: Result<IndexEventCheckpoint?, Error>
            do { read = .success(try await database.eventCheckpointRecord(volumeID: groupingID)) }
            catch { read = .failure(error) }
            #if DEBUG
            if let gate = checkpointReadGateForTesting {
                checkpointReadGateForTesting = nil
                checkpointReadWaitingForTesting = true
                await gate.value
                checkpointReadWaitingForTesting = false
            }
            #endif
            guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
            if initializingCheckpointStreams?.attempt == startup.attempt {
                initializingCheckpointStreams?.streams.remove(groupingID)
            }
            let persisted: IndexEventCheckpoint?
            let tracksWatermarks: Bool
            switch read {
            case .success(let checkpoint):
                checkpointLedger.seed(stream: groupingID, checkpoint: checkpoint)
                unavailableCheckpointStreams.remove(groupingID)
                checkpointReadFailures[groupingID] = nil
                persisted = checkpoint; tracksWatermarks = true
            case .failure(let error):
                // A read-level cancellation is not proof that this startup was
                // replaced. Its owner checks above decide that; keep live work.
                if !(error is CancellationError) { recordCheckpointReadFailure(error, stream: groupingID) }
                persisted = nil; tracksWatermarks = false
            }
            let persistedCheckpoint = persisted?.value
            let checkpoint = tracksWatermarks ? persistedCheckpoint : nil
            guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
            if checkpoint == nil {
                let sourcePaths = groupRoots.map { TraceFileIO.canonicalPath($0.path) }
                    .filter { candidate in canonicalRoots.contains { $0.comparisonKey == candidate.comparisonKey } }
                    .map(\.path)
                reconciliationPaths.formUnion(sourcePaths)
            }
            TraceTestHooks.appendLine(
                "\(groupingID),persisted=\(String(describing: persistedCheckpoint)),replay=\(String(describing: checkpoint)),reconcile=\(reconciliationPaths.sorted())",
                pathKey: "TRACE_TEST_WATCHER_RECONFIG_AUDIT_PATH"
            )
            configurations.append((groupingID, groupRoots, checkpoint, tracksWatermarks))
        }

        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        watcherRootsByAgent = rootsByAgent
        watchedSourceRoots = canonicalRoots.map { URL(fileURLWithPath: $0.path) }
        watcherStartupPending = true
        startupReconciliationPaths = reconciliationPaths
        let unavailable = unavailableCheckpointStreams
        let transcriptIngress = makeSourceIngress(database: database, generation: generation,
            kind: .transcript(safety: false), rootsByAgent: rootsByAgent, unavailableStreams: unavailable)
        sourceIngressMailboxes.append(transcriptIngress)
        let replacements = configurations.map { configuration in
            (configuration, FSEventsWatcher(roots: configuration.roots, identifier: configuration.id,
                sinceWhen: configuration.checkpoint, tracksWatermarks: configuration.tracksWatermarks
            ) { changes in transcriptIngress.enqueue(changes) })
        }
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        var started: [FSEventsWatcher] = []
        var failedRoots: [URL] = []
        for (configuration, watcher) in replacements {
            #if DEBUG
            let didStart = !failsWatcherStartForTesting && watcher.start()
            #else
            let didStart = watcher.start()
            #endif
            if didStart { started.append(watcher) }
            else { failedRoots += configuration.roots }
        }
        watchers = started
        let metadataIngress = makeSourceIngress(database: database, generation: generation,
            kind: .metadata, rootsByAgent: rootsByAgent, unavailableStreams: [])
        sourceIngressMailboxes.append(metadataIngress)
        #if DEBUG
        currentMetadataIngressForTesting = metadataIngress
        #endif
        let metadataWatcher = CodexMetadataWatcher(metadataDirectories: metadataRoots, mapping: sidecarMapping) { changes, diagnostics in
            metadataIngress.enqueue(changes, diagnostics: diagnostics)
        }
        self.metadataWatcher = metadataWatcher
        TraceTestHooks.appendLine("enter,generation=\(generation),revision=\(sourceConfigurationRevision)", pathKey: "TRACE_TEST_METADATA_START_AUDIT_PATH")
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        await metadataWatcher.start()
        #if DEBUG
        if let gate = watcherReadinessGateForTesting {
            watcherReadinessWaitingForTesting = true
            await gate.value
            watcherReadinessWaitingForTesting = false
        }
        #endif
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        guard settings.onboardingComplete else { return deferWatcherStartup(startup) }
        // A coalesced caller may strengthen reconciliation while preparation is suspended.
        if startup.forceRootReconciliation {
            startupReconciliationPaths.formUnion(canonicalRoots.map(\.path))
        }
        TraceTestHooks.appendLine("started,generation=\(generation),revision=\(sourceConfigurationRevision)", pathKey: "TRACE_TEST_METADATA_START_AUDIT_PATH")
        if !failedRoots.isEmpty {
            let failedCanonical = failedRoots.map { TraceFileIO.canonicalPath($0.path) }
            startupReconciliationPaths.formUnion(canonicalRoots.compactMap { root in
                failedCanonical.contains(where: { $0.intersects(root) }) ? root.path : nil
            })
            sourceMonitoringWarnings.append("Some source folders could not be monitored; periodic reconciliation remains active.")
        }
        updateMonitoringWarnings()
        guard watcherStartupIsCurrent(startup), !Task.isCancelled else { return .superseded }
        guard settings.onboardingComplete else { return deferWatcherStartup(startup) }
        startupActivity = Self.startupActivity(
            hasCachedIndex: hasCachedIndex, forceRootReconciliation: startup.forceRootReconciliation,
            reconciliationPaths: startupReconciliationPaths)
        startup.phase = .ready
        return .started(startup.receipt)
    }

    private static func startupActivity(
        hasCachedIndex: Bool, forceRootReconciliation: Bool,
        reconciliationPaths: Set<String>
    ) -> IndexActivity {
        guard !reconciliationPaths.isEmpty else { return .cachedLaunch }
        guard hasCachedIndex else { return .initialBuild }
        return forceRootReconciliation ? .rootRecovery : .launchReconciliation
    }

    private static func recoveryActivity(
        for recovery: IndexRecoveryWork, sources: [any SessionSource]
    ) -> IndexActivity {
        let rootKeys = Set(sources.flatMap(\.roots).map {
            TraceFileIO.canonicalPath($0.scanURL.path).comparisonKey
        })
        let includesRoot = recovery.reconciliationPaths.contains {
            rootKeys.contains(TraceFileIO.canonicalPath($0).comparisonKey)
        }
        return includesRoot ? .rootRecovery : .subtreeRecovery
    }

    private enum SourceIngressKind: Sendable { case transcript(safety: Bool), metadata }

    private func makeSourceIngress(database: IndexDatabase, generation: UInt64, kind: SourceIngressKind,
                                   rootsByAgent: [AgentKind: [TraceFileIO.CanonicalPath]],
                                   unavailableStreams: Set<String>, testingInjection: Bool = false,
                                   observe: (@MainActor @Sendable (SourceIngressMailbox.Delivery, SourceIngressMailbox.Transfer) -> Void)? = nil) -> SourceIngressMailbox {
        let transcript: Bool
        switch kind { case .transcript: transcript = true; case .metadata: transcript = false }
        return SourceIngressMailbox(prepare: { changes in
            transcript ? SourceIngressMailbox.normalizeTranscript(changes, rootsByAgent: rootsByAgent, unavailableStreams: unavailableStreams)
                : SourceIngressMailbox.normalizeMetadata(changes, navigationRoots: Array(rootsByAgent.values.joined()))
        }, receivePrepared: { [weak self, weak database] delivery in
            guard let self, let database else { return .retired }
            let outcome = await self.receiveSourceIngress(delivery, database: database, generation: generation, kind: kind, testingInjection: testingInjection)
            #if DEBUG
            // An explicit observer owns these test receipts. Ignored background
            // callbacks are not part of that injected invocation.
            if observe != nil { self.sourceIngressTransfersForTesting?.append(outcome) }
            #endif
            observe?(delivery, outcome)
            return outcome
        }, retire: { [weak self, weak database] changes in
            guard let self, let database, self.database === database, !self.terminating else { return }
            await self.routeBufferedSourceWork(.init(database: database, changes: changes, obligations: []))
        })
    }

    private func sourceIngressRejection(database: IndexDatabase, generation: UInt64) -> SourceIngressMailbox.Transfer? {
        if self.database !== database || terminating { return .retired }
        if watcherGeneration != generation { return .rejected }
        return nil
    }

    private func receiveSourceIngress(_ delivery: SourceIngressMailbox.Delivery, database: IndexDatabase,
                                      generation: UInt64, kind: SourceIngressKind, testingInjection: Bool = false) async -> SourceIngressMailbox.Transfer {
        if let rejection = sourceIngressRejection(database: database, generation: generation) { return rejection }
        #if DEBUG
        if suppressLiveWatcherIngressForTesting && !testingInjection { return .rejected }
        #endif
        let acceptsCheckpoints: Bool, safety: Bool
        switch kind {
        case .transcript(let isSafety):
            guard settings.onboardingComplete else { return .rejected }
            acceptsCheckpoints = true; safety = isSafety
        case .metadata:
            acceptsCheckpoints = false; safety = false
            if let diagnostics = delivery.diagnostics {
                metadataMonitoringWarnings = diagnostics; updateMonitoringWarnings()
            }
        }
        // Warning publication may synchronously replace the attachment or watcher.
        if let rejection = sourceIngressRejection(database: database, generation: generation) { return rejection }
        let navigationWork = delivery.boundary.navigation(in: navigationWorkLedger)
        let reservations = delivery.boundary.reservations(in: checkpointLedger, acceptsCheckpoints: acceptsCheckpoints)
        if delivery.startsBoundary, delivery.boundary.value.recoveryEligible || safety {
            var complete = delivery.boundary.value.changes; complete.checkpointReservations = reservations
            complete.navigationWork = navigationWork
            if enrollDeferredRebuildRecovery(changes: complete, safety: safety) != nil {
                return .recoveryTransferred
            }
        }
        var changes = delivery.changes; changes.checkpointReservations = reservations
        changes.navigationWork = navigationWork
        let outcome = await routeSourceChanges(changes, acceptsCheckpoints: acceptsCheckpoints, safety: safety)
        #if DEBUG
        if let gate = sourceIngressAfterTransferGateForTesting {
            sourceIngressAfterTransferGateForTesting = nil
            sourceIngressAfterTransferWaitingForTesting = true
            await gate.value
            sourceIngressAfterTransferWaitingForTesting = false
        }
        #endif
        // Delivery has transferred to the scheduler or same-database buffer.
        // Later watcher freshness cannot turn that fact into rejection. Actual
        // database retirement still retires this boundary's obsolete ownership.
        return self.database === database && !terminating ? outcome : .retired
    }

    @discardableResult
    private func routeSourceChanges(_ changes: SourceChanges, acceptsCheckpoints: Bool,
                                    completion: (@Sendable () -> Void)? = nil,
                                    delivery: RecoveryEnrollment? = nil, safety: Bool = false) async -> SourceIngressMailbox.Transfer {
        guard let owner = database, !terminating else { delivery?.retire(); return .retired }
        guard changes.hasIndexWork || (acceptsCheckpoints && !changes.watermarks.isEmpty)
                || !changes.checkpointReservations.isEmpty || completion != nil || delivery != nil || safety else { return .ordinaryTransferred }
        let obligations: [BufferedOrdinaryWork]
        if completion != nil || delivery != nil || safety {
            let once = BufferedCompletion(completion ?? {})
            obligations = [.init(completion: { once.complete() }, delivery: delivery, safety: safety)]
        } else { obligations = [] }
        guard let changes = await prepareSourceWork(changes), !terminating, database === owner else {
            obligations.forEach { $0.delivery?.retire() }
            return .retired
        }
        await routeBufferedSourceWork(.init(database: owner, changes: changes, obligations: obligations))
        return !terminating && database === owner ? .ordinaryTransferred : .retired
    }

    private func submitSourceChanges(_ changes: SourceChanges,
                                     completion: (@Sendable () -> Void)? = nil, safety: Bool = false) async {
        guard let scheduler else { return }
        #if DEBUG
        if let count = sourceChangeSubmissionCountForTesting { sourceChangeSubmissionCountForTesting = count + 1 }
        #endif
        TraceTestHooks.appendLine(
            "paths=\(changes.paths.sorted()),reconcile=\(changes.reconciliationPaths.sorted()),reasons=\(changes.recoveryReasons.map(\.rawValue).sorted())",
            pathKey: "TRACE_TEST_WATCHER_RECONFIG_AUDIT_PATH"
        )
        var changes = changes
        if rebuildRequest?.database === database, rebuildRequest?.reset.isCommitted == false {
            await scheduler.requestOrdinaryRecovery(paths: changes.paths,
                reconciliationPaths: changes.reconciliationPaths,
                activity: safety ? .safetyVerification : (changes.hasIndexWork ? activity(for: changes) : .fileChanges),
                satisfiesSafetyReconciliation: safety ? true : nil,
                watermarks: changes.watermarks, streamRoots: changes.streamRoots,
                onOrdinaryWorkCompleted: completion, checkpointReservations: changes.checkpointReservations, navigationWork: changes.navigationWork)
        } else if let completion {
            changes.navigationWork = IndexNavigationWork.coalesced(changes.navigationWork + navigationWorkForScope(settings.indexScope, hasIndexWork: changes.hasIndexWork || safety))
            await scheduler.request(paths: changes.paths,
                reconciliationPaths: changes.reconciliationPaths, scope: settings.indexScope,
                activity: safety ? .safetyVerification : (changes.hasIndexWork ? activity(for: changes) : .fileChanges),
                satisfiesSafetyReconciliation: safety ? true : nil,
                watermarks: changes.watermarks, streamRoots: changes.streamRoots,
                onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: completion,
                checkpointReservations: changes.checkpointReservations, navigationWork: changes.navigationWork)
        } else {
            changes.navigationWork = IndexNavigationWork.coalesced(changes.navigationWork + navigationWorkForScope(settings.indexScope, hasIndexWork: changes.hasIndexWork || safety))
            await scheduler.request(paths: changes.paths,
                reconciliationPaths: changes.reconciliationPaths, scope: settings.indexScope,
                activity: safety ? .safetyVerification : (changes.hasIndexWork ? activity(for: changes) : .fileChanges),
                satisfiesSafetyReconciliation: safety ? true : nil,
                watermarks: changes.watermarks, streamRoots: changes.streamRoots,
                checkpointReservations: changes.checkpointReservations, navigationWork: changes.navigationWork)
        }
        TraceTestHooks.appendLine(changes.paths.sorted().joined(separator: "\n"), pathKey: "TRACE_TEST_SOURCE_CHANGES_AUDIT_PATH")
    }

    private func activity(for changes: SourceChanges) -> IndexActivity {
        guard changes.requiresReconciliation else {
            return changes.historyDone ? .launchCatchUp : .fileChanges
        }
        if changes.recoveryReasons.contains(.eventsDropped)
            || changes.recoveryReasons.contains(.eventIDsWrapped) { return .eventStreamRecovery }
        if changes.recoveryReasons.contains(.rootChanged) { return .rootRecovery }
        if changes.requiresReconciliation { return .subtreeRecovery }
        return changes.historyDone ? .launchCatchUp : .fileChanges
    }

    private func beginWatcherConfiguration() -> UInt64 {
        retireCheckpointPreparation()
        sourceIngressMailboxes.forEach { $0.close() }; sourceIngressMailboxes = []
        watcherStartup?.task?.cancel()
        watcherStartup = nil
        watcherGeneration &+= 1
        let retiring = watchers
        let retiringMetadata = metadataWatcher
        let previousTeardown = watcherTeardownTask
        watchers = []
        metadataWatcher = nil
        monitoringWarnings = checkpointMonitoringWarnings
        metadataMonitoringWarnings = []
        sourceMonitoringWarnings = []
        watcherTeardownTask = Task.detached(priority: .utility) {
            await previousTeardown?.value
            retiring.forEach { $0.stop() }
            retiringMetadata?.stop()
        }
        safetyVerificationTask?.cancel()
        safetyVerificationTask = nil
        return watcherGeneration
    }

    private func retireCheckpointPreparation(attempt: UUID? = nil) {
        guard let preparing = initializingCheckpointStreams,
              attempt == nil || attempt == preparing.attempt else { return }
        unavailableCheckpointStreams.subtract(preparing.streams)
        unavailableCheckpointStreams.formUnion(checkpointReadFailures.keys)
        initializingCheckpointStreams = nil
    }

    private func resetCheckpointRecovery() {
        initializingCheckpointStreams = nil
        unavailableCheckpointStreams = []
        checkpointReadFailures = [:]
        schedulerPausedCheckpointStreams = []
        updateMonitoringWarnings()
    }

    private func updateMonitoringWarnings() {
        let warnings = Array(Set(metadataMonitoringWarnings + sourceMonitoringWarnings + checkpointMonitoringWarnings)).sorted()
        if monitoringWarnings != warnings { monitoringWarnings = warnings }
    }

    private func invalidateWatchers() {
        sourceReloadActivation = nil
        _ = beginWatcherConfiguration()
        watchedSourceRoots = []
        watcherRootsByAgent = [:]
        watcherStartupPending = true
    }

    private func startSafetyVerificationLoop() {
        guard safetyVerificationTask == nil, database != nil, scheduler != nil else { return }
        let generation = watcherGeneration
        safetyVerificationTask = Task { [weak self] in
            guard let self else { return }
            await self.runSafetyVerificationLoop(generation: generation)
            if self.watcherGeneration == generation {
                self.safetyVerificationTask = nil
            }
        }
    }

    private func runSafetyVerificationLoop(generation: UInt64) async {
        let day = Int64(TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_SAFETY_INTERVAL_MS"
        ) ?? 24 * 60 * 60 * 1_000)
        let startupDelay = Int64(TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_SAFETY_START_DELAY_MS"
        ) ?? 3_000)
        let retryDelay = Int64(TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_SAFETY_RETRY_DELAY_MS"
        ) ?? 15 * 60 * 1_000)
        var firstDueCheck = true
        var retryNotBefore: Int64?

        while !Task.isCancelled, generation == watcherGeneration {
            guard let database, let scheduler else { return }
            let lastSuccess = try? await database.lastSafetyReconciliationMilliseconds()
            guard !Task.isCancelled, generation == watcherGeneration else { return }
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            var dueAt = lastSuccess.map { $0 + day } ?? now
            if let retryNotBefore { dueAt = max(dueAt, retryNotBefore) }
            var delay = max(0, dueAt - now)
            if firstDueCheck, delay == 0 { delay = startupDelay }
            firstDueCheck = false
            if delay > 0 {
                do { try await Task.sleep(for: .milliseconds(delay)) }
                catch { return }
            }
            guard !Task.isCancelled, generation == watcherGeneration else { return }
            await scheduler.waitUntilIdle()
            guard !Task.isCancelled, generation == watcherGeneration else { return }

            let refreshedLast = try? await database.lastSafetyReconciliationMilliseconds()
            guard !Task.isCancelled, generation == watcherGeneration else { return }
            let refreshedNow = Int64(Date().timeIntervalSince1970 * 1_000)
            if let refreshedLast, refreshedNow - refreshedLast < day {
                retryNotBefore = nil
                continue
            }

            let before = refreshedLast
            var safetyChanges = SourceChanges()
            safetyChanges.reconciliationPaths = Set(watchedSourceRoots.map(\.path))
            let enrollment = await routeLiveSourceChanges(safetyChanges, acceptsCheckpoints: false,
                recoveryEligible: true, safety: true)
            if let enrollment { _ = await enrollment.waitForDelivery() }
            guard !Task.isCancelled, generation == watcherGeneration else { return }
            await scheduler.waitUntilIdle()
            guard !Task.isCancelled, generation == watcherGeneration else { return }
            let after = try? await database.lastSafetyReconciliationMilliseconds()
            if after == before {
                retryNotBefore = Int64(Date().timeIntervalSince1970 * 1_000) + retryDelay
            } else {
                retryNotBefore = nil
            }
        }
    }

    private static func volumeIdentifier(for url: URL) -> String {
        var candidate = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        if let identifier = try? candidate.resourceValues(
            forKeys: [.volumeUUIDStringKey]
        ).volumeUUIDString { return identifier }
        var info = stat()
        if stat(candidate.path, &info) == 0 { return "device-\(TraceFileIO.unsignedDevice(info.st_dev))" }
        return "volume-unknown"
    }

    private func invalidateTerminalSummaryRefresh() {
        pendingFullSummaryRefresh = nil
        terminalSummaryTaskID = nil
        terminalSummaryTask?.cancel()
        terminalSummaryTask = nil
    }

    private func summaryRefreshIsCurrent(_ owner: SummaryRefreshOwner) -> Bool {
        !terminating && database === owner.database && attachmentGeneration == owner.attachment
            && sourceConfigurationRevision == owner.configuration && summaryRequestID == owner.id
    }

    private func terminalSummaryTranscriptIsCurrent(_ receipt: TerminalSummaryReceipt?) -> Bool {
        guard let receipt else { return !terminating }
        return !terminating && database === receipt.database && attachmentGeneration == receipt.attachment
            && sourceConfigurationRevision == receipt.configuration
            && indexWorkflow.generation == receipt.workflow && !indexWorkflow.isActive
    }

    @discardableResult
    private func refreshTerminalSummaries(_ reconciliation: ProjectReconciliationMode, usageEvent: UInt64) -> Task<Void, Never>? {
        guard !terminating, let database else { return nil }
        let receipt = TerminalSummaryReceipt(database: database, attachment: attachmentGeneration,
            configuration: sourceConfigurationRevision, workflow: indexWorkflow.generation, reconciliation: reconciliation, usageEvent: usageEvent)
        pendingFullSummaryRefresh = receipt
        let owner = SummaryRefreshOwner(database: database, attachment: attachmentGeneration,
                                        configuration: sourceConfigurationRevision)
        // Reserve the request before spawning work, so a newer summary can inherit
        // the full tail without an older queued task superseding it on startup.
        summaryRequestID = owner.id
        terminalSummaryTask?.cancel()
        terminalSummaryTaskID = owner.id
        terminalSummaryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if terminalSummaryTaskID == owner.id {
                    terminalSummaryTaskID = nil
                    terminalSummaryTask = nil
                }
            }
            guard !Task.isCancelled, summaryRefreshIsCurrent(owner) else { return }
            await reloadSummaries(owner: owner, terminal: receipt)
        }
        return terminalSummaryTask
    }

    private func reloadSummaries(
        lightweight: Bool = false,
        loadCosts: Bool = true,
        projectReconciliation: ProjectReconciliationMode = .ongoing,
        owner: SummaryRefreshOwner? = nil,
        terminal: TerminalSummaryReceipt? = nil,
        sidebarReadContext: SidebarReadContext = .ordinary,
        usageEvent suppliedUsageEvent: UInt64? = nil
    ) async {
        guard let database else { return }
        let owner = owner ?? SummaryRefreshOwner(database: database, attachment: attachmentGeneration,
                                                 configuration: sourceConfigurationRevision)
        if terminal == nil { summaryRequestID = owner.id }
        let refresh = owner.id
        if !lightweight, (automaticNavigationIsCommitted || pendingMessageRestore != nil), !indexWorkflow.isActive {
            // One terminal event is deduplicated; an explicit full refresh is a
            // distinct request even while inheriting the terminal summary tail.
            let event = terminal?.workflow == indexWorkflow.generation ? indexWorkflow.generation : owner.id
            await restoreAutomaticNavigation(after: progress, event: event)
            guard summaryRefreshIsCurrent(owner) else { return }
        }
        if !lightweight, pendingResetBookmarks != nil {
            await restorePendingResetBookmarks(owner: owner)
            guard summaryRefreshIsCurrent(owner) else { return }
        }
        let fullReceipt = pendingFullSummaryRefresh
        let rootReceipt = rootReceipt(for: database)
        let fullRefresh = !lightweight || fullReceipt != nil
        let usageEvent = suppliedUsageEvent ?? terminal?.usageEvent ?? fullReceipt?.usageEvent
            ?? (sidebarReadContext == .startup ? installedUsageEvent : pendingAttachment?.usageEvent)
            ?? (fullRefresh ? newUsageRecoveryEvent() : nil)
        func isCurrent() -> Bool {
            !Task.isCancelled && summaryRefreshIsCurrent(owner)
        }
        func transcriptIsCurrent() -> Bool {
            isCurrent() && terminalSummaryTranscriptIsCurrent(terminal)
        }
        func currentReconciliation() -> ProjectReconciliationMode {
            if let receipt = terminal ?? fullReceipt {
                return receipt.workflow == indexWorkflow.generation && !indexWorkflow.isActive
                    ? receipt.reconciliation : .ongoing
            }
            if let saved = savedSidebarReconciliation() { return saved }
            return projectReconciliation
        }
        guard isCurrent() else { return }
        if fullRefresh { reconcileUsageWork(event: usageEvent) }
        guard isCurrent() else { return }
        while let sessionListTask {
            await sessionListTask.value
            guard isCurrent() else { return }
        }
        guard isCurrent() else { return }
        let projectCanonicalKey = selectedProjectCanonicalKey
        let projectRequest = UUID()
        projectRequestID = projectRequest
        backgroundSidebarRequest = projectRequest
        defer { finishBackgroundSidebarRequest(projectRequest) }
        let ensuredSessionID = selectionSourceIdentity?.generation == database.contentGeneration ? selectedSessionID : nil
        let dataGeneration = sidebarDataGeneration
        let selectedSessionRequest = sessionRequestID
        let pageCount = sessionListProjectKey == projectCanonicalKey
            ? max(loadedSessionPageCount, pageState.read(\.requestedDepth)) : 1
        let sidebar: SidebarSnapshot?
        let sidebarError: Error?
        do {
            #if DEBUG
            if owner.failsSidebarForTesting {
                throw DatabaseError(resultCode: .SQLITE_BUSY, message: "Synthetic owned sidebar failure")
            }
            if failSidebarReadForUITesting {
                failSidebarReadForUITesting = false
                throw DatabaseError(resultCode: .SQLITE_BUSY, message: "Synthetic sidebar failure")
            }
            if sidebarReadContext == .startup,
               TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_STARTUP_SIDEBAR_LOAD_ONCE") {
                TraceTestHooks.touch(pathKey: "TRACE_TEST_STARTUP_SIDEBAR_FAILURE_CONSUMED_PATH")
                throw DatabaseError(resultCode: .SQLITE_BUSY, message: "Synthetic startup sidebar load failure")
            }
            #endif
            let snapshot = try await database.sidebarSnapshot(
                projectCanonicalKey: projectCanonicalKey, pageCount: pageCount, ensuringSessionID: ensuredSessionID)
            #if DEBUG
            guard isCurrent() else { return }
            if let gate = owner.sidebarGateForTesting {
                heldSidebarSummaryIDsForTesting.append(owner.id)
                await gate.value
            }
            if owner.holdsSidebarForUITesting {
                if let delay = TraceTestHooks.delayMilliseconds(
                    for: "TRACE_TEST_SUMMARY_PAGE_HOLD_MS", cappedAt: 30_000) {
                    if writeSidebarMarker(owner.id, path: TraceTestHooks.environment["TRACE_TEST_SUMMARY_PAGE_STARTED_PATH"]) {
                        try await TraceTestHooks.waitForRelease(pathKey: "TRACE_TEST_SUMMARY_PAGE_RELEASE_PATH",
                                                               timeoutMilliseconds: delay)
                    }
                }
            }
            if let path = sidebarMarkerPathForTesting { _ = writeSidebarMarker(owner.id, path: path) }
            #endif
            guard snapshot.contentGeneration == database.contentGeneration else { throw CancellationError() }
            sidebar = snapshot
            sidebarError = nil
        } catch {
            sidebar = nil
            sidebarError = error
        }
        #if DEBUG
        if let gate = summarySidebarGateForTesting {
            summarySidebarWaitingForTesting = true
            await gate.value
            summarySidebarWaitingForTesting = false
        }
        #endif
        let loadedProjects = sidebar?.projects
        let loadedRecent = sidebar?.recentSessions ?? recentSessions
        let loadedSessions = sidebar?.sessionList
        guard isCurrent() else { return }
        if let sidebarError, !(sidebarError is CancellationError) {
            let reconciliation = currentReconciliation()
            let startedAt = currentSidebarSummaryFailure?.startedAt ?? clock.now
            sidebarSummaryFailure = .init(database: database,
                workflow: indexWorkflow.generation, configuration: sourceConfigurationRevision,
                reconciliation: reconciliation, startedAt: startedAt)
            if fullRefresh || startedAt.duration(to: clock.now) >= .seconds(1) {
                let message = "Could not refresh projects. Try again."
                if sidebarSummaryError != message {
                    sidebarSummaryError = message
                }
            }
            guard isCurrent() else { return }
            recordSummaryReadFailure(sidebarError, operation: .sidebar)
            guard isCurrent() else { return }
        }
        let reconciliation = currentReconciliation()
        let globalProjectFilterReconciliation: SessionSearchModel.ProjectFilterReconciliation
        let mainProjectFilterReconciliation: SessionSearchModel.ProjectFilterReconciliation
        if let loadedProjects {
            globalProjectFilterReconciliation = globalSearch.resolveProjectFilter(
                in: loadedProjects,
                missingProject: currentReconciliation().globalMissingProjectPolicy
            )
            guard isCurrent() else { return }
            mainProjectFilterReconciliation = mainSearch.resolveProjectFilter(
                in: loadedProjects,
                missingProject: currentReconciliation().mainMissingProjectPolicy,
                preservingResults: hasSearchReturnContext && !mainSearch.results.isEmpty
            )
            guard isCurrent() else { return }
            projects = loadedProjects
            guard isCurrent() else { return }
            reconcileSelectedProject(in: loadedProjects)
        } else {
            switch reconciliation {
            case .ongoing:
                globalProjectFilterReconciliation = .unchanged
                mainProjectFilterReconciliation = .unchanged
            case .completed, .terminalRetaining:
                // A failed summary read cannot establish that a canonical project was
                // deleted. Retain both filters, but do not leave either search blocked.
                globalProjectFilterReconciliation = globalSearch.resolveProjectFilter(
                    in: projects, missingProject: .retain
                )
                guard isCurrent() else { return }
                if currentReconciliation() == .ongoing {
                    mainProjectFilterReconciliation = .unchanged
                } else {
                    mainProjectFilterReconciliation = mainSearch.resolveProjectFilter(
                        in: projects, missingProject: .retain,
                        preservingResults: hasSearchReturnContext && !mainSearch.results.isEmpty
                    )
                }
            }
        }
        guard isCurrent() else { return }
        recentSessions = loadedRecent
        guard isCurrent() else { return }
        if loadedProjects != nil { acknowledgeRootSummary(rootReceipt, projects: true) }
        if globalProjectFilterReconciliation.requiresSearchRefresh,
           !globalSearch.query.isEmpty {
            globalSearchNeedsRefresh = true
            scheduleAutomaticSearch()
        }
        if mainProjectFilterReconciliation.requiresSearchRefresh,
           !mainSearch.query.isEmpty {
            if hasSearchReturnContext { mainSearch.markResultsStale() }
            else { mainSearchNeedsRefresh = true; scheduleAutomaticSearch() }
        }
        if mainSearchNeedsResetAfterAutomaticCommit, !mainSearch.query.isEmpty,
           !mainSearch.isResolvingProjectFilter, !indexWorkflow.isActive {
            mainSearchNeedsResetAfterAutomaticCommit = false
            mainSearchNeedsRefresh = false
            mainSearch.search(sort: settings.searchSort, trigger: .automatic)
            guard isCurrent() else { return }
        }
        if selectedProjectCanonicalKey == projectCanonicalKey,
           projectRequestID == projectRequest,
           let loadedSessions {
            func pageIsCurrent() -> Bool {
                isCurrent() && projectRequestID == projectRequest && selectedProjectCanonicalKey == projectCanonicalKey
            }
            acceptSessionPages(loadedSessions, attempted: ensuredSessionID, depth: pageCount,
                               rootReceipt: rootReceipt, dataGeneration: dataGeneration, isCurrent: pageIsCurrent)
            guard isCurrent() else { return }
        }
        if loadedProjects != nil {
            pendingSidebarSummaryRetry = false
            if sidebarSummaryRetryOwner == nil, isRetryingSidebarSummary { isRetryingSidebarSummary = false }
            guard isCurrent() else { return }
            clearSidebarSummaryFailure()
            guard isCurrent() else { return }
        }
        finishBackgroundSidebarRequest(projectRequest)
        let loadedTranscript: SessionTranscriptSnapshot?
        if let ensuredSessionID, transcriptIsCurrent(),
           transcriptRequestIsCurrent(database: database, sessionID: ensuredSessionID, request: selectedSessionRequest, summary: refresh) {
            do {
                loadedTranscript = try await database.transcriptSnapshot(
                    sessionID: ensuredSessionID, expectedGeneration: selectionSourceIdentity?.generation ?? observedContentGeneration,
                    expectedReference: selectionSourceIdentity?.reference, knownSession: selectedSession, knownMessageCount: messages.count
                )
            } catch {
                loadedTranscript = nil
                #if DEBUG
                if let gate = summaryTranscriptFailureGateForTesting {
                    summaryTranscriptFailureWaitingForTesting = true
                    await gate.value
                    summaryTranscriptFailureWaitingForTesting = false
                }
                #endif
                if transcriptIsCurrent(), !(error is CancellationError),
                   transcriptRequestIsCurrent(database: database, sessionID: ensuredSessionID,
                                              request: selectedSessionRequest, summary: refresh) {
                    scheduleTranscriptRecovery(error: error.localizedDescription, database: database,
                                               sessionID: ensuredSessionID, request: selectedSessionRequest, summary: refresh)
                }
            }
        } else {
            loadedTranscript = nil
        }
        #if DEBUG
        if loadedTranscript != nil, let gate = summaryTranscriptGateForTesting {
            summaryTranscriptWaitingForTesting = true
            await gate.value
            summaryTranscriptWaitingForTesting = false
        }
        #endif
        if currentReconciliation() != .ongoing,
           let delay = TraceTestHooks.delayMilliseconds(
            for: "TRACE_TEST_PROJECT_RECONCILIATION_DELAY_MS",
            cappedAt: 5_000,
            marker: .touch(pathKey: "TRACE_TEST_PROJECT_RECONCILIATION_STARTED_PATH")
           ) {
            try? await Task.sleep(for: .milliseconds(delay))
        }
        guard isCurrent() else { return }
        if transcriptIsCurrent(), let sessionID = ensuredSessionID,
           let loadedTranscript,
           transcriptRequestIsCurrent(database: database, sessionID: sessionID,
                                      request: selectedSessionRequest, summary: refresh) {
            await refreshSelectedTranscript(loadedTranscript, database: database,
                                            sessionID: sessionID, request: selectedSessionRequest,
                                            summary: refresh, terminal: terminal)
        }
        if !fullRefresh || !isCurrent() { return }
        #if DEBUG
        if sidebarSummaryRetryOwner?.id == owner.id,
           let delay = TraceTestHooks.delayMilliseconds(
               for: "TRACE_TEST_SIDEBAR_RETRY_TAIL_HOLD_MS", cappedAt: 30_000,
               marker: .touch(pathKey: "TRACE_TEST_SIDEBAR_RETRY_TAIL_STARTED_PATH")) {
            try? await TraceTestHooks.waitForRelease(
                pathKey: "TRACE_TEST_SIDEBAR_RETRY_TAIL_RELEASE_PATH", timeoutMilliseconds: delay)
        }
        if let gate = summaryTailGateForTesting {
            summaryTailWaitingForTesting = true
            await gate.value
            summaryTailWaitingForTesting = false
        }
        #endif
        guard isCurrent() else { return }
        let loadedSourceHealth: Result<[SourceHealth], Error>
        do { loadedSourceHealth = .success(try await database.sourceHealth()) }
        catch { loadedSourceHealth = .failure(error) }
        guard isCurrent() else { return }
        let loadedStatistics: Result<IndexStatistics, Error>
        do { loadedStatistics = .success(try await database.statistics()) }
        catch { loadedStatistics = .failure(error) }
        #if DEBUG
        if let gate = summaryMetadataGateForTesting {
            summaryMetadataWaitingForTesting = true
            await gate.value
            summaryMetadataWaitingForTesting = false
        }
        #endif
        guard isCurrent() else { return }
        switch loadedSourceHealth {
        case .success(let health):
            summaryReadFailures[.sourceHealth] = nil
            sourceHealth = health
        case .failure(let error): recordSummaryReadFailure(error, operation: .sourceHealth)
        }
        guard isCurrent() else { return }
        switch loadedStatistics {
        case .success(let snapshot):
            summaryReadFailures[.statistics] = nil
            statistics = snapshot
        case .failure(let error): recordSummaryReadFailure(error, operation: .statistics)
        }
        guard isCurrent() else { return }
        if case .success = loadedStatistics { acknowledgeRootSummary(rootReceipt, statistics: true) }
        if case .success(let snapshot) = loadedStatistics {
            try? await diagnostics.recordIndexSize(bytes: snapshot.databaseBytes)
        }
        guard isCurrent() else { return }
        func restorationIsTerminal() -> Bool {
            !indexWorkflow.isActive
                && (indexWorkflow.terminalPhase != nil || [.complete, .failed].contains(progress.phase))
        }
        if mayRestoreSession {
            if settings.lastSessionID != nil || settings.pendingNavigationReference != nil {
                let stored = settings.lastSessionID
                let restored: Result<SessionSummary?, Error>
                let reference = settings.pendingNavigationReference
                do {
                    #if DEBUG
                    if TraceTestHooks.failOnce(for: "TRACE_TEST_FAIL_SESSION_RESTORATION_ONCE") {
                        TraceTestHooks.touch(pathKey: "TRACE_TEST_SESSION_RESTORATION_FAILED_PATH")
                        throw DatabaseError(resultCode: .SQLITE_BUSY, message: "Synthetic restoration failure")
                    }
                    #endif
                    if let reference {
                        restored = .success(try await database.resolveNavigationReference(reference)?.session)
                    } else if let stored { restored = .success(try await database.session(id: stored)) }
                    else { restored = .success(nil) }
                }
                catch { restored = .failure(error) }
                #if DEBUG
                if let gate = summaryRestorationGateForTesting {
                    summaryRestorationWaitingForTesting = true
                    await gate.value
                    summaryRestorationWaitingForTesting = false
                }
                #endif
                guard isCurrent() else { return }
                if mayRestoreSession, settings.lastSessionID == stored, selectedSessionID == nil {
                    switch restored {
                    case .success(.some(let session)):
                        summaryReadFailures[.restoration] = nil
                        guard settings.pendingNavigationReference == reference else { break }
                        ModelPublicationBatch.perform {
                            settings.pendingNavigationReference = nil
                            selectSession(session.id)
                        }
                    case .success(.none):
                        summaryReadFailures[.restoration] = nil
                        if restorationIsTerminal(), reference == nil || (progress.phase == .complete
                            && progress.unresolvedFailedFiles == 0 && progress.unresolvedDiscoveryFailures == 0) {
                            mayRestoreSession = false
                            if reference != nil {
                                settings.pendingNavigationReference = nil
                                settings.lastSessionID = nil
                            }
                        }
                    case .failure(let error):
                        // A failed lookup cannot confirm deletion. Keep restoration
                        // eligible for the next ordinary full summary refresh.
                        recordSummaryReadFailure(error, operation: .restoration)
                    }
                }
            } else if restorationIsTerminal() {
                mayRestoreSession = false
            }
        }
        guard isCurrent() else { return }
        if loadCosts { reloadCosts() }
        guard isCurrent() else { return }
        reconcileUsageWork(event: usageEvent)
        guard isCurrent() else { return }
        refreshDiagnostics()
        if let fullReceipt, pendingFullSummaryRefresh?.id == fullReceipt.id { pendingFullSummaryRefresh = nil }
        #if DEBUG
        guard isCurrent() else { return }
        let terminalReceipt = terminal ?? fullReceipt
        let terminalWorkflowID = terminalReceipt.flatMap {
            $0.workflow == indexWorkflow.generation && !indexWorkflow.isActive ? $0.workflow : nil
        }
        let completion = FullSummaryCompletion(summaryID: refresh, terminalWorkflowID: terminalWorkflowID,
            storedSessionID: settings.lastSessionID,
            mayRestoreSession: mayRestoreSession,
            selectedSessionID: selectedSessionID, selectedProjectCanonicalKey: selectedProjectCanonicalKey,
            loadedSessionPageCount: loadedSessionPageCount)
        fullSummaryCompletionForTesting = completion
        if TraceTestHooks.isUITesting,
           let path = TraceTestHooks.environment["TRACE_TEST_FULL_SUMMARY_COMPLETED_PATH"],
           let data = try? JSONEncoder().encode(completion) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        #endif
    }

    private func recordCheckpointReadFailure(_ error: Error, stream: String) {
        let failure = DatabaseFailureDiagnostic(error)
        guard checkpointReadFailures[stream, default: []].insert(failure).inserted else { return }
        failure.log(to: Self.summaryReadLog, operation: "checkpoint read")
        #if DEBUG
        checkpointReadFailureForTesting?(failure.primary, failure.extended)
        #endif
    }

    private func recordSummaryReadFailure(_ error: Error, operation: SummaryReadOperation) {
        guard !(error is CancellationError) else { return }
        let failure = DatabaseFailureDiagnostic(error)
        guard summaryReadFailures[operation, default: []].insert(failure).inserted else { return }
        failure.log(to: Self.summaryReadLog, operation: operation.rawValue)
        #if DEBUG
        summaryReadFailureForTesting?(.init(operation: operation, primaryCode: failure.primary, extendedCode: failure.extended))
        #endif
    }

    private func indexErrorMessage(_ error: Error, sourceReload: Bool = false, prefix: String = "") -> String {
        guard error is DatabaseError else { return prefix + error.localizedDescription }
        recordSummaryReadFailure(error, operation: sourceReload ? .sourceReload : .indexStatus)
        return sourceReload ? "Could not apply source settings. Try again." : "Could not update the index. Try again."
    }

    #if DEBUG
    @discardableResult
    private func writeSidebarMarker(_ summary: UUID, path: String?) -> Bool {
        guard let path else { return true }
        do {
            try Data(summary.uuidString.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            sidebarTestControlFailuresForTesting.append(summary)
            TraceTestHooks.appendLine(summary.uuidString + "|marker-write-failed", pathKey: "TRACE_TEST_SUMMARY_CONTROL_FAILURE_PATH")
            return false
        }
    }
    #endif

    private func recordCostsFailure(_ error: Error, operation: CostsFailureOperation) {
        guard !(error is CancellationError) else { return }
        recordCostsFailure(DatabaseFailureDiagnostic(error), operation: operation)
    }

    private func recordCostsFailure(_ failure: DatabaseFailureDiagnostic, operation: CostsFailureOperation) {
        guard costsFailures[operation, default: []].insert(failure).inserted else { return }
        failure.log(to: Self.costsLog, operation: operation.rawValue)
        #if DEBUG
        costsFailureForTesting?(.init(operation: operation, primaryCode: failure.primary, extendedCode: failure.extended))
        #endif
    }

    private func reconcileSelectedProject(in loadedProjects: [ProjectSummary]) {
        guard let selectedProjectCanonicalKey else {
            if selectedProjectID != nil { selectedProjectID = nil }
            if selectedProjectDisplayName != nil { selectedProjectDisplayName = nil }
            return
        }
        guard let project = loadedProjects.first(where: {
            $0.canonicalKey == selectedProjectCanonicalKey
        }) else {
            return
        }
        if selectedProjectID != project.id { selectedProjectID = project.id }
        if selectedProjectDisplayName != project.displayName {
            selectedProjectDisplayName = project.displayName
        }
    }

    private func loadPricing() {
        let candidates = [
            Bundle.main.url(forResource: "default-pricing", withExtension: "json", subdirectory: "Pricing"),
            Bundle.main.url(forResource: "default-pricing", withExtension: "json"),
        ].compactMap { $0 }
        guard let url = candidates.first else {
            pricingError = "Bundled pricing data is missing."
            return
        }
        do {
            let loaded = try PricingCatalog.load(bundledURL: url, overrideURL: TraceRuntime.testDirectory?.appendingPathComponent("pricing.json") ?? PricingCatalog.defaultOverrideURL())
            pricing = loaded.catalog
            pricingError = loaded.overrideError
        } catch {
            pricingError = error.localizedDescription
        }
    }

    private func costDateBounds() -> (from: String?, through: String?) {
        let calendar = Calendar.current
        let now = Date()
        let start: Date?
        switch settings.costRange {
        case .sevenDays: start = calendar.date(byAdding: .day, value: -6, to: now)
        case .thirtyDays: start = calendar.date(byAdding: .day, value: -29, to: now)
        case .yearToDate: start = calendar.date(from: calendar.dateComponents([.year], from: now))
        case .allTime: start = nil
        case .custom: start = customCostStart
        }
        let end = settings.costRange == .custom ? customCostEnd : now
        return (start.map(Self.dayFormatter.string), Self.dayFormatter.string(from: end))
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

@MainActor
final class TraceEnvironment {
    static let shared = TraceEnvironment()
    let settings: AppSettings
    lazy var model = TraceModel(
        settings: settings,
        watcherGroupingPolicy: TraceTestHooks.isUITesting
            && TraceTestHooks.environment["TRACE_TEST_SPLIT_WATCHERS_BY_ROOT"] == "1"
            ? .byRoot
            : .byVolume,
        startupActivityObserver: { activity in
            TraceTestHooks.appendLine(
                activity.rawValue, pathKey: "TRACE_TEST_STARTUP_ACTIVITY_AUDIT_PATH"
            )
        }
    )
    private init() {
        let settings = AppSettings()
        if TraceTestHooks.isUITesting {
            let environment = TraceTestHooks.environment
            if environment["TRACE_TEST_SEED_ONBOARDING_COMPLETE"] == "1" {
                settings.onboardingComplete = true
            }
            if settings.additionalClaudeRoots.isEmpty,
               let encodedRoots = environment["TRACE_TEST_SEED_ADDITIONAL_CLAUDE_ROOTS"],
               let data = encodedRoots.data(using: .utf8),
               let roots = try? JSONDecoder().decode([String].self, from: data) {
                settings.additionalClaudeRoots = roots
            }
        }
        self.settings = settings
    }
}
