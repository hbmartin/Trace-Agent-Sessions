import Clocks
import Foundation

// Time, capacity and filesystem answers are inputs. The scheduler owns the
// queues, reservations, timers and receipt lifetimes behind these decisions.
enum RecoveryPolicy {
    typealias Instant = AnyClock<Duration>.Instant
    static let nestedProbeInterval: Duration = .seconds(5)
    static let maximumNestedProbeInterval: Duration = .seconds(60)
    static let perScheduler = 2
    static let perProcess = 4

    enum Work: Equatable { case incoming, ordinary, retry(Int), nestedOrReceipts }
    enum Failure: Equatable { case retryReset, retryOrdinary, deferReset, park }

    static func work(incoming: Bool, ordinary: Bool, due: Int?) -> Work {
        if incoming { return .incoming }
        if ordinary { return .ordinary }
        return due.map(Work.retry) ?? .nestedOrReceipts
    }

    static func failure(rebuild: Bool, allowsReset: Bool, resetAttempt: Int,
                        ordinaryAttempt: Int, cancelled: Bool) -> Failure {
        if rebuild {
            return allowsReset && (cancelled || resetAttempt == 0) ? .retryReset : .deferReset
        }
        return cancelled || ordinaryAttempt == 0 ? .retryOrdinary : .park
    }

    static func firstDue(_ deadlines: [Instant], now: Instant) -> Int? {
        deadlines.indices.filter { deadlines[$0] <= now }.min { deadlines[$0] < deadlines[$1] }
    }

    static func wakeup(deadlines: [Instant], nested: Instant?) -> Instant? {
        (deadlines + [nested].compactMap { $0 }).min()
    }

    struct Capacity: Sendable {
        let processSaturated: Bool
        let localStallDeadline: Instant?
    }
    enum Action: Equatable, Sendable {
        case reconcile
        case probe
        case verify(cancelingProbe: UUID?)
    }
    enum NestedScan {
        case verification, afterSuccessfulProbe, ordinary(retained: Bool)

        /// Only a selected retry can impose backoff. A separate covering scan
        /// can clear it only while retaining this ancestor's deferred work.
        func requiresBackoff(previous: Bool, ancestor: TraceFileIO.CanonicalPath,
                             owners: Set<TraceFileIO.CanonicalPath>, wholeRoot: Bool,
                             availabilityFailures: Set<TraceFileIO.CanonicalPath>,
                             failuresByRoot: [TraceFileIO.CanonicalPath: IndexCoordinator.RootRetryFailures]) -> Bool {
            switch self {
            case .afterSuccessfulProbe:
                // Remaining blockers contradict the successful probe.
                return true
            case .ordinary(let retained):
                guard previous && retained else { return previous }
            case .verification:
                break
            }
            guard wholeRoot, !owners.isEmpty, owners.isDisjoint(with: availabilityFailures) else { return true }
            if let direct = failuresByRoot[ancestor],
               !direct.filePaths.isEmpty || !direct.reconciliationPaths.isEmpty || direct.hitDescriptorLimit {
                return true
            }
            // The ancestor retry covers separately scanned sources and hidden
            // roots, including shared files regardless of their retry routing.
            return failuresByRoot.contains { root, failures in
                (!failures.filePaths.isEmpty || failures.hasNonAbsenceDiscoveryFailure)
                    && root != ancestor && ancestor.contains(root)
            }
        }
    }

    struct Nested: Sendable {
        enum State: Equatable { case waiting, probing(UUID), ready, reconciling }
        private(set) var owners: Set<TraceFileIO.CanonicalPath>
        var delay: Duration
        var retryNotBefore: Instant
        var probeNotBefore: Instant
        var nextEventProbe: Instant
        var nextProbeAdmission: Instant?
        var verificationRequested = false
        var matchingEventDuringProbe = false
        var state: State = .waiting {
            didSet {
                matchingEventDuringProbe = false
                switch state {
                case .waiting, .probing: verificationScan = false
                case .ready, .reconciling: break
                }
            }
        }
        /// The ready or running scan was requested because probe capacity
        /// stayed held, not because a probe found the owners available.
        var verificationScan = false
        /// A covering scan found failures other than absent owners. Matching
        /// events then wait for the backoff probe instead of advancing it.
        var reconciliationFailed = false
        private(set) var ownerRevision: UInt64 = 0

        var probeDeadline: Instant { max(probeNotBefore, nextProbeAdmission ?? probeNotBefore) }

        var verificationDeadline: Instant? {
            verificationRequested ? max(retryNotBefore, nextEventProbe) : nil
        }

