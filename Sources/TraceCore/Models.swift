import Foundation
import os

public enum AgentKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case claudeCode = "claude_code"
    case codex
    case gemini

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini"
        }
    }
}

public enum IndexScope: Int, Codable, CaseIterable, Sendable, Identifiable {
    case proseOnly
    case proseAndToolInvocations
    case everything

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .proseOnly: "Prose only"
        case .proseAndToolInvocations: "Prose + tool invocations"
        case .everything: "Everything"
        }
    }
}

public enum SourceFormat: String, Codable, Sendable {
    case claudeJSONL
    case codexJSONL
    case geminiJSON
    case geminiJSONL
}

public enum MessageRole: String, Codable, Sendable {
    case user
    case assistant
    case toolUse = "tool_use"
    case toolResult = "tool_result"
    case system
    case reasoning
}

public struct SourceRoot: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(agent.rawValue):\(url.path)" }
    public let agent: AgentKind
    public let url: URL
    public let isDefault: Bool
    private let cachedScanURL: URL
    private let cachedScanPath: TraceFileIO.CanonicalPath
    private let configuredComponents: [String]
    private let savedScanPath: SavedScanPath?
    private let frozenHops: [FrozenScanHop]
    let hasSymlinkedComponent: Bool

    public init(agent: AgentKind, url: URL, isDefault: Bool = true) {
        // The configured path is the durable identity. Resolving it here made the
        // same symlink alternate identities as its target mounted and unmounted.
        let configuredURL = url.standardized
        let resolved = Self.resolveScanURL(configuredURL, recordSymlinkHops: true)
        let scanPath = TraceFileIO.canonicalPath(resolved.url.path)
        self.init(
            agent: agent, configuredURL: configuredURL, isDefault: isDefault,
            frozenScanURL: resolved.url, frozenScanPath: scanPath,
            hasSymlinkedComponent: resolved.encounteredSymlink,
            captureScanPath: resolved.complete && (resolved.encounteredSymlink || !scanPath.isCaseSensitive)
                ? scanPath.path : nil,
            hops: resolved.encounteredSymlink ? resolved.symlinkHops : []
        )
    }

    init(
        agent: AgentKind, url: URL, isDefault: Bool,
        frozenScanURL: URL, frozenCaseSensitive: Bool,
        hasSymlinkedComponent: Bool = false,
        probeOverrides: ScanPathProbeOverrides = .init()
    ) {
        let configuredURL = url.standardized
        let scanURL = frozenScanURL.standardized
        let resolved = Self.resolveScanURL(configuredURL, recordSymlinkHops: true,
            linkDestination: probeOverrides.linkDestination)
        let observedPath = TraceFileIO.canonicalPath(resolved.url.path).path
        // Canonicalize both sides so a /private or case-variant spelling still records the path.
        let capture = resolved.complete && (resolved.encounteredSymlink || !frozenCaseSensitive)
            && TraceFileIO.comparisonKey(observedPath, caseSensitive: frozenCaseSensitive)
                == TraceFileIO.comparisonKey(TraceFileIO.canonicalPath(scanURL.path).path, caseSensitive: frozenCaseSensitive)
        self.init(
            agent: agent, configuredURL: configuredURL, isDefault: isDefault,
            frozenScanURL: scanURL,
            frozenScanPath: .init(
                path: scanURL.path,
                comparisonKey: TraceFileIO.comparisonKey(
                    scanURL.path, caseSensitive: frozenCaseSensitive
                ),
                isCaseSensitive: frozenCaseSensitive
            ),
            hasSymlinkedComponent: hasSymlinkedComponent,
            captureScanPath: capture ? observedPath : nil,
            hops: resolved.encounteredSymlink ? resolved.symlinkHops : [],
            probeOverrides: probeOverrides
        )
    }

    private init(
        agent: AgentKind, configuredURL: URL, isDefault: Bool,
        frozenScanURL: URL, frozenScanPath: TraceFileIO.CanonicalPath,
        hasSymlinkedComponent: Bool, captureScanPath: String?, hops: [ScanSymlinkHop],
        probeOverrides: ScanPathProbeOverrides = .init()
    ) {
        self.agent = agent
        self.url = configuredURL
        self.isDefault = isDefault
        cachedScanURL = frozenScanURL
        cachedScanPath = frozenScanPath
        configuredComponents = Self.lexicalComponents(self.url.path)
        self.hasSymlinkedComponent = hasSymlinkedComponent
        if let captureScanPath {
            var probe = ScanPathProbe(overrides: probeOverrides)
            savedScanPath = SavedScanPath(captureScanPath, probe: &probe, inheritMissingCaseRule: hops.isEmpty)
            frozenHops = hops.map { FrozenScanHop($0, probe: &probe) }
        } else {
            savedScanPath = nil
            frozenHops = []
        }
    }

    /// The stable path used for I/O during this source configuration. Every
    /// symlinked component is resolved lexically, including dangling targets.
    public var scanURL: URL { cachedScanURL }
    var scanPath: TraceFileIO.CanonicalPath { cachedScanPath }

    var rootScope: SourceRootScope {
        rootScope(in: mappingContext)
    }

    var rootSelectionDepth: Int {
        cachedScanURL.pathComponents.count
    }

    var mappingContext: SourceRootPathContext {
        let scanPath: TraceFileIO.CanonicalPath
        if FileManager.default.fileExists(atPath: url.path) {
            let live = TraceFileIO.canonicalPath(url.path)
            let liveFrozenKey = TraceFileIO.comparisonKey(
                live.path, caseSensitive: cachedScanPath.isCaseSensitive
            )
            scanPath = liveFrozenKey == cachedScanPath.comparisonKey ? live : cachedScanPath
        } else {
            scanPath = cachedScanPath
        }
        return SourceRootPathContext(
            scanPath: scanPath,
            configuredComponents: configuredComponents
        )
    }

    func hasCurrentScanPath(
        _ frozen: TraceFileIO.CanonicalPath, probeOverrides: ScanPathProbeOverrides = .init()
    ) -> Bool {
        let resolved = Self.resolveScanURL(url, recordSymlinkHops: !frozenHops.isEmpty,
            linkDestination: probeOverrides.linkDestination)
        guard resolved.complete else { return false }
        let current = TraceFileIO.canonicalPath(resolved.url.path)
        if current.path.utf8.elementsEqual(frozen.path.utf8) { return true }
        var probe = ScanPathProbe(overrides: probeOverrides)
        guard let savedScanPath else {
            guard current.path == frozen.path else { return false }
            let live = Self.lexicalComponents(current.path).dropFirst()
            let saved = Self.lexicalComponents(frozen.path).dropFirst()
            return zip(saved.indices, live.indices).allSatisfy { savedIndex, liveIndex in
                saved[savedIndex].utf8.elementsEqual(live[liveIndex].utf8)
                    || probe.matchesEquivalentName(saved[savedIndex], live: liveIndex, in: live, savedParent: {
                        ScanPathProbe.parentPath(before: savedIndex, in: saved)
                    })
            }
        }

        if frozenHops.isEmpty {
            guard !frozen.isCaseSensitive,
                  TraceFileIO.comparisonKey(current.path, caseSensitive: false) == frozen.comparisonKey,
                  savedScanPath.matchesText(frozen.path, allowingSharedBlocker: true, probe: &probe) else { return false }
            return savedScanPath.matchesText(current.path, allowingSharedBlocker: true, probe: &probe)
        }
        let matchesFrozen = savedScanPath.matches(frozen.path, probe: &probe)
        if matchesFrozen, savedScanPath.matches(current.path, probe: &probe) { return true }

        let observed = resolved.symlinkHops
        // A file can explain an unreachable target after every saved link was followed.
        // A link that was itself below the file has been lost.
        if frozenHops.count == observed.count,
           matchesFrozen || savedScanPath.matchesText(frozen.path, allowingSharedBlocker: true, probe: &probe),
           savedScanPath.matchesText(current.path, allowingSharedBlocker: true, probe: &probe),
           zip(frozenHops, observed).allSatisfy({ saved, live in
               saved.matches(live, allowingSharedBlocker: true, probe: &probe)
           }) { return true }

        guard matchesFrozen else { return false }
        let hidden = frozenHops.dropFirst(observed.count)
        guard let firstHidden = hidden.first,
              let missing = Self.outermostMissingAncestor(of: resolved.url),
              let boundary = probe.anchor(Self.lexicalComponents(missing.path).dropFirst()),
              boundary.suffix.count == 1,
              savedScanPath.containsMissingDirectory(boundary, strictlyBelow: false, probe: &probe),
              firstHidden.location.containsMissingDirectory(boundary, strictlyBelow: true, probe: &probe) else { return false }

        for (saved, live) in zip(frozenHops, observed) {
            guard saved.matches(live, probe: &probe) else { return false }
        }
        for hop in hidden.dropFirst() {
            if hop.location.containsMissingDirectory(boundary, strictlyBelow: true, probe: &probe) { continue }
            // macOS top-level aliases can occur again after a hidden hop. Check the
            // readable link before allowing it outside the missing directory.
            guard hop.reference.isTopLevelAlias,
                  let destination = Self.linkReader(probeOverrides.linkDestination)(hop.reference.linkPath),
                  hop.destination.matches(Self.absoluteSymlinkDestination(destination,
                      at: URL(fileURLWithPath: hop.reference.linkPath)).path, probe: &probe) else { return false }
        }
        return true
    }

    /// A per-pass view of paths that can supply absence evidence for a failed link.
    struct RetryPathProbe {
        struct Location {
            struct Key: Hashable {
                fileprivate enum Identity: Hashable {
                    case anchored(ScanPathProbe.DirectoryID, [ExactPath])
                    case exact(ExactPath)
                }

                fileprivate let identity: Identity
            }

            fileprivate let components: [ExactPath]
            fileprivate let foldedComponents: [String]
            fileprivate let foldedAnchorSuffix: [String]?
            let key: Key

            /// Names below the deepest existing folder must match byte for byte, because their
            /// volume may not be mounted now and its name matching rules are unknown. A mismatch
            /// only withholds absence evidence, which keeps the retry backed off.
            func contains(_ target: Self) -> Bool {
                if target.components.starts(with: components) { return true }
                guard case let .anchored(owner, suffix) = key.identity,
                      case let .anchored(targetOwner, targetSuffix) = target.key.identity,
                      owner == targetOwner else { return false }
                return targetSuffix.starts(with: suffix)
            }

            /// Whether `observed`, a folder seen present during this pass, may lie strictly
            /// inside this location. A match disputes absence, so names are compared case-folded:
            /// joining spellings that a volume keeps apart only keeps the backoff.
            func mayStrictlyContain(_ observed: Self) -> Bool {
                func isStrictPrefix(_ names: [String], of other: [String]) -> Bool {
                    names.count < other.count && other.starts(with: names)
                }
                if isStrictPrefix(foldedComponents, of: observed.foldedComponents) { return true }
                guard case let .anchored(owner, _) = key.identity,
                      case let .anchored(observedOwner, _) = observed.key.identity, owner == observedOwner,
                      let suffix = foldedAnchorSuffix, let observedSuffix = observed.foldedAnchorSuffix
                else { return false }
                return isStrictPrefix(suffix, of: observedSuffix)
            }
        }

        private var probe = ScanPathProbe(overrides: .init())
        private var locations: [ExactPath: Location] = [:]

        mutating func location(of path: String) -> Location {
            let exact = ExactPath(path)
            if let cached = locations[exact] { return cached }
            let names = SourceRoot.lexicalComponents(path).dropFirst()
            let components = names.map(ExactPath.init)
            func folded(_ names: some Sequence<String>) -> [String] {
                names.map { TraceFileIO.comparisonKey($0, caseSensitive: false) }
            }
            let identity: Location.Key.Identity
            var foldedAnchorSuffix: [String]?
            if let anchor = probe.retryAnchor(names) {
                identity = .anchored(anchor.parent, anchor.suffix.map(ExactPath.init))
                foldedAnchorSuffix = folded(anchor.suffix)
            } else {
                identity = .exact(exact)
            }
            let location = Location(components: components, foldedComponents: folded(names),
                foldedAnchorSuffix: foldedAnchorSuffix, key: .init(identity: identity))
            locations[exact] = location
            return location
        }
    }

    /// The outermost missing component of a resolved path. Only absence can come from an
    /// unmounted volume. A non-directory ancestor means the tree was replaced, so an alias
    /// below it is gone rather than hidden. A root configured directly below that file
    /// still matches its unchanged path, in any canonically equivalent spelling. Other
    /// lookup errors leave the path's state unknown.
    private static func outermostMissingAncestor(of url: URL) -> URL? {
        var candidate = url.standardized
        var missing: URL?
        var info = stat()
        while lstat(candidate.path, &info) != 0 {
            guard errno == ENOENT else { return nil }
            missing = candidate
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { break }
            candidate = parent
        }
        return missing
    }

    func rootScope(in context: SourceRootPathContext) -> SourceRootScope {
        SourceRootScope(
            scanPath: context.scanPath,
            relativeScope: RootRelativeScope(
                components: [], caseSensitive: context.scanPath.isCaseSensitive
            )
        )
    }

    /// Resolves a discovery path against the scan identity captured when this root
    /// was created. Configured-path containment is checked first so a later symlink
    /// repoint cannot reinterpret an alias path inside the old target.
    func scope(forRawPath rawPath: String) -> SourceRootScope? {
        scope(forRawPath: rawPath, in: mappingContext)
    }

    func scope(
        forRawPath rawPath: String, in context: SourceRootPathContext
    ) -> SourceRootScope? {
        let standardized = URL(fileURLWithPath: rawPath).standardized.path
        if standardized == url.path || standardized == cachedScanURL.path {
            return rootScope(in: context)
        }
        let lexical = Self.lexicalComponents(rawPath)
        let scanPath: TraceFileIO.CanonicalPath
        if Self.hasPrefix(
            Self.comparisonComponents(
                lexical, caseSensitive: context.scanPath.isCaseSensitive
            ),
            prefix: context.configuredComparisonComponents
        ) {
            var mapped = URL(fileURLWithPath: context.scanPath.path, isDirectory: true)
            for component in lexical.dropFirst(configuredComponents.count) {
                mapped.appendPathComponent(component)
            }
            scanPath = TraceFileIO.canonicalPath(mapped.path)
        } else {
            scanPath = TraceFileIO.canonicalPath(rawPath)
        }
        return scope(forScanPath: scanPath, in: context)
    }

    func reconciliationScope(forRawPath rawPath: String) -> SourceRootScope? {
        reconciliationScope(forRawPath: rawPath, in: mappingContext)
    }

    func reconciliationScope(
        forRawPath rawPath: String, in context: SourceRootPathContext
    ) -> SourceRootScope? {
        if let scope = scope(forRawPath: rawPath, in: context) { return scope }
        // A link inside the configured tree may resolve outside it. Its topology
        // can replace a previously indexed target, so prove the affected root
        // through discovery instead of pretending the external target is a subtree.
        if lexicalDiscoveryScope(rawPath, in: context) != nil {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: rawPath, isDirectory: &directory), directory.boolValue { return nil }
            return rootScope(in: context)
        }
        let lexical = Self.lexicalComponents(rawPath)
        let compared = Self.comparisonComponents(
            lexical, caseSensitive: context.scanPath.isCaseSensitive
        )
        if Self.hasPrefix(context.configuredComparisonComponents, prefix: compared)
            || Self.hasPrefix(context.scanComparisonComponents, prefix: compared) {
            return rootScope(in: context)
        }
        return nil
    }

    func scope(forScanPath path: TraceFileIO.CanonicalPath) -> SourceRootScope? {
        scope(forScanPath: path, in: mappingContext)
    }

    func scope(
        forScanPath path: TraceFileIO.CanonicalPath,
        in context: SourceRootPathContext
    ) -> SourceRootScope? {
        let components = Self.lexicalComponents(path.path)
        guard Self.hasPrefix(
            Self.comparisonComponents(
                components, caseSensitive: context.scanPath.isCaseSensitive
            ),
            prefix: context.scanComparisonComponents
        ) else { return nil }
        if components.count == context.scanComponents.count {
            return rootScope(in: context)
        }
        return SourceRootScope(
            scanPath: path,
            relativeScope: RootRelativeScope(
                components: Array(components.dropFirst(context.scanComponents.count)),
                caseSensitive: context.scanPath.isCaseSensitive
            )
        )
    }

    func scope(forRelativePath path: String) -> SourceRootScope? {
        let context = mappingContext
        guard let relativeScope = RootRelativeScope(
            persistedPath: path, caseSensitive: context.scanPath.isCaseSensitive
        ) else { return nil }
        if relativeScope.isRoot { return rootScope(in: context) }
        var mapped = URL(fileURLWithPath: context.scanPath.path, isDirectory: true)
        for component in relativeScope.components { mapped.appendPathComponent(component) }
        let canonical = TraceFileIO.canonicalPath(mapped.path)
        return scope(forScanPath: canonical, in: context) ?? rootScope(in: context)
    }

    // Lexical discovery membership is independent of a file symlink's target.
    // This value is never persisted or used as the ingestion identity.
    func lexicalDiscoveryScope(_ path: String, in context: SourceRootPathContext) -> SourceRootScope? {
        let components = Self.lexicalComponents(path)
        let compared = Self.comparisonComponents(components, caseSensitive: context.scanPath.isCaseSensitive)
        let depth: Int
        if Self.hasPrefix(compared, prefix: context.configuredComparisonComponents) { depth = context.configuredComparisonComponents.count }
        else if Self.hasPrefix(compared, prefix: context.scanComparisonComponents) { depth = context.scanComponents.count }
        else {
            let cached = Self.lexicalComponents(cachedScanURL.path)
            guard Self.hasPrefix(compared, prefix: Self.comparisonComponents(cached, caseSensitive: context.scanPath.isCaseSensitive)) else { return nil }
            depth = cached.count
        }
        let suffix = Array(components.dropFirst(depth))
        let base = context.scanPath.path == "/" ? "" : context.scanPath.path
        let path = suffix.isEmpty ? context.scanPath.path : base + "/" + suffix.joined(separator: "/")
        return .init(scanPath: .init(path: path,
            comparisonKey: TraceFileIO.comparisonKey(path, caseSensitive: context.scanPath.isCaseSensitive),
            isCaseSensitive: context.scanPath.isCaseSensitive),
            relativeScope: .init(components: suffix, caseSensitive: context.scanPath.isCaseSensitive))
    }

    // Coverage has a private namespace for root-owned external file targets.
    // NUL cannot occur in a filesystem component. Broad root facts still retire
    // old target facts; no relocation dictionary or persistent schema is needed.
    func navigationScope(forStoredPath path: String, in context: SourceRootPathContext) -> RootRelativeScope {
        relativeScope(forStoredPath: path, in: context) ?? .init(
            components: ["\0external"] + path.precomposedStringWithCanonicalMapping.split(separator: "/").map(String.init), caseSensitive: true)
    }

    /// Maps an indexed path back into this root without re-resolving symlinks.
    /// A failed mapping is intentionally conservative during subtree cleanup.
    func relativeScope(
        forStoredPath path: String, in context: SourceRootPathContext
    ) -> RootRelativeScope? {
        relativeScope(
            forStoredPath: path,
            scanComponents: context.scanComponents,
            caseSensitive: context.scanPath.isCaseSensitive
        )
    }

    private func relativeScope(
        forStoredPath path: String, scanComponents: [String], caseSensitive: Bool
    ) -> RootRelativeScope? {
        let scanComparisonComponents = Self.comparisonComponents(
            scanComponents, caseSensitive: caseSensitive
        )
        let components = Self.lexicalComponents(path)
        guard Self.hasPrefix(
            Self.comparisonComponents(
                components, caseSensitive: caseSensitive
            ),
            prefix: scanComparisonComponents
        ) else { return nil }
        return RootRelativeScope(
            components: Array(components.dropFirst(scanComponents.count)),
            caseSensitive: caseSensitive
        )
    }

    private static func lexicalComponents(_ path: String) -> [String] {
        URL(fileURLWithPath: path, isDirectory: true).standardized.pathComponents
    }

    private static func comparisonComponents(
        _ components: [String], caseSensitive: Bool
    ) -> [String] {
        components.map { TraceFileIO.comparisonKey($0, caseSensitive: caseSensitive) }
    }

    private static func hasPrefix(_ components: [String], prefix: [String]) -> Bool {
        guard components.count >= prefix.count else { return false }
        return zip(components, prefix).allSatisfy(==)
    }

    private enum CodingKeys: String, CodingKey { case agent, url, isDefault }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agent: try values.decode(AgentKind.self, forKey: .agent),
            url: try values.decode(URL.self, forKey: .url),
            isDefault: try values.decode(Bool.self, forKey: .isDefault)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(agent, forKey: .agent)
        try values.encode(url, forKey: .url)
        try values.encode(isDefault, forKey: .isDefault)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agent == rhs.agent && lhs.url == rhs.url && lhs.isDefault == rhs.isDefault
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(agent)
        hasher.combine(url)
        hasher.combine(isDefault)
    }

    public static func deduplicated(_ roots: [SourceRoot]) -> [SourceRoot] {
        var configuredKeys: Set<String> = []
        var scanKeys: Set<String> = []
        var kept: [SourceRoot] = []
        let ordered = roots.enumerated().sorted { lhs, rhs in
            if lhs.element.isDefault != rhs.element.isDefault {
                return lhs.element.isDefault
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        for root in ordered {
            let configured = TraceFileIO.canonicalPath(root.url.path).comparisonKey
            let configuredKey = "\(root.agent.rawValue):\(configured)"
            let scanKey = "\(root.agent.rawValue):\(root.scanPath.comparisonKey)"
            guard !configuredKeys.contains(configuredKey), !scanKeys.contains(scanKey) else { continue }
            configuredKeys.insert(configuredKey)
            scanKeys.insert(scanKey)
            kept.append(root)
        }
        return kept
    }

    static func discoveryLinkTarget(_ url: URL) -> TraceFileIO.CanonicalPath? {
        guard let observation = observeDiscoveryLinkTarget(url), !observation.hasNonDirectoryAncestor else { return nil }
        return observation.path
    }

    // Discovery needs a target even when its leaf is absent. A cycle or hop-limit
    // outcome cannot qualify another target's absence.
    static func observeDiscoveryLinkTarget(
        _ url: URL
    ) -> (path: TraceFileIO.CanonicalPath, hasNonDirectoryAncestor: Bool)? {
        let manager = FileManager.default
        guard let destination = try? manager.destinationOfSymbolicLink(atPath: url.path) else { return nil }
        let start = destination.hasPrefix("/") ? URL(fileURLWithPath: destination, isDirectory: false)
            : url.deletingLastPathComponent().appendingPathComponent(destination, isDirectory: false)
        let resolved = resolveScanURL(start)
        guard resolved.complete else { return nil }
        let target = TraceFileIO.canonicalPath(resolved.url.path)
        do {
            if try manager.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeSymbolicLink { return nil }
        } catch {
            let code = underlyingPOSIXCode(error)
            var info = stat()
            if code == Int(ENOTDIR) || (code == nil && lstat(target.path, &info) != 0 && errno == ENOTDIR) {
                return (target, true)
            }
            let error = error as NSError
            let missing = (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileReadNoSuchFile.rawValue)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
            guard missing else { return nil }
        }
        return (target, false)
    }

    private struct ScanSymlinkHop: Sendable {
        let linkPath: String
        let destinationPath: String

        /// A link directly below the filesystem root, such as /var or /tmp.
        var isTopLevelAlias: Bool { URL(fileURLWithPath: linkPath).pathComponents.count <= 2 }
    }

    /// Overrides apply to one capture or comparison. Each receives the resolved directory,
    /// except `linkDestination`, which replaces readlink while links are followed, and
    /// `entry`, which replaces the lookup of a name inside a folder and returns nil to defer
    /// to it. `directoryEntryName` supplies the fallback name proof for synthetic entries.
    /// Other `stat` and `lstat` checks still read the real filesystem.
    struct ScanPathProbeOverrides {
        var caseSensitivity: ((URL) -> Bool)?
        var volumeUUID: ((URL) -> UUID?)?
        var directoryInode: ((URL) -> ino_t?)?
        var linkDestination: ((String) -> String?)?
        var entry: ((URL) -> ScanPathEntry?)?
        var directoryEntryName: ((URL) -> String?)?
    }

    /// A path's exact UTF-8 bytes, as stat, lstat, realpath and readlink receive them.
    /// String equality and hashing join canonically equivalent spellings, which a
    /// normalization-sensitive filesystem keeps apart.
    struct ExactPath: Hashable, Sendable {
        let path: String

        init(_ path: String) { self.path = path }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.path.utf8.elementsEqual(rhs.path.utf8) }

        func hash(into hasher: inout Hasher) {
            var path = path
            path.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    /// What a lookup that does not follow a final link found at a name inside a folder.
    enum ScanPathEntry: Equatable, Sendable {
        case found(device: dev_t, inode: ino_t)
        case missing
        case unavailable

        fileprivate func identifiesSameEntry(as other: Self) -> Bool {
            guard case let .found(_, inode) = self, inode != 0 else { return false }
            return self == other
        }
    }

    private struct FrozenScanHop: Sendable {
        let reference: ScanSymlinkHop
        let location: SavedScanPath
        let destination: SavedScanPath

        init(_ hop: ScanSymlinkHop, probe: inout ScanPathProbe) {
            reference = hop
            location = SavedScanPath(hop.linkPath, probe: &probe)
            destination = SavedScanPath(hop.destinationPath, probe: &probe)
        }

        func matches(
            _ live: ScanSymlinkHop, allowingSharedBlocker: Bool = false, probe: inout ScanPathProbe
        ) -> Bool {
            guard location.matches(live.linkPath, probe: &probe) else { return false }
            return destination.matches(live.destinationPath, probe: &probe)
                || (allowingSharedBlocker
                    && destination.matchesText(live.destinationPath, allowingSharedBlocker: true, probe: &probe))
        }
    }

    private struct SavedScanPath: Sendable {
        private struct Component: Sendable {
            let name: String
            let parent: ScanPathProbe.DirectoryID?
            let caseSensitive: Bool
            let wasDirectory: Bool
            let mountBoundaryDistance: Int?
        }

        private let components: [Component]

        init(_ path: String, probe: inout ScanPathProbe, inheritMissingCaseRule: Bool = false) {
            var parent = URL(fileURLWithPath: "/", isDirectory: true)
            components = SourceRoot.lexicalComponents(path).dropFirst().map { name in
                let child = parent.appendingPathComponent(name, isDirectory: false)
                defer { parent = child }
                let directory = probe.directory(parent.path)
                let owner = directory.metadata
                let caseSensitive: Bool
                if case .missing = directory, inheritMissingCaseRule {
                    caseSensitive = probe.deepestExistingDirectory(parent.path)?.metadata.caseSensitive ?? true
                } else {
                    caseSensitive = owner?.caseSensitive ?? true
                }
                let distance = caseSensitive || owner == nil ? nil : probe.mountBoundaryDistance(of: parent.path)
                return Component(name: name, parent: owner?.identity, caseSensitive: caseSensitive,
                    wasDirectory: probe.directory(child.path).metadata != nil, mountBoundaryDistance: distance)
            }
        }

        func matchesText(
            _ path: String, allowingSharedBlocker: Bool = false, probe: inout ScanPathProbe
        ) -> Bool {
            let names = SourceRoot.lexicalComponents(path).dropFirst()
            return names.count == components.count && matches(components[...], names: names, in: names,
                allowingSharedBlocker: allowingSharedBlocker, probe: &probe)
        }

        /// Text supports remounted volumes and re-created folders. Directory identity
        /// also allows alternate spellings through firmlinks.
        func matches(_ path: String, probe: inout ScanPathProbe) -> Bool {
            let names = SourceRoot.lexicalComponents(path).dropFirst()
            if names.count == components.count, matches(components[...], names: names, in: names, probe: &probe) {
                return true
            }
            guard let anchor = probe.anchor(names), components.count >= anchor.suffix.count else { return false }
            let remaining = components.suffix(anchor.suffix.count)
            guard matchesAnchor(anchor.parent, at: remaining.startIndex, probe: &probe) else { return false }
            return matches(remaining, names: anchor.suffix, in: names, probe: &probe)
        }

        func containsMissingDirectory(
            _ boundary: ScanPathProbe.Anchor, strictlyBelow: Bool, probe: inout ScanPathProbe
        ) -> Bool {
            guard !boundary.suffix.isEmpty else { return false }
            let candidates = strictlyBelow ? components.dropLast() : components[...]
            let depth = boundary.components.count
            if candidates.count >= depth, candidates[depth - 1].wasDirectory,
               matches(candidates.prefix(depth), names: boundary.components, in: boundary.components, probe: &probe) {
                return true
            }
            return candidates.indices.contains { position in
                candidates[position].wasDirectory && matchesAnchor(boundary.parent, at: position, probe: &probe)
                    && Self.matchesName(candidates[position], live: boundary.suffix.startIndex, in: boundary.components,
                        probe: &probe)
            }
        }

        private func matchesAnchor(_ live: ScanPathProbe.DirectoryID, at position: Int, probe: inout ScanPathProbe) -> Bool {
            guard let saved = components[position].parent, saved.volume == live.volume, saved.inode == live.inode else {
                return false
            }
            // Another folder can take a deleted folder's inode: UUID-less mounts collide, and
            // FAT, exFAT and NTFS volumes report a UUID but reuse file IDs. Prove that the saved
            // spelling still reaches this directory, as a firmlink or top-level alias does.
            let savedParent = "/" + components[..<position].map(\.name).joined(separator: "/")
            return probe.directory(savedParent).metadata?.identity == live
        }

        private func matches(
            _ saved: ArraySlice<Component>, names: ArraySlice<String>, in path: ArraySlice<String>,
            allowingSharedBlocker: Bool = false,
            probe: inout ScanPathProbe
        ) -> Bool {
            zip(saved.indices, names.indices).allSatisfy { savedIndex, liveIndex in
                Self.matchesName(saved[savedIndex], live: liveIndex, in: path, probe: &probe,
                    savedParent: allowingSharedBlocker ? {
                        "/" + self.components[..<savedIndex].lazy.map(\.name).joined(separator: "/")
                    } : nil)
            }
        }

        private static func matchesName(
            _ saved: Component, live index: Int, in path: ArraySlice<String>, probe: inout ScanPathProbe,
            savedParent: (() -> String)? = nil
        ) -> Bool {
            let live = path[index]
            if saved.name.utf8.elementsEqual(live.utf8) { return true }
            if saved.name == live {
                return probe.matchesEquivalentName(saved.name, live: index, in: path, savedParent: savedParent)
            }
            guard !saved.caseSensitive,
                  TraceFileIO.comparisonKey(saved.name, caseSensitive: false)
                    == TraceFileIO.comparisonKey(live, caseSensitive: false) else { return false }

            let parent = ScanPathProbe.parentPath(before: index, in: path)
            switch probe.directory(parent) {
            case .found(let owner):
                // comparisonKey folds more names than some volumes do: HFS+, exFAT and SMB keep ß
                // and SS apart. As for Unicode spellings, both names must reach one entry or be absent.
                guard owner.caseSensitive else {
                    return probe.matchesEntries(saved.name, live, in: URL(fileURLWithPath: parent, isDirectory: true))
                }
                // A name directly inside an ejected volume keeps its saved rule only while
                // both spellings are proven absent from the exposed backing folder. A live
                // entry, a dangling link or an unreadable folder keeps the live rule.
                guard saved.mountBoundaryDistance == 0, let savedVolume = saved.parent?.volume,
                      savedVolume != owner.identity.volume,
                      let mountPoint = probe.deepestExistingDirectory(parent), mountPoint.missingCount == 0,
                      probe.isOnContainingVolume(mountPoint) else { return false }
                return probe.entry(named: saved.name, in: mountPoint.url) == .missing
                    && probe.entry(named: live, in: mountPoint.url) == .missing
            case .notDirectory:
                // Below a file, a case-only spelling follows the shared-blocker rule for Unicode spellings.
                guard savedParent != nil, probe.caseSensitivityAtBlocker(parent) == false else { return false }
                return probe.matchesEquivalentName(saved.name, live: index, in: path, savedParent: savedParent)
            case .unavailable:
                return false
            case .missing:
                guard let live = probe.deepestExistingDirectory(parent) else { return false }
                // A mount below the live directory has disappeared. If its mount point
                // is still present, it must now belong to the containing filesystem.
                if let boundary = saved.mountBoundaryDistance, let savedVolume = saved.parent?.volume,
                   savedVolume != live.metadata.identity.volume, live.missingCount > 0 {
                    if boundary < live.missingCount { return true }
                    if boundary == live.missingCount, probe.isOnContainingVolume(live) { return true }
                }
                return !live.metadata.caseSensitive
            }
        }
    }

    /// Runs `body` with a lookup of the name a folder reports for a directory entry. Every
    /// lookup goes through one descriptor, so all of them reach the same folder even if a
    /// link above it moves meanwhile. Search permission is enough. Nil when the folder
    /// cannot be opened.
    static func withReportedDirectoryEntryNames<Result>(
        inDirectory path: String, _ body: ((String) -> String?) -> Result
    ) -> Result? {
        let descriptor = open(path, O_SEARCH | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return body { ScanPathProbe.observeDirectoryEntryName($0, in: descriptor) }
    }

    fileprivate struct ScanPathProbe {
        /// Mount points and UUIDs describe the saved volume boundary independently of
        /// the kernel's active filesystem ID.
        struct Volume: Hashable, Sendable {
            let mountPoint: String
            let uuid: UUID?
        }

        /// APFS and HFS+ volume roots are all inode 2, so the volume is part of the identity.
        struct DirectoryID: Hashable, Sendable {
            let volume: Volume
            let mount: Mount
            let inode: ino_t
        }

        struct DirectoryMetadata {
            let identity: DirectoryID
            let caseSensitive: Bool
        }

        struct ExistingDirectory {
            let url: URL
            let metadata: DirectoryMetadata
            let missingCount: Int
        }

        enum Directory {
            case found(DirectoryMetadata)
            case missing
            /// A known non-directory at the path, or ENOTDIR when the blocking entry is higher up.
            /// For differing parent paths, `blockingEntry` requires stat and lstat to agree.
            /// Identical parent paths can share an obstruction through a symlink.
            case notDirectory(blocker: ScanPathEntry?)
            case unavailable

            var metadata: DirectoryMetadata? {
                if case let .found(metadata) = self { return metadata }
                return nil
            }
        }

        struct Anchor {
            let parent: DirectoryID
            let components: ArraySlice<String>
            let firstSuffixIndex: Int

            var suffix: ArraySlice<String> { components[firstSuffixIndex...] }
        }

        struct Mount: Hashable, Sendable {
            let path: String
            let filesystemID0: Int32
            let filesystemID1: Int32
        }

        private struct DirectoryNamePair: Hashable {
            let parent: ExactPath
            let saved: ExactPath
            let live: ExactPath
        }

        private let overrides: ScanPathProbeOverrides
        private var directories: [ExactPath: Directory] = [:]
        private var volumes: [Mount: (uuid: UUID?, caseSensitive: Bool)] = [:]
        private var resolvedDirectories: [ExactPath: URL?] = [:]
        private var deepestDirectories: [ExactPath: ExistingDirectory?] = [:]
        private var boundaryDistances: [ExactPath: Int?] = [:]
        private var entries: [ExactPath: ScanPathEntry] = [:]
        private var matchingDirectoryNames: [DirectoryNamePair: Bool] = [:]
        private var blockerCaseRules: [ExactPath: Bool?] = [:]

        init(overrides: ScanPathProbeOverrides) {
            self.overrides = overrides
        }

        mutating func directory(_ path: String) -> Directory {
            let key = ExactPath(path)
            if let cached = directories[key] { return cached }
            let result = observeDirectory(path)
            directories[key] = result
            return result
        }

        /// The deepest folder on a path after its readable links are followed. A folder
        /// that exists is its own answer.
        mutating func deepestExistingDirectory(_ path: String) -> ExistingDirectory? {
            let key = ExactPath(path)
            if let cached = deepestDirectories[key] { return cached }
            // stat follows a symlink, but ENOENT at a dangling symlink gives no
            // evidence about its lexical parent. First follow the readable hops.
            let resolved = SourceRoot.resolveScanURL(URL(fileURLWithPath: path, isDirectory: true),
                linkDestination: overrides.linkDestination)
            let result = resolved.complete ? deepestDirectory(at: resolved.url) : nil
            deepestDirectories.updateValue(result, forKey: key)
            return result
        }

        /// Names that the comparison key joins, canonically equivalent or case-folded, can still
        /// be separate entries: Unicode normalization and case sensitivity are independent
        /// filesystem rules, and HFS+ folds fewer names than Foundation. Existing entries can
        /// confirm that both spellings reach the same object.
        ///
        /// Absence cannot tell the spellings apart. When neither has an entry, or the parent
        /// is missing, they count as one name. A non-directory can also explain both missing
        /// spellings when both paths reach that same obstruction and the root's links survive.
        ///
        mutating func matchesEquivalentName(
            _ saved: String, live index: Int, in path: ArraySlice<String>, savedParent: (() -> String)? = nil
        ) -> Bool {
            let parentPath = Self.parentPath(before: index, in: path)
            switch directory(parentPath) {
            case .found:
                return matchesEntries(saved, path[index], in: URL(fileURLWithPath: parentPath, isDirectory: true))
            case .notDirectory:
                guard let savedParent else { return false }
                let savedPath = savedParent()
                if savedPath.utf8.elementsEqual(parentPath.utf8) { return true }
                let savedBlocker = blockingEntry(at: savedPath)
                return savedBlocker.identifiesSameEntry(as: blockingEntry(at: parentPath))
            case .missing:
                guard let parent = deepestExistingDirectory(parentPath) else { return false }
                return parent.missingCount > 0 || matchesEntries(saved, path[index], in: parent.url)
            case .unavailable:
                return false
            }
        }

        mutating func matchesEntries(_ saved: String, _ live: String, in parent: URL) -> Bool {
            let savedEntry = entry(named: saved, in: parent)
            let liveEntry = entry(named: live, in: parent)
            if (savedEntry == .missing && liveEntry == .missing) || savedEntry.identifiesSameEntry(as: liveEntry) {
                return true
            }
            // Some mounts assign inodes by lookup spelling. A name returned by the
            // filesystem can still establish directory identity within this parent.
            guard case let .found(savedDevice, _) = savedEntry,
                  case let .found(liveDevice, _) = liveEntry, savedDevice == liveDevice else {
                return false
            }
            return matchesReportedDirectoryNames(saved, live, in: parent)
        }

        private mutating func matchesReportedDirectoryNames(_ saved: String, _ live: String, in parent: URL) -> Bool {
            let key = DirectoryNamePair(parent: ExactPath(parent.path), saved: ExactPath(saved), live: ExactPath(live))
            if let cached = matchingDirectoryNames[key] { return cached }
            func match(_ observe: (String) -> String?) -> Bool {
                guard let first = observe(saved), let second = observe(live) else { return false }
                return first.utf8.elementsEqual(second.utf8)
            }
            let result: Bool
            if let override = overrides.directoryEntryName {
                result = match { override(parent.appendingPathComponent($0, isDirectory: false)) }
            } else {
                // A name observed on disk cannot substantiate an injected entry identity.
                guard overrides.entry == nil else { return false }
                // A failed open is not cached. It can pass, as descriptor pressure does.
                guard let observed = SourceRoot.withReportedDirectoryEntryNames(inDirectory: key.parent.path, match) else {
                    return false
                }
                result = observed
            }
            matchingDirectoryNames[key] = result
            return result
        }

        fileprivate static func observeDirectoryEntryName(_ name: String, in descriptor: Int32) -> String? {
            var request = attrlist()
            request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE)
            var storage = [UInt8](repeating: 0, count: Int(NAME_MAX) * 3 + 64)
            return storage.withUnsafeMutableBytes { bytes in
                guard getattrlistat(descriptor, name, &request, bytes.baseAddress, bytes.count, UInt(FSOPT_NOFOLLOW)) == 0 else {
                    return nil
                }
                let length = Int(bytes.loadUnaligned(as: UInt32.self))
                let maskOffset = MemoryLayout<UInt32>.size
                let nameOffset = maskOffset + MemoryLayout<attribute_set_t>.size
                let typeOffset = nameOffset + MemoryLayout<attrreference_t>.size
                guard length <= bytes.count, length >= typeOffset + MemoryLayout<UInt32>.size else { return nil }
                let returned = bytes.loadUnaligned(fromByteOffset: maskOffset, as: attribute_set_t.self)
                let required = UInt32(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE)
                guard returned.commonattr & required == required,
                      bytes.loadUnaligned(fromByteOffset: typeOffset, as: UInt32.self) == VDIR.rawValue else {
                    return nil
                }
                let reference = bytes.loadUnaligned(fromByteOffset: nameOffset, as: attrreference_t.self)
                let start = nameOffset + Int(reference.attr_dataoffset)
                let end = start + Int(reference.attr_length)
                guard start >= typeOffset + MemoryLayout<UInt32>.size, end <= length,
                      end > start + 1, bytes[end - 1] == 0 else { return nil }
                let name = bytes[start..<(end - 1)]
                guard !name.contains(0), !name.contains(UInt8(ascii: "/")),
                      let decoded = String(bytes: name, encoding: .utf8), decoded != ".", decoded != ".." else {
                    return nil
                }
                return decoded
            }
        }

        private mutating func concreteBlocker(at path: String) -> (url: URL, entry: ScanPathEntry)? {
            var candidate = URL(fileURLWithPath: path, isDirectory: true)
            while case let .notDirectory(blocker) = directory(candidate.path) {
                if let blocker { return (candidate, blocker) }
                let parent = candidate.deletingLastPathComponent()
                guard parent.path != candidate.path else { break }
                candidate = parent
            }
            return nil
        }

        private mutating func blockingEntry(at path: String) -> ScanPathEntry {
            guard let blocker = concreteBlocker(at: path) else { return .unavailable }
            let observed = entry(named: blocker.url.lastPathComponent, in: blocker.url.deletingLastPathComponent())
            return blocker.entry.identifiesSameEntry(as: observed) ? blocker.entry : .unavailable
        }

        mutating func caseSensitivityAtBlocker(_ path: String) -> Bool? {
            guard let blocker = concreteBlocker(at: path) else { return nil }
            let key = ExactPath(blocker.url.path)
            if let cached = blockerCaseRules[key] { return cached }
            let value = Self.mountedVolume(key.path).map { mount in
                if let override = overrides.caseSensitivity {
                    let real = blocker.url.resolvingSymlinksInPath()
                    return override(real.deletingLastPathComponent())
                }
                return volumeMetadata(mount).caseSensitive
            }
            blockerCaseRules.updateValue(value, forKey: key)
            return value
        }

        /// A name inside an existing folder. A dangling link is an entry. Errors other
        /// than ENOENT leave the name's state unknown.
        mutating func entry(named name: String, in directory: URL) -> ScanPathEntry {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            let key = ExactPath(url.path)
            if let cached = entries[key] { return cached }
            let result = overrides.entry?(url) ?? Self.observeEntry(key.path)
            entries[key] = result
            return result
        }

        private static func observeEntry(_ path: String) -> ScanPathEntry {
            var info = stat()
            if lstat(path, &info) == 0 { return .found(device: info.st_dev, inode: info.st_ino) }
            return errno == ENOENT ? .missing : .unavailable
        }

        private mutating func deepestDirectory(at url: URL) -> ExistingDirectory? {
            var candidate = url
            var missingCount = 0
            while true {
                switch directory(candidate.path) {
                case .found(let metadata):
                    return ExistingDirectory(url: candidate, metadata: metadata, missingCount: missingCount)
                case .notDirectory, .unavailable:
                    return nil
                case .missing:
                    let parent = candidate.deletingLastPathComponent()
                    guard parent.path != candidate.path else { return nil }
                    candidate = parent
                    missingCount += 1
                }
            }
        }

        mutating func isOnContainingVolume(_ live: ExistingDirectory) -> Bool {
            let parent = live.url.deletingLastPathComponent().path
            guard parent != live.url.path, let containing = directory(parent).metadata?.identity else { return false }
            return containing.mount == live.metadata.identity.mount && containing.volume == live.metadata.identity.volume
        }

        mutating func mountBoundaryDistance(of path: String) -> Int? {
            guard let resolved = resolvedDirectory(path), let volume = directory(path).metadata?.identity.volume else {
                return nil
            }
            return mountBoundaryDistance(from: resolved, on: volume)
        }

        private mutating func mountBoundaryDistance(from url: URL, on volume: Volume) -> Int? {
            let key = ExactPath(url.path)
            if let cached = boundaryDistances[key] { return cached }
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path, let parentVolume = directory(parent.path).metadata?.identity.volume else {
                return nil
            }
            let distance = parentVolume == volume ? mountBoundaryDistance(from: parent, on: volume).map { $0 + 1 } : 0
            boundaryDistances.updateValue(distance, forKey: key)
            return distance
        }

        private mutating func observeDirectory(_ path: String) -> Directory {
            var info = stat()
            guard stat(path, &info) == 0 else {
                switch errno {
                case ENOENT: return .missing
                case ENOTDIR: return .notDirectory(blocker: nil)
                default: return .unavailable
                }
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                return .notDirectory(blocker: .found(device: info.st_dev, inode: info.st_ino))
            }
            // Without its volume, a folder's identity and case rule are unknown.
            guard let mount = Self.mountedVolume(path) else { return .unavailable }
            let metadata = volumeMetadata(mount)
            var uuid = metadata.uuid
            var caseSensitive = metadata.caseSensitive
            var inode = info.st_ino
            if overrides.volumeUUID != nil || overrides.caseSensitivity != nil || overrides.directoryInode != nil {
                let directory = resolvedDirectory(path) ?? URL(fileURLWithPath: path, isDirectory: true)
                if let override = overrides.volumeUUID { uuid = override(directory) }
                if let override = overrides.caseSensitivity { caseSensitive = override(directory) }
                if let override = overrides.directoryInode?(directory) { inode = override }
            }
            let identity = DirectoryID(volume: Volume(mountPoint: mount.path, uuid: uuid), mount: mount, inode: inode)
            return .found(DirectoryMetadata(identity: identity, caseSensitive: caseSensitive))
        }

        private static func mountedVolume(_ path: String) -> Mount? {
            var filesystem = statfs()
            guard statfs(path, &filesystem) == 0 else { return nil }
            return Mount(path: mountPoint(of: filesystem),
                filesystemID0: filesystem.f_fsid.val.0, filesystemID1: filesystem.f_fsid.val.1)
        }

        private mutating func volumeMetadata(_ mount: Mount) -> (uuid: UUID?, caseSensitive: Bool) {
            if let cached = volumes[mount] { return cached }
            let url = URL(fileURLWithPath: mount.path, isDirectory: true)
            let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeSupportsCaseSensitiveNamesKey])
            let caseSensitive = TraceFileIO.probeVolumeCaseSensitivity(resourceValue: values?.volumeSupportsCaseSensitiveNames) {
                pathconf(mount.path, _PC_CASE_SENSITIVE)
            }
            let result = (values?.volumeUUIDString.flatMap(UUID.init(uuidString:)), caseSensitive)
            volumes[mount] = result
            return result
        }

        private mutating func resolvedDirectory(_ path: String) -> URL? {
            let key = ExactPath(path)
            if let cached = resolvedDirectories[key] { return cached }
            let url: URL?
            if let resolved = realpath(path, nil) {
                url = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                free(resolved)
            } else {
                url = nil
            }
            resolvedDirectories.updateValue(url, forKey: key)
            return url
        }

        private static func mountPoint(of volume: statfs) -> String {
            withUnsafeBytes(of: volume.f_mntonname) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
        }

        /// Use the deepest observable containing directory. Its identity can be
        /// reached through a macOS firmlink as well as through the saved spelling.
        mutating func anchor(_ components: ArraySlice<String>) -> Anchor? {
            for index in components.indices.reversed() {
                switch directory(Self.parentPath(before: index, in: components)) {
                case let .found(metadata):
                    return Anchor(parent: metadata.identity, components: components, firstSuffixIndex: index)
                case .missing: continue
                case .notDirectory, .unavailable: return nil
                }
            }
            return nil
        }

        /// A blocked path still has a live containing directory. Preserve the full
        /// suffix after that directory, including the blocking entry's name.
        mutating func retryAnchor(_ components: ArraySlice<String>) -> Anchor? {
            var end = components.endIndex
            while true {
                switch directory(Self.parentPath(before: end, in: components)) {
                case .found(let metadata):
                    guard metadata.identity.inode != 0 else { return nil }
                    return Anchor(parent: metadata.identity, components: components, firstSuffixIndex: end)
                case .missing, .notDirectory:
                    guard end > components.startIndex else { return nil }
                    end -= 1
                case .unavailable:
                    return nil
                }
            }
        }

        static func parentPath(before index: Int, in components: ArraySlice<String>) -> String {
            "/" + components[..<index].joined(separator: "/")
        }
    }

    private static func absoluteSymlinkDestination(_ destination: String, at link: URL) -> URL {
        (destination.hasPrefix("/")
            ? URL(fileURLWithPath: destination)
            : link.deletingLastPathComponent().appendingPathComponent(destination)).standardized
    }

    private static func linkReader(_ override: ((String) -> String?)?) -> (String) -> String? {
        override ?? { try? FileManager.default.destinationOfSymbolicLink(atPath: $0) }
    }

    private static func resolveScanURL(
        _ configuredURL: URL, recordSymlinkHops: Bool = false, linkDestination: ((String) -> String?)? = nil
    ) -> (url: URL, encounteredSymlink: Bool, complete: Bool, symlinkHops: [ScanSymlinkHop]) {
        let readLink = linkReader(linkDestination)
        var pending = Array(configuredURL.standardized.pathComponents.dropFirst())
        var candidate = URL(fileURLWithPath: "/", isDirectory: true)
        // A cycle repeats a state byte for byte. Distinct links can have spellings that String equates.
        var visited: Set<ExactPath> = []
        var encounteredSymlink = false
        var symlinkHops: [ScanSymlinkHop] = []
        var hops = 0

        while !pending.isEmpty {
            candidate.appendPathComponent(pending.removeFirst())
            while hops < 32,
                  let destination = readLink(candidate.path) {
                let resolutionState = ExactPath(candidate.path + "\u{0}" + pending.joined(separator: "/"))
                guard visited.insert(resolutionState).inserted else {
                    return (candidate.standardized, encounteredSymlink, false, symlinkHops)
                }
                // macOS exposes stable top-level aliases such as /var ->
                // /private/var. They canonicalize path identity but do not make
                // an otherwise optional default root an unavailable mount.
                if candidate.pathComponents.count > 2 { encounteredSymlink = true }
                hops += 1
                let resolved = absoluteSymlinkDestination(destination, at: candidate)
                if recordSymlinkHops {
                    symlinkHops.append(.init(linkPath: candidate.path, destinationPath: resolved.path))
                }
                pending = Array(resolved.pathComponents.dropFirst()) + pending
                candidate = URL(fileURLWithPath: "/", isDirectory: true)
            }
            if hops == 32, readLink(candidate.path) != nil {
                return (candidate.standardized, encounteredSymlink, false, symlinkHops)
            }
        }
        return (candidate.standardized, encounteredSymlink, true, symlinkHops)
    }
}

