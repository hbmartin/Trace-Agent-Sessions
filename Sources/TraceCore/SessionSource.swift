import Darwin
import Foundation

public protocol SessionSource: Sendable {
    var agent: AgentKind { get }
    var roots: [SourceRoot] { get }
    /// Opt in only when scoped discovery accepts individual file paths, including
    /// missing files, and reports authoritative empty results or failures for them.
    /// Legacy adapters receive containing-directory requests instead.
    var supportsFileScopedDiscovery: Bool { get }

    func discover() throws -> [DiscoveredSourceFile]
    /// Discovers files only below the supplied paths. Implementations may fall back to a
    /// full discovery, but built-in sources keep recovery scans constrained to the affected
    /// subtree or root.
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile]
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error>
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error>
    /// Reads from a committed boundary using its durable identity and timestamp context.
    /// The compatibility bridge supplies identity only. Adapters and forwarding
    /// wrappers must implement this overload to preserve durable timestamp context.
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error>
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage
}

protocol NestedRootTrackingSource: SessionSource {
    func discoverResult(scopedTo paths: Set<String>?, tracking: NestedRootTracking?) throws -> DiscoveryResult
}

struct NestedRootTracking: Sendable {
    let scannerID: String
    let directories: [String: SourceRootScope]
}

enum NestedDirectoryStatus: Equatable, Sendable {
    case directory(device: dev_t, inode: ino_t)
    case missing, ancestorNotDirectory, notDirectory, unreadable, descriptorLimit

    var isDirectory: Bool {
        if case .directory = self { return true }
        return false
    }

    var isAbsent: Bool { self == .missing || self == .ancestorNotDirectory }

    private static func lookupFailure(_ code: Int32, directoryWasObserved: Bool = false) -> Self {
        switch code {
        case ENOENT: .missing
        case ENOTDIR where !directoryWasObserved: .ancestorNotDirectory
        case EMFILE, ENFILE: .descriptorLimit
        default: .unreadable
        }
    }

    static func observe(_ path: String) -> Self {
        var info = stat()
        guard lstat(path, &info) == 0 else { return lookupFailure(errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .notDirectory }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return lookupFailure(errno, directoryWasObserved: true) }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            return .unreadable
        }
        return .directory(device: opened.st_dev, inode: opened.st_ino)
    }
}

func underlyingPOSIXCode(_ error: Error) -> Int? {
    var current = error as NSError
    for _ in 0..<4 {
        if current.domain == NSPOSIXErrorDomain { return current.code }
        guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
        current = underlying
    }
    return nil
}

func hitDescriptorLimit(_ error: Error) -> Bool {
    let code = underlyingPOSIXCode(error)
    return code == Int(EMFILE) || code == Int(ENFILE)
}

enum NestedRootVisit: Sendable {
    case observed(NestedRootObservation)
    case excluded, unvisited
}

struct NestedRootObservation: Sendable {
    private(set) var status: NestedDirectoryStatus?
    private(set) var descriptorExhausted = false
    private(set) var directoryWasObserved = false

    mutating func record(_ observation: NestedDirectoryStatus) {
        if observation.isDirectory { directoryWasObserved = true }
        if observation == .descriptorLimit {
            descriptorExhausted = true
        } else if let status, status != observation {
            self.status = .unreadable
        } else {
            status = observation
        }
    }
}

enum FileLinkTargetState: Hashable, Sendable { case missing, nonRegular, unavailable }
// Reference-backed only on failed admissions; healthy discovery retains no
// additional per-file target storage. Equality describes evidence, not allocation.
final class ChangedLinkEvidence: Hashable, Sendable {
    let capturedTarget: TraceFileIO.CanonicalPath
    let currentTarget: TraceFileIO.CanonicalPath?
    let currentState: FileLinkTargetState
    init(capturedTarget: TraceFileIO.CanonicalPath, currentTarget: TraceFileIO.CanonicalPath?, currentState: FileLinkTargetState) {
        self.capturedTarget = capturedTarget
        self.currentTarget = currentTarget
        self.currentState = currentState
    }
    static func == (lhs: ChangedLinkEvidence, rhs: ChangedLinkEvidence) -> Bool {
        lhs.capturedTarget == rhs.capturedTarget && lhs.currentTarget == rhs.currentTarget && lhs.currentState == rhs.currentState
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(capturedTarget); hasher.combine(currentTarget); hasher.combine(currentState)
    }
}

enum DiscoveryFailureEvidence: Hashable, Sendable {
    case unknown
    case fileLink(target: TraceFileIO.CanonicalPath?, state: FileLinkTargetState)
    case changedLink(ChangedLinkEvidence)

    var isLink: Bool {
        switch self { case .fileLink, .changedLink: true; case .unknown: false }
    }

    var observedTargets: [String] {
        switch self {
        case .unknown: []
        case let .fileLink(target, _): target.map { [$0.path] } ?? []
        case let .changedLink(evidence): [evidence.capturedTarget.path] + (evidence.currentTarget.map { [$0.path] } ?? [])
        }
    }
}

private func observeFileLinkFailure(
    at path: String
) -> (evidence: DiscoveryFailureEvidence, retryAbsenceTarget: TraceFileIO.CanonicalPath?) {
    guard let observation = SourceRoot.observeDiscoveryLinkTarget(URL(fileURLWithPath: path, isDirectory: false)) else {
        return (.fileLink(target: nil, state: .unavailable), nil)
    }
    let target = observation.path
    if observation.hasNonDirectoryAncestor {
        // A blocked ancestor can explain retry timing while membership stays uncertain.
        return (.fileLink(target: nil, state: .unavailable), target)
    }
    do {
        let type = try FileManager.default.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType
        return (.fileLink(target: target, state: type == .typeRegular ? .unavailable : .nonRegular), nil)
    } catch {
        let code = underlyingPOSIXCode(error)
        let error = error as NSError
        let missing = (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileReadNoSuchFile.rawValue)
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
        let retryAbsence = code == Int(ENOENT) || (code == nil && missing)
        return (.fileLink(target: target, state: missing ? .missing : .unavailable), retryAbsence ? target : nil)
    }
}

