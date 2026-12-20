import Foundation
import os
@_spi(TraceApp) import TraceCore

/// Serial, owner-scoped handoff from watcher queues to the main actor.
final class SourceIngressMailbox: Sendable {
    enum Transfer: Sendable, Equatable {
        case rejected, ordinaryTransferred, recoveryTransferred, retired
    }
    typealias Prepared = SourceRoutingPlan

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
    static func normalizeTranscript(_ changes: SourceChanges,
                                    rootsByAgent: [AgentKind: [TraceFileIO.CanonicalPath]],
                                    unavailableStreams: Set<String>) -> Prepared {
        .normalizeTranscript(changes, rootsByAgent: rootsByAgent, unavailableStreams: unavailableStreams)
    }

    static func normalizeMetadata(_ changes: SourceChanges, navigationRoots: [TraceFileIO.CanonicalPath] = []) -> Prepared {
        .normalizeMetadata(changes, navigationRoots: navigationRoots)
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
final class IndexingService {
    private(set) var generation: UInt64 = 0
    private var mailboxes: [SourceIngressMailbox] = []
    private var watchers: [FSEventsWatcher] = []
    private var metadata: CodexMetadataWatcher?
    private var teardown: Task<Void, Never>?

    var watcherCount: Int { watchers.count }
    var metadataAttached: Bool { metadata != nil }

    func register(_ mailbox: SourceIngressMailbox) { mailboxes.append(mailbox) }
    func close(_ mailbox: SourceIngressMailbox) {
        mailbox.close()
        mailboxes.removeAll { $0 === mailbox }
    }
    func install(_ started: [FSEventsWatcher]) { watchers = started }
    func install(_ watcher: CodexMetadataWatcher) { metadata = watcher }
    func waitForTeardown() async { await teardown?.value }

    // Stop admitting fragments synchronously. Serialize native teardown
    // behind its predecessor without waiting on the main actor.
    func retireWatchers() {
        mailboxes.forEach { $0.close() }
        mailboxes.removeAll()
        generation &+= 1
        let retiring = watchers, retiringMetadata = metadata, previous = teardown
        watchers = []
        metadata = nil
        teardown = Task.detached(priority: .utility) {
            await previous?.value
            retiring.forEach { $0.stop() }
            retiringMetadata?.stop()
        }
    }

    func rejection(for attempt: UInt64, attached: Bool) -> SourceIngressMailbox.Transfer? {
        guard attached else { return .retired }
        return generation == attempt ? nil : .rejected
    }

    // The complete boundary owns both reservations, even for a fragmented
    // batch. Offer it to deferred recovery before submitting any prefix.
    func admit(_ delivery: SourceIngressMailbox.Delivery, acceptsCheckpoints: Bool, safety: Bool,
               navigation: IndexNavigationWorkLedger, checkpoints: IndexCheckpointLedger,
               enroll: (SourceChanges) -> Bool) -> SourceChanges? {
        let work = delivery.boundary.navigation(in: navigation)
        let reservations = delivery.boundary.reservations(in: checkpoints, acceptsCheckpoints: acceptsCheckpoints)
        func enrolled(_ source: SourceChanges) -> SourceChanges {
            var changes = source
            changes.checkpointReservations = reservations
            changes.navigationWork = work
            return changes
        }
        if delivery.startsBoundary, delivery.boundary.value.recoveryEligible || safety,
           enroll(enrolled(delivery.boundary.value.changes)) { return nil }
        return enrolled(delivery.changes)
    }
}