struct SourceRootScope: Hashable, Sendable {
    let scanPath: TraceFileIO.CanonicalPath
    let relativeScope: RootRelativeScope
}

struct SourceRootPathContext: Hashable, Sendable {
    let scanPath: TraceFileIO.CanonicalPath
    let configuredComparisonComponents: [String]
    let scanComponents: [String]
    let scanComparisonComponents: [String]

    init(scanPath: TraceFileIO.CanonicalPath, configuredComponents: [String]) {
        self.scanPath = scanPath
        configuredComparisonComponents = configuredComponents.map {
            TraceFileIO.comparisonKey($0, caseSensitive: scanPath.isCaseSensitive)
        }
        scanComponents = URL(fileURLWithPath: scanPath.path, isDirectory: true)
            .standardized.pathComponents
        scanComparisonComponents = scanComponents.map {
            TraceFileIO.comparisonKey($0, caseSensitive: scanPath.isCaseSensitive)
        }
    }
}

struct RootRelativeScope: Hashable, Sendable {
    let path: String
    let components: [String]
    private let comparisonComponents: [String]
    let isCaseSensitive: Bool

    init(components: [String], caseSensitive: Bool) {
        self.components = components
        path = components.joined(separator: "/")
        comparisonComponents = components.map {
            TraceFileIO.comparisonKey($0, caseSensitive: caseSensitive)
        }
        isCaseSensitive = caseSensitive
    }