// Only failed admission asks for ancestry proof. ENOENT below a dangling
// higher alias is unavailable ancestry, not proof of a deleted source. The walk
// never climbs past the source root: a missing root, such as an unmounted
// volume, is unavailable ancestry rather than proof that the file was deleted.
func confirmedMissingAncestry(
    at scope: SourceRootScope, identity: TraceFileIO.CanonicalPath,
    attributes: (String) throws -> [FileAttributeKey: Any] = { try FileManager.default.attributesOfItem(atPath: $0) }
) -> Bool {
    let path = scope.scanPath.path
    var depth = scope.relativeScope.components.count
    var ancestor = (path as NSString).deletingLastPathComponent
    while depth > 0, !ancestor.isEmpty {
        depth -= 1
        switch discoveryAdmissionStatus(at: ancestor, attributes: attributes) {
        case .missing:
            guard depth > 0 else { return false }
            let parent = (ancestor as NSString).deletingLastPathComponent
            guard parent != ancestor, !parent.isEmpty else { return false }
            ancestor = parent
        case .present(.typeDirectory):
            return TraceFileIO.canonicalPath(path) == identity
                && discoveryAdmissionStatus(at: path, attributes: attributes) == .missing
        case .present(.typeSymbolicLink):
            guard let target = SourceRoot.discoveryLinkTarget(URL(fileURLWithPath: ancestor, isDirectory: false)),
                  discoveryAdmissionStatus(at: target.path, attributes: attributes).type == .typeDirectory else { return false }
            return TraceFileIO.canonicalPath(path) == identity
                && discoveryAdmissionStatus(at: path, attributes: attributes) == .missing
        default:
            return false
        }
    }
    return false
}

private func changedLinkEvidence(
    capturedTarget: TraceFileIO.CanonicalPath, at scope: SourceRootScope?,
    currentIdentity: TraceFileIO.CanonicalPath? = nil
) -> DiscoveryFailureEvidence {
    func unavailable() -> DiscoveryFailureEvidence {
        .changedLink(.init(capturedTarget: capturedTarget, currentTarget: nil, currentState: .unavailable))
    }
    guard let scope else { return unavailable() }
    let path = scope.scanPath.path
    guard case let .fileLink(target, state) = observeFileLinkFailure(at: path).evidence else { preconditionFailure() }
    if let target {
        if let currentIdentity, TraceFileIO.canonicalPath(path) != currentIdentity { return unavailable() }
        return .changedLink(.init(capturedTarget: capturedTarget, currentTarget: target, currentState: state))
    }
    // A regular leaf may be reached through a changed ancestor rather than a
    // leaf link. Keep its qualified current identity without admitting the file.
    let status = discoveryAdmissionStatus(at: path)
    switch status {
    case .unavailable, .present(.typeSymbolicLink):
        return unavailable()
    default:
        // The earlier identity is an admission hint, not fresh absence proof.
        // A second parent retarget must not qualify the earlier target as missing.
        let current = TraceFileIO.canonicalPath(path)
        if let currentIdentity, currentIdentity != current {
            return unavailable()
        }
        let parent = (current.path as NSString).deletingLastPathComponent
        let parentStatus = discoveryAdmissionStatus(at: parent)
        guard parentStatus.type == .typeDirectory else {
            let confirmedMissing = status == .missing
                && confirmedMissingAncestry(at: scope, identity: current)
            return .changedLink(.init(capturedTarget: capturedTarget, currentTarget: nil,
                currentState: confirmedMissing ? .missing : .unavailable))
        }
        let currentState: FileLinkTargetState = status == .missing ? .missing
            : status.type == .typeRegular ? .unavailable : .nonRegular
        return .changedLink(.init(capturedTarget: capturedTarget, currentTarget: current, currentState: currentState))
    }
}

private func revalidatedLinkFailure(_ failure: DiscoveryFailure, at scope: SourceRootScope?) -> DiscoveryFailure {
    var result = failure
    switch failure.evidence {
    case .unknown: break
    case .fileLink:
        let current = scope.map { observeFileLinkFailure(at: $0.scanPath.path) }
        if current?.evidence != failure.evidence {
            result.evidence = .unknown
            result.retryAbsenceTarget = nil
        } else if let target = failure.retryAbsenceTarget?.path,
                  current?.retryAbsenceTarget?.path.utf8.elementsEqual(target.utf8) != true {
            result.retryAbsenceTarget = nil
        }
    case let .changedLink(evidence):
        // A second retarget must not erase the captured identity.
        result.evidence = changedLinkEvidence(capturedTarget: evidence.capturedTarget, at: scope)
    }
    return result
}

// Provenance survives evidence revalidation; an ordinary-file failure does not
// imply an unknown external alias merely because no link history exists.
enum DiscoveryFailureOrigin: Hashable, Sendable { case unresolvedScope, ordinaryFile, link }
enum DiscoveryPathIssue: Hashable, Sendable { case rejectedStart, ancestorNotDirectory, descriptorLimit }

public struct DiscoveryFailure: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case missingRoot
        case unreadable
    }

    public let agent: AgentKind
    public let root: URL
    public let path: String
    public let message: String
    public let kind: Kind
    public let requestedScopePath: String?
    let requestedScope: SourceRootScope?
    var origin: DiscoveryFailureOrigin = .unresolvedScope
    var pathIssue: DiscoveryPathIssue?
    var evidence: DiscoveryFailureEvidence = .unknown {
        didSet { if evidence.isLink { origin = .link } }
    }
    var retryAbsenceTarget: TraceFileIO.CanonicalPath?
    var reportsRootAbsence: Bool { kind == .missingRoot || pathIssue == .ancestorNotDirectory }

    public init(
        agent: AgentKind, root: URL, path: String, message: String,
        kind: Kind = .unreadable, requestedScopePath: String? = nil
    ) {
        self.agent = agent
        self.root = root.standardized
        self.path = path
        self.message = message
        self.kind = kind
        self.requestedScopePath = requestedScopePath
        requestedScope = nil
    }

    init(
        agent: AgentKind, root: URL, path: String, message: String,
        kind: Kind = .unreadable, requestedScope: SourceRootScope
    ) {
        self.agent = agent
        self.root = root.standardized
        self.path = path
        self.message = message
        self.kind = kind
        self.requestedScopePath = requestedScope.scanPath.path
        self.requestedScope = requestedScope
    }
}

