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
    let conflicting: Set<DiscoveryFailureEvidence>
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