    init?(persistedPath: String, caseSensitive: Bool) {
        guard !persistedPath.hasPrefix("/") else { return nil }
        let components = persistedPath.isEmpty
            ? []
            : persistedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        self.init(components: components, caseSensitive: caseSensitive)
    }

    var comparisonKey: String { comparisonComponents.joined(separator: "/") }
    var isRoot: Bool { components.isEmpty }

    func contains(_ other: RootRelativeScope) -> Bool {
        guard isCaseSensitive == other.isCaseSensitive,
              comparisonComponents.count <= other.comparisonComponents.count
        else { return false }
        return zip(comparisonComponents, other.comparisonComponents).allSatisfy(==)
    }

    func intersects(_ other: RootRelativeScope) -> Bool {
        contains(other) || other.contains(self)
    }

    static func == (lhs: RootRelativeScope, rhs: RootRelativeScope) -> Bool {
        lhs.isCaseSensitive == rhs.isCaseSensitive
            && lhs.comparisonComponents == rhs.comparisonComponents
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(isCaseSensitive)
        hasher.combine(comparisonComponents)
    }
}

public struct DiscoveredSourceFile: Hashable, Sendable {
    public let agent: AgentKind
    public let root: URL
    public let url: URL
    public let format: SourceFormat
    let canonicalPath: TraceFileIO.CanonicalPath
    let discoveryPath: String
    // Set only by captured built-in enumeration; public reconstruction stays unqualified.
    private(set) var capturedRegularNonLink = false
    // The entry was listed in its canonical path's folder, so that path gives the listed parent.
    private var useCanonicalLeafParent = false