struct NormalizedDiscoveryFailure: Hashable, Sendable {
    let failure: DiscoveryFailure
    let scanPath: TraceFileIO.CanonicalPath
    let relativeScope: RootRelativeScope
    let linkLocation: SourceRootScope?

    init(failure: DiscoveryFailure, scope: SourceRootScope, linkLocation: SourceRootScope? = nil) {
        self.failure = failure
        scanPath = scope.scanPath
        relativeScope = scope.relativeScope
        self.linkLocation = linkLocation
    }
}

struct VerifiedDiscoveryResult: Sendable {
    let files: [DiscoveredSourceFile]
    let observations: [NormalizedDiscoveryFailure]

    var failures: [NormalizedDiscoveryFailure] { deduplicatedNormalizedDiscoveryFailures(observations) }
}

// Immutable scope lookup: one normalization per file and policy, then ancestor
// membership checks independent of the number of requested scopes.
struct DiscoveryScopeMatcher {
    private let sensitive: Set<String>, insensitive: Set<String>
    init(_ scopes: [SourceRootScope]) { self.init(scopes.map(\.scanPath)) }
    init(_ paths: [TraceFileIO.CanonicalPath]) {
        sensitive = Set(paths.filter(\.isCaseSensitive).map { $0.path.precomposedStringWithCanonicalMapping })
        insensitive = Set(paths.filter { !$0.isCaseSensitive }.map { $0.comparisonKey.precomposedStringWithCanonicalMapping })
    }
    private func contains(_ path: String, keys: Set<String>) -> Bool {
        var key = path
        while true {
            if keys.contains(key) { return true }
            guard let parent = TraceFileIO.parentPath(of: key) else { return false }
            key = parent
        }
    }
    func contains(_ path: TraceFileIO.CanonicalPath) -> Bool {
        if !sensitive.isEmpty, contains(path.path.precomposedStringWithCanonicalMapping, keys: sensitive) { return true }
        return !insensitive.isEmpty && contains(TraceFileIO.comparisonKey(path.path, caseSensitive: false).precomposedStringWithCanonicalMapping, keys: insensitive)
    }
}

// Admission keeps unreadable ancestry distinct from a confirmed absent leaf.
// The injected reader is internal and allows the same error policy in Release tests.
enum DiscoveryAdmissionStatus: Equatable {
    case present(FileAttributeType)
    case missing
    case unavailable

    var type: FileAttributeType? {
        if case let .present(type) = self { return type }
        return nil
    }
}

func discoveryAdmissionStatus(
    at path: String,
    attributes: (String) throws -> [FileAttributeKey: Any] = { try FileManager.default.attributesOfItem(atPath: $0) }
) -> DiscoveryAdmissionStatus {
    do {
        guard let type = try attributes(path)[.type] as? FileAttributeType else { return .unavailable }
        return .present(type)
    } catch {
        var current = error as NSError
        for _ in 0..<4 {
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                current = underlying
                continue
            }
            let missing = (current.domain == NSPOSIXErrorDomain && current.code == Int(ENOENT))
                || (current.domain == NSCocoaErrorDomain && current.code == CocoaError.Code.fileReadNoSuchFile.rawValue)
            return missing ? .missing : .unavailable
        }
        return .unavailable
    }
}

typealias FailedDiscoveryAdmissionProbe = @Sendable (String, TraceFileIO.CanonicalPath) -> Void

