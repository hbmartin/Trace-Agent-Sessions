import CryptoKit
import Darwin
import Foundation
import os

public enum TraceFileIO {
    /// Uses the same filename classification as source discovery, including for
    /// deleted files that cannot be looked up on disk.
    public static func isSessionTranscript(_ url: URL, agent: AgentKind) -> Bool {
        sourceFormat(for: url, agent: agent) != nil
    }

    private struct VolumeCaseSensitivityCache {
        var values: [String: Bool] = [:]
        var probeCounts: [String: Int] = [:]
    }

    private static let volumeCaseSensitivity = OSAllocatedUnfairLock(
        initialState: VolumeCaseSensitivityCache()
    )

    public struct CanonicalPath: Hashable, Sendable {
        public let path: String
        public let comparisonKey: String
        let isCaseSensitive: Bool

        public func contains(_ other: CanonicalPath) -> Bool {
            if comparisonKey == other.comparisonKey { return true }
            let prefix = comparisonKey == "/" || comparisonKey.hasSuffix("/")
                ? comparisonKey
                : comparisonKey + "/"
            return other.comparisonKey.hasPrefix(prefix)
        }

        public func intersects(_ other: CanonicalPath) -> Bool {
            contains(other) || other.contains(self)
        }

        /// Containment under one case rule. Keys from different volumes can disagree,
        /// such as a target re-resolved on the boot volume after a case-sensitive
        /// volume is ejected. String comparison already treats NFC and NFD spellings as equal.
        func contains(_ other: CanonicalPath, caseSensitive: Bool) -> Bool {
            func key(_ path: CanonicalPath) -> String {
                path.isCaseSensitive == caseSensitive
                    ? path.comparisonKey
                    : TraceFileIO.comparisonKey(path.path, caseSensitive: caseSensitive)
            }
            let base = key(self), candidate = key(other)
            if base == candidate { return true }
            return candidate.hasPrefix(base == "/" || base.hasSuffix("/") ? base : base + "/")
        }
    }

    /// Observed leaf identity with only its parent resolved. This is distinct
    /// from the canonical target and cannot be used as an ingestion identity.
    public struct FileLocation: Sendable {
        private let path: String
        fileprivate init(path: String) { self.path = path }
        public func isWithin(_ root: CanonicalPath) -> Bool {
            let key = comparisonKey(path, caseSensitive: root.isCaseSensitive)
            let prefix = root.comparisonKey == "/" ? "/" : root.comparisonKey + "/"
            return key == root.comparisonKey || key.hasPrefix(prefix)
        }
        public func matchesCanonicalPath(_ target: CanonicalPath) -> Bool {
            comparisonKey(path, caseSensitive: target.isCaseSensitive) == target.comparisonKey
        }
    }

    /// Batch-local parent resolution, performed on the preparation executor.
    public struct FileLocationResolver: Sendable {
        private var parents: [String: CanonicalPath] = [:]
        public init() {}
        public mutating func location(_ rawPath: String) -> FileLocation {
            let url = URL(fileURLWithPath: rawPath).standardizedFileURL
            let parent = url.deletingLastPathComponent().path
            let canonical = parents[parent] ?? canonicalPath(parent)
            parents[parent] = canonical
            return .init(path: URL(fileURLWithPath: canonical.path).appendingPathComponent(url.lastPathComponent).path)
        }
    }

    public static func canonicalPath(_ rawPath: String) -> CanonicalPath {
        resolvedPath(rawPath)
    }