    final class ListingRootContext: Sendable {
        @TaskLocal static var current: ListingRootContext?

        private let agent: AgentKind
        private let scanSpelling: String
        private let comparisonKey: String
        private let isCaseSensitive: Bool

        init(agent: AgentKind, scanPath: TraceFileIO.CanonicalPath) {
            self.agent = agent
            scanSpelling = TraceFileIO.scanPathSpelling(scanPath.path)
            isCaseSensitive = scanPath.isCaseSensitive
            comparisonKey = TraceFileIO.comparisonKey(scanSpelling, caseSensitive: isCaseSensitive)
        }

        fileprivate func confirmsAlternateSpelling(_ physicalPath: String, agent: AgentKind) -> Bool {
            guard self.agent == agent, !physicalPath.utf8.elementsEqual(scanSpelling.utf8),
                  TraceFileIO.comparisonKey(physicalPath, caseSensitive: isCaseSensitive) == comparisonKey,
                  let scanned = TraceFileIO.observedDirectoryPhysicalPath(scanSpelling, rejectingSymlinks: true)
            else { return false }
            return scanned.utf8.elementsEqual(physicalPath.utf8)
        }
    }

    struct ListingRootObservation: Sendable {
        let physicalPath: String
        let path: String
        let confirmedContext: ListingRootContext?
    }