func verifiedDiscoveryResult(
    _ result: DiscoveryResult, agent: AgentKind, root: SourceRoot,
    capturedContext: SourceRootPathContext, currentContext: SourceRootPathContext,
    configuredRoots: [SourceRoot] = [], configuredContexts: [String: SourceRootPathContext]? = nil,
    scopes: [SourceRootScope],
    failedAdmissionProbe: FailedDiscoveryAdmissionProbe? = nil,
    frozenIdentityProbe: FailedDiscoveryAdmissionProbe? = nil
) -> VerifiedDiscoveryResult {
    let scannedScopes = Set(scopes.map(\.relativeScope))
    guard capturedContext == currentContext else {
        return .init(files: [], observations: scopes.map { scope in
            .init(failure: .init(agent: agent, root: root.url, path: scope.scanPath.path,
                message: "The configured source path changed while Trace was running"), scope: scope)
        })
    }
    let matcher = DiscoveryScopeMatcher(scopes)
    let contexts = configuredContexts ?? Dictionary(
        configuredRoots.filter { $0.id != root.id }.map { ($0.id, $0.mappingContext) },
        uniquingKeysWith: { first, _ in first })
    var aliases: [String: TraceFileIO.CanonicalPath] = [:]
    func canonicalRoot(_ candidate: URL) -> TraceFileIO.CanonicalPath {
        if let cached = aliases[candidate.path] { return cached }
        let value = TraceFileIO.canonicalPath(candidate.path); aliases[candidate.path] = value; return value
    }
    func sameRoot(_ candidate: URL) -> Bool {
        if candidate.path == root.url.path { return true }
        if configuredRoots.contains(where: { $0.url.path == candidate.path }) { return false }
        return canonicalRoot(candidate) == capturedContext.scanPath
    }
    func originatingScope(rootURL: URL, path: String) -> SourceRootScope? {
        guard path.hasPrefix("/") else { return nil }
        if rootURL.path == root.url.path { return root.lexicalDiscoveryScope(path, in: capturedContext) }
        if let owner = configuredRoots.first(where: { $0.url.path == rootURL.path }) {
            return contexts[owner.id].flatMap { owner.lexicalDiscoveryScope(path, in: $0) }
        }
        if root.lexicalDiscoveryScope(rootURL.path, in: capturedContext)?.relativeScope.isRoot == true {
            return root.lexicalDiscoveryScope(path, in: capturedContext)
        }
        return nil
    }
    func acceptsRoot(_ candidate: URL, path: String) -> Bool {
        if sameRoot(candidate) { return true }
        return originatingScope(rootURL: candidate, path: path) != nil
    }
    func receivingLinkScope(_ origin: SourceRootScope?, path: String) -> SourceRootScope? {
        if let origin { return root.scope(forScanPath: origin.scanPath, in: capturedContext) }
        return root.lexicalDiscoveryScope(path, in: capturedContext)
    }
    func verifiedLinkLocation(_ origin: SourceRootScope?) -> SourceRootScope? {
        origin.flatMap { root.scope(forScanPath: $0.scanPath, in: capturedContext) }
    }
    var qualifiedFailures = result.failures.compactMap { failure -> NormalizedDiscoveryFailure? in
        guard failure.agent == agent else { return nil }
        let origin = originatingScope(rootURL: failure.root, path: failure.path)
        if !sameRoot(failure.root) {
            // Sharing file failures must not manufacture an outer-root availability error.
            guard failure.kind != .missingRoot, let origin, !origin.relativeScope.isRoot else { return nil }
        }
        let checked = revalidatedLinkFailure(failure, at: origin)
        var rebased: DiscoveryFailure
        if failure.evidence.isLink,
           let lexical = receivingLinkScope(origin, path: failure.path) {
            rebased = DiscoveryFailure(agent: agent, root: failure.root, path: failure.path, message: failure.message,
                kind: failure.kind, requestedScope: lexical)
        } else if root.scope(forRawPath: failure.path, in: capturedContext) == nil,
           let lexical = root.lexicalDiscoveryScope(failure.path, in: capturedContext) {
            rebased = DiscoveryFailure(agent: agent, root: failure.root, path: failure.path, message: failure.message,
                kind: failure.kind, requestedScope: lexical)
        } else {
            rebased = DiscoveryFailure(agent: agent, root: failure.root, path: failure.path, message: failure.message,
                kind: failure.kind, requestedScopePath: failure.requestedScopePath)
        }
        rebased.evidence = checked.evidence
        rebased.retryAbsenceTarget = checked.retryAbsenceTarget
        rebased.origin = checked.origin
        rebased.pathIssue = checked.pathIssue
        let location = failure.origin == .link ? verifiedLinkLocation(origin) : nil
        guard let normalized = normalizedDiscoveryFailure(rebased, for: root, in: capturedContext, linkLocation: location),
              scannedScopes.contains(where: { $0.intersects(normalized.relativeScope) }) else { return nil }
        return normalized
    }
    var files: [DiscoveredSourceFile] = []
    for file in result.files {
        // Failure presence always excludes the candidate, even when its error
        // belongs to another configured root. Public wrappers may reconstruct
        // values, so private evidence is an optimization, never admission proof.
        if let failure = file.discoveryFailure {
            let origin = originatingScope(rootURL: failure.root, path: failure.path)
            if file.agent == agent, acceptsRoot(file.root, path: file.discoveryPath),
               let lexical = receivingLinkScope(origin, path: file.discoveryPath),
               scannedScopes.contains(where: { $0.intersects(lexical.relativeScope) }) {
                let revalidated = revalidatedLinkFailure(failure, at: origin)
                qualifiedFailures.append(.init(failure: revalidated, scope: lexical,
                    linkLocation: revalidated.origin == .link ? verifiedLinkLocation(origin) : nil))
            } else if file.agent == agent, sameRoot(file.root),
                      scopes.contains(where: { $0.relativeScope.isRoot }) {
                // A wrapper can lose lexical origin as well as failure metadata.
                // An unverifiable failed value cannot authorize empty discovery.
                qualifiedFailures += scopes.filter { $0.relativeScope.isRoot }.map {
                    .init(failure: .init(agent: agent, root: root.url, path: file.discoveryPath,
                        message: "Could not verify the unavailable source membership"), scope: $0)
                }
            }
            continue
        }
        let canonicalMember = matcher.contains(file.canonicalPath)
        let lexical = canonicalMember ? nil : root.lexicalDiscoveryScope(file.discoveryPath, in: capturedContext)
        let lexicalMember = lexical.map { matcher.contains($0.scanPath) } ?? false
        guard canonicalMember || lexicalMember else {
            // A whole-root adapter claiming an external target without lexical
            // membership has not proved an authoritative empty result. Larger
            // legacy discoveries remain harmlessly filtered for narrow requests.
            if sameRoot(file.root), scopes.contains(where: { $0.relativeScope.isRoot }) {
                qualifiedFailures += scopes.filter { $0.relativeScope.isRoot }.map {
                    .init(failure: .init(agent: agent, root: root.url, path: file.discoveryPath,
                        message: "Could not verify the discovered source membership"), scope: $0)
                }
            }
            continue
        }
        let identityAccepted = file.agent == agent && acceptsRoot(file.root, path: file.discoveryPath)
        let targetStatus = canonicalMember ? nil : discoveryAdmissionStatus(at: file.url.path)
        let currentIdentity = TraceFileIO.canonicalPath(file.discoveryPath)
        // Physical discovery already observed the right spelling. Resolve an
        // alias-spelled candidate now, before the later failure qualification.
        let needsOriginMapping = file.root.path != root.url.path || root.url.path != capturedContext.scanPath.path
        let capturedOrigin = needsOriginMapping ? originatingScope(rootURL: file.root, path: file.discoveryPath) : lexical
        let frozenIdentity: TraceFileIO.CanonicalPath
        if let capturedOrigin, capturedOrigin.scanPath.path != file.discoveryPath {
            frozenIdentity = TraceFileIO.canonicalPath(capturedOrigin.scanPath.path)
            frozenIdentityProbe?(file.discoveryPath, frozenIdentity)
        } else {
            frozenIdentity = currentIdentity
        }
        let identityMatches = TraceFileIO.comparisonKey(currentIdentity.path,
            caseSensitive: file.canonicalPath.isCaseSensitive) == file.canonicalPath.comparisonKey
        guard identityAccepted else {
            if let fileScope = lexical ?? root.scope(forScanPath: file.canonicalPath, in: capturedContext) {
                qualifiedFailures.append(.init(failure: .init(agent: agent, root: root.url, path: file.discoveryPath,
                    message: "The adapter returned an incompatible source identity"), scope: fileScope))
            } else {
                qualifiedFailures += scopes.map { .init(failure: .init(agent: agent, root: root.url, path: file.discoveryPath,
                    message: "The adapter returned an incompatible source identity"), scope: $0) }
            }
            continue
        }
        // Captured enumeration metadata may outlive the discovery invocation.
        // It localizes a missing-file failure, but never admits a replacement link.
        let currentStatus = canonicalMember ? discoveryAdmissionStatus(at: file.url.path) : (targetStatus ?? .unavailable)
        let currentType = currentStatus.type
        let regular = currentType == .typeRegular
        guard regular && identityMatches else {
            let origin = capturedOrigin ?? originatingScope(rootURL: file.root, path: file.discoveryPath)
            let mappedDiscovery = receivingLinkScope(origin, path: file.discoveryPath)
            let capturedLinkIdentity = mappedDiscovery.map {
                TraceFileIO.comparisonKey($0.scanPath.path, caseSensitive: file.canonicalPath.isCaseSensitive)
                    != file.canonicalPath.comparisonKey
            } ?? false
            var stableOrdinaryMembership = false
            if !capturedLinkIdentity, identityMatches, currentStatus != .unavailable, currentType != .typeSymbolicLink {
                let parentPath = (file.discoveryPath as NSString).deletingLastPathComponent
                let parent = TraceFileIO.canonicalPath(parentPath)
                let capturedParent = (file.canonicalPath.path as NSString).deletingLastPathComponent
                stableOrdinaryMembership = TraceFileIO.comparisonKey(parent.path,
                    caseSensitive: file.canonicalPath.isCaseSensitive) == TraceFileIO.comparisonKey(capturedParent,
                    caseSensitive: file.canonicalPath.isCaseSensitive)
                    && discoveryAdmissionStatus(at: parent.path).type == .typeDirectory
            }
            let failureScope: SourceRootScope?
            if file.capturedRegularNonLink {
                failureScope = root.scope(forScanPath: file.canonicalPath, in: capturedContext)
            } else if capturedLinkIdentity || stableOrdinaryMembership {
                failureScope = mappedDiscovery
            } else {
                failureScope = nil
            }
            if let fileScope = failureScope, matcher.contains(fileScope.scanPath) {
                var failure = DiscoveryFailure(agent: agent, root: file.root, path: file.discoveryPath,
                    message: "The source file changed during discovery", requestedScope: fileScope)
                // Ordinary provenance describes proven membership, including a
                // non-session replacement at the same stable, non-link location.
                if stableOrdinaryMembership { failure.origin = .ordinaryFile }
                if capturedLinkIdentity || !identityMatches || currentType == .typeSymbolicLink {
                    // A regular leaf can still be reached through a retargeted
                    // ancestor. Keep both captured and current target identities.
                    if origin != nil { failedAdmissionProbe?(file.discoveryPath, frozenIdentity) }
                    failure.evidence = changedLinkEvidence(capturedTarget: file.canonicalPath, at: origin,
                        currentIdentity: frozenIdentity)
                }
                qualifiedFailures.append(.init(failure: failure, scope: fileScope,
                    linkLocation: failure.origin == .link ? verifiedLinkLocation(origin) : nil))
                continue
            }
            // Public reconstruction can erase lexical origin. Validate identity
            // first, then withhold unprovable membership rather than treating an
            // unavailable canonical spelling as authoritative empty discovery.
            qualifiedFailures.append(.init(failure: .init(agent: agent, root: root.url, path: file.discoveryPath,
                message: "Could not verify the unavailable source membership"), scope: root.rootScope(in: capturedContext)))
            continue
        }
        files.append(.init(agent: agent, root: root.url, canonicalPath: file.canonicalPath,
            format: file.format, discoveryPath: file.discoveryPath))
    }
    var seen: Set<NormalizedDiscoveryFailure> = []
    return .init(files: files, observations: qualifiedFailures.filter { seen.insert($0).inserted })
}