        mutating func updateOwners(_ observed: Set<TraceFileIO.CanonicalPath>, wholeRoot: Bool,
                                   descriptorRetryNotBefore: Instant?) {
            let updated = wholeRoot ? observed : owners.union(observed)
            let ownersChanged = updated != owners
            if ownersChanged {
                owners = updated
                ownerRevision &+= 1
                nextProbeAdmission = nil
            }
            // A whole-root scan has already checked what a pending request asked
            // to verify. Later events can request another check.
            if wholeRoot || ownersChanged {
                verificationRequested = false
                matchingEventDuringProbe = false
            }
            if wholeRoot, owners.isEmpty, let descriptorRetryNotBefore {
                retryNotBefore = max(retryNotBefore, descriptorRetryNotBefore)
                probeNotBefore = max(probeNotBefore, retryNotBefore)
                state = .waiting
                return
            }
            guard ownersChanged else { return }
            if owners.isEmpty {
                switch state {
                case .waiting, .probing: state = .ready
                case .ready, .reconciling: break
                }
            } else if state == .ready {
                state = .waiting
                probeNotBefore = max(probeNotBefore, nextEventProbe)
            }
        }

        mutating func postpone(from now: Instant) {
            delay = min(delay * 2, RecoveryPolicy.maximumNestedProbeInterval)
            retryNotBefore = now.advanced(by: delay)
            probeNotBefore = retryNotBefore
            nextEventProbe = now.advanced(by: RecoveryPolicy.nestedProbeInterval)
            nextProbeAdmission = nil
            verificationRequested = false
            state = .waiting
        }

        init(owners: Set<TraceFileIO.CanonicalPath>, now: Instant) {
            self.owners = owners
            delay = RecoveryPolicy.nestedProbeInterval
            let first = now.advanced(by: RecoveryPolicy.nestedProbeInterval)
            retryNotBefore = first
            probeNotBefore = first
            nextEventProbe = first
        }

        // An event during a probe can change state without rearming the timer.
        mutating func receive(_ events: Set<TraceFileIO.CanonicalPath>, now: Instant) -> Bool {
            let mayAdvanceProbe: Bool
            let recordsInFlightEvent: Bool
            switch state {
            case .waiting:
                mayAdvanceProbe = !reconciliationFailed
                recordsInFlightEvent = false
            case .probing:
                mayAdvanceProbe = false
                recordsInFlightEvent = !matchingEventDuringProbe
            case .ready, .reconciling: return false
            }
            // A matching event can advance a probe. An ancestor scan still
            // observes the existing reconciliation deadline, and runs only
            // if probe capacity stays held.
            let proposed = mayAdvanceProbe ? min(probeNotBefore, max(now, nextEventProbe)) : probeNotBefore
            let changesDeadline = !verificationRequested || proposed != probeNotBefore
            // Match events only when the retry would change.
            guard changesDeadline || recordsInFlightEvent,
                  owners.contains(where: { owner in events.contains { $0.intersects(owner) } })
            else { return false }
            probeNotBefore = proposed
            verificationRequested = true
            if recordsInFlightEvent { matchingEventDuringProbe = true }
            return changesDeadline
        }

        // A stale answer only restores the cooldown. It cannot make the
        // replacement owner list eligible for reconciliation.
        mutating func finish(ownerRevision: UInt64, available: Bool, now: Instant) -> Bool {
            nextEventProbe = now.advanced(by: RecoveryPolicy.nestedProbeInterval)
            if self.ownerRevision != ownerRevision {
                state = .waiting
                probeNotBefore = max(probeNotBefore, nextEventProbe)
                return false
            } else if available {
                verificationRequested = false
                state = .ready
            } else {
                let needsRecheck = matchingEventDuringProbe
                postpone(from: now)
                if needsRecheck {
                    verificationRequested = true
                    if !reconciliationFailed { probeNotBefore = min(probeNotBefore, nextEventProbe) }
                }
            }
            return true
        }
    }

    // Timer selection and dispatch share these rules. A busy probe normally has a full
    // interval to finish. Process saturation lets a due verification bypass the stall deadline.
    static func next(for retry: Nested, capacity: Capacity, reservedAt: Instant?)
        -> (deadline: Instant, action: Action)? {
        let verification = retry.verificationDeadline
        switch retry.state {
        case .waiting:
            if retry.owners.isEmpty { return (retry.retryNotBefore, .reconcile) }
            if let localStallDeadline = capacity.localStallDeadline {
                return verification.map { deadline in
                    (capacity.processSaturated ? deadline : max(deadline, localStallDeadline), .verify(cancelingProbe: nil))
                }
            }
            if capacity.processSaturated, let verification, verification <= retry.probeDeadline {
                return (verification, .verify(cancelingProbe: nil))
            }
            return (retry.probeDeadline, .probe)
        case let .probing(id):
            return verification.map { deadline in
                let stallDeadline = reservedAt?.advanced(by: Self.nestedProbeInterval) ?? deadline
                return (capacity.processSaturated ? deadline : max(deadline, stallDeadline), .verify(cancelingProbe: id))
            }
        case .ready, .reconciling:
            return nil
        }
    }
}