    // Entries listed in their canonical path's folder need no extra allocation. Other
    // observations are boxed with a separate value for the larger discovery failure.
    private final class FailureStorage: Sendable {
        let value: DiscoveryFailure
        init(_ value: DiscoveryFailure) { self.value = value }
    }
    private final class DiscoveryStorage: Sendable {
        let listedParentPath: String?
        let observedRoot: ListingRootObservation?
        let failure: FailureStorage?

        init(listedParentPath: String?, observedRoot: ListingRootObservation?, failure: DiscoveryFailure?) {
            self.listedParentPath = listedParentPath
            self.observedRoot = observedRoot
            self.failure = failure.map(FailureStorage.init)
        }
    }
    private var discoveryStorage: DiscoveryStorage?

    /// The folder the entry was listed in, resolved when the value was built. A value built
    /// earlier and returned again still reports that earlier listing.
    var listedParentPath: String? {
        if useCanonicalLeafParent { return TraceFileIO.parentPath(of: canonicalPath.path) }
        return discoveryStorage?.listedParentPath
    }

    /// A legacy listing outside its declared root's physical tree can observe the root directly.
    var observedRootPath: String? { discoveryStorage?.observedRoot?.path }

    func observedListingRoot(at scanSpelling: String, in context: ListingRootContext?) -> Bool {
        guard let observation = discoveryStorage?.observedRoot else { return false }
        return observation.physicalPath.utf8.elementsEqual(scanSpelling.utf8)
            || (context != nil && observation.confirmedContext === context)
    }

    var allocatesDiscoveryStorageForTesting: Bool { discoveryStorage != nil }

    var discoveryFailure: DiscoveryFailure? {
        get { discoveryStorage?.failure?.value }
        set {
            let parent = discoveryStorage?.listedParentPath
            let root = discoveryStorage?.observedRoot
            discoveryStorage = parent != nil || root != nil || newValue != nil
                ? DiscoveryStorage(listedParentPath: parent, observedRoot: root, failure: newValue) : nil
        }
    }

    /// Builds an entry that an adapter is listing now. Build values during the listing
    /// they report so the recorded directory observations belong to that pass.
    public init(agent: AgentKind, root: URL, url: URL, format: SourceFormat) {
        self.init(agent: agent, root: root, url: url, format: format, beforeResolvingAncestorForTesting: nil)
    }

    init(agent: AgentKind, root: URL, url: URL, format: SourceFormat,
         beforeResolvingAncestorForTesting: (() -> Void)?) {
        let discoveryPath = url.standardizedFileURL.path
        let canonical = TraceFileIO.resolvedPath(discoveryPath, checkingRegularLeaf: true,
            beforeResolvingAncestorForTesting: beforeResolvingAncestorForTesting)
        let parent = TraceFileIO.parentPath(of: discoveryPath).flatMap(TraceFileIO.observedDirectoryPath)
        // A parent inside the root's folder, as configured or as observed now, gives the parent
        // walk its evidence. Only a listing that reaches outside both records the root itself.
        let rootPath = root.standardized.path
        let observedRoot = parent.flatMap { physicalParent -> ListingRootObservation? in
            guard !TraceFileIO.isPath(physicalParent, within: TraceFileIO.scanPathSpelling(rootPath)),
                  let physicalRoot = TraceFileIO.observedDirectoryPhysicalPath(rootPath) else { return nil }
            let rootSpelling = TraceFileIO.observedPathSpelling(physicalRoot)
            guard !TraceFileIO.isPath(physicalParent, within: rootSpelling) else { return nil }
            // A case fold can join names that refer to different directories. Verify the
            // captured scanner spelling while the listing exists, without following a retarget.
            let confirmedContext = ListingRootContext.current.flatMap { context in
                context.confirmsAlternateSpelling(physicalRoot, agent: agent) ? context : nil
            }
            return .init(physicalPath: physicalRoot, path: rootSpelling, confirmedContext: confirmedContext)
        }
        self.init(agent: agent, root: root, canonicalPath: canonical, format: format,
            discoveryPath: discoveryPath, listedParentPath: parent, observedRoot: observedRoot)
    }

    init(agent: AgentKind, root: URL, url: URL, format: SourceFormat, capturedRegularNonLink: Bool,
         parentObservation: inout TraceFileIO.ListingParentObservation,
         beforeResolvingAncestorForTesting: (() -> Void)? = nil) {
        let discoveryPath = url.standardizedFileURL.path
        let canonical = TraceFileIO.resolvedPath(discoveryPath, checkingRegularLeaf: capturedRegularNonLink,
            beforeResolvingAncestorForTesting: beforeResolvingAncestorForTesting)
        var parent: String?
        if let listed = TraceFileIO.parentPath(of: discoveryPath) {
            if capturedRegularNonLink {
                parent = parentObservation.observe(listed, canonicalParent: TraceFileIO.parentPath(of: canonical.path))
            } else {
                parentObservation = .init()
                parent = TraceFileIO.observedDirectoryPath(listed)
            }
        }
        self.init(agent: agent, root: root, canonicalPath: canonical, format: format,
            discoveryPath: discoveryPath, listedParentPath: parent)
        self.capturedRegularNonLink = capturedRegularNonLink
    }

    init(agent: AgentKind, root: URL, canonicalPath: TraceFileIO.CanonicalPath, format: SourceFormat,
         discoveryPath: String? = nil, listedParentPath: String? = nil, observedRoot: ListingRootObservation? = nil,
         discoveryFailure: DiscoveryFailure? = nil) {
        self.discoveryPath = discoveryPath ?? canonicalPath.path
        self.agent = agent
        self.root = root.standardized
        self.canonicalPath = canonicalPath
        self.url = URL(fileURLWithPath: canonicalPath.path)
        self.format = format
        if let listedParentPath, let canonicalParent = TraceFileIO.parentPath(of: canonicalPath.path) {
            useCanonicalLeafParent = listedParentPath.utf8.elementsEqual(canonicalParent.utf8)
        }
        let storedParent = useCanonicalLeafParent ? nil : listedParentPath
        if storedParent != nil || observedRoot != nil || discoveryFailure != nil {
            discoveryStorage = DiscoveryStorage(listedParentPath: storedParent, observedRoot: observedRoot,
                failure: discoveryFailure)
        }
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agent == rhs.agent && lhs.root == rhs.root && lhs.canonicalPath == rhs.canonicalPath && lhs.format == rhs.format
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(agent); hasher.combine(root); hasher.combine(canonicalPath); hasher.combine(format)
    }
}

public struct IndexRecoveryWork: Sendable {
    public let filePaths: Set<String>
    public let reconciliationPaths: Set<String>

    public init(filePaths: Set<String> = [], reconciliationPaths: Set<String> = []) {
        self.filePaths = filePaths
        self.reconciliationPaths = reconciliationPaths
    }

    public var isEmpty: Bool { filePaths.isEmpty && reconciliationPaths.isEmpty }
}

public struct SourceFailureCounts: Equatable, Sendable {
    public let fileFailures: Int
    public let discoveryFailures: Int

    public init(fileFailures: Int = 0, discoveryFailures: Int = 0) {
        self.fileFailures = fileFailures
        self.discoveryFailures = discoveryFailures
    }
}

public struct SourceFingerprint: Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let size: Int64
    public let modificationNanoseconds: Int64
    public let headHash: Data
    public let headLength: Int

    public init(
        device: UInt64,
        inode: UInt64,
        size: Int64,
        modificationNanoseconds: Int64,
        headHash: Data,
        headLength: Int
    ) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modificationNanoseconds = modificationNanoseconds
        self.headHash = headHash
        self.headLength = headLength
    }
}

public enum LocatorKind: String, Codable, Sendable {
    case byteRange = "byte_range"
    case keyedRecord = "keyed_record"
}

public struct RecordLocator: Codable, Hashable, Sendable {
    public let kind: LocatorKind
    public let offset: Int64?
    public let length: Int64?
    public let key: String?

    public static func byteRange(offset: Int64, length: Int64, key: String? = nil) -> Self {
        .init(kind: .byteRange, offset: offset, length: length, key: key)
    }

    public static func keyed(_ key: String) -> Self {
        .init(kind: .keyedRecord, offset: nil, length: nil, key: key)
    }
}

public struct MessageSections: Codable, Equatable, Sendable {
    public var prose: String
    public var toolInvocation: String
    public var toolOutput: String
    public var reasoning: String
    public var hasNonTextContent: Bool

    public init(
        prose: String = "",
        toolInvocation: String = "",
        toolOutput: String = "",
        reasoning: String = "",
        hasNonTextContent: Bool = false
    ) {
        self.prose = prose
        self.toolInvocation = toolInvocation
        self.toolOutput = toolOutput
        self.reasoning = reasoning
        self.hasNonTextContent = hasNonTextContent
    }