func sourceFormat(for url: URL, agent: AgentKind) -> SourceFormat? {
    let pathExtension = url.pathExtension.lowercased()
    switch agent {
    case .claudeCode:
        return pathExtension == "jsonl" ? .claudeJSONL : nil
    case .codex:
        return pathExtension == "jsonl" && url.lastPathComponent.hasPrefix("rollout-")
            ? .codexJSONL : nil
    case .gemini:
        guard url.deletingLastPathComponent().lastPathComponent == "chats",
              url.lastPathComponent.hasPrefix("session-") else { return nil }
        if pathExtension == "jsonl" { return .geminiJSONL }
        return pathExtension == "json" ? .geminiJSON : nil
    }
}

func normalizedDiscoveryFailures(
    _ failures: [DiscoveryFailure], for root: SourceRoot,
    in capturedContext: SourceRootPathContext? = nil
) -> [NormalizedDiscoveryFailure] {
    let context = capturedContext ?? root.mappingContext
    return deduplicatedNormalizedDiscoveryFailures(failures.compactMap {
        normalizedDiscoveryFailure($0, for: root, in: context)
    })
}

private func normalizedDiscoveryFailure(
    _ failure: DiscoveryFailure, for root: SourceRoot, in context: SourceRootPathContext,
    linkLocation: SourceRootScope? = nil
) -> NormalizedDiscoveryFailure? {
    let mapped = root.scope(forRawPath: failure.path, in: context)
    let requested = failure.requestedScope
        ?? failure.requestedScopePath.flatMap { root.scope(forRawPath: $0, in: context) }
    let scope: SourceRootScope?
    if failure.evidence.isLink, let requested {
        scope = requested
    } else if let requested, let mapped, !requested.relativeScope.intersects(mapped.relativeScope) {
        scope = requested
    } else {
        scope = mapped ?? requested
    }
    return scope.map { .init(failure: failure, scope: $0, linkLocation: linkLocation) }
}