    /// The non-following regular-leaf check avoids a redundant target lookup during discovery.
    /// Canonical file resolution supplies the ingestion path. It carries no listing evidence.
    static func resolvedPath(_ rawPath: String, checkingRegularLeaf: Bool = false,
                             beforeResolvingAncestorForTesting: (() -> Void)? = nil) -> CanonicalPath {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        var ancestor = standardized
        var missingComponents: [String] = []
        var status = stat()
        let foundRegularLeaf = checkingRegularLeaf && lstat(standardized.path, &status) == 0
            && status.st_mode & S_IFMT == S_IFREG
        while !foundRegularLeaf && stat(ancestor.path, &status) != 0 {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { break }
            missingComponents.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        beforeResolvingAncestorForTesting?()
        let resolvedAncestor = ancestor.resolvingSymlinksInPath()
        var resolved = resolvedAncestor
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        resolved = resolved.standardizedFileURL
        let path = resolved.path
        let caseSensitive = volumeIsCaseSensitive(at: resolvedAncestor)
        return .init(path: path, comparisonKey: comparisonKey(path, caseSensitive: caseSensitive),
            isCaseSensitive: caseSensitive)
    }

    /// Cache one successful directory observation for consecutive built-in entries.
    /// A changed canonical parent forces another observation even if the input spelling is the same.
    struct ListingParentObservation {
        private var last: (listed: String, physical: String)?

        mutating func observe(_ listedParent: String, canonicalParent: String?) -> String? {
            if let last, let canonicalParent, last.listed.utf8.elementsEqual(listedParent.utf8),
               last.physical.utf8.elementsEqual(canonicalParent.utf8) {
                return last.physical
            }
            let physical = TraceFileIO.observedDirectoryPath(listedParent)
            last = physical.map { (listedParent, $0) }
            return physical
        }
    }

    static func observedListingParent(of url: URL) -> String? {
        parentPath(of: url.standardizedFileURL.path).flatMap(observedDirectoryPath)
    }

    /// Capture a directory's type and physical path from one kernel observation. Darwin's
    /// reported paths already account for firmlinks, including names reached through the Data volume.
    /// The result is spelled like canonical paths, so byte comparisons with them hold.
    static func observedDirectoryPath(_ path: String) -> String? {
        observedDirectoryPhysicalPath(path).map(observedPathSpelling)
    }

    /// Keep kernel name bytes for identity checks, apart from the stable macOS alias spelling.
    static func observedDirectoryPhysicalPath(_ path: String, rejectingSymlinks: Bool = false) -> String? {
        if !rejectingSymlinks {
            let attributes = directoryPathAttributes(at: path)
            if let physical = attributes.path { return scanPathSpelling(physical) }
            guard attributes.pathUnavailable else { return nil }
        }

        let lookupPath = rejectingSymlinks ? expandedPrivateAlias(path) : path
        let flags = O_SEARCH | O_CLOEXEC | (rejectingSymlinks ? O_NOFOLLOW_ANY : 0)
        let descriptor = open(lookupPath, flags)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer in
            buffer.initialize(repeating: 0)
            guard let base = buffer.baseAddress, fcntl(descriptor, F_GETPATH, base) == 0,
                  base.pointee == 0x2f, let physical = String(validatingCString: base) else { return nil }
            return scanPathSpelling(physical)
        }
    }

    /// The kernel reports a name's stored bytes, and a folder made by a POSIX tool can store a
    /// precomposed accent. URL paths decompose accents with Foundation's file-system rules, which
    /// keep some characters such as U+212A, so spell the observation through URL as well.
    static func observedPathSpelling(_ physical: String) -> String {
        URL(fileURLWithPath: physical, isDirectory: true).path
    }