    public func indexedText(for scope: IndexScope) -> String {
        switch scope {
        case .proseOnly:
            prose
        case .proseAndToolInvocations:
            [prose, toolInvocation].filter { !$0.isEmpty }.joined(separator: "\n")
        case .everything:
            [prose, toolInvocation, toolOutput].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    public var flags: Int {
        (prose.isEmpty ? 0 : 1)
            | (toolInvocation.isEmpty && toolOutput.isEmpty ? 0 : 2)
            | (reasoning.isEmpty ? 0 : 4)
            | (hasNonTextContent ? 8 : 0)
    }

    public var preferredPreview: String {
        if !prose.isEmpty { return prose }
        if !toolInvocation.isEmpty { return toolInvocation }
        if !toolOutput.isEmpty { return toolOutput }
        return reasoning
    }

    private enum CodingKeys: String, CodingKey {
        case prose, toolInvocation, toolOutput, reasoning, hasNonTextContent
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        prose = try container.decodeIfPresent(String.self, forKey: .prose) ?? ""
        toolInvocation = try container.decodeIfPresent(String.self, forKey: .toolInvocation) ?? ""
        toolOutput = try container.decodeIfPresent(String.self, forKey: .toolOutput) ?? ""
        reasoning = try container.decodeIfPresent(String.self, forKey: .reasoning) ?? ""
        hasNonTextContent = try container.decodeIfPresent(Bool.self, forKey: .hasNonTextContent) ?? false
    }
}

public struct ParsedMessage: Sendable {
    public let sourceKey: String
    public let externalID: String?
    public let sessionExternalID: String
    public let cwd: String
    public let timestampMilliseconds: Int64
    public let role: MessageRole
    public let sections: MessageSections
    public let locator: RecordLocator
    public let model: String?
    public let isSidechain: Bool
    public let hasError: Bool
    public let toolName: String?
    public let usage: UsageObservation?

    public init(
        sourceKey: String,
        externalID: String?,
        sessionExternalID: String,
        cwd: String,
        timestampMilliseconds: Int64,
        role: MessageRole,
        sections: MessageSections,
        locator: RecordLocator,
        model: String? = nil,
        isSidechain: Bool = false,
        hasError: Bool = false,
        toolName: String? = nil,
        usage: UsageObservation? = nil
    ) {
        self.sourceKey = sourceKey
        self.externalID = externalID
        self.sessionExternalID = sessionExternalID
        self.cwd = cwd
        self.timestampMilliseconds = timestampMilliseconds
        self.role = role
        self.sections = sections
        self.locator = locator
        self.model = model
        self.isSidechain = isSidechain
        self.hasError = hasError
        self.toolName = toolName
        self.usage = usage
    }
}

public struct UsageObservation: Codable, Equatable, Sendable {
    public let dedupeKey: String
    public let model: String
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let cacheWriteTokens: Int64?
    public let cacheReadTokens: Int64?
    public let reasoningTokens: Int64?

    public init(
        dedupeKey: String,
        model: String,
        inputTokens: Int64? = nil,
        outputTokens: Int64? = nil,
        cacheWriteTokens: Int64? = nil,
        cacheReadTokens: Int64? = nil,
        reasoningTokens: Int64? = nil
    ) {
        self.dedupeKey = dedupeKey
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cacheReadTokens = cacheReadTokens
        self.reasoningTokens = reasoningTokens
    }
}

public enum SessionEventKind: String, Sendable {
    case failed
    case aborted
}

public struct ParsedSessionEvent: Sendable {
    public let sourceKey: String
    public let sessionExternalID: String
    public let cwd: String
    public let timestampMilliseconds: Int64
    public let kind: SessionEventKind
    public var detail: String? = nil
    public var locator: RecordLocator? = nil
}

public struct ParsedUsageRecord: Sendable {
    public let sourceKey: String
    public let sessionExternalID: String
    public let cwd: String
    public let timestampMilliseconds: Int64
    public let isSidechain: Bool
    public let usage: UsageObservation
}

/// Context at the last committed byte boundary. The fallback stays fixed across appends.
public struct SourceReadContext: Sendable {
    public var sessionID: String?
    public var fallbackTimestampMilliseconds: Int64
    public var lastValidTimestampMilliseconds: Int64?

    public init(sessionID: String? = nil, fallbackTimestampMilliseconds: Int64,
                lastValidTimestampMilliseconds: Int64? = nil) {
        self.sessionID = sessionID
        self.fallbackTimestampMilliseconds = fallbackTimestampMilliseconds
        self.lastValidTimestampMilliseconds = lastValidTimestampMilliseconds
    }

    var timestampMilliseconds: Int64 {
        lastValidTimestampMilliseconds ?? fallbackTimestampMilliseconds
    }

    mutating func observeTimestamp(_ value: Any?) -> ParsedRecord? {
        guard let timestamp = JSONHelpers.explicitTimestampMilliseconds(value) else { return nil }
        lastValidTimestampMilliseconds = timestamp
        return .timestampContext(timestamp)
    }
}

public enum ParsedRecord: Sendable {
    case message(ParsedMessage)
    case usage(ParsedUsageRecord)
    case event(ParsedSessionEvent)
    case sessionContext(String)
    /// An explicit valid timestamp, including one on an otherwise ignored record.
    case timestampContext(Int64)
    case checkpoint(Int64)
}

public struct HydratedMessage: Sendable {
    public let role: MessageRole
    public let sections: MessageSections
    public let toolName: String?
    public let hasError: Bool
}

public struct ParseDiagnostic: Codable, Identifiable, Sendable {
    public let id: UUID
    public let agent: AgentKind
    public let path: String
    public let offset: Int64?
    public let message: String
    public let timestamp: Date

    public init(agent: AgentKind, path: String, offset: Int64?, message: String) {
        self.id = UUID()
        self.agent = agent
        self.path = path
        self.offset = offset
        self.message = message
        self.timestamp = Date()
    }
}

public enum SearchSort: String, Codable, CaseIterable, Sendable {
    case recency
    case relevance
}

public struct SearchFilters: Equatable, Sendable {
    public var agents: Set<AgentKind>
    public var projectCanonicalKey: String?
    public var fromMilliseconds: Int64?
    public var toMilliseconds: Int64?
    public var errorsOnly: Bool

    public init(
        agents: Set<AgentKind> = [],
        projectCanonicalKey: String? = nil,
        fromMilliseconds: Int64? = nil,
        toMilliseconds: Int64? = nil,
        errorsOnly: Bool = false
    ) {
        self.agents = agents
        self.projectCanonicalKey = projectCanonicalKey
        self.fromMilliseconds = fromMilliseconds
        self.toMilliseconds = toMilliseconds
        self.errorsOnly = errorsOnly
    }
}

public struct SearchCursor: Codable, Hashable, Sendable {
    public let rowID: Int64
    public let rank: Double?
    public let timestampMilliseconds: Int64?

    public init(rowID: Int64, rank: Double?, timestampMilliseconds: Int64? = nil) {
        self.rowID = rowID
        self.rank = rank
        self.timestampMilliseconds = timestampMilliseconds
    }
}

/// Identity of one committed content generation. Row IDs are valid only
/// within this generation, including when a reset later fails checkpointing.
public struct IndexContentGeneration: Hashable, Codable, Sendable {
    let value: String
    var databaseFamily: String { String(value.split(separator: ":").first ?? "") }
    func advanced() -> Self {
        .init(value: (databaseFamily.isEmpty ? UUID().uuidString : databaseFamily) + ":" + UUID().uuidString)
    }
    public func belongsToSameDatabase(as other: Self) -> Bool {
        databaseFamily == other.databaseFamily
    }
}

public struct SearchResult: Identifiable, Sendable {
    public let id: Int64
    public let sessionID: Int64
    public let projectID: Int64
    public let projectCanonicalKey: String
    public let projectName: String
    public let sessionTitle: String
    public var sessionHasPlan: Bool = false
    public let agent: AgentKind
    public let role: MessageRole
    public let timestampMilliseconds: Int64
    public let prefix: String
    public let sourcePath: String
    public let rank: Double?
    public var contentGeneration: IndexContentGeneration? = nil
    public var navigationReference: SessionNavigationReference? = nil
}

public struct SearchPage: Sendable {
    public let results: [SearchResult]
    public let nextCursor: SearchCursor?
    public var contentGeneration: IndexContentGeneration? = nil

    public func uniqueResults(excluding existingIDs: Set<Int64>) -> [SearchResult] {
        var seen = existingIDs
        return results.filter { seen.insert($0.id).inserted }
    }
}

public struct ProjectSummary: Identifiable, Sendable {
    public let id: Int64
    public let canonicalKey: String
    public let displayName: String
    public let rootPath: String
    public let sessionCount: Int
    public let lastActivityMilliseconds: Int64
}

public struct SessionCursor: Hashable, Sendable {
    public let projectCanonicalKey: String?
    public let lastActivityMilliseconds: Int64
    public let sessionID: Int64

    public init(projectCanonicalKey: String?, lastActivityMilliseconds: Int64, sessionID: Int64) {
        self.projectCanonicalKey = projectCanonicalKey
        self.lastActivityMilliseconds = lastActivityMilliseconds
        self.sessionID = sessionID
    }
}

public struct SessionPage: Sendable {
    public let sessions: [SessionSummary]
    public let totalCount: Int
    public let nextCursor: SessionCursor?
    public var contentGeneration: IndexContentGeneration? = nil
}

public struct SessionListSnapshot: Sendable {
    public let sessions: [SessionSummary]
    public let totalCount: Int
    public let nextCursor: SessionCursor?
    public let pageCount: Int
    public var contentGeneration: IndexContentGeneration? = nil
}

public struct SidebarSnapshot: Sendable {
    public let projects: [ProjectSummary]
    public let recentSessions: [SessionSummary]
    public let sessionList: SessionListSnapshot
    public var contentGeneration: IndexContentGeneration? = nil
}

/// One logical anchor in a generation-fenced capture. Multiple requests may
/// identify the same session, for example its bookmark and a search target.
public struct NavigationCaptureRequest: Sendable {
    public let sessionID: Int64
    public let anchorMessageID: Int64?
    public let expectedReference: SessionNavigationReference?
    public let stableAnchor: SessionNavigationReference?
    /// Numeric fallback is eligible only in this exact content generation.
    public let anchorGeneration: IndexContentGeneration?
    public init(sessionID: Int64, anchorMessageID: Int64? = nil,
                expectedReference: SessionNavigationReference? = nil,
                stableAnchor: SessionNavigationReference? = nil,
                anchorGeneration: IndexContentGeneration? = nil) {
        self.sessionID = sessionID; self.anchorMessageID = anchorMessageID
        self.expectedReference = expectedReference; self.stableAnchor = stableAnchor
        self.anchorGeneration = anchorGeneration
    }
}

/// Immutable compressed radix nodes. A common path prefix is one edge rather
/// than one heap object and dictionary per UTF-8 byte.
private struct NavigationRank: Comparable, Sendable {
    let admission: UInt64
    var execution: UInt64 = 0
    static func < (a: Self, b: Self) -> Bool {
        a.admission == b.admission ? a.execution < b.execution : a.admission < b.admission
    }
}
private struct NavigationFact: Sendable { let rank: NavigationRank; let covered: Bool }
private final class NavigationScopeIndex: Sendable {
    let segment: [UInt8]
    let value: NavigationFact?
    let children: [UInt8: NavigationScopeIndex]
    let maximum: NavigationRank?
    let minimumAdmission: UInt64?
    let hasUncovered: Bool
    let counts: (nodes: Int, facts: Int)
    init(segment: [UInt8] = [], value: NavigationFact? = nil, children: [UInt8: NavigationScopeIndex] = [:]) {
        self.segment = segment; self.value = value; self.children = children
        maximum = ([value?.rank].compactMap { $0 } + children.values.compactMap(\.maximum)).max()
        minimumAdmission = ([value?.rank.admission].compactMap { $0 } + children.values.compactMap(\.minimumAdmission)).min()
        hasUncovered = value?.covered == false || children.values.contains { $0.hasUncovered }
        counts = (1 + children.values.reduce(0) { $0 + $1.counts.nodes },
            (value == nil ? 0 : 1) + children.values.reduce(0) { $0 + $1.counts.facts })
    }
    private static func node(_ segment: [UInt8], _ value: NavigationFact?, _ children: [UInt8: NavigationScopeIndex]) -> NavigationScopeIndex {
        if value == nil, children.count == 1, let child = children.values.first {
            return .init(segment: segment + child.segment, value: child.value, children: child.children)
        }
        return .init(segment: segment, value: value, children: children)
    }
    func visit(_ prefix: [UInt8] = [], _ body: ([UInt8], NavigationFact) -> Void) {
        let path = prefix + segment
        if let value { body(path, value) }
        for child in children.values { child.visit(path, body) }
    }
    func latest(_ key: [UInt8]) -> NavigationFact? {
        var node = self, position = 0, result: NavigationFact?
        while key.count - position >= node.segment.count,
              key[position..<(position + node.segment.count)].elementsEqual(node.segment) {
            position += node.segment.count
            if let value = node.value, result.map({ $0.rank <= value.rank }) ?? true { result = value }
            guard position < key.count, let next = node.children[key[position]] else { break }
            node = next
        }
        return result
    }
    private func subtree(_ key: [UInt8]) -> NavigationScopeIndex? {
        var node = self, position = 0
        while true {
            let count = min(key.count - position, node.segment.count)
            guard key[position..<(position + count)].elementsEqual(node.segment.prefix(count)) else { return nil }
            position += count
            if position == key.count { return node }
            guard count == node.segment.count, let next = node.children[key[position]] else { return nil }
            node = next
        }
    }
    func maximumIntersecting(_ key: [UInt8]) -> NavigationRank? {
        [latest(key)?.rank, subtree(key)?.maximum].compactMap { $0 }.max()
    }
    func fullyCovered(_ key: [UInt8], through admission: UInt64) -> Bool {
        guard let inherited = latest(key), inherited.covered, inherited.rank.admission >= admission else { return false }
        guard let child = subtree(key) else { return true }
        return !child.hasUncovered && (child.minimumAdmission.map { $0 >= admission } ?? true)
    }
    private func retaining(after rank: NavigationRank) -> NavigationScopeIndex? {
        guard maximum.map({ $0 > rank }) == true else { return nil }
        return Self.node(segment, value.flatMap { $0.rank > rank ? $0 : nil },
            children.compactMapValues { $0.retaining(after: rank) })
    }
    func setting(_ key: [UInt8], _ fact: NavigationFact, at position: Int = 0) -> NavigationScopeIndex {
        if position == 0, let inherited = latest(key) {
            if inherited.rank > fact.rank { return self }
            if inherited.rank == fact.rank, inherited.covered == fact.covered,
               subtree(key)?.hasUncovered != true { return self }
        }
        var shared = 0
        while shared < segment.count, position + shared < key.count, segment[shared] == key[position + shared] { shared += 1 }
        if shared < segment.count {
            let old = Self.node(Array(segment.dropFirst(shared)), value, children)
            var branches: [UInt8: NavigationScopeIndex] = [old.segment[0]: old]
            let remainder = Array(key.dropFirst(position + shared))
            if remainder.isEmpty { return Self.node(Array(segment.prefix(shared)), fact, branches.compactMapValues { $0.retaining(after: fact.rank) }) }
            branches[remainder[0]] = .init(segment: remainder, value: fact)
            return Self.node(Array(segment.prefix(shared)), nil, branches)
        }
        let position = position + shared
        if position == key.count {
            if let value, value.rank > fact.rank { return self }
            return Self.node(segment, fact, children.compactMapValues { $0.retaining(after: fact.rank) })
        }
        var branches = children
        let byte = key[position]
        if let child = branches[byte] { branches[byte] = child.setting(key, fact, at: position) }
        else { branches[byte] = .init(segment: Array(key.dropFirst(position)), value: fact) }
        return Self.node(segment, value, branches)
    }

}

private func navigationAbsoluteKey(_ comparisonKey: String) -> [UInt8] {
    Array((comparisonKey == "/" ? "/" : comparisonKey + "/").utf8)
}

/// Accepted source coverage. Old snapshots remain immutable while incremental
/// merges copy only affected scope prefixes, not the retained file dictionary.
public struct IndexNavigationCoverage: Sendable {
    struct Fact: Sendable { let order: UInt64; let covered: Bool }
    struct Region: Sendable {
        let root: SourceRoot
        let context: SourceRootPathContext
        var facts: [RootRelativeScope: Fact]
    }
    private struct IndexedRegion: Sendable {
        let root: SourceRoot
        let context: SourceRootPathContext
        var index: NavigationScopeIndex
    }
    public let contentGeneration: IndexContentGeneration
    public let scope: IndexScope
    let performedFullScan: Bool
    private var order: UInt64 = 0
    // Only a freshly-produced value retains its delta. A merged cache holds the
    // persistent index, with no accumulated full-file dictionary to filter.
    private var delta: [String: IndexedRegion]
    private var regions: [String: IndexedRegion] = [:]
    init(contentGeneration: IndexContentGeneration, scope: IndexScope, regions: [Region], performedFullScan: Bool = false) {
        self.contentGeneration = contentGeneration; self.scope = scope; self.performedFullScan = performedFullScan; delta = [:]
        for region in regions {
            self.regions[region.root.id] = .init(root: region.root, context: region.context,
                index: Self.applying(region.facts, to: .init(), order: 0))
        }
        delta = self.regions
    }
    private static func key(_ relative: RootRelativeScope) -> [UInt8] {
        Array((relative.isRoot ? "" : relative.comparisonKey + "/").utf8)
    }
    private static func applying(_ facts: [RootRelativeScope: Fact], to original: NavigationScopeIndex,
                                 order: UInt64) -> NavigationScopeIndex {
        var index = original
        for (path, fact) in facts.sorted(by: { $0.key.components.count < $1.key.components.count }) {
            index = index.setting(key(path), .init(rank: .init(admission: order), covered: fact.covered))
        }
        return index
    }
    public func covers(_ reference: SessionNavigationReference) -> Bool {
        guard let region = regions[reference.agent + ":" + reference.root] else { return false }
        let relative = region.root.navigationScope(forStoredPath: reference.path, in: region.context)
        return region.index.latest(Self.key(relative))?.covered == true
    }
    fileprivate func absoluteKey(_ reference: SessionNavigationReference) -> [UInt8]? {
        guard let region = regions[reference.agent + ":" + reference.root] else { return nil }
        let relative = region.root.navigationScope(forStoredPath: reference.path, in: region.context)
        return Self.absoluteKey(Self.key(relative), in: region.context)
    }
    public func merging(_ newer: Self) -> Self {
        guard contentGeneration == newer.contentGeneration, scope == newer.scope else { return newer }
        var result = self; result.order &+= 1; result.delta = [:]
        for (id, region) in newer.delta {
            let old = result.regions[id]
            var index = old?.context == region.context ? old!.index : .init()
            region.index.visit { key, fact in
                index = index.setting(key, .init(rank: .init(admission: result.order), covered: fact.covered))
            }
            result.regions[id] = .init(root: region.root, context: region.context, index: index)
        }
        // Public callers may combine previously merged values too. Traverse only
        // that supplied value when it has no producer delta.
        if newer.delta.isEmpty {
            let offset = result.order
            for (id, incoming) in newer.regions {
                var index = result.regions[id].flatMap { $0.context == incoming.context ? $0.index : nil } ?? .init()
                var facts: [([UInt8], NavigationFact)] = []
                incoming.index.visit { facts.append(($0, $1)) }
                for (key, fact) in facts.sorted(by: { $0.1.rank < $1.1.rank }) {
                    index = index.setting(key, .init(rank: .init(admission: offset + fact.rank.admission), covered: fact.covered))
                }
                result.regions[id] = .init(root: incoming.root, context: incoming.context, index: index)
            }
            result.order += newer.order
        }
        return result
    }
    // Source identity precedes the canonical path. Providers and configured
    // aliases may scan the same directory without sharing observation authority.
    private static func sourcePrefix(_ id: String) -> [UInt8] { [0] + Array(id.utf8) + [0] }
    private static func absoluteKey(_ relative: [UInt8], in context: SourceRootPathContext) -> [UInt8] {
        // The root and a root-owned external target can have different policies.
        navigationAbsoluteKey(context.scanPath.comparisonKey) + relative
    }
    fileprivate var sourceRoots: [String: [UInt8]] {
        regions.mapValues { Self.absoluteKey([], in: $0.context) }
    }
    fileprivate func qualifiedKey(_ reference: SessionNavigationReference) -> [UInt8]? {
        absoluteKey(reference).map { Self.sourcePrefix(reference.agent + ":" + reference.root) + $0 }
    }
    fileprivate static func qualifying(_ key: [UInt8], roots: [String: [UInt8]]) -> [[UInt8]] {
        if key.first == 0 {
            return roots.keys.contains { key.starts(with: sourcePrefix($0)) } ? [key] : []
        }
        return roots.compactMap { id, root in
            if key.starts(with: root) { return sourcePrefix(id) + key }
            if root.starts(with: key) { return sourcePrefix(id) + root }
            return nil
        }
    }
    fileprivate func observationIndex(admission: UInt64, execution: UInt64) -> NavigationScopeIndex {
        var result = NavigationScopeIndex()
        for (id, region) in delta {
            let base = Self.sourcePrefix(id) + Self.absoluteKey([], in: region.context)
            region.index.visit { key, fact in
                result = result.setting(base + key, .init(rank: .init(admission: admission, execution: execution), covered: fact.covered))
            }
        }
        return result
    }
}

/// Prepared without filesystem access when canonical identities already exist.
/// Preparation creates no obligation; reserve makes it synchronously visible.
public struct IndexNavigationInputs: Sendable {
    fileprivate let index: NavigationScopeIndex
    fileprivate let fullScan: Bool
    public init(canonicalPaths: Set<TraceFileIO.CanonicalPath>,
                canonicalReconciliationPaths: Set<TraceFileIO.CanonicalPath>, fullScan: Bool = false) {
        var index = NavigationScopeIndex()
        let fact = NavigationFact(rank: .init(admission: 0), covered: false)
        if fullScan { index = index.setting([], fact) }
        for path in canonicalPaths.union(canonicalReconciliationPaths) {
            index = index.setting(navigationAbsoluteKey(path.comparisonKey), fact)
        }
        self.index = index; self.fullScan = fullScan
    }
    fileprivate init(index: NavigationScopeIndex, fullScan: Bool) { self.index = index; self.fullScan = fullScan }
}

/// An immutable sequence treap makes admission and removal logarithmic without
/// copying a corpus-sized dictionary while readers hold a snapshot.
private final class NavigationAdmissions: Sendable {
    let sequence: UInt64, priority: UInt64
    let inputs: IndexNavigationInputs
    let left: NavigationAdmissions?, right: NavigationAdmissions?
    init(_ sequence: UInt64, _ inputs: IndexNavigationInputs, _ left: NavigationAdmissions? = nil, _ right: NavigationAdmissions? = nil) {
        self.sequence = sequence; self.inputs = inputs; self.left = left; self.right = right
        var hash = sequence &+ 0x9e3779b97f4a7c15
        hash = (hash ^ (hash >> 30)) &* 0xbf58476d1ce4e5b9
        hash = (hash ^ (hash >> 27)) &* 0x94d049bb133111eb
        priority = hash ^ (hash >> 31)
    }
    static func merge(_ a: NavigationAdmissions?, _ b: NavigationAdmissions?) -> NavigationAdmissions? {
        guard let a else { return b }; guard let b else { return a }
        if a.priority > b.priority { return .init(a.sequence, a.inputs, a.left, merge(a.right, b)) }
        return .init(b.sequence, b.inputs, merge(a, b.left), b.right)
    }
    func split(after sequence: UInt64) -> (NavigationAdmissions?, NavigationAdmissions?) {
        if self.sequence <= sequence {
            let parts = right?.split(after: sequence) ?? (nil, nil)
            return (.init(self.sequence, inputs, left, parts.0), parts.1)
        }
        let parts = left?.split(after: sequence) ?? (nil, nil)
        return (parts.0, .init(self.sequence, inputs, parts.1, right))
    }
    func removing(_ sequence: UInt64) -> NavigationAdmissions? {
        if self.sequence == sequence { return Self.merge(left, right) }
        if sequence < self.sequence { return .init(self.sequence, inputs, left?.removing(sequence), right) }
        return .init(self.sequence, inputs, left, right?.removing(sequence))
    }
    func visit(_ body: (UInt64, IndexNavigationInputs) -> Void) { left?.visit(body); body(sequence, inputs); right?.visit(body) }
    func required(_ key: [UInt8]) -> UInt64? {
        if let newest = right?.required(key) { return newest }
        if inputs.index.latest(key) != nil { return sequence }
        return left?.required(key)
    }
}

/// Database-owned source obligations. Admission never takes the folding lock.
public final class IndexNavigationWorkLedger: Sendable {
    private struct State {
        var sequence: UInt64 = 0, execution: UInt64 = 0, revision: UInt64 = 0
        var pending: NavigationAdmissions?
        var observed = NavigationScopeIndex()
        var content: IndexContentGeneration?
        var scope: IndexScope?
        var contextExecution: UInt64 = 0
        var sourceRoots: [String: [UInt8]] = [:]
        var executions: Set<UInt64> = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    // Only background coverage builders take this lock. Main-actor admission,
    // absence queries and retirement take short state snapshots instead.
    private let folding = NSLock()
    #if DEBUG
    private let observationHook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    func setObservationHookForTesting(_ hook: (@Sendable () -> Void)?) { observationHook.withLock { $0 = hook } }
    #endif
    public init() {}
    public func reserve(canonicalPaths: Set<TraceFileIO.CanonicalPath>,
                        canonicalReconciliationPaths: Set<TraceFileIO.CanonicalPath>, fullScan: Bool = false) -> [IndexNavigationWork] {
        reserve(.init(canonicalPaths: canonicalPaths, canonicalReconciliationPaths: canonicalReconciliationPaths, fullScan: fullScan))
    }
    public func reserve(_ inputs: IndexNavigationInputs) -> [IndexNavigationWork] {
        guard inputs.index.maximum != nil else { return [] }
        return state.withLock { value in
            value.sequence &+= 1
            value.pending = NavigationAdmissions.merge(value.pending, .init(value.sequence, inputs))
            return [.init(ledger: self, sequence: value.sequence)]
        }
    }
    public func permitsAbsence(_ reference: SessionNavigationReference, coverage: IndexNavigationCoverage) -> Bool {
        guard coverage.covers(reference), let key = coverage.absoluteKey(reference),
              let qualified = coverage.qualifiedKey(reference) else { return false }
        let snapshot = state.withLock { ($0.pending, $0.observed, $0.content, $0.scope) }
        guard let needed = [snapshot.0?.required(key), snapshot.0?.required(qualified)].compactMap({ $0 }).max() else { return true }
        guard snapshot.2 == coverage.contentGeneration, snapshot.3 == coverage.scope,
              let paid = snapshot.1.latest(qualified), paid.covered else { return false }
        return paid.rank.admission >= needed
    }
    fileprivate func retire(_ sequence: UInt64) {
        let retired = state.withLock { value -> NavigationAdmissions? in
            let previous = value.pending
            value.pending = previous?.removing(sequence); value.revision &+= 1
            return previous
        }
        withExtendedLifetime(retired) {} // Large prepared deltas are released outside the ingress lock.
    }
    fileprivate func begin() -> UInt64 {
        state.withLock { value in value.execution &+= 1; value.executions.insert(value.execution); return value.execution }
    }
    fileprivate func finish(_ execution: UInt64) {
        state.withLock { $0.executions.remove(execution) }
        folding.lock(); defer { folding.unlock() }
        let snapshot = state.withLock { $0 }
        guard snapshot.executions.isEmpty else { return }
        let compact = Self.compact(snapshot.observed, pending: snapshot.pending, roots: snapshot.sourceRoots)
        state.withLock { value in
            if value.revision == snapshot.revision { value.observed = compact; value.revision &+= 1 }
        }
    }
    private static func compact(_ observed: NavigationScopeIndex, pending: NavigationAdmissions?, roots: [String: [UInt8]]) -> NavigationScopeIndex {
        var needed = NavigationScopeIndex()
        pending?.visit { admission, inputs in
            inputs.index.visit { key, _ in
                let qualified = key.isEmpty ? [key] : IndexNavigationCoverage.qualifying(key, roots: roots)
                for key in qualified { needed = needed.setting(key, .init(rank: .init(admission: admission), covered: false)) }
            }
        }
        var compact = NavigationScopeIndex()
        observed.visit { key, fact in
            guard let requirement = needed.maximumIntersecting(key) else { return }
            if fact.covered, let parent = compact.latest(key), parent.covered,
               parent.rank.admission >= requirement.admission { return }
            compact = compact.setting(key, fact)
        }
        return compact
    }
    fileprivate func observe(_ coverage: IndexNavigationCoverage, through sequence: UInt64, execution: UInt64) {
        folding.lock(); defer { folding.unlock() }
        let observations = coverage.observationIndex(admission: sequence, execution: execution)
        while true {
            let snapshot = state.withLock { $0 }
            let sameContext = snapshot.content == coverage.contentGeneration && snapshot.scope == coverage.scope
            guard sameContext || execution >= snapshot.contextExecution else { return }
            var observed = sameContext ? snapshot.observed : .init()
            // Every producer includes its complete configured roster, even
            // sources with no observations. Older executions cannot reinstall
            // a displaced roster or retain obsolete configured-root metadata.
            let roots = execution >= snapshot.contextExecution ? coverage.sourceRoots : snapshot.sourceRoots
            observations.visit { key, fact in
                if !IndexNavigationCoverage.qualifying(key, roots: roots).isEmpty {
                    observed = observed.setting(key, fact)
                }
            }
            var remaining: NavigationAdmissions?
            let captured = snapshot.sequence
            snapshot.pending?.visit { admission, inputs in
                // This execution cannot classify work admitted after its boundary.
                guard admission <= sequence else {
                    remaining = NavigationAdmissions.merge(remaining, .init(admission, inputs))
                    return
                }
                var required = NavigationScopeIndex()
                if inputs.fullScan, coverage.performedFullScan, admission <= sequence {
                    for key in IndexNavigationCoverage.qualifying([], roots: roots) where !observed.fullyCovered(key, through: admission) {
                        required = required.setting(key, .init(rank: .init(admission: admission), covered: false))
                    }
                } else {
                    inputs.index.visit { key, _ in
                        // A global reset requirement expands only after an actual
                        // full scan. Ordinary admissions qualify against every
                        // configured overlapping source, including empty regions.
                        let qualified = key.isEmpty ? [] : IndexNavigationCoverage.qualifying(key, roots: roots)
                        // An unmatched generic path is not evidence of source removal.
                        // Only a previously qualified identity can be retired by a roster.
                        if key.isEmpty || (qualified.isEmpty && key.first != 0) {
                            required = required.setting(key, .init(rank: .init(admission: admission), covered: false))
                        } else {
                            for key in qualified where !observed.fullyCovered(key, through: admission) {
                                required = required.setting(key, .init(rank: .init(admission: admission), covered: false))
                            }
                        }
                    }
                }
                if required.maximum != nil {
                    let expanded = inputs.fullScan && coverage.performedFullScan && admission <= sequence
                    remaining = NavigationAdmissions.merge(remaining, .init(admission, .init(index: required, fullScan: inputs.fullScan && !expanded)))
                }
            }
            // A paid leaf needs no retained history after older executions have
            // retired. Keep failure exceptions and facts needed by broad debt.
            if snapshot.executions.allSatisfy({ $0 >= execution }) {
                observed = Self.compact(observed, pending: remaining, roots: roots)
            }
            let folded = remaining, accepted = observed
            #if DEBUG
            observationHook.withLock { $0 }?()
            #endif
            let committed = state.withLock { value -> Bool in
                guard value.revision == snapshot.revision else { return false }
                let later = value.pending?.split(after: captured).1
                value.pending = NavigationAdmissions.merge(folded, later)
                value.observed = accepted; value.content = coverage.contentGeneration; value.scope = coverage.scope
                value.sourceRoots = roots
                value.contextExecution = max(value.contextExecution, execution); value.revision &+= 1
                return true
            }
            if committed { return }
        }
    }
    #if DEBUG
    public var countsForTesting: [String: Int] { retainedCounts }
    var retainedConfiguredSourcesForTesting: Int { state.withLock { $0.sourceRoots.count } }
    #endif
    #if TRACE_CHECKPOINT_BENCHMARK
    public var benchmarkCounts: [String: Int] { retainedCounts }
    #endif
    private var retainedCounts: [String: Int] {
        let snapshot = state.withLock { ($0.pending, $0.observed, $0.executions.count) }
        var required = 0, nodes = 0, receipts = 0
        snapshot.0?.visit { _, inputs in let count = inputs.index.counts; required += count.facts; nodes += count.nodes; receipts += 1 }
        let observed = snapshot.1.counts
        return ["requiredScopeFacts": required, "observedScopeFacts": observed.facts,
                "scopeNodes": nodes + observed.nodes, "pendingReceipts": receipts, "activeExecutions": snapshot.2]
    }
}
/// Opaque enrollment shared by every fragment of its original delivery.
public struct IndexNavigationWork: Sendable {
    fileprivate let ledger: IndexNavigationWorkLedger
    fileprivate let sequence: UInt64
    /// The owner may retire undelivered work or reset-only work returned before
    /// commitment. Accepted ordinary inputs retain their independent enrollment.
    public func retire() { ledger.retire(sequence) }
    public static func coalesced(_ inputs: [Self]) -> [Self] {
        var latest: [ObjectIdentifier: Self] = [:]
        for input in inputs {
            let key = ObjectIdentifier(input.ledger)
            if latest[key].map({ $0.sequence < input.sequence }) ?? true { latest[key] = input }
        }
        return Array(latest.values)
    }
    struct Execution: Sendable { let work: IndexNavigationWork; let sequence: UInt64 }
    static func begin(_ inputs: [Self]) -> [Execution] {
        coalesced(inputs).map { .init(work: $0, sequence: $0.ledger.begin()) }
    }
    static func observe(_ coverage: IndexNavigationCoverage, executions: [Execution]) {
        for execution in executions { execution.work.ledger.observe(coverage, through: execution.work.sequence, execution: execution.sequence) }
    }
    static func finish(_ executions: [Execution]) {
        for execution in executions { execution.work.ledger.finish(execution.sequence) }
    }
}

/// An opaque source identity used to restore navigation after row IDs change.
/// It is captured by IndexDatabase, never constructed from presentation text.
public struct SessionNavigationReference: Hashable, Codable, Sendable {
    let agent: String
    let root: String
    let path: String
    let externalSessionID: String
    let anchorSourceKey: String?
    let anchorExternalID: String?

    public func representsSameSession(as other: Self) -> Bool {
        agent == other.agent && root == other.root && path == other.path && externalSessionID == other.externalSessionID
    }
    public func anchored(at identity: MessageNavigationIdentity) -> Self {
        .init(agent: agent, root: root, path: path, externalSessionID: externalSessionID,
            anchorSourceKey: identity.sourceKey, anchorExternalID: identity.externalID)
    }

    public func preservingAnchor(from reference: Self) -> Self {
        let anchored = anchorSourceKey != nil || anchorExternalID != nil
        return .init(agent: agent, root: root, path: path, externalSessionID: externalSessionID,
            anchorSourceKey: anchored ? anchorSourceKey : reference.anchorSourceKey,
            anchorExternalID: anchored ? anchorExternalID : reference.anchorExternalID)
    }

    /// Match with the same precedence as database resolution: an external ID
    /// owns the anchor even if a rewrite changed its source offset.
    public func matchesAnchor(_ identity: MessageNavigationIdentity) -> Bool {
        if let external = anchorExternalID { return identity.externalID == external }
        if let key = anchorSourceKey { return identity.sourceKey == key }
        return false
    }

    public var hasStableAnchor: Bool { anchorSourceKey != nil || anchorExternalID != nil }

    public var unanchored: Self {
        .init(agent: agent, root: root, path: path, externalSessionID: externalSessionID,
            anchorSourceKey: nil, anchorExternalID: nil)
    }


}

public struct MessageNavigationIdentity: Hashable, Sendable {
    let sourceKey: String
    let externalID: String?
}

public struct SessionSummary: Identifiable, Sendable {
    public let id: Int64
    public let projectID: Int64
    public let projectCanonicalKey: String
    public let agent: AgentKind
    public let title: String
    public var hasPlan: Bool = false
    public let startedAtMilliseconds: Int64
    public let lastActivityMilliseconds: Int64
    public let messageCount: Int
    public let hadError: Bool
    public let sourcePath: String
    public var sourceGeneration: Int64 = 0
    public var errorRevision: Int64 = 0
    public var contentGeneration: IndexContentGeneration? = nil
    public var navigationReference: SessionNavigationReference? = nil

    public var transcriptIdentity: SessionTranscriptIdentity { .init(self) }
}

/// Identifies the source contents backing a transcript, independently of its
/// growing row count and display metadata.
public struct SessionTranscriptIdentity: Equatable, Sendable {
    public let contentGeneration: IndexContentGeneration?
    public let sessionID: Int64
    public let sourceGeneration: Int64
    public let sourcePath: String

    public init(_ session: SessionSummary) {
        contentGeneration = session.contentGeneration
        sessionID = session.id
        sourceGeneration = session.sourceGeneration
        sourcePath = session.sourcePath
    }
}

/// Metadata and rows read from one database snapshot. Nil rows mean that the
/// caller's known generation, source path, and row count are still current.
public struct SessionTranscriptSnapshot: Sendable {
    /// Increasing read order within the IndexDatabase instance that produced this snapshot.
    public let readRevision: UInt64
    public let session: SessionSummary?
    public let messages: [MessageSummary]?
    public var contentGeneration: IndexContentGeneration? = nil
}

public struct MessageSummary: Identifiable, Sendable {
    public let id: Int64
    public let role: MessageRole
    public let timestampMilliseconds: Int64
    public let prefix: String
    public let toolSummary: String?
    public let characterCount: Int
    public let hasError: Bool
    public let sourcePath: String
    public let sourceFormat: SourceFormat
    public let locator: RecordLocator
    public var sectionFlags: Int? = nil
    public var navigationIdentity: MessageNavigationIdentity? = nil
}

public struct SourceHealth: Identifiable, Sendable {
    public let id: String
    public let agent: AgentKind
    public let rootPath: String
    public let fileCount: Int
    public let earliestSessionMilliseconds: Int64?
    public let lastScanMilliseconds: Int64?
    public let error: String?
}

public struct UsageRollup: Identifiable, Sendable {
    public var id: String { "\(day):\(projectID):\(model):\(isSidechain)" }
    public let day: String
    public let projectID: Int64
    public let projectName: String
    public let model: String
    public let isSidechain: Bool
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheWriteTokens: Int64
    public let cacheReadTokens: Int64
    public let reasoningTokens: Int64

    public init(
        day: String,
        projectID: Int64,
        projectName: String,
        model: String,
        isSidechain: Bool,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheWriteTokens: Int64,
        cacheReadTokens: Int64,
        reasoningTokens: Int64
    ) {
        self.day = day
        self.projectID = projectID
        self.projectName = projectName
        self.model = model
        self.isSidechain = isSidechain
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cacheReadTokens = cacheReadTokens
        self.reasoningTokens = reasoningTokens
    }
}

public struct IndexStatistics: Sendable {
    public let sourceFileCount: Int
    public let projectCount: Int
    public let sessionCount: Int
    public let messageCount: Int
    public let databaseBytes: Int64
}

public enum CostRange: String, CaseIterable, Sendable, Identifiable {
    case sevenDays
    case thirtyDays
    case yearToDate
    case allTime
    case custom

    public var id: String { rawValue }
}

public struct SessionFailure: Sendable, Identifiable {
    public var id: String { "\(timestampMilliseconds):\(kind):\(detail)" }
    public let timestampMilliseconds: Int64
    public let kind: String
    public let toolName: String?
    public let detail: String
    public let locator: RecordLocator?
}

public struct TranscriptVisibility: Hashable, Sendable {
    public var tools: Bool
    public var system: Bool
    public var reasoning: Bool

    public init(tools: Bool = true, system: Bool = true, reasoning: Bool = true) {
        self.tools = tools
        self.system = system
        self.reasoning = reasoning
    }

    public func includes(role: MessageRole) -> Bool {
        switch role {
        case .system: system
        case .reasoning: reasoning
        case .toolUse, .toolResult: tools
        default: true
        }
    }

    public func includes(_ message: MessageSummary) -> Bool {
        if message.hasError { return true }
        // System is a record category; section switches also apply inside it.
        if !includes(role: message.role) { return false }
        if let flags = message.sectionFlags {
            if flags == 0 { return false }
            let includesAttachment = flags & 8 != 0 && includes(role: message.role)
            return flags & 1 != 0 || (tools && flags & 2 != 0) || (reasoning && flags & 4 != 0) || includesAttachment
        }
        return includes(role: message.role)
    }

    public func text(_ message: HydratedMessage, expandedReasoning: Bool) -> String {
        guard message.role != .system || system else { return "" }
        var sections = [message.sections.prose]
        if tools { sections += [message.sections.toolInvocation, message.sections.toolOutput] }
        if reasoning && expandedReasoning { sections.append(message.sections.reasoning) }
        return sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

#if TRACE_CHECKPOINT_BENCHMARK
extension IndexNavigationCoverage {
    public static func benchmarkFixture(generation: IndexContentGeneration, names: [String], covered: Bool) -> Self {
        let root = SourceRoot(agent: .claudeCode, url: URL(fileURLWithPath: "/tmp/navigation-cache"))
        let context = root.mappingContext
        let facts = Dictionary(uniqueKeysWithValues: names.map {
            (RootRelativeScope(components: $0.isEmpty ? [] : [$0], caseSensitive: context.scanPath.isCaseSensitive), Fact(order: 0, covered: covered))
        })
        return .init(contentGeneration: generation, scope: .proseOnly, regions: [Region(root: root, context: context, facts: facts)])
    }
    public static func benchmarkSharedFixture(generation: IndexContentGeneration, names: [String], covered: Bool) -> Self {
        let roots = [AgentKind.claudeCode, .codex].map { SourceRoot(agent: $0, url: URL(fileURLWithPath: "/tmp/navigation-cache")) }
        let regions = roots.map { root in
            let context = root.mappingContext
            let facts = Dictionary(uniqueKeysWithValues: names.map {
                (RootRelativeScope(components: $0.isEmpty ? [] : [$0], caseSensitive: context.scanPath.isCaseSensitive), Fact(order: 0, covered: covered))
            })
            return Region(root: root, context: context, facts: facts)
        }
        return .init(contentGeneration: generation, scope: .proseOnly, regions: regions)
    }
    public func benchmarkReferences(_ name: String) -> [SessionNavigationReference] {
        regions.values.map { region in
            .init(agent: region.root.agent.rawValue, root: region.root.url.path,
                path: region.context.scanPath.path + "/" + name, externalSessionID: "fixture", anchorSourceKey: nil, anchorExternalID: nil)
        }
    }
    public func benchmarkCovers(_ name: String) -> Bool {
        guard let region = regions.values.first else { return false }
        return covers(.init(agent: region.root.agent.rawValue, root: region.root.url.path,
            path: region.context.scanPath.path + "/" + name, externalSessionID: "fixture", anchorSourceKey: nil, anchorExternalID: nil))
    }
}
#endif

#if TRACE_CHECKPOINT_BENCHMARK
// TRACE_NAVIGATION_LEDGER_WORKLOAD_V2
extension IndexNavigationWorkLedger {
    public func benchmarkAdmission(_ paths: Set<TraceFileIO.CanonicalPath>) -> @Sendable () -> [IndexNavigationWork] {
        let inputs = IndexNavigationInputs(canonicalPaths: paths, canonicalReconciliationPaths: [])
        return { self.reserve(inputs) }
    }
    public func benchmarkObserve(_ coverage: IndexNavigationCoverage, work: [IndexNavigationWork]) {
        let executions = IndexNavigationWork.begin(work)
        let stamp = CheckpointAcceptanceBenchmark.begin()
        IndexNavigationWork.observe(coverage, executions: executions)
        IndexNavigationWork.finish(executions)
        CheckpointAcceptanceBenchmark.end(stamp)
    }
}
extension IndexNavigationCoverage {
    public func benchmarkReference(_ name: String) -> SessionNavigationReference {
        let region = regions.values.first!
        return .init(agent: region.root.agent.rawValue, root: region.root.url.path,
            path: region.context.scanPath.path + "/" + name, externalSessionID: "fixture", anchorSourceKey: nil, anchorExternalID: nil)
    }
}
#endif