func deduplicatedNormalizedDiscoveryFailures(
    _ failures: [NormalizedDiscoveryFailure]
) -> [NormalizedDiscoveryFailure] {
    func provenancePriority(_ failure: DiscoveryFailure) -> Int {
        switch failure.evidence {
        case .changedLink: return 0
        case .fileLink: return 1
        case .unknown:
            switch failure.origin {
            case .link: return 2
            case .unresolvedScope: return 3
            case .ordinaryFile: return 4
            }
        }
    }
    let ordered = failures.sorted { lhs, rhs in
        let left = (
            lhs.relativeScope.comparisonKey,
            (lhs.failure.pathIssue == .descriptorLimit ? 16 : 0)
                + provenancePriority(lhs.failure) * 2 + (lhs.failure.kind == .unreadable ? 0 : 1),
            lhs.failure.message,
            lhs.failure.path,
            lhs.failure.agent.rawValue,
            lhs.failure.root.path
        )
        let right = (
            rhs.relativeScope.comparisonKey,
            (rhs.failure.pathIssue == .descriptorLimit ? 16 : 0)
                + provenancePriority(rhs.failure) * 2 + (rhs.failure.kind == .unreadable ? 0 : 1),
            rhs.failure.message,
            rhs.failure.path,
            rhs.failure.agent.rawValue,
            rhs.failure.root.path
        )
        return left < right
    }
    var seen: Set<RootRelativeScope> = []
    return ordered.filter { seen.insert($0.relativeScope).inserted }
}

public struct DiscoveryResult: Sendable {
    public var files: [DiscoveredSourceFile]
    public var failures: [DiscoveryFailure]
    var nestedRootVisits: [String: NestedRootVisit] = [:]
    var preflightDirectoryPaths: [String: String] = [:]

    // Legacy array discovery defers these candidates to individual reads.
    struct RejectedFileLink: Sendable {
        let agent: AgentKind, root: URL, url: URL, format: SourceFormat, failure: DiscoveryFailure
        let listedParentPath: String?

        func materialize() -> DiscoveredSourceFile {
            .init(agent: agent, root: root, canonicalPath: TraceFileIO.canonicalPath(url.path), format: format,
                discoveryPath: url.standardizedFileURL.path, listedParentPath: listedParentPath, discoveryFailure: failure)
        }
    }
    var rejectedFileLinks: [RejectedFileLink] = []
    public init(files: [DiscoveredSourceFile] = [], failures: [DiscoveryFailure] = []) {
        self.files = files
        self.failures = failures
    }
}

public enum SessionSourceError: LocalizedError, Sendable {
    case unreadableFile(String)
    case unreadableDirectory(String, String)
    case malformedRecord(String)
    case unsupportedLocator
    case missingRecord(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let path): "Unable to read \(path)"
        case .unreadableDirectory(let path, let reason):
            "Unable to enumerate \(path): \(reason)"
        case .malformedRecord(let reason): "Malformed session record: \(reason)"
        case .unsupportedLocator: "The source adapter does not support this message locator"
        case .missingRecord(let key): "The source record \(key) no longer exists"
        }
    }
}