    private static func directoryPathAttributes(at path: String) -> (path: String?, pathUnavailable: Bool) {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_OBJTYPE | ATTR_CMN_FULLPATH)
        let maskOffset = MemoryLayout<UInt32>.size
        let typeOffset = maskOffset + MemoryLayout<attribute_set_t>.size
        let pathOffset = typeOffset + MemoryLayout<UInt32>.size
        let fixedLength = pathOffset + MemoryLayout<attrreference_t>.size
        return withUnsafeTemporaryAllocation(byteCount: fixedLength + Int(PATH_MAX), alignment: 4) { bytes in
            guard getattrlist(path, &request, bytes.baseAddress, bytes.count, 0) == 0 else {
                let error = errno
                return (nil, error == ENOTSUP || error == EOPNOTSUPP || error == ENOSYS || error == EINVAL)
            }
            let length = Int(bytes.loadUnaligned(as: UInt32.self))
            guard length >= typeOffset, length <= bytes.count else { return (nil, false) }
            let returned = bytes.loadUnaligned(fromByteOffset: maskOffset, as: attribute_set_t.self)
            guard returned.commonattr & UInt32(ATTR_CMN_OBJTYPE) != 0 else { return (nil, true) }
            guard length >= pathOffset,
                  bytes.loadUnaligned(fromByteOffset: typeOffset, as: UInt32.self) == VDIR.rawValue else {
                return (nil, false)
            }
            guard returned.commonattr & UInt32(ATTR_CMN_FULLPATH) != 0 else { return (nil, true) }
            guard length >= fixedLength else { return (nil, false) }
            let reference = bytes.loadUnaligned(fromByteOffset: pathOffset, as: attrreference_t.self)
            let start = pathOffset + Int(reference.attr_dataoffset)
            let end = start + Int(reference.attr_length)
            guard start >= fixedLength, end <= length, end > start + 1,
                  bytes[start] == 0x2f, bytes[end - 1] == 0 else { return (nil, false) }
            let physical = bytes[start..<(end - 1)]
            guard !physical.contains(0) else { return (nil, false) }
            return (String(bytes: physical, encoding: .utf8), false)
        }
    }

    /// macOS reaches /etc, /tmp and /var through top-level links into /private. Canonical scan
    /// paths use the short spelling, which `resolvingSymlinksInPath` applies only while the path
    /// still exists, so shorten a resolved spelling here without another lookup. Bytes, not
    /// Characters: a slash and a following combining mark can share a Swift Character.
    static func scanPathSpelling(_ path: String) -> String {
        let bytes = path.utf8, prefix = "/private/".utf8
        guard bytes.starts(with: prefix) else { return path }
        let shortened = bytes.dropFirst(prefix.count - 1)
        let name = shortened.dropFirst().prefix { $0 != 0x2f }
        guard !name.isEmpty, privateTopLevelAliases.contains(String(decoding: name, as: UTF8.self)) else { return path }
        return String(decoding: shortened, as: UTF8.self)
    }

    private static let privateTopLevelAliases: Set<String> = Set(["etc", "tmp", "var"].filter { name in
        guard let resolved = realpath("/" + name, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == "/private/" + name
    })

    private static func expandedPrivateAlias(_ path: String) -> String {
        let name = String(decoding: path.utf8.dropFirst().prefix { $0 != 0x2f }, as: UTF8.self)
        return privateTopLevelAliases.contains(name) ? "/private" + path : path
    }

    /// Walk paths at slash bytes. A slash and a following combining mark can share a Swift Character.
    static func parentPath(of path: String) -> String? {
        guard path != "/", let slash = path.utf8.lastIndex(of: 0x2f) else { return nil }
        return slash == path.utf8.startIndex ? "/" : String(decoding: path.utf8[..<slash], as: UTF8.self)
    }

    /// Byte containment for paths spelled alike, such as URL-derived paths. "/" contains every path.
    static func isPath(_ path: String, within base: String) -> Bool {
        guard base != "/" else { return path.utf8.first == 0x2f }
        let bytes = path.utf8
        guard bytes.starts(with: base.utf8) else { return false }
        let rest = bytes.dropFirst(base.utf8.count)
        return rest.isEmpty || rest.first == 0x2f
    }

    static func comparisonKey(_ path: String, caseSensitive: Bool) -> String {
        caseSensitive ? path : path.folding(
            options: [.caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    static func volumeIsCaseSensitive(at existingURL: URL) -> Bool {
        let values = try? existingURL.resourceValues(forKeys: [
            .volumeUUIDStringKey,
            .volumeSupportsCaseSensitiveNamesKey,
        ])
        return cachedVolumeCaseSensitivity(volumeID: values?.volumeUUIDString) {
            probeVolumeCaseSensitivity(
                at: existingURL,
                resourceValue: values?.volumeSupportsCaseSensitiveNames
            )
        }
    }

    static func cachedVolumeCaseSensitivity(
        volumeID: String?, probe: () -> Bool
    ) -> Bool {
        guard let volumeID else { return probe() }
        if let cached = volumeCaseSensitivity.withLock({ $0.values[volumeID] }) {
            return cached
        }
        let detected = probe()
        return volumeCaseSensitivity.withLock { cache in
            if let cached = cache.values[volumeID] { return cached }
            cache.values[volumeID] = detected
            cache.probeCounts[volumeID, default: 0] += 1
            return detected
        }
    }

    private static func probeVolumeCaseSensitivity(
        at existingURL: URL, resourceValue: Bool?
    ) -> Bool {
        probeVolumeCaseSensitivity(resourceValue: resourceValue) {
            pathconf(existingURL.path, _PC_CASE_SENSITIVE)
        }
    }

    static func probeVolumeCaseSensitivity(
        resourceValue: Bool?, pathConfiguration: () -> Int
    ) -> Bool {
        if let resourceValue { return resourceValue }
        let pathConfiguration = pathConfiguration()
        if pathConfiguration == 0 || pathConfiguration == 1 {
            return pathConfiguration == 1
        }
        // Avoid merging distinct paths when the volume cannot report its behavior.
        return true
    }

    static func resetVolumeCaseSensitivityCacheForTesting() {
        volumeCaseSensitivity.withLock { $0 = .init() }
    }

    static var volumeCaseSensitivityProbeCountForTesting: Int {
        volumeCaseSensitivity.withLock { cache in
            cache.probeCounts.values.reduce(0, +)
        }
    }

    public static func isCodexMetadataSidecar(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name == "session_index.jsonl" { return true }
        guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { return false }
        let start = name.index(name.startIndex, offsetBy: "state_".count)
        let end = name.index(name.endIndex, offsetBy: -".sqlite".count)
        let generation = name[start..<end]
        return !generation.isEmpty && generation.allSatisfy(\.isNumber)
    }

    public static func isCodexMetadataChangePath(_ url: URL) -> Bool {
        if isCodexMetadataSidecar(url) { return true }
        let name = url.lastPathComponent
        guard name.hasSuffix(".sqlite-wal") else { return false }
        let database = url.deletingLastPathComponent().appendingPathComponent(
            String(name.dropLast("-wal".count))
        )
        return isCodexMetadataSidecar(database)
    }

    public static func modificationMilliseconds(url: URL) -> Int64 {
        if let fingerprint = try? fingerprint(url: url) {
            return fingerprint.modificationNanoseconds / 1_000_000
        }
        if let modified = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date {
            return Int64(modified.timeIntervalSince1970 * 1_000)
        }
        return 0
    }

    public static func read(url: URL, offset: Int64, length: Int64) throws -> Data {
        guard offset >= 0, length >= 0, length <= Int64(Int.max) else {
            throw SessionSourceError.unreadableFile(url.path)
        }
        let handle = try openRegularSessionFile(url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: Int(length)) else { return Data() }
        return data
    }

    public static func fingerprint(url: URL, preferredHeadLength: Int? = nil) throws -> SourceFingerprint {
        var status = stat()
        let handle = try openRegularSessionFile(url)
        defer { try? handle.close() }
        guard fstat(handle.fileDescriptor, &status) == 0 else {
            throw SessionSourceError.unreadableFile(url.path)
        }

        let fileSize = Int64(status.st_size)
        let headLength = max(0, min(preferredHeadLength ?? 4_096, 4_096, Int(fileSize)))
        let head = try handle.read(upToCount: headLength) ?? Data()
        let digest = Data(SHA256.hash(data: head))
        let modificationNanoseconds = Int64(status.st_mtimespec.tv_sec) * 1_000_000_000
            + Int64(status.st_mtimespec.tv_nsec)

        return .init(
            device: unsignedDevice(status.st_dev),
            inode: UInt64(status.st_ino),
            size: fileSize,
            modificationNanoseconds: modificationNanoseconds,
            headHash: digest,
            headLength: headLength
        )
    }

    public static func unsignedDevice(_ device: dev_t) -> UInt64 {
        UInt64(UInt32(bitPattern: device))
    }

    /// Validate the opened file, allowing the actual null device only for a session index.
    static func openRegularMetadataFile(
        _ url: URL, allowingNullSessionIndex: Bool = false,
        openFile: (String, Int32) -> Int32 = { open($0, $1) }
    ) throws -> FileHandle {
        try openRegularFile(url, allowingNullSessionIndex: allowingNullSessionIndex, openFile: openFile)
    }

    static func openRegularSessionFile(
        _ url: URL, openFile: (String, Int32) -> Int32 = { open($0, $1) }
    ) throws -> FileHandle {
        try openRegularFile(url, allowingNullSessionIndex: false, openFile: openFile)
    }

    private static func openRegularFile(
        _ url: URL, allowingNullSessionIndex: Bool,
        openFile: (String, Int32) -> Int32
    ) throws -> FileHandle {
        let fd = openFile(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        var nullDevice = stat()
        let isNullIndex = allowingNullSessionIndex && info.st_mode & S_IFMT == S_IFCHR
            && stat("/dev/null", &nullDevice) == 0
            && nullDevice.st_mode & S_IFMT == S_IFCHR
            && info.st_rdev == nullDevice.st_rdev
        guard info.st_mode & S_IFMT == S_IFREG || isNullIndex else {
            close(fd)
            throw SessionSourceError.unreadableFile("\(url.path): target is not a regular file")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// Relates changes to a symlinked Codex sidecar's target back to the metadata
/// directory whose cached names were loaded through that sidecar.
public struct CodexMetadataSidecarMapping: Equatable, Sendable {
    private let sidecarsByDependency: [String: Set<String>]
    private let insensitiveDependencies: [String: Set<String>]
    private let insensitiveHomes: Set<String>
    public let targetDirectories: [URL]
    public let configuredSidecars: Set<String>
    public let linkPaths: Set<String>
    public let metadataDirectoryPaths: Set<String>
    public let diagnostics: [String]
    private let linkDestinations: [String: String]
    private let homeEntries: [String: Set<String>]
    let namespaceDirectories: [URL]
    let directContentFiles: [URL]
    private let entryIdentities: [String: EntryIdentity]
    private let directFileIdentities: [String: EntryIdentity]

    private struct EntryIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let kind: UInt16
        init(_ path: String, trackRegularFile: Bool = false) {
            var value = stat()
            if lstat(path, &value) == 0 {
                kind = UInt16(value.st_mode & S_IFMT)
                // Recursive streams survive regular-file replacement. Direct file
                // monitors must retain the identity to reopen a replaced inode.
                device = kind == S_IFREG && !trackRegularFile ? 0 : TraceFileIO.unsignedDevice(value.st_dev)
                inode = kind == S_IFREG && !trackRegularFile ? 0 : UInt64(value.st_ino)
            } else { device = 0; inode = 0; kind = 0 }
        }
    }

    public init(metadataDirectories: [URL]) {
        self.init(metadataDirectories: metadataDirectories, userHome: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(metadataDirectories: [URL], userHome: URL) {
        var dependencies: [String: Set<String>] = [:]
        var insensitiveDependencies: [String: Set<String>] = [:]
        var directories: Set<String> = []
        var namespaceDirectories: Set<String> = []
        var identityPaths: Set<String> = []
        var directFiles: Set<String> = []
        let userHome = TraceFileIO.canonicalPath(userHome.path).path
        func addContentFile(_ path: String) {
            let url = URL(fileURLWithPath: path)
            let parent = TraceFileIO.canonicalPath(url.deletingLastPathComponent().path).path
            if parent == "/" || parent == userHome {
                directFiles.insert(URL(fileURLWithPath: parent).appendingPathComponent(url.lastPathComponent).path)
            }
        }
        func addContentDirectory(_ path: String) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
            let canonical = TraceFileIO.canonicalPath(path).path
            identityPaths.insert(canonical)
            if canonical == "/" || canonical == userHome { namespaceDirectories.insert(canonical) }
            else { directories.insert(canonical) }
        }
        var configured: Set<String> = []
        var links: Set<String> = []
        var homes: Set<String> = []
        var warnings: Set<String> = []
        let fm = FileManager.default
        func watchParent(of path: String) {
            var parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            while !fm.fileExists(atPath: parent.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                let next = parent.deletingLastPathComponent()
                if next == parent { break }
                parent = next
            }
            let physical = TraceFileIO.canonicalPath(parent.path).path
            namespaceDirectories.insert(physical)
            identityPaths.formUnion([path, parent.path, physical])
        }
        // Resolve one component at a time, recording ancestor and intermediate links.
        // Foundation's final resolution loses those dependencies and can loop on cycles.
        func resolve(_ path: String) -> (path: String, dependencies: Set<String>, links: Set<String>, complete: Bool) {
            var remaining = URL(fileURLWithPath: path).standardizedFileURL.pathComponents.dropFirst().map { $0 }
            var current = URL(fileURLWithPath: "/")
            var seen: Set<String> = []
            var foundLinks: Set<String> = []
            var found: Set<String> = [path]
            var hops = 0
            while !remaining.isEmpty {
                let component = remaining.removeFirst()
                if component == "." { continue }
                if component == ".." { current.deleteLastPathComponent(); continue }
                current.appendPathComponent(component)
                found.insert(current.path)
                identityPaths.insert(current.path)
                watchParent(of: current.path)
                if let destination = try? fm.destinationOfSymbolicLink(atPath: current.path) {
                    found.insert(current.path)
                    hops += 1
                    foundLinks.insert(current.path)
                    let state = current.path + "|" + remaining.joined(separator: "/")
                    guard hops <= 40, seen.insert(state).inserted else {
                        return (current.path, found, foundLinks, false)
                    }
                    if destination.hasPrefix("/") { current = URL(fileURLWithPath: "/") }
                    else { current.deleteLastPathComponent() }
                    remaining = destination.split(separator: "/").map(String.init) + remaining
                }
            }
            found.insert(current.path)
            return (current.path, found, foundLinks, true)
        }
        for directory in metadataDirectories {
            let home = directory.standardizedFileURL.path
            watchParent(of: home)
            let resolvedHome = resolve(home)
            homes.formUnion([home, resolvedHome.path, TraceFileIO.canonicalPath(resolvedHome.path).path])
            for link in resolvedHome.links { links.insert(link); watchParent(of: link) }
            if !resolvedHome.complete {
                warnings.insert("\(home): incomplete Codex metadata monitoring (symlink cycle or more than 40 hops)")
                continue
            }
            var homeIsDirectory: ObjCBool = false
            if fm.fileExists(atPath: resolvedHome.path, isDirectory: &homeIsDirectory), homeIsDirectory.boolValue {
                addContentDirectory(resolvedHome.path)
            } else {
                watchParent(of: URL(fileURLWithPath: resolvedHome.path).appendingPathComponent("session_index.jsonl").path)
            }
            let names = (try? fm.contentsOfDirectory(atPath: resolvedHome.path)) ?? []
            // Retain a missing index dependency so recovery/creation invalidates its cache.
            let candidates = Set(names.filter { TraceFileIO.isCodexMetadataSidecar(URL(fileURLWithPath: $0)) })
                .union(["session_index.jsonl"])
            for name in candidates {
                let configuredPath = directory.appendingPathComponent(name).standardizedFileURL.path
                configured.insert(configuredPath)
                let resolved = resolve(configuredPath)
                if resolved.complete {
                    addContentDirectory(URL(fileURLWithPath: resolved.path).deletingLastPathComponent().path)
                    addContentFile(resolved.path)
                }
                links.formUnion(resolved.links)
                links.formUnion(resolved.links.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
                var paths = resolved.dependencies
                paths.insert(URL(fileURLWithPath: resolvedHome.path).appendingPathComponent(name).path)
                if name.hasSuffix(".sqlite") {
                    for walPath in Set([resolved.path + "-wal", configuredPath + "-wal"]) {
                        let wal = resolve(walPath)
                        paths.formUnion(wal.dependencies)
                        links.formUnion(wal.links)
                        if wal.complete {
                            paths.insert(wal.path)
                            addContentDirectory(URL(fileURLWithPath: wal.path).deletingLastPathComponent().path)
                            addContentFile(wal.path)
                        } else {
                            warnings.insert("\(configuredPath): incomplete Codex metadata monitoring (WAL symlink cycle or more than 40 hops)")
                        }
                    }
                }
                for path in paths {
                    let url = URL(fileURLWithPath: path)
                    let parent = TraceFileIO.canonicalPath(url.deletingLastPathComponent().path)
                    let physicalParent = parent.path
                    let parentNormalized = URL(fileURLWithPath: physicalParent).appendingPathComponent(url.lastPathComponent).path
                    dependencies[parentNormalized, default: []].insert(configuredPath)
                    let canonical = TraceFileIO.canonicalPath(path)
                    dependencies[canonical.path, default: []].insert(configuredPath)
                    if !parent.isCaseSensitive {
                        for variant in [path, parentNormalized] {
                            insensitiveDependencies[TraceFileIO.comparisonKey(variant, caseSensitive: false), default: []].insert(configuredPath)
                        }
                    }
                    if !canonical.isCaseSensitive {
                        insensitiveDependencies[canonical.comparisonKey, default: []].insert(configuredPath)
                    }
                    if links.contains(path) { links.insert(parentNormalized) }
                    dependencies[path, default: []].insert(configuredPath)
                    dependencies[URL(fileURLWithPath: path).standardizedFileURL.path, default: []].insert(configuredPath)
                    watchParent(of: path)
                }
                if !resolved.complete {
                    warnings.insert("\(configuredPath): incomplete Codex metadata monitoring (symlink cycle or more than 40 hops)")
                }
            }
        }
        sidecarsByDependency = dependencies
        self.insensitiveDependencies = insensitiveDependencies
        insensitiveHomes = Set(homes.compactMap { path in
            let canonical = TraceFileIO.canonicalPath(path)
            return canonical.isCaseSensitive ? nil : TraceFileIO.comparisonKey(path, caseSensitive: false)
        })
        targetDirectories = directories.sorted().map { URL(fileURLWithPath: $0) }
        configuredSidecars = configured
        linkPaths = links
        metadataDirectoryPaths = homes
        diagnostics = warnings.sorted()
        linkDestinations = Set(dependencies.keys).union(homes).union(identityPaths).reduce(into: [:]) { result, path in
            result[path] = (try? fm.destinationOfSymbolicLink(atPath: path)) ?? ""
        }
        homeEntries = homes.reduce(into: [:]) { result, path in
            result[path] = Self.sidecarNames(at: path)
        }
        self.namespaceDirectories = namespaceDirectories.sorted().map { URL(fileURLWithPath: $0) }
        directContentFiles = directFiles.sorted().map { URL(fileURLWithPath: $0) }
        directFileIdentities = directFiles.reduce(into: [:]) { result, path in
            result[path] = EntryIdentity(path, trackRegularFile: true)
        }
        entryIdentities = identityPaths.union(homes).union(directories).reduce(into: [:]) { result, path in
            result[path] = EntryIdentity(path)
        }
    }

    public func configuredSidecarsWithChangedDependencies(comparedTo other: Self) -> Set<String> {
        var affected = configuredSidecars.symmetricDifference(other.configuredSidecars)
        for dependency in Set(sidecarsByDependency.keys).union(other.sidecarsByDependency.keys) {
            if sidecarsByDependency[dependency] != other.sidecarsByDependency[dependency]
                || linkDestinations[dependency] != other.linkDestinations[dependency]
                || entryIdentities[dependency] != other.entryIdentities[dependency] {
                affected.formUnion(sidecarsByDependency[dependency] ?? [])
                affected.formUnion(other.sidecarsByDependency[dependency] ?? [])
            }
            if directFileIdentities[dependency] != other.directFileIdentities[dependency] {
                affected.formUnion(sidecarsByDependency[dependency] ?? [])
                affected.formUnion(other.sidecarsByDependency[dependency] ?? [])
            }
        }
        return affected
    }

    private static func sidecarNames(at path: String) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter {
            TraceFileIO.isCodexMetadataSidecar(URL(fileURLWithPath: $0))
        })
    }

    /// Called only for a relevant dependency/structure event, on a utility queue.
    /// Content writes keep the mapping; replacement of a directly watched file does not.
    public var topologyHasChanged: Bool {
        let fm = FileManager.default
        return linkDestinations.contains { path, destination in
            ((try? fm.destinationOfSymbolicLink(atPath: path)) ?? "") != destination
        } || homeEntries.contains { Self.sidecarNames(at: $0.key) != $0.value }
            || entryIdentities.contains { EntryIdentity($0.key) != $0.value }
            || directFileIdentities.contains { EntryIdentity($0.key, trackRegularFile: true) != $0.value }
    }

    func monitorIdentityChanged(at path: String, comparedTo other: Self) -> Bool {
        entryIdentities[path] != other.entryIdentities[path]
            || directFileIdentities[path] != other.directFileIdentities[path]
    }

    /// No filesystem access: safe for filtering raw FSEvents before canonicalization.
    public func configuredRawChangePaths(for path: String) -> Set<String> {
        if let matched = sidecarsByDependency[path] { return matched }
        guard !insensitiveDependencies.isEmpty else { return [] }
        return insensitiveDependencies[TraceFileIO.comparisonKey(path, caseSensitive: false)] ?? []
    }

    public func configuredChangePaths(for path: String) -> Set<String> {
        let raw = URL(fileURLWithPath: path).standardizedFileURL.path
        let matched = configuredRawChangePaths(for: raw)
        if !matched.isEmpty { return matched }
        return configuredRawChangePaths(for: TraceFileIO.canonicalPath(raw).path)
    }

    public func configuredRecoveryPaths(for scope: String) -> Set<String> {
        let prefix = scope.hasSuffix("/") ? scope : scope + "/"
        var result = sidecarsByDependency.reduce(into: Set<String>()) { result, entry in
            if entry.key == scope || entry.key.hasPrefix(prefix) { result.formUnion(entry.value) }
        }
        let folded = TraceFileIO.comparisonKey(scope, caseSensitive: false)
        let foldedPrefix = folded.hasSuffix("/") ? folded : folded + "/"
        for entry in insensitiveDependencies where entry.key == folded || entry.key.hasPrefix(foldedPrefix) {
            result.formUnion(entry.value)
        }
        return result
    }

    public func isMetadataStructurePath(_ path: String) -> Bool {
        if linkPaths.contains(path) || metadataDirectoryPaths.contains(path) { return true }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let home = metadataDirectoryPaths.contains(parent)
            || insensitiveHomes.contains(TraceFileIO.comparisonKey(parent, caseSensitive: false))
        return home && TraceFileIO.isCodexMetadataSidecar(url)
    }
}

public struct JSONLineRecord: Sendable {
    public let offset: Int64
    public let data: Data
    public let endOffset: Int64
}

/// A finite, pull-driven reader. Appends beyond the captured boundary belong to the next pass.
final class JSONLineCursor {
    private let handle: FileHandle
    private let endOffset: Int64
    private var readOffset: Int64
    private var bufferOffset: Int64
    private var buffer = Data()
    private(set) var checkpoint: Int64

    init(
        url: URL, from offset: Int64, through boundary: Int64? = nil,
        allowingNullSessionIndex: Bool = false,
        openFile: (String, Int32) -> Int32 = { open($0, $1) }
    ) throws {
        handle = try TraceFileIO.openRegularMetadataFile(url,
            allowingNullSessionIndex: allowingNullSessionIndex, openFile: openFile)
        let size = Int64(try handle.seekToEnd())
        endOffset = min(size, boundary ?? size)
        readOffset = max(0, offset)
        bufferOffset = readOffset
        checkpoint = readOffset
        try handle.seek(toOffset: UInt64(readOffset))
    }

    deinit { try? handle.close() }

    func next() throws -> JSONLineRecord? {
        while true {
            try Task.checkCancellation()
            if let newline = buffer.firstIndex(of: 0x0A) {
                let count = buffer.distance(from: buffer.startIndex, to: newline)
                var line = Data(buffer.prefix(count))
                if line.last == 0x0D { line.removeLast() }
                let start = bufferOffset
                let consumed = count + 1
                buffer.removeFirst(consumed)
                bufferOffset += Int64(consumed)
                checkpoint = bufferOffset
                return .init(offset: start, data: line, endOffset: checkpoint)
            }
            guard readOffset < endOffset,
                  let chunk = try handle.read(upToCount: Int(min(256 * 1_024, endOffset - readOffset))),
                  !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            readOffset += Int64(chunk.count)
        }
    }
}

public enum JSONLineReader {
    public static func forEachCompleteLine(
        at url: URL,
        from startOffset: Int64,
        body: (JSONLineRecord) throws -> Void
    ) throws -> Int64 {
        let cursor = try JSONLineCursor(url: url, from: startOffset)
        while let line = try cursor.next() {
            if !line.data.isEmpty { try body(line) }
        }
        return cursor.checkpoint
    }
}

/// Each iterator is consumed serially. The parser and cursor are owned exclusively by that iterator.
private final class RecordStreamState: @unchecked Sendable {
    let url: URL
    let offset: Int64
    let boundary: Int64?
    let parse: (JSONLineRecord) throws -> [ParsedRecord]
    var cursor: JSONLineCursor?
    var pending: ArraySlice<ParsedRecord> = []

    init(url: URL, offset: Int64, boundary: Int64?, parse: @escaping (JSONLineRecord) throws -> [ParsedRecord]) {
        self.url = url
        self.offset = offset
        self.boundary = boundary
        self.parse = parse
    }

    func next() throws -> ParsedRecord? {
        try Task.checkCancellation()
        if let record = pending.popFirst() { return record }
        if cursor == nil { cursor = try JSONLineCursor(url: url, from: offset, through: boundary) }
        guard let line = try cursor?.next() else { return nil }
        let records = line.data.isEmpty ? [] : try parse(line)
        pending = ArraySlice(records + [.checkpoint(line.endOffset)])
        return pending.popFirst()
    }
}

enum ParsedRecordStream {
    static func jsonLines(
        url: URL, from offset: Int64, through boundary: Int64?,
        parse: @escaping (JSONLineRecord) throws -> [ParsedRecord]
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        let state = RecordStreamState(url: url, offset: offset, boundary: boundary, parse: parse)
        return AsyncThrowingStream(unfolding: { try state.next() })
    }
}

public enum JSONDocumentScanner {
    /// Returns byte ranges for object values in the first JSON array associated
    /// with `arrayKey`. The scanner handles escaped strings and nested values.
    public static func objectRanges(in data: Data, arrayKey: String) -> [Range<Int>] {
        let bytes = [UInt8](data)
        guard let arrayStart = arrayStart(bytes: bytes, key: arrayKey) else { return [] }

        var result: [Range<Int>] = []
        var index = arrayStart + 1
        var inString = false
        var escaped = false
        var objectDepth = 0
        var objectStart: Int?

        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
                index += 1
                continue
            }

            if byte == 0x22 {
                inString = true
            } else if byte == 0x7B {
                if objectDepth == 0 { objectStart = index }
                objectDepth += 1
            } else if byte == 0x7D, objectDepth > 0 {
                objectDepth -= 1
                if objectDepth == 0, let start = objectStart {
                    result.append(start..<(index + 1))
                    objectStart = nil
                }
            } else if byte == 0x5D, objectDepth == 0 {
                break
            }
            index += 1
        }
        return result
    }

    static func arrayStart(in data: Data, arrayKey: String) -> Int? {
        arrayStart(bytes: [UInt8](data), key: arrayKey)
    }

    private static func arrayStart(bytes: [UInt8], key: String) -> Int? {
        guard let keyData = "\"\(key)\"".data(using: .utf8) else { return nil }
        let needle = [UInt8](keyData)
        guard bytes.count >= needle.count else { return nil }

        var inString = false
        var escaped = false
        var index = 0
        while index <= bytes.count - needle.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
                index += 1
                continue
            }

            if byte == 0x22 {
                if Array(bytes[index..<(index + needle.count)]) == needle {
                    var cursor = index + needle.count
                    while cursor < bytes.count, bytes[cursor].isJSONWhitespace { cursor += 1 }
                    if cursor < bytes.count, bytes[cursor] == 0x3A {
                        cursor += 1
                        while cursor < bytes.count, bytes[cursor].isJSONWhitespace { cursor += 1 }
                        if cursor < bytes.count, bytes[cursor] == 0x5B { return cursor }
                    }
                }
                inString = true
            }
            index += 1
        }
        return nil
    }
}

private extension UInt8 {
    var isJSONWhitespace: Bool {
        self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D
    }
}