public extension SessionSource {
    var supportsFileScopedDiscovery: Bool { false }

    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
                 initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialSessionID: initialContext.sessionID)
    }

    func discoverResult(scopedTo paths: Set<String>? = nil) throws -> DiscoveryResult {
        .init(files: try paths.map(discover(scopedTo:)) ?? discover())
    }

    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] {
        guard !paths.isEmpty else { return [] }
        let matcher = DiscoveryScopeMatcher(paths.map(TraceFileIO.canonicalPath))
        let contexts = roots.map { root in
            let context = root.mappingContext
            return (root, context, matcher.contains(context.scanPath))
        }
        var rootIdentities: [String: TraceFileIO.CanonicalPath] = [:]
        return try discover().filter { file in
            if matcher.contains(file.canonicalPath) { return true }
            // Preserve lexical membership until verification proves identity and
            // target type. Resolving the leaf here would discard external links.
            return contexts.contains { root, context, includesRoot in
                if root.lexicalDiscoveryScope(file.discoveryPath, in: context)
                    .map({ matcher.contains($0.scanPath) }) == true { return true }
                // A whole-root result claiming this root must reach verification
                // even when its membership is unproven. Silently dropping it
                // would turn identity failure into authoritative empty discovery.
                guard includesRoot else { return false }
                if file.root.path == root.url.path { return true }
                let identity = rootIdentities[file.root.path] ?? TraceFileIO.canonicalPath(file.root.path)
                rootIdentities[file.root.path] = identity
                return identity == context.scanPath
            }
        }
    }

    func records(in file: DiscoveredSourceFile, from offset: Int64) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: nil)
    }

    func discoverFiles(
        extensions allowedExtensions: Set<String>,
        scopedTo paths: Set<String>? = nil,
        classify: (URL) -> SourceFormat?
    ) throws -> [DiscoveredSourceFile] {
        let result = try discoverFilesResult(
            extensions: allowedExtensions, scopedTo: paths, classify: classify
        )
        if let failure = result.failures.first(where: { failure in
            if failure.evidence.isLink { return false }
            if failure.kind != .missingRoot { return true }
            return !roots.contains { $0.url.path == failure.root.path && $0.isDefault }
        }) {
            throw SessionSourceError.unreadableDirectory(failure.path, failure.message)
        }
        return result.files + result.rejectedFileLinks.map { $0.materialize() }
    }

    func discoverFilesResult(
        extensions allowedExtensions: Set<String>,
        scopedTo paths: Set<String>? = nil,
        classify: (URL) -> SourceFormat?
    ) throws -> DiscoveryResult {
        try discoverFilesResult(extensions: allowedExtensions, scopedTo: paths, tracking: nil, classify: classify)
    }

    internal func discoverFilesResult(
        extensions allowedExtensions: Set<String>,
        scopedTo paths: Set<String>?,
        tracking: NestedRootTracking?,
        observeNestedDirectory: (String) -> NestedDirectoryStatus = NestedDirectoryStatus.observe,
        classify: (URL) -> SourceFormat?
    ) throws -> DiscoveryResult {
        let manager = FileManager.default
        var files: [DiscoveredSourceFile] = []
        var rejectedFileLinks: [DiscoveryResult.RejectedFileLink] = []
        var failures: [DiscoveryFailure] = []
        var nestedRootVisits: [String: NestedRootVisit] = [:]
        var preflightDirectoryPaths: [String: String] = [:]

        func excludedByAncestor(_ url: URL, depth: Int) -> Bool {
            var ancestor = url.standardizedFileURL
            for _ in 0..<depth {
                let properties = try? ancestor.resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
                if ancestor.lastPathComponent.hasPrefix(".") || properties?.isHidden == true || properties?.isPackage == true {
                    return true
                }
                ancestor = ancestor.deletingLastPathComponent()
            }
            return false
        }

        func hasNonDirectoryAncestor(_ path: String, code: Int?) -> Bool {
            if let code { return code == Int(ENOTDIR) }
            // Foundation can wrap the lookup failure in an opaque Cocoa error.
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOTDIR
        }

        func itemTypeIfPresent(for url: URL) throws -> FileAttributeType? {
            do {
                return try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            } catch {
                let fileError = error as NSError
                let code = underlyingPOSIXCode(error)
                let isMissing = code == Int(ENOENT) || (code == nil && fileError.domain == NSCocoaErrorDomain
                    && fileError.code == CocoaError.Code.fileReadNoSuchFile.rawValue)
                if isMissing { return nil }
                throw error
            }
        }

        func pathFailure(_ error: Error, root: SourceRoot, path: String, scope: SourceRootScope,
                         enumerating: Bool = false) -> DiscoveryFailure {
            let code = underlyingPOSIXCode(error)
            let message = enumerating ? error.localizedDescription
                : SessionSourceError.unreadableDirectory(path, error.localizedDescription).localizedDescription
            var failure = DiscoveryFailure(agent: agent, root: root.url, path: path, message: message,
                requestedScope: scope)
            if code == Int(EMFILE) || code == Int(ENFILE) { failure.pathIssue = .descriptorLimit }
            else if !enumerating, hasNonDirectoryAncestor(path, code: code) { failure.pathIssue = .ancestorNotDirectory }
            return failure
        }

        for root in roots {
            let context = root.mappingContext
            let rootScope = root.rootScope(in: context)
            let starts: [(url: URL, scope: SourceRootScope)]
            if let paths {
                let scopes = paths.compactMap {
                    root.reconciliationScope(forRawPath: $0, in: context)
                }
                if scopes.contains(where: { $0.relativeScope.isRoot }) {
                    starts = [(root.scanURL, rootScope)]
                } else {
                    starts = scopes.map {
                        (URL(fileURLWithPath: $0.scanPath.path), $0)
                    }
                }
            } else {
                starts = [(root.scanURL, rootScope)]
            }

            // Do not touch roots that cannot contribute to this scoped request.
            guard !starts.isEmpty else { continue }

            let caseSensitive = context.scanPath.isCaseSensitive
            var trackedPaths: [String: [(id: String, scope: SourceRootScope)]] = [:]
            var expectedDirectories: [(id: String, scope: SourceRootScope)] = []
            var enclosingDirectories: [(id: String, scope: SourceRootScope)] = []
            var relevantDirectories: [String: SourceRootScope] = [:]
            if let tracking, root.id == tracking.scannerID {
                for (id, scope) in tracking.directories {
                    guard starts.contains(where: { $0.scope.relativeScope.intersects(scope.relativeScope) }) else { continue }
                    relevantDirectories[id] = scope
                    if starts.contains(where: { $0.scope.relativeScope.contains(scope.relativeScope) }) {
                        // A root walk uses scanURL, while narrower starts use
                        // scanPath. The two can spell a macOS system alias differently.
                        let walkPath = scope.relativeScope.components.reduce(root.scanURL) {
                            $0.appendingPathComponent($1, isDirectory: true)
                        }.path
                        let keys = Set([scope.scanPath.path, walkPath].map {
                            TraceFileIO.comparisonKey($0, caseSensitive: caseSensitive)
                        })
                        for key in keys { trackedPaths[key, default: []].append((id, scope)) }
                        expectedDirectories.append((id, scope))
                        nestedRootVisits[id] = .unvisited
                    }
                    if starts.contains(where: {
                        scope.relativeScope != $0.scope.relativeScope && scope.relativeScope.contains($0.scope.relativeScope)
                    }) {
                        enclosingDirectories.append((id, scope))
                    }
                }
            }

            func recordVisit(_ id: String, status: NestedDirectoryStatus) {
                var observation = NestedRootObservation()
                if case let .observed(prior) = nestedRootVisits[id] { observation = prior }
                observation.record(status)
                nestedRootVisits[id] = .observed(observation)
            }

            func observeTrackedPath(_ url: URL) {
                let key = TraceFileIO.comparisonKey(url.path, caseSensitive: caseSensitive)
                guard let tracked = trackedPaths[key], let first = tracked.first else { return }
                let status = observeNestedDirectory(first.scope.scanPath.path)
                for entry in tracked {
                    recordVisit(entry.id, status: status)
                }
            }

            let rootItemType: FileAttributeType?
            do { rootItemType = try itemTypeIfPresent(for: root.scanURL) }
            catch is CancellationError { throw CancellationError() }
            catch {
                failures.append(pathFailure(error, root: root, path: root.scanURL.path, scope: rootScope))
                continue
            }
            guard let rootItemType else {
                failures.append(.init(
                    agent: agent, root: root.url, path: root.scanURL.path,
                    message: "The configured source root is not currently available",
                    kind: .missingRoot, requestedScope: rootScope
                ))
                continue
            }
            guard rootItemType == .typeDirectory else {
                failures.append(.init(
                    agent: agent, root: root.url, path: root.scanURL.path,
                    message: "The configured source root is not a directory",
                    requestedScope: rootScope
                ))
                continue
            }
            preflightDirectoryPaths[root.id] = root.scanURL.path

            var parentObservation = TraceFileIO.ListingParentObservation()
            func appendFile(_ url: URL, format: SourceFormat, capturedType: FileAttributeType? = nil) {
                let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if properties?.isSymbolicLink == true {
                    // Healthy links retain the existing Foundation fast path.
                    // Only unavailable leaves need bounded target qualification.
                    let resolved = url.resolvingSymlinksInPath()
                    let type = (try? manager.attributesOfItem(atPath: resolved.path)[.type]) as? FileAttributeType
                    if type != .typeRegular {
                        parentObservation = .init()
                        let listedParentPath = TraceFileIO.observedListingParent(of: url)
                        let scope = root.lexicalDiscoveryScope(url.path, in: context) ?? rootScope
                        var failure = DiscoveryFailure(agent: agent, root: root.url, path: url.path,
                            message: "The source link target is not currently available", requestedScope: scope)
                        let observation = observeFileLinkFailure(at: url.path)
                        failure.evidence = observation.evidence
                        failure.retryAbsenceTarget = observation.retryAbsenceTarget
                        failures.append(failure)
                        rejectedFileLinks.append(.init(agent: agent, root: root.url, url: url, format: format,
                            failure: failure, listedParentPath: listedParentPath))
                        return
                    }
                }
                let capturedRegularNonLink = properties?.isSymbolicLink == false
                    && (properties?.isRegularFile ?? (capturedType == .typeRegular))
                files.append(.init(agent: agent, root: root.url, url: url, format: format,
                    capturedRegularNonLink: capturedRegularNonLink, parentObservation: &parentObservation))
            }
            var seenStarts: Set<String> = []
            for start in starts {
                let startPath = TraceFileIO.canonicalPath(start.url.path)
                guard let mappedScope = root.scope(forScanPath: startPath, in: context),
                      mappedScope.relativeScope == start.scope.relativeScope else {
                    var failure = DiscoveryFailure(
                        agent: agent, root: root.url, path: start.scope.scanPath.path,
                        message: "The configured source path changed while Trace was running",
                        requestedScope: start.scope
                    )
                    failure.pathIssue = .rejectedStart
                    failures.append(failure)
                    continue
                }
                let startScope = start.scope
                guard seenStarts.insert(startScope.relativeScope.comparisonKey).inserted else {
                    continue
                }
                let startsAtRoot = startScope.relativeScope.isRoot
                // Starting below an excluded ancestor must agree with a full
                // enumeration. The explicitly configured root itself is allowed.
                if !startsAtRoot, excludedByAncestor(start.url, depth: startScope.relativeScope.components.count) { continue }
                if !trackedPaths.isEmpty { observeTrackedPath(start.url) }
                // A narrow walk starts inside these directories and never yields
                // their boundary entries through the enumerator.
                for entry in enclosingDirectories where entry.scope.relativeScope.contains(startScope.relativeScope) {
                    recordVisit(entry.id, status: observeNestedDirectory(entry.scope.scanPath.path))
                }
                let itemType: FileAttributeType?
                do {
                    itemType = startsAtRoot
                        ? rootItemType
                        : try itemTypeIfPresent(for: start.url)
                }
                catch is CancellationError { throw CancellationError() }
                catch {
                    failures.append(pathFailure(error, root: root, path: start.url.path, scope: startScope))
                    continue
                }
                guard let itemType else {
                    // The root preflight above proved the root is available, so a
                    // missing descendant is a successful empty subtree scan.
                    continue
                }
                if itemType != .typeDirectory {
                    if allowedExtensions.contains(start.url.pathExtension.lowercased()),
                       let format = classify(start.url) {
                        appendFile(start.url, format: format, capturedType: itemType)
                    }
                    continue
                }
                guard let enumerator = manager.enumerator(
                    at: start.url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { url, error in
                        failures.append(pathFailure(error, root: root, path: url.path, scope: startScope, enumerating: true))
                        return true
                    }
                ) else {
                    failures.append(.init(
                        agent: agent, root: root.url, path: start.url.path,
                        message: "the file-system enumerator could not be created",
                        requestedScope: startScope
                    ))
                    continue
                }

                // Include every entry type at a candidate depth. A tracked
                // directory can have been replaced by a file or symlink.
                var trackedNames: [Int: Set<String>] = [:]
                for entry in expectedDirectories where startScope.relativeScope.contains(entry.scope.relativeScope) {
                    let parts = entry.scope.relativeScope.components
                    let depth = parts.count - startScope.relativeScope.components.count
                    if depth > 0, let name = parts.last {
                        trackedNames[depth, default: []].insert(TraceFileIO.comparisonKey(name, caseSensitive: caseSensitive))
                    }
                }
                for case let url as URL in enumerator {
                    try Task.checkCancellation()
                    if !trackedNames.isEmpty, let names = trackedNames[enumerator.level],
                       names.contains(TraceFileIO.comparisonKey(url.lastPathComponent, caseSensitive: caseSensitive)) {
                        observeTrackedPath(url)
                    }
                    guard allowedExtensions.contains(url.pathExtension.lowercased()),
                          let format = classify(url)
                    else { continue }
                    appendFile(url, format: format)
                }
            }
            for (id, scope) in relevantDirectories {
                if case .observed = nestedRootVisits[id] { continue }
                let intersecting = starts.filter { $0.scope.relativeScope.intersects(scope.relativeScope) }
                if intersecting.allSatisfy({ start in
                    let intersection = scope.relativeScope.contains(start.scope.relativeScope) ? start.scope : scope
                    return excludedByAncestor(URL(fileURLWithPath: intersection.scanPath.path),
                                              depth: intersection.relativeScope.components.count)
                }) {
                    nestedRootVisits[id] = .excluded
                }
            }
        }

        var result = DiscoveryResult(files: files, failures: failures)
        result.rejectedFileLinks = rejectedFileLinks
        result.nestedRootVisits = nestedRootVisits
        result.preflightDirectoryPaths = preflightDirectoryPaths
        return result
    }
}
