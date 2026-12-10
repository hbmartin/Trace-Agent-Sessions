import Clocks
import CustomDump
import CoreServices
import Darwin
import GRDB
import os
import XCTest
@testable import TraceCore

final class IndexingRegressionTests: XCTestCase {

    // These leaves read as ENOENT, so they reach the ancestry walk. Absence is
    // proven only from an available directory anchor at or beneath the source root.
    func testHigherMissingAncestryRequiresAvailableDirectoryAnchor() throws {
        for mode in ["missing", "healthy-alias", "dangling", "missing-root"] {
            let evidence = try XCTUnwrap(changedLinkAncestryEvidence(mode), mode)
            XCTAssertEqual(evidence.currentState, ["missing", "healthy-alias"].contains(mode) ? .missing : .unavailable, mode)
            XCTAssertNil(evidence.currentTarget, mode)
        }
    }

    // These leaves read as ELOOP, ENOTDIR or EACCES, so the evidence is
    // unavailable before any ancestry walk. testAncestryWalkRejectsUnusableAnchors
    // covers the walk's own rejection branches.
    func testUnavailableLeafReturnsBeforeAncestryWalk() throws {
        // A superuser reads through the permission-0 fixture, which then reaches the walk.
        let modes = geteuid() == 0 ? ["loop", "non-directory"] : ["loop", "non-directory", "unavailable"]
        for mode in modes {
            let evidence = try XCTUnwrap(changedLinkAncestryEvidence(mode), mode)
            XCTAssertEqual(evidence.currentState, .unavailable, mode)
            XCTAssertNil(evidence.currentTarget, mode)
        }
    }

    // The walk runs only after the leaf read as ENOENT, and a changed ancestor can
    // race that read. Each unusable anchor keeps its real state while the leaf and
    // its intermediates report ENOENT. Only a directory anchor inside the root proves absence.
    func testAncestryWalkRejectsUnusableAnchors() throws {
        for mode in ["directory", "file-alias", "loop", "unavailable", "missing-root", "outside-root", "alternate-case"] {
            let parent = try directory(), rootURL = parent.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            let root = SourceRoot(agent: .claudeCode, url: rootURL, isDefault: false,
                frozenScanURL: rootURL, frozenCaseSensitive: false)
            let context = SourceRootPathContext(scanPath: root.scanPath, configuredComponents: rootURL.pathComponents)
            let anchor = rootURL.appendingPathComponent("anchor"), file = parent.appendingPathComponent("file.txt")
            try Data().write(to: file)
            switch mode {
            case "file-alias": try FileManager.default.createSymbolicLink(at: anchor, withDestinationURL: file)
            case "loop": try FileManager.default.createSymbolicLink(at: anchor, withDestinationURL: anchor)
            case "missing-root": try FileManager.default.removeItem(at: rootURL)
            default: try FileManager.default.createDirectory(at: anchor, withIntermediateDirectories: true)
            }
            let base: URL
            switch mode {
            case "alternate-case": base = parent.appendingPathComponent("ROOT/anchor")
            case "outside-root": base = parent.appendingPathComponent("root-neighbor")
            default: base = anchor
            }
            let deep = base.appendingPathComponent("deep"), path = deep.appendingPathComponent("a.jsonl").path
            if mode == "outside-root" {
                XCTAssertNil(root.lexicalDiscoveryScope(path, in: context))
                continue
            }
            let scope = try XCTUnwrap(root.lexicalDiscoveryScope(path, in: context))
            let missing: Set<String> = [scope.scanPath.path, (scope.scanPath.path as NSString).deletingLastPathComponent]
            let unavailable: Set<String> = mode == "unavailable" ? [anchor.path] : []
            let attributes: (String) throws -> [FileAttributeKey: Any] = { candidate in
                if missing.contains(candidate) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
                if unavailable.contains(candidate) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }
                return try FileManager.default.attributesOfItem(atPath: candidate)
            }
            XCTAssertEqual(confirmedMissingAncestry(at: scope, identity: TraceFileIO.canonicalPath(scope.scanPath.path),
                attributes: attributes), ["directory", "alternate-case"].contains(mode), mode)
        }
    }

    private func changedLinkAncestryEvidence(_ mode: String) throws -> ChangedLinkEvidence? {
        let parent = try directory(), rootURL = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let link = rootURL.appendingPathComponent("link"), external = parent.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        if mode == "healthy-alias" || mode == "dangling" {
            try FileManager.default.createSymbolicLink(at: link,
                withDestinationURL: mode == "healthy-alias" ? external : parent.appendingPathComponent("absent"))
        } else if mode == "loop" {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: link)
        } else if mode == "non-directory" {
            try Data().write(to: link)
        } else if mode == "unavailable" {
            try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: link.path)
        }
        defer { if mode == "unavailable" { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: link.path) } }
        let source = ClaudeCodeSource(roots: [rootURL]), root = source.roots[0], context = root.mappingContext
        // An unmounted volume removes the root itself. The frozen mapping context still matches.
        if mode == "missing-root" { try FileManager.default.removeItem(at: rootURL) }
        let path = link.appendingPathComponent("deep/a.jsonl")
        var failure = DiscoveryFailure(agent: source.agent, root: rootURL, path: path.path,
            message: "Captured ancestor changed", requestedScopePath: rootURL.path)
        failure.evidence = .changedLink(.init(capturedTarget: TraceFileIO.canonicalPath(parent.appendingPathComponent("captured.jsonl").path),
            currentTarget: nil, currentState: .unavailable))
        failure.origin = .link
        let result = verifiedDiscoveryResult(.init(failures: [failure]), agent: source.agent, root: root,
            capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
        guard case let .changedLink(evidence) = result.failures.first?.failure.evidence else { return nil }
        return evidence
    }

    private func makeExternalAncestryFixture(in root: URL, targetDirectory: URL? = nil) throws -> (
        subtree: URL, nestedLink: URL, siblingLink: URL, capturedTarget: URL, unrelatedTarget: URL
    ) {
        let parent = targetDirectory ?? root.deletingLastPathComponent()
        let subtree = root.appendingPathComponent("link"), deep = subtree.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let captured = parent.appendingPathComponent("captured.txt"), unrelated = parent.appendingPathComponent("unrelated.txt")
        for (target, id) in [(captured, "captured"), (unrelated, "unrelated")] {
            let record = line(1).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"\(id)\"")
            try Data(record.utf8).write(to: target)
        }
        let nested = deep.appendingPathComponent("a.jsonl"), sibling = root.appendingPathComponent("b.jsonl")
        try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: captured)
        try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: unrelated)
        return (subtree, nested, sibling, captured, unrelated)
    }

    func testConfiguredAliasChangeKeepsFrozenAncestryForReconciliation() async throws {
        for repoint in [false, true] {
            let parent = try directory(), configured = parent.appendingPathComponent("configured")
            let scan = parent.appendingPathComponent("scan"), replacement = parent.appendingPathComponent("replacement")
            let fixture = try makeExternalAncestryFixture(in: scan)
            try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: scan)
            let source = ProvenanceRaceSource(root: configured)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [source])
            await coordinator.indexAll(scope: .proseOnly)
            let initial = try await database.sessions()
            let captured = TraceFileIO.canonicalPath(fixture.capturedTarget.path).path
            let unrelated = TraceFileIO.canonicalPath(fixture.unrelatedTarget.path).path
            XCTAssertEqual(Set(initial.map(\.sourcePath)), Set([captured, unrelated]))
            try FileManager.default.removeItem(at: fixture.siblingLink)
            source.fault.withLock { $0 = .mutation {
                try FileManager.default.removeItem(at: configured)
                if repoint { try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: replacement) }
                try FileManager.default.removeItem(at: fixture.subtree)
            } }
            let result = await coordinator.indexAllResult(scope: .proseOnly)
            let remaining = try await database.sessions()
            XCTAssertEqual(result.failedFiles, 1, "Repoint=\(repoint)")
            XCTAssertEqual(remaining.map(\.sourcePath), [captured], "Repoint=\(repoint)")
        }
    }

    func testAliasSpelledFailureReadsTheFrozenScanPath() throws {
        for (repoint, retainedLeaf) in [(false, false), (true, false), (true, true)] {
            let parent = try directory()
            let alias = parent.appendingPathComponent("configured"), frozen = parent.appendingPathComponent("frozen")
            let replacement = parent.appendingPathComponent("replacement")
            let relative = "sub/deep/a.jsonl"
            let frozenLeaf = frozen.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: frozen.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: replacement.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: frozen)
            let root = SourceRoot(agent: .claudeCode, url: alias), context = root.mappingContext
            let capturedTarget = TraceFileIO.canonicalPath(parent.appendingPathComponent("former.txt").path)
            var failure = DiscoveryFailure(agent: root.agent, root: alias, path: alias.appendingPathComponent(relative).path,
                message: "Changed link")
            failure.evidence = .changedLink(.init(capturedTarget: capturedTarget, currentTarget: nil, currentState: .unavailable))

            try FileManager.default.removeItem(at: alias)
            if repoint { try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: replacement) }
            if retainedLeaf {
                try FileManager.default.createDirectory(at: frozenLeaf.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(line(1).utf8).write(to: frozenLeaf)
            }
            let result = verifiedDiscoveryResult(.init(failures: [failure]), agent: root.agent, root: root,
                capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
            let mode = "repoint=\(repoint), retainedLeaf=\(retainedLeaf)"
            guard let checked = result.failures.first, case let .changedLink(evidence) = checked.failure.evidence else {
                XCTFail("Missing link evidence for \(mode)")
                continue
            }
            XCTAssertEqual(checked.relativeScope.path, relative)
            XCTAssertEqual(evidence.capturedTarget, capturedTarget)
            XCTAssertEqual(evidence.currentState, retainedLeaf ? .unavailable : .missing)
            XCTAssertEqual(evidence.currentTarget, retainedLeaf ? TraceFileIO.canonicalPath(frozenLeaf.path) : nil)
        }
    }

    func testMissingNestedOwnerRetainsOuterOwnedRowsUntilRecovery() async throws {
        for mode in ["failure", "wrapper", "candidate", "duplicates"] {
            let parent = try directory(), outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let fixture = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
            let source = ProvenanceRaceSource(root: outer)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [source])
            await coordinator.indexAll(scope: .proseOnly)
            let captured = TraceFileIO.canonicalPath(fixture.capturedTarget.path)
            let unrelated = TraceFileIO.canonicalPath(fixture.unrelatedTarget.path)
            let seed = try await database.sessions()
            XCTAssertEqual(Set(seed.map(\.sourcePath)), [captured.path, unrelated.path])
            let outerRoot = source.roots[0], innerRoot = SourceRoot(agent: source.agent, url: inner, isDefault: false)
            let contexts = [outerRoot.id: outerRoot.mappingContext, innerRoot.id: innerRoot.mappingContext]
            source.additionalRoots.withLock { $0 = [innerRoot] }
            let unavailable = parent.appendingPathComponent("unmounted")
            let duplicatedSnapshot: DiscoveryResult?
            if mode == "duplicates" {
                // b is back in the tree when it becomes unavailable, but only
                // a was enumerated. Neither verifier receives a missing-root report.
                let parked = parent.appendingPathComponent("parked")
                try FileManager.default.moveItem(at: fixture.siblingLink, to: parked)
                let adapter = ClaudeCodeSource(roots: [outer, inner])
                let snapshot = try adapter.discoverResult(scopedTo: [outerRoot.scanPath.path])
                try FileManager.default.moveItem(at: parked, to: fixture.siblingLink)
                XCTAssertEqual(snapshot.files.count, 2)
                XCTAssertEqual(Set(snapshot.files.map(\.root)), [outer, inner])
                XCTAssertTrue(snapshot.failures.isEmpty)
                duplicatedSnapshot = snapshot
            } else {
                duplicatedSnapshot = nil
            }
            try FileManager.default.moveItem(at: inner, to: unavailable)
            var failure = DiscoveryFailure(agent: source.agent, root: inner, path: fixture.nestedLink.path, message: "Changed link")
            failure.evidence = .changedLink(.init(capturedTarget: captured, currentTarget: nil, currentState: .unavailable))
            let missingRoot = DiscoveryFailure(agent: source.agent, root: inner, path: inner.path,
                message: "Source root unavailable", kind: .missingRoot)
            var result = DiscoveryResult(failures: [missingRoot])
            if let duplicatedSnapshot {
                result = duplicatedSnapshot
            } else if mode == "failure" {
                result.failures.append(failure)
            } else {
                var candidate = DiscoveredSourceFile(agent: source.agent, root: inner, canonicalPath: captured,
                    format: .claudeJSONL, discoveryPath: fixture.nestedLink.path)
                if mode == "wrapper" { candidate.discoveryFailure = failure }
                result.files = [candidate]
            }
            let context = try XCTUnwrap(contexts[outerRoot.id])
            let checked = verifiedDiscoveryResult(result, agent: source.agent, root: outerRoot, capturedContext: context,
                currentContext: outerRoot.mappingContext, configuredRoots: source.roots, configuredContexts: contexts,
                scopes: [outerRoot.rootScope(in: context)])
            XCTAssertEqual(checked.failures.count, 1)
            if mode == "duplicates" {
                let states = checked.observations.compactMap { observation -> FileLinkTargetState? in
                    guard case let .changedLink(evidence) = observation.failure.evidence else { return nil }
                    return evidence.currentState
                }
                XCTAssertEqual(states.count, 2)
                XCTAssertEqual(Set(states), [.missing, .unavailable])
            } else {
                guard let retainedFailure = checked.failures.first?.failure,
                      case let .changedLink(evidence) = retainedFailure.evidence else {
                    XCTFail("Missing link evidence for \(mode)")
                    continue
                }
                XCTAssertEqual(retainedFailure.root, inner)
                XCTAssertEqual(evidence.currentState, .unavailable)
            }

            let rejected = result
            source.fault.withLock { $0 = .result(rejected) }
            let update = await coordinator.indexAllResult(scope: .proseOnly)
            let retained = try await database.sessions()
            XCTAssertEqual(Set(retained.map(\.sourcePath)), Set(seed.map(\.sourcePath)), mode)
            let reference = try XCTUnwrap(seed.first { $0.sourcePath == unrelated.path }?.navigationReference)
            XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference), mode)
            try FileManager.default.moveItem(at: unavailable, to: inner)
            try FileManager.default.removeItem(at: fixture.siblingLink)
            source.fault.withLock { $0 = .none }
            await coordinator.indexAll(scope: .proseOnly)
            let recovered = try await database.sessions()
            XCTAssertEqual(recovered.map(\.sourcePath), [captured.path], mode)
        }
    }

    func testNestedRootMissingBeforeDiscoveryFencesOuterReconciliation() async throws {
        for incremental in [false, true] {
            for warm in [false, true] {
                let parent = try directory(), outer = parent.appendingPathComponent("outer")
                let inner = outer.appendingPathComponent("inner")
                let fixture = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
                let stale = outer.appendingPathComponent("outside-inner.jsonl")
                try Data(line(1).utf8).write(to: stale)
                let outerSource = ClaudeCodeSource(roots: [outer]), innerSource = ProvenanceRaceSource(root: inner)
                innerSource.includesBaseRoot.withLock { $0 = false }
                let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                let seeded = IndexCoordinator(database: database, sources: [outerSource, innerSource])
                await seeded.indexAll(scope: .proseOnly)
                let initial = try await database.sessions()
                XCTAssertEqual(initial.count, 3)
                let external = TraceFileIO.canonicalPath(fixture.unrelatedTarget.path).path
                let reference = try XCTUnwrap(initial.first { $0.sourcePath == external }?.navigationReference)
                let saved = parent.appendingPathComponent("unmounted")
                try FileManager.default.moveItem(at: inner, to: saved)
                if !incremental { try FileManager.default.removeItem(at: stale) }
                innerSource.additionalRoots.withLock {
                    $0 = [SourceRoot(agent: innerSource.agent, url: inner, isDefault: false)]
                }
                let adapter = ClaudeCodeSource(roots: [outer, inner])
                let raw = try adapter.discoverResult(scopedTo: [inner.path])
                XCTAssertTrue(raw.files.isEmpty)
                XCTAssertEqual(raw.failures.count, 1)
                XCTAssertEqual(raw.failures.first?.kind, .missingRoot)
                let coordinator = warm ? seeded : IndexCoordinator(database: database, sources: [adapter])
                let update = await (incremental
                    ? coordinator.reconcile(paths: [inner.path], scope: .proseOnly, activity: .fileChanges)
                    : coordinator.indexAllResult(scope: .proseOnly))
                let retained = try await database.sessions()
                XCTAssertEqual(retained.count, incremental ? 3 : 2, "Incremental=\(incremental), warm=\(warm)")
                XCTAssertTrue(retained.contains { $0.sourcePath == external })
                XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
                let counts = try await database.unresolvedSourceFailureCounts()
                XCTAssertEqual(counts.discoveryFailures, 1)
                try FileManager.default.moveItem(at: saved, to: inner)
                try FileManager.default.removeItem(at: fixture.siblingLink)
                let recovered = await coordinator.indexAllResult(scope: .proseOnly)
                let final = try await database.sessions()
                XCTAssertFalse(final.contains { $0.sourcePath == external })
                XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
            }
        }
    }

    func testWidenedIncrementalPassChecksUnavailableNestedOwner() async throws {
        for splitAdapters in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let fixture = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
            let sibling = outer.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: sibling.appendingPathComponent("live.jsonl"), withDestinationURL: fixture.unrelatedTarget)
            let stale = outer.appendingPathComponent("stale.jsonl")
            try Data(line(1).utf8).write(to: stale)

            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let outerSource = ClaudeCodeSource(roots: [outer])
            await IndexCoordinator(database: database, sources: [outerSource]).indexAll(scope: .proseOnly)
            let captured = TraceFileIO.canonicalPath(fixture.capturedTarget.path).path
            let initial = try await database.sessions()
            let reference = try XCTUnwrap(initial.first { $0.sourcePath == captured }?.navigationReference)
            XCTAssertEqual(reference.root, outer.path)
            XCTAssertEqual(initial.count, 3)

            let shared = ClaudeCodeSource(roots: [outer, inner])
            let nestedSource = ProvenanceRaceSource(root: inner)
            nestedSource.includesBaseRoot.withLock { $0 = false }
            nestedSource.additionalRoots.withLock { $0 = [SourceRoot(agent: .claudeCode, url: inner, isDefault: false)] }
            let sources: [any SessionSource] = splitAdapters ? [outerSource, nestedSource] : [shared]
            let coordinator = IndexCoordinator(database: database, sources: sources)
            _ = await coordinator.reconcile(paths: [sibling.path], scope: .proseOnly, activity: .fileChanges)
            let parked = parent.appendingPathComponent("offline")
            try FileManager.default.moveItem(at: inner, to: parked)
            _ = await coordinator.reconcile(paths: [inner.path], scope: .proseOnly, activity: .fileChanges)
            try FileManager.default.removeItem(at: stale)

            // The sibling alone has no owner scope inside inner, but its known link
            // widens the outer attempt. A shared adapter emits the foreign failure.
            if !splitAdapters {
                let discovery = try shared.discoverResult(scopedTo: [outer.path])
                XCTAssertEqual(discovery.failures.map(\.kind), [.missingRoot])
                XCTAssertEqual(discovery.failures.first?.root, inner)
            }
            let result = await coordinator.reconcile(paths: [sibling.path], scope: .proseOnly, activity: .fileChanges)
            let final = try await database.sessions()
            let health = try await database.sourceHealth()
            XCTAssertEqual(Set(final.map(\.sourcePath)), [captured, TraceFileIO.canonicalPath(fixture.unrelatedTarget.path).path])
            XCTAssertEqual(result.failedReconciliationPaths, [outer.path])
            XCTAssertEqual(result.failedFiles, 1)
            XCTAssertNotNil(health.first { $0.rootPath == inner.path }?.error)
            XCTAssertNil(health.first { $0.rootPath == outer.path }?.error)
            XCTAssertFalse(try XCTUnwrap(result.navigationCoverage).covers(reference))
        }
    }


    func testWidenedScanRetainsNestedRowsWhenDirectoryReturnsBeforeVerification() async throws {
        for splitAdapters in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let sibling = outer.appendingPathComponent("sibling")
            let fixture = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            let siblingAlias = sibling.appendingPathComponent("known.jsonl")
            try FileManager.default.createSymbolicLink(at: siblingAlias, withDestinationURL: fixture.unrelatedTarget)
            let local = inner.appendingPathComponent("local.jsonl")
            try Data(line(1).utf8).write(to: local)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer])]).indexAll(scope: .proseOnly)
            let initial = try await database.sessions()
            XCTAssertEqual(initial.count, 3)
            XCTAssertTrue(initial.allSatisfy { $0.navigationReference?.root == outer.path })

            // The shared adapter can prove absence with just its root-level report.
            // The split adapter must use the walk, because it has no inner owner to report.
            let source = ProvenanceRaceSource(root: outer, nestedRoots: splitAdapters ? [] : [inner],
                                             tracksNestedRoots: splitAdapters)
            let sources: [any SessionSource] = splitAdapters ? [source, ClaudeCodeSource(roots: [inner])] : [source]
            let coordinator = IndexCoordinator(database: database, sources: sources)
            _ = await coordinator.reconcile(paths: [sibling.path], scope: .proseOnly, activity: .fileChanges)

            let parked = parent.appendingPathComponent("offline")
            let innerID = SourceRoot(agent: .claudeCode, url: inner).id
            source.fault.withLock {
                $0 = .aroundDiscovery(before: {
                    try FileManager.default.moveItem(at: inner, to: parked)
                }, after: { result in
                    try FileManager.default.moveItem(at: parked, to: inner)
                    if splitAdapters {
                        XCTAssertTrue(result.failures.isEmpty)
                        guard case .unvisited = result.nestedRootVisits[innerID] else {
                            XCTFail("The built-in walk did not capture the unvisited nested root")
                            return
                        }
                    } else {
                        XCTAssertEqual(result.failures.map(\.kind), [.missingRoot])
                        XCTAssertTrue(result.nestedRootVisits.isEmpty)
                    }
                })
            }

            let blocked = await coordinator.reconcile(paths: [sibling.path], scope: .proseOnly, activity: .fileChanges)
            let retained = try await database.sessions()
            XCTAssertEqual(Set(retained.map(\.id)), Set(initial.map(\.id)))
            XCTAssertEqual(blocked.failedReconciliationPaths, [outer.path])
            let health = try await database.sourceHealth()
            XCTAssertNil(health.first { $0.rootPath == outer.path }?.error)
            XCTAssertNotNil(health.first { $0.rootPath == inner.path }?.error)

            try FileManager.default.removeItem(at: fixture.siblingLink)
            try FileManager.default.removeItem(at: siblingAlias)
            let reopened = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let pending = try await reopened.unresolvedRecoveryWork()
            XCTAssertEqual(pending.reconciliationPaths, [outer.path, inner.path])
            let recovery = IndexCoordinator(database: reopened, sources: sources)
            let retried = await recovery.reconcile(paths: pending.reconciliationPaths, scope: .proseOnly, activity: .subtreeRecovery)
            let recovered = try await reopened.sessions()
            XCTAssertEqual(retried.failedFiles, 0)
            XCTAssertEqual(Set(recovered.map(\.sourcePath)),
                           [TraceFileIO.canonicalPath(local.path).path, TraceFileIO.canonicalPath(fixture.capturedTarget.path).path])
            let finished = try await reopened.unresolvedRecoveryWork()
            XCTAssertTrue(finished.reconciliationPaths.isEmpty)
        }
    }

    func testNestedRegularFileReplacementWithholdsOuterCleanupAndRecovery() async throws {
        for alreadyBlocked in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let fixture = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer])]).indexAll(scope: .proseOnly)
            let initial = try await database.sessions()
            XCTAssertEqual(initial.count, 2)

            // A never-seen default root is optional only when it is absent.
            let source = ClaudeCodeSource(roots: alreadyBlocked ? [outer, inner] : [inner, outer])
            let coordinator = IndexCoordinator(database: database, sources: [source])
            let parked = parent.appendingPathComponent("offline")
            try FileManager.default.moveItem(at: inner, to: parked)
            if alreadyBlocked {
                _ = await coordinator.indexAllResult(scope: .proseOnly)
                let pending = try await database.unresolvedRecoveryWork()
                XCTAssertEqual(pending.reconciliationPaths, [outer.path, inner.path])
            }
            try Data("replacement".utf8).write(to: inner)
            let blocked = await coordinator.indexAllResult(scope: .proseOnly)
            let retained = try await database.sessions()
            XCTAssertEqual(Set(retained.map(\.id)), Set(initial.map(\.id)))
            XCTAssertEqual(blocked.failedFiles, 1)
            XCTAssertEqual(blocked.failedReconciliationPaths, [outer.path])
            let blockedHealth = try await database.sourceHealth()
            XCTAssertNil(blockedHealth.first { $0.rootPath == outer.path }?.error)
            XCTAssertEqual(blockedHealth.first { $0.rootPath == inner.path }?.error, "The configured source root is not a directory")
            let pending = try await database.unresolvedRecoveryWork()
            XCTAssertEqual(pending.reconciliationPaths, [outer.path, inner.path])

            try FileManager.default.removeItem(at: inner)
            try FileManager.default.moveItem(at: parked, to: inner)
            try FileManager.default.removeItem(at: fixture.siblingLink)
            let cold = IndexCoordinator(database: database, sources: [source])
            _ = await cold.reconcile(paths: pending.reconciliationPaths, scope: .proseOnly, activity: .subtreeRecovery)
            let remaining = try await database.sessions()
            XCTAssertEqual(remaining.map(\.sourcePath), [TraceFileIO.canonicalPath(fixture.capturedTarget.path).path])
            let finished = try await database.unresolvedRecoveryWork()
            XCTAssertTrue(finished.reconciliationPaths.isEmpty)
        }
    }


    func testUnreadableOrReplacedNestedDirectoryKeepsOnlyOwnerDiagnostic() async throws {
        for replace in [false, true] {
            if !replace && geteuid() == 0 { continue }
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            _ = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let seed = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer])])
            await seed.indexAll(scope: .proseOnly)
            let initial = try await database.sessions()
            XCTAssertEqual(initial.count, 2)

            let source = ProvenanceRaceSource(root: outer, nestedRoots: [inner], tracksNestedRoots: !replace)
            if replace {
                let parked = parent.appendingPathComponent("original")
                source.fault.withLock {
                    $0 = .aroundDiscovery(before: {
                        try FileManager.default.moveItem(at: inner, to: parked)
                        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
                    }, after: { result in
                        XCTAssertTrue(result.failures.isEmpty)
                        XCTAssertTrue(result.nestedRootVisits.isEmpty)
                    })
                }
            } else {
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: inner.path)
            }
            defer {
                if !replace {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inner.path)
                }
            }

            let update = await IndexCoordinator(database: database, sources: [source]).indexAllResult(scope: .proseOnly)
            let retained = try await database.sessions()
            XCTAssertEqual(Set(retained.map(\.id)), Set(initial.map(\.id)))
            XCTAssertEqual(update.failedFiles, 1)
            XCTAssertEqual(update.failedReconciliationPaths, [outer.path])
            let health = try await database.sourceHealth()
            XCTAssertNil(health.first { $0.rootPath == outer.path }?.error)
            XCTAssertNotNil(health.first { $0.rootPath == inner.path }?.error)
        }
    }

    func testEmptyOrExcludedNestedDirectoryAndDisjointScopeDoNotBlockCleanup() async throws {
        for name in ["empty", ".hidden"] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent(name)
            let sibling = outer.appendingPathComponent("sibling")
            let fixture = try makeExternalAncestryFixture(in: outer, targetDirectory: parent)
            for path in [inner, sibling] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let source = ClaudeCodeSource(roots: [outer, inner])
            let seeded = IndexCoordinator(database: database, sources: [source])
            await seeded.indexAll(scope: .proseOnly)
            try FileManager.default.removeItem(at: fixture.siblingLink)
            let fullScan = await seeded.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(fullScan.failedFiles, 0)
            let remaining = try await database.sessions()
            XCTAssertEqual(remaining.map(\.sourcePath), [TraceFileIO.canonicalPath(fixture.capturedTarget.path).path])

            try FileManager.default.removeItem(at: inner)
            let cold = IndexCoordinator(database: database, sources: [source])
            let unrelated = await cold.reconcile(paths: [sibling.path], scope: .proseOnly, activity: .fileChanges)
            XCTAssertEqual(unrelated.failedFiles, 0)
            XCTAssertTrue(unrelated.failedReconciliationPaths.isEmpty)
            let pending = try await database.unresolvedRecoveryWork()
            XCTAssertTrue(pending.reconciliationPaths.isEmpty)
        }
    }

    func testFailedAncestorTraversalDoesNotInvalidateReadableNestedOwner() async throws {
        for rejectedStart in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let intermediate = outer.appendingPathComponent("search-only")
            let inner = intermediate.appendingPathComponent("inner")
            let outerRow = inner.appendingPathComponent("outer-owned.jsonl")
            let innerRow = inner.appendingPathComponent("inner-owned.jsonl")
            let manager = FileManager.default
            try manager.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data(line(1, project: "/tmp/OuterOwned").utf8).write(to: outerRow)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let scanner = ProvenanceRaceSource(root: outer)
            let owner = ClaudeCodeSource(roots: [inner])
            await IndexCoordinator(database: database, sources: [scanner]).indexAll(scope: .proseOnly)
            try manager.removeItem(at: outerRow)
            try Data(line(2, project: "/tmp/InnerOwned").utf8).write(to: innerRow)
            await IndexCoordinator(database: database, sources: [owner]).indexAll(scope: .proseOnly)
            let seeded = try await database.sessions()
            XCTAssertEqual(seeded.count, 2)
            try manager.removeItem(at: innerRow)

            if rejectedStart {
                let scope = try XCTUnwrap(scanner.roots[0].scope(forScanPath: owner.roots[0].scanPath,
                    in: scanner.roots[0].mappingContext))
                var failure = DiscoveryFailure(agent: scanner.agent, root: outer, path: scope.scanPath.path,
                    message: "The configured source path changed while Trace was running", requestedScope: scope)
                failure.pathIssue = .rejectedStart
                var result = DiscoveryResult(failures: [failure])
                result.nestedRootVisits[owner.roots[0].id] = .unvisited
                let captured = result
                scanner.fault.withLock { $0 = .result(captured) }
            } else {
                try manager.setAttributes([.posixPermissions: 0o111], ofItemAtPath: intermediate.path)
            }
            defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: intermediate.path) }

            let coordinator = IndexCoordinator(database: database, sources: [scanner, owner])
            let pass = await coordinator.indexAllResult(scope: .proseOnly)
            let health = try await database.sourceHealth()
            let remaining = try await database.sessions()
            XCTAssertEqual(pass.failedFiles, 1, "rejected start: \(rejectedStart)")
            XCTAssertNotNil(health.first { $0.rootPath == outer.path }?.error)
            XCTAssertNil(health.first { $0.rootPath == inner.path }?.error)
            XCTAssertEqual(remaining.map(\.sourcePath), [TraceFileIO.canonicalPath(outerRow.path).path])
            let recovery = try await database.unresolvedRecoveryWork()
            let failedScope = rejectedStart ? inner : intermediate
            XCTAssertEqual(recovery.reconciliationPaths, [TraceFileIO.canonicalPath(failedScope.path).path])
        }
    }

    func testMissingOwnerUnderExcludedDirectoryDoesNotBlockAncestorCleanup() async throws {
        for excludedName in [".hidden", "Excluded.app"] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let excluded = outer.appendingPathComponent(excludedName, isDirectory: true)
            let inner = excluded.appendingPathComponent("inner")
            let fixture = try makeExternalAncestryFixture(in: outer, targetDirectory: parent)
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let source = ClaudeCodeSource(roots: [outer, inner])
            await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
            try FileManager.default.removeItem(at: inner)
            try FileManager.default.removeItem(at: fixture.siblingLink)

            let scanner = source.roots[0], owner = source.roots[1]
            let scope = try XCTUnwrap(scanner.scope(forScanPath: owner.scanPath, in: scanner.mappingContext))
            let narrow = try source.discoverResult(scopedTo: [inner.path],
                tracking: .init(scannerID: scanner.id, directories: [owner.id: scope]))
            guard case .excluded = narrow.nestedRootVisits[owner.id] else {
                XCTFail("A narrow start under \(excludedName) must honor the same exclusion as a full walk")
                continue
            }

            let cold = IndexCoordinator(database: database, sources: [source])
            let pass = await cold.indexAllResult(scope: .proseOnly)
            let health = try await database.sourceHealth()
            let remaining = try await database.sessions()
            let recovery = try await database.unresolvedRecoveryWork()
            XCTAssertEqual(pass.failedFiles, 1, excludedName)
            XCTAssertNotNil(health.first { $0.rootPath == inner.path }?.error, excludedName)
            XCTAssertNil(health.first { $0.rootPath == outer.path }?.error, excludedName)
            XCTAssertEqual(remaining.map(\.sourcePath), [TraceFileIO.canonicalPath(fixture.capturedTarget.path).path], excludedName)
            XCTAssertEqual(recovery.reconciliationPaths, [TraceFileIO.canonicalPath(inner.path).path], excludedName)
        }
    }

    func testNestedDefaultBlocksOuterCleanupOnlyAfterItHasBeenScanned() async throws {
        for previouslyScanned in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("optional")
            let fixture = try makeExternalAncestryFixture(in: outer, targetDirectory: parent)
            if previouslyScanned {
                try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            }
            let source = ClaudeCodeSource(roots: [inner, outer])
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [source])
            await coordinator.indexAll(scope: .proseOnly)
            let initial = try await database.sessions()
            let stale = TraceFileIO.canonicalPath(fixture.unrelatedTarget.path).path
            let reference = try XCTUnwrap(initial.first { $0.sourcePath == stale }?.navigationReference)
            if previouslyScanned { try FileManager.default.removeItem(at: inner) }
            try FileManager.default.removeItem(at: fixture.siblingLink)

            let result = await coordinator.indexAllResult(scope: .proseOnly)
            let remaining = try await database.sessions()
            let health = try await database.sourceHealth()
            let retry = try await database.unresolvedRecoveryWork()
            XCTAssertEqual(remaining.contains { $0.sourcePath == stale }, previouslyScanned)
            XCTAssertEqual(try XCTUnwrap(result.navigationCoverage).covers(reference), !previouslyScanned)
            XCTAssertEqual(result.failedFiles, previouslyScanned ? 1 : 0)
            XCTAssertEqual(retry.reconciliationPaths.contains(outer.path), previouslyScanned)
            XCTAssertEqual(health.first { $0.rootPath == inner.path }?.lastScanMilliseconds != nil, previouslyScanned)
        }
    }

    func testNestedBlockedOuterCleanupSurvivesReopenNarrowRetryAndCancellation() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let fixture = try makeExternalAncestryFixture(in: inner, targetDirectory: parent)
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        let source = ClaudeCodeSource(roots: [outer, inner])
        let stale = TraceFileIO.canonicalPath(fixture.unrelatedTarget.path).path
        let parked = parent.appendingPathComponent("offline")
        do {
            let database = try IndexDatabase(url: databaseURL)
            await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer])]).indexAll(scope: .proseOnly)
            let seed = try await database.sessions()
            XCTAssertEqual(seed.count, 2)
            XCTAssertTrue(seed.allSatisfy { $0.navigationReference?.root == outer.path })
            let coordinator = IndexCoordinator(database: database, sources: [source])
            _ = await coordinator.reconcile(paths: [fixture.subtree.path], scope: .proseOnly, activity: .fileChanges)
            #if DEBUG
            let history = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
            XCTAssertEqual(history.count, 1, "the second alias is absent from this coordinator's history")
            #endif
            try FileManager.default.moveItem(at: inner, to: parked)
            let blocked = await coordinator.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(blocked.failedReconciliationPaths, [outer.path])
            let retained = try await database.sessions()
            XCTAssertEqual(retained.first { $0.sourcePath == stale }?.navigationReference?.root, outer.path)
        }

        try FileManager.default.moveItem(at: parked, to: inner)
        try FileManager.default.removeItem(at: fixture.siblingLink)
        let reopened = try IndexDatabase(url: databaseURL)
        let saved = try await reopened.unresolvedRecoveryWork()
        XCTAssertEqual(saved.reconciliationPaths, [inner.path, outer.path])
        let cold = IndexCoordinator(database: reopened, sources: [source])
        let narrow = await cold.reconcile(paths: [inner.path], scope: .proseOnly, activity: .subtreeRecovery)
        XCTAssertEqual(narrow.failedFiles, 0)
        let stillPending = try await reopened.unresolvedRecoveryWork()
        XCTAssertEqual(stillPending.reconciliationPaths, [outer.path])

        let cancelBeforeCleanup: @Sendable (IndexProgress) async -> Void = { progress in
            if progress.phase == .reconciling {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let canceled = await Task {
            await cold.reconcile(paths: stillPending.reconciliationPaths, scope: .proseOnly,
                                 activity: .subtreeRecovery, progress: cancelBeforeCleanup)
        }.value
        XCTAssertEqual(canceled.phase, .cancelled)
        let interrupted = try await reopened.unresolvedRecoveryWork()
        XCTAssertEqual(interrupted.reconciliationPaths, [outer.path])
        let beforeRetry = try await reopened.sessions()
        XCTAssertTrue(beforeRetry.contains { $0.sourcePath == stale })

        let result = await cold.reconcile(paths: interrupted.reconciliationPaths, scope: .proseOnly, activity: .subtreeRecovery)
        XCTAssertEqual(result.phase, .complete)
        let remaining = try await reopened.sessions()
        XCTAssertFalse(remaining.contains { $0.sourcePath == stale })
        let recovered = try await reopened.unresolvedRecoveryWork()
        XCTAssertTrue(recovered.reconciliationPaths.isEmpty)
    }

    func testScopedMissingRootOnlySuppressesNeverScannedAbsentDefault() async throws {
        enum Mode: CaseIterable { case neverScanned, scanned, mixed, present }
        for mode in Mode.allCases {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("default")
            let subtree = inner.appendingPathComponent("sub")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            if mode == .scanned || mode == .present {
                try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            }
            if mode == .scanned {
                let seed = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [inner])])
                await seed.indexAll(scope: .proseOnly)
                try FileManager.default.removeItem(at: inner)
            }

            let source = ProvenanceRaceSource(root: inner)
            let missing = DiscoveryFailure(agent: source.agent, root: inner, path: subtree.path,
                message: "Source root is unavailable", kind: .missingRoot, requestedScopePath: subtree.path)
            var failures = [missing]
            if mode == .mixed {
                failures.append(.init(agent: source.agent, root: inner, path: subtree.path, message: "Unreadable"))
            }
            let result = DiscoveryResult(failures: failures)
            source.fault.withLock { $0 = .result(result) }
            let coordinator = IndexCoordinator(database: database, sources: [source])
            let update = await coordinator.reconcile(paths: [subtree.path], scope: .proseOnly, activity: .subtreeRecovery)
            let health = try await database.sourceHealth()
            XCTAssertEqual(update.failedFiles, mode == .neverScanned ? 0 : 1, "\(mode)")
            XCTAssertEqual(health.first?.lastScanMilliseconds == nil, mode == .neverScanned, "\(mode)")

            if mode == .neverScanned {
                let builtIn = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [inner, outer])])
                let full = await builtIn.indexAllResult(scope: .proseOnly)
                let recovery = try await database.unresolvedRecoveryWork()
                XCTAssertEqual(full.failedFiles, 0)
                XCTAssertTrue(recovery.reconciliationPaths.isEmpty)
            }
        }
    }

    func testNonDirectoryAncestorIsOptionalOnlyForNeverScannedDefault() async throws {
        enum Mode: CaseIterable { case neverScannedDefault, scannedDefault, explicitRoot }
        for mode in Mode.allCases {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let component = outer.appendingPathComponent("component")
            let inner = component.appendingPathComponent("inner")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let source = ClaudeCodeSource(roots: mode == .explicitRoot ? [outer, inner] : [inner, outer])
            let coordinator = IndexCoordinator(database: database, sources: [source])
            if mode == .scannedDefault {
                try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
                await coordinator.indexAll(scope: .proseOnly)
                try FileManager.default.removeItem(at: component)
            }
            try Data("file at the parent path".utf8).write(to: component)
            if mode == .neverScannedDefault {
                let narrow = await coordinator.reconcile(paths: [inner.path], scope: .proseOnly, activity: .subtreeRecovery)
                XCTAssertEqual(narrow.failedFiles, 0)
                XCTAssertTrue(narrow.failedReconciliationPaths.isEmpty)
            }
            let pass = await coordinator.indexAllResult(scope: .proseOnly)
            let health = try await database.sourceHealth()
            let nestedHealth = try XCTUnwrap(health.first { $0.rootPath == inner.path })
            let optional = mode == .neverScannedDefault
            XCTAssertEqual(nestedHealth.error == nil, optional, "\(mode)")
            XCTAssertEqual(nestedHealth.lastScanMilliseconds == nil, optional, "\(mode)")
            XCTAssertEqual(pass.failedReconciliationPaths.isEmpty, optional, "\(mode)")
            let recovery = try await database.unresolvedRecoveryWork()
            XCTAssertEqual(recovery.reconciliationPaths.contains(TraceFileIO.canonicalPath(outer.path).path), !optional, "\(mode)")
        }
    }

    func testDescriptorExhaustionWithholdsCoverageWithoutStampingRootHealth() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
        let fixture = try makeExternalAncestryFixture(in: outer, targetDirectory: parent)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let scanner = ClaudeCodeSource(roots: [outer])
        let owner = ProvenanceRaceSource(root: inner)
        await IndexCoordinator(database: database, sources: [scanner]).indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: fixture.siblingLink)
        let coordinator = IndexCoordinator(database: database, sources: [scanner, owner])
        for code in [POSIXErrorCode.EMFILE, .ENFILE] {
            owner.fault.withLock { $0 = .throwing(code) }
            let pass = await coordinator.indexAllResult(scope: .proseOnly)
            let health = try await database.sourceHealth()
            let nestedHealth = try XCTUnwrap(health.first { $0.rootPath == inner.path })
            let remaining = try await database.sessions()
            XCTAssertEqual(pass.failedFiles, 1)
            XCTAssertEqual(pass.failedReconciliationPaths, [TraceFileIO.canonicalPath(outer.path).path])
            XCTAssertNil(nestedHealth.error)
            XCTAssertNil(nestedHealth.lastScanMilliseconds)
            XCTAssertEqual(remaining.count, 2)
        }
        owner.fault.withLock { $0 = .none }
        let recovered = await coordinator.indexAllResult(scope: .proseOnly)
        let final = try await database.sessions()
        XCTAssertEqual(recovered.failedFiles, 0)
        XCTAssertEqual(final.map(\.sourcePath), [TraceFileIO.canonicalPath(fixture.capturedTarget.path).path])
    }

    func testNestedVisitTrackingAcrossDepthsAndNarrowStarts() throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let start = outer.appendingPathComponent("start")
        let shallow = start.appendingPathComponent("Shallow")
        let deep = start.appendingPathComponent("other/level/Deep")
        let manager = FileManager.default
        for root in [shallow, deep] { try manager.createDirectory(at: root, withIntermediateDirectories: true) }
        let source = ClaudeCodeSource(roots: [outer])
        let scanner = source.roots[0], context = scanner.mappingContext
        let deepSpelling = context.scanPath.isCaseSensitive ? deep : deep.deletingLastPathComponent().appendingPathComponent("deep")
        func tracking(_ paths: [URL]) throws -> NestedRootTracking {
            let owners = try paths.map { url in
                let scope = try XCTUnwrap(scanner.lexicalDiscoveryScope(url.path, in: context))
                return (String(url.lastPathComponent.lowercased()), scope)
            }
            return .init(scannerID: scanner.id, directories: Dictionary(uniqueKeysWithValues: owners))
        }
        let tracked = try tracking([shallow, deepSpelling])
        for paths in [Set([outer.path]), Set([start.path]), Set([deep.path])] {
            let result = try source.discoverResult(scopedTo: paths, tracking: tracked)
            guard case let .observed(observation) = result.nestedRootVisits["deep"] else {
                XCTFail("Deep root was not observed for \(paths)")
                continue
            }
            XCTAssertTrue(observation.status?.isDirectory == true)
            if !paths.contains(deep.path) {
                guard case let .observed(observation) = result.nestedRootVisits["shallow"] else {
                    XCTFail("Shallow root was not observed for \(paths)")
                    continue
                }
                XCTAssertTrue(observation.status?.isDirectory == true)
            }
        }
        try manager.removeItem(at: deep)
        try Data().write(to: deep)
        let result = try source.discoverResult(scopedTo: [start.path], tracking: tracked)
        guard case let .observed(observation) = result.nestedRootVisits["deep"] else {
            return XCTFail("The file replacing the nested directory was not observed")
        }
        XCTAssertEqual(observation.status, .notDirectory)
    }

    func testNestedVisitDescriptorExhaustionDoesNotPersistRootHealth() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let starts = [inner.appendingPathComponent("a"), inner.appendingPathComponent("b")]
        for start in starts { try FileManager.default.createDirectory(at: start, withIntermediateDirectories: true) }
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let scanner = ProvenanceRaceSource(root: outer)
        let coordinator = IndexCoordinator(database: database, sources: [scanner, ClaudeCodeSource(roots: [inner])])
        let identity = NestedDirectoryStatus.observe(inner.path)
        XCTAssertTrue(identity.isDirectory)
        let other = NestedDirectoryStatus.directory(device: 0, inode: 0)
        for observations in [[.descriptorLimit, identity], [identity, .descriptorLimit], [identity, other]] {
            let remaining = OSAllocatedUnfairLock(initialState: observations)
            scanner.fault.withLock {
                $0 = .observingNestedDirectories { path in
                    XCTAssertEqual(path, TraceFileIO.canonicalPath(inner.path).path)
                    return remaining.withLock { $0.isEmpty ? .unreadable : $0.removeFirst() }
                }
            }
            let result = await coordinator.reconcile(paths: Set(starts.map(\.path)), scope: .proseOnly, activity: .subtreeRecovery)
            let health = try await database.sourceHealth()
            let nested = try XCTUnwrap(health.first { $0.rootPath == inner.path })
            let recovery = try await database.unresolvedRecoveryWork()
            let ancestor = TraceFileIO.canonicalPath(outer.path).path
            XCTAssertTrue(remaining.withLock { $0.isEmpty })
            XCTAssertTrue(result.failedReconciliationPaths.contains(ancestor))
            XCTAssertTrue(recovery.reconciliationPaths.contains(ancestor))
            if observations.contains(.descriptorLimit) {
                XCTAssertNil(nested.error)
                XCTAssertNil(nested.lastScanMilliseconds)
            } else {
                XCTAssertNotNil(nested.error)
                XCTAssertNotNil(nested.lastScanMilliseconds)
            }
        }
    }

    #if DEBUG
    func testRecoveredNestedRootRoutesExternalReadFailures() async throws {
        enum Failure: CaseIterable, Sendable {
            case transient, persistent, emfile, wrappedENFILE, ordinaryEMFILE, ordinaryWrappedENFILE

            var error: any Error {
                switch self {
                case .transient, .persistent:
                    SessionSourceError.malformedRecord("synthetic selected failure")
                case .emfile, .ordinaryEMFILE:
                    POSIXError(.EMFILE)
                case .wrappedENFILE, .ordinaryWrappedENFILE:
                    NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue,
                        userInfo: [NSUnderlyingErrorKey: POSIXError(.ENFILE)])
                }
            }

            var retryDelay: Duration {
                switch self {
                case .transient, .persistent, .ordinaryEMFILE, .ordinaryWrappedENFILE: .seconds(5)
                case .emfile, .wrappedENFILE: .seconds(10)
                }
            }
        }

        for failure in Failure.allCases {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let marker = outer.appendingPathComponent("whole-scan.jsonl")
            let external = parent.appendingPathComponent("external.jsonl")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data(line(1).utf8).write(to: marker)
            try Data(line(2).utf8).write(to: external)
            try FileManager.default.createSymbolicLink(at: outer.appendingPathComponent("link.jsonl"), withDestinationURL: external)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let clock = TestClock<Duration>()
            let failures = MutableFailureSelection([])
            let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [outer, inner]),
                failures: failures, readError: { failure.error })
            let coordinator = IndexCoordinator(database: database, sources: [source], clock: clock)
            await coordinator.indexAll(scope: .proseOnly)
            try FileManager.default.removeItem(at: inner)

            let markerPath = TraceFileIO.canonicalPath(marker.path).path
            let externalPath = TraceFileIO.canonicalPath(external.path).path
            let wholeScans = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])
            let externalFailures = OSAllocatedUnfairLock(initialState: 0)
            let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
            let acknowledgments = OSAllocatedUnfairLock(initialState: 0)
            let ledger = IndexCheckpointLedger()
            ledger.seed(stream: "outer", checkpoint: nil)
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
                if update.phase == .indexing, update.currentPath == markerPath {
                    wholeScans.withLock { _ = $0.insert(update.passID) }
                }
                if update.phase == .complete, update.failedPaths.contains(externalPath) {
                    externalFailures.withLock { $0 += 1 }
                }
            }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let value = updates["outer"] { checkpoints.withLock { $0.append(value.value) } }
            })
            let reservation = ledger.reserve(watermarks: ["outer": 42], streamRoots: ["outer": [outer.path]],
                hasIndexWork: true, reconciliationPaths: [inner.path])
            await scheduler.request(reconciliationPaths: [inner.path],
                onOrdinaryWorkCompleted: { acknowledgments.withLock { $0 += 1 } },
                checkpointReservations: [reservation], navigationWork: [])
            await scheduler.waitUntilIdle()
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            failures.replace(with: [external.lastPathComponent])
            try Data((line(2) + line(3)).utf8).write(to: external)
            let failedScans: Int
            if failure == .ordinaryEMFILE || failure == .ordinaryWrappedENFILE {
                await scheduler.request(reconciliationPaths: [outer.path])
                await scheduler.waitUntilIdle()
                XCTAssertEqual(wholeScans.withLock { $0.count }, 1, "Descriptor pressure preserves the pending deadline")
                if failure == .ordinaryEMFILE {
                    await clock.advance(by: .seconds(4))
                    await scheduler.waitUntilIdle()
                    XCTAssertEqual(wholeScans.withLock { $0.count }, 1)
                    await clock.advance(by: .seconds(1) + .nanoseconds(1))
                    failedScans = 2
                } else {
                    // The ordinary retry can satisfy the deferred scan.
                    failedScans = 1
                }
            } else {
                await clock.advance(by: .seconds(5) + .nanoseconds(1))
                failedScans = 1
            }
            try await waitForCondition { externalFailures.withLock { $0 == failedScans } }
            await scheduler.waitUntilIdle()
            let dormantScopes = await scheduler.dormantReconciliationPathsForTesting
            XCTAssertTrue(dormantScopes.isEmpty, "\(failure)")
            XCTAssertEqual(wholeScans.withLock { $0.count }, failedScans, "\(failure)")
            XCTAssertTrue(checkpoints.withLock { $0.isEmpty }, "\(failure)")
            XCTAssertEqual(acknowledgments.withLock { $0 }, 0, "\(failure)")

            if failure != .persistent { failures.replace(with: []) }
            await clock.advance(by: failure.retryDelay - .seconds(1))
            await scheduler.waitUntilIdle()
            XCTAssertEqual(wholeScans.withLock { $0.count }, failedScans, "\(failure) ran before its deadline")
            await clock.advance(by: .seconds(1) + .nanoseconds(1))
            if failure == .persistent {
                try await waitForCondition { externalFailures.withLock { $0 == 2 } }
                await scheduler.waitUntilIdle()
                await clock.advance(by: .seconds(180))
                await scheduler.waitUntilIdle()
                XCTAssertEqual(wholeScans.withLock { $0.count }, 2, "Only one ordinary retry is allowed")
                let pending = try await database.unresolvedRecoveryWork()
                XCTAssertTrue(pending.filePaths.contains(externalPath))
                XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
                XCTAssertEqual(acknowledgments.withLock { $0 }, 0)

                failures.replace(with: [])
                await scheduler.request(paths: [external.path], reconciliationPaths: [outer.path])
            }
            try await waitForCondition { checkpoints.withLock { $0 == [42] } }
            await scheduler.waitUntilIdle()
            XCTAssertEqual(wholeScans.withLock { $0.count }, failedScans + (failure == .persistent ? 2 : 1), "\(failure)")
            XCTAssertEqual(acknowledgments.withLock { $0 }, 1, "\(failure)")
            let retained = await scheduler.retainedOrdinaryReceiptCountForTesting
            XCTAssertEqual(retained, 0, "\(failure)")
            await scheduler.stop()
            try await clock.checkSuspension()
        }
    }

    func testNestedHandoffRetriesOnlyTheRetiredAncestorInAMixedPass() async throws {
        let parent = try directory()
        let roots = ["a", "b"].map { parent.appendingPathComponent($0) }
        let owners = roots.map { $0.appendingPathComponent("owner") }
        let targets = ["a-target.jsonl", "b-target.jsonl"].map { parent.appendingPathComponent($0) }
        let shared = parent.appendingPathComponent("shared.jsonl")
        let otherRoot = parent.appendingPathComponent("other")
        let unrelated = otherRoot.appendingPathComponent("unrelated.jsonl")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: unrelated)
        try Data(line(1).utf8).write(to: shared)
        for index in roots.indices {
            try FileManager.default.createDirectory(at: owners[index], withIntermediateDirectories: true)
            try Data(line(1).utf8).write(to: targets[index])
            try FileManager.default.createSymbolicLink(at: roots[index].appendingPathComponent("link.jsonl"),
                withDestinationURL: targets[index])
            try FileManager.default.createSymbolicLink(at: roots[index].appendingPathComponent("shared-link.jsonl"),
                withDestinationURL: shared)
        }
        let failures = MutableFailureSelection([])
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: roots + owners + [otherRoot]), failures: failures)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [source], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        for owner in owners { try FileManager.default.removeItem(at: owner) }

        let targetPaths = targets.map { TraceFileIO.canonicalPath($0.path).path }
        let sharedPath = TraceFileIO.canonicalPath(shared.path).path
        let unrelatedPath = TraceFileIO.canonicalPath(unrelated.path).path
        let expectedFailures = Set(targetPaths + [sharedPath])
        let failedTogether = OSAllocatedUnfairLock(initialState: false)
        let secondAttempts = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let handled = OSAllocatedUnfairLock(initialState: 0)
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let pauseNext = OSAllocatedUnfairLock(initialState: false)
        let probeGate = DispatchSemaphore(value: 0)
        let scanGate = BatchLatch()
        defer {
            probeGate.signal()
            probeGate.signal()
            Task { await scanGate.release() }
        }
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "first", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .indexing, update.currentPath == targetPaths[1] {
                secondAttempts.withLock { _ = $0.insert(update.passID) }
            }
            if update.phase == .complete {
                if expectedFailures.isSubset(of: update.failedPaths) { failedTogether.withLock { $0 = true } }
                if pauseNext.withLock({ $0 }) { await scanGate.pauseOnce() }
            }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            if let value = updates["first"] { checkpoints.withLock { $0.append(value.value) } }
        })
        await scheduler.setNestedDirectoryProbeForTesting { _ in
            checks.withLock { $0 += 1 }
            return probeGate.wait(timeout: .now() + 10) == .success
        }
        await scheduler.setNestedProbeHandledForTesting { handled.withLock { $0 += 1 } }
        let reservation = ledger.reserve(watermarks: ["first": 42], streamRoots: ["first": [roots[0].path, shared.path]],
            hasIndexWork: true, paths: [shared.path], reconciliationPaths: [owners[0].path])
        await scheduler.request(reconciliationPaths: Set(owners.map(\.path)), checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        try FileManager.default.createDirectory(at: owners[0], withIntermediateDirectories: true)
        failures.replace(with: Set((targets + [shared]).map(\.lastPathComponent)))
        for target in targets + [shared] { try Data((line(1) + line(2)).utf8).write(to: target) }
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { checks.withLock { $0 == 2 } }
        // Let both probes become ready before selecting a single nested batch.
        pauseNext.withLock { $0 = true }
        await scheduler.request(paths: [parent.appendingPathComponent("unrelated").path])
        try await scanGate.waitForPause()
        probeGate.signal()
        probeGate.signal()
        try await waitForCondition { handled.withLock { $0 == 2 } }
        pauseNext.withLock { $0 = false }
        await scanGate.release()
        try await waitForCondition { failedTogether.withLock { $0 } }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(secondAttempts.withLock { $0.count }, 1)
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        let dormantWhileBlocked = await scheduler.dormantFilePathsForTesting
        XCTAssertTrue(dormantWhileBlocked.isEmpty)

        failures.replace(with: [targets[1].lastPathComponent])
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { checkpoints.withLock { $0 == [42] } }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(secondAttempts.withLock { $0.count }, 1)
        let outstanding = try await database.unresolvedRecoveryWork()
        let secondRoot = TraceFileIO.canonicalPath(roots[1].path).path
        XCTAssertTrue(outstanding.reconciliationPaths.contains(secondRoot))

        failures.replace(with: [targets[1].lastPathComponent, unrelated.lastPathComponent])
        try Data((line(1) + line(2)).utf8).write(to: unrelated)
        await scheduler.request(paths: [unrelated.path])
        await scheduler.waitUntilIdle()
        try FileManager.default.createDirectory(at: owners[1], withIntermediateDirectories: true)
        failures.replace(with: [unrelated.lastPathComponent])
        await scheduler.setNestedDirectoryProbeForTesting { NestedDirectoryStatus.observe($0).isDirectory }
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { secondAttempts.withLock { $0.count } == 2 }
        await scheduler.waitUntilIdle()
        let recovered = try await database.unresolvedRecoveryWork()
        XCTAssertFalse(recovered.reconciliationPaths.contains(secondRoot))
        let dormantAfterRecovery = await scheduler.dormantFilePathsForTesting
        XCTAssertEqual(dormantAfterRecovery, [unrelatedPath])

        failures.replace(with: [])
        await scheduler.request(paths: [unrelated.path])
        await scheduler.waitUntilIdle()
        let dormantAfterRequest = await scheduler.dormantFilePathsForTesting
        XCTAssertTrue(dormantAfterRequest.isEmpty)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testOrdinaryDescriptorFailureRetainsNewNavigationWorkAndRetryDeadline() async throws {
        for ordinaryRetrySucceeds in [true, false] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let file = outer.appendingPathComponent("stale.jsonl")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data(line(1).utf8).write(to: file)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let clock = TestClock<Duration>()
            let scanner = ProvenanceRaceSource(root: outer)
            let coordinator = IndexCoordinator(database: database, sources: [scanner, ClaudeCodeSource(roots: [inner])], clock: clock)
            await coordinator.indexAll(scope: .proseOnly)
            let seeded = try await database.sessions()
            let reference = try XCTUnwrap(seeded.first?.navigationReference)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.removeItem(at: inner)

            let ancestor = scanner.roots[0].scanPath
            let failedPasses = OSAllocatedUnfairLock(initialState: 0)
            let acknowledgments = OSAllocatedUnfairLock(initialState: 0)
            let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
            let ledger = IndexCheckpointLedger()
            let navigation = IndexNavigationWorkLedger()
            let coverage = OSAllocatedUnfairLock<IndexNavigationCoverage?>(initialState: nil)
            ledger.seed(stream: "outer", checkpoint: nil)
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
                guard update.phase == .complete else { return }
                coverage.withLock { $0 = update.navigationCoverage }
                if update.failedReconciliationPaths.contains(ancestor.path) { failedPasses.withLock { $0 += 1 } }
            }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let value = updates["outer"] { checkpoints.withLock { $0.append(value.value) } }
            })
            await scheduler.request(reconciliationPaths: [inner.path])
            await scheduler.waitUntilIdle()

            // A failed deferred scan sets a backoff that matching events cannot advance.
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            scanner.fault.withLock { $0 = .throwing(.EMFILE) }
            await clock.advance(by: .seconds(5) + .nanoseconds(1))
            await scheduler.request()
            try await waitForCondition { failedPasses.withLock { $0 } == 2 }
            await scheduler.waitUntilIdle()

            let reservation = ledger.reserve(watermarks: ["outer": 42], streamRoots: ["outer": [outer.path]],
                hasIndexWork: true, reconciliationPaths: [outer.path])
            let work = navigation.reserve(canonicalPaths: [], canonicalReconciliationPaths: [ancestor])
            await scheduler.request(reconciliationPaths: [outer.path],
                onOrdinaryWorkCompleted: { acknowledgments.withLock { $0 += 1 } },
                checkpointReservations: [reservation], navigationWork: work)
            await scheduler.waitUntilIdle()
            XCTAssertEqual(failedPasses.withLock { $0 }, 3)
            XCTAssertEqual(navigation.countsForTesting["pendingReceipts"], 1)
            XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
            XCTAssertEqual(acknowledgments.withLock { $0 }, 0)

            if ordinaryRetrySucceeds { scanner.fault.withLock { $0 = .none } }
            await clock.advance(by: .seconds(4))
            await scheduler.request()
            await scheduler.waitUntilIdle()
            XCTAssertEqual(failedPasses.withLock { $0 }, 3)
            XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
            await clock.advance(by: .seconds(1) + .nanoseconds(1))
            await scheduler.request()
            if !ordinaryRetrySucceeds {
                try await waitForCondition { failedPasses.withLock { $0 } == 4 }
                await scheduler.waitUntilIdle()
                XCTAssertEqual(navigation.countsForTesting["pendingReceipts"], 1)
                XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
                XCTAssertEqual(acknowledgments.withLock { $0 }, 0)
                scanner.fault.withLock { $0 = .none }
                await clock.advance(by: .seconds(5) + .nanoseconds(1))
                await scheduler.request()
            }
            try await waitForCondition { checkpoints.withLock { $0 == [42] } }
            await scheduler.waitUntilIdle()
            XCTAssertEqual(navigation.countsForTesting["pendingReceipts"], 0)
            XCTAssertTrue(navigation.permitsAbsence(reference, coverage: try XCTUnwrap(coverage.withLock { $0 })))
            XCTAssertEqual(acknowledgments.withLock { $0 }, 1)
            let acceptedProbes = await scheduler.nestedAvailabilityProbeCountForTesting
            XCTAssertEqual(acceptedProbes, ordinaryRetrySucceeds ? 1 : 2)
            let retainedReceipts = await scheduler.retainedOrdinaryReceiptCountForTesting
            XCTAssertEqual(retainedReceipts, 0)
            await scheduler.stop()
            try await clock.checkSuspension()
        }
    }

    func testNewDeferredRetryTakesDescriptorLimitedSiblingFromSpentOrdinaryRetry() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let sibling = outer.appendingPathComponent("sibling")
        let unrelated = parent.appendingPathComponent("unrelated")
        for root in [inner, sibling, unrelated] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let scanner = ProvenanceRaceSource(root: outer)
        let unrelatedSource = ProvenanceRaceSource(root: unrelated)
        let clock = TestClock<Duration>()
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database,
            sources: [scanner, ClaudeCodeSource(roots: [inner]), unrelatedSource], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        let passes = OSAllocatedUnfairLock(initialState: 0)
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "outer", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .complete { passes.withLock { $0 += 1 } }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            if let value = updates["outer"] { checkpoints.withLock { $0.append(value.value) } }
        })
        scanner.fault.withLock { $0 = .throwing(.EMFILE) }
        unrelatedSource.fault.withLock { $0 = .throwing(.EACCES) }
        let reservation = ledger.reserve(watermarks: ["outer": 42], streamRoots: ["outer": [outer.path]],
            hasIndexWork: true, reconciliationPaths: [outer.path])
        await scheduler.request(reconciliationPaths: [outer.path, unrelated.path], checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(passes.withLock { $0 }, 1)

        try FileManager.default.removeItem(at: inner)
        var siblingFailure = DiscoveryFailure(agent: scanner.agent, root: outer, path: sibling.path,
            message: "Could not open another file", requestedScopePath: sibling.path)
        siblingFailure.pathIssue = .descriptorLimit
        scanner.fault.withLock { [siblingFailure] in $0 = .additionalFailure(siblingFailure) }
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { passes.withLock { $0 == 2 } }
        await scheduler.waitUntilIdle()
        let unrelatedPath = unrelatedSource.roots[0].scanPath.path
        let dormantAfterOrdinary = await scheduler.dormantReconciliationPathsForTesting
        XCTAssertEqual(dormantAfterOrdinary, [unrelatedPath])
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })

        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        scanner.fault.withLock { $0 = .none }
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { checkpoints.withLock { $0 == [42] } }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(passes.withLock { $0 }, 3)
        unrelatedSource.fault.withLock { $0 = .none }
        await scheduler.request(reconciliationPaths: [unrelated.path])
        await scheduler.waitUntilIdle()
        let remainingDormant = await scheduler.dormantReconciliationPathsForTesting
        XCTAssertTrue(remainingDormant.isEmpty)
        XCTAssertEqual(passes.withLock { $0 }, 4)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testNestedRetrySurvivesDescriptorExhaustionInAncestorScan() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let target = parent.appendingPathComponent("external.jsonl")
        let linkDirectory = outer.appendingPathComponent("links")
        let link = linkDirectory.appendingPathComponent("linked.jsonl")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: linkDirectory, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let scanner = ProvenanceRaceSource(root: outer)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [scanner, ClaudeCodeSource(roots: [inner])], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        let seeded = try await database.sessions()
        XCTAssertEqual(seeded.count, 1)
        try FileManager.default.removeItem(at: inner)
        let ancestor = scanner.roots[0].scanPath.path
        let failedRetries = OSAllocatedUnfairLock(initialState: 0)
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let acknowledgments = OSAllocatedUnfairLock(initialState: 0)
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "outer", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { progress in
            if progress.phase == .complete, progress.failedReconciliationPaths.contains(ancestor) {
                failedRetries.withLock { $0 += 1 }
            }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            if let value = updates["outer"] { checkpoints.withLock { $0.append(value.value) } }
        })
        let reservation = ledger.reserve(watermarks: ["outer": 42], streamRoots: ["outer": [outer.path]],
            hasIndexWork: true, reconciliationPaths: [inner.path])
        await scheduler.request(reconciliationPaths: [inner.path], onRebuildReset: {}, onRebuildDeferred: {},
            onOrdinaryWorkCompleted: { acknowledgments.withLock { $0 += 1 } }, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(failedRetries.withLock { $0 }, 1)

        try FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        scanner.fault.withLock { $0 = .throwing(.EMFILE) }
        // A late TestClock sleeper can stay suspended at the exact deadline.
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { failedRetries.withLock { $0 } == 2 }
        await scheduler.waitUntilIdle()
        let blocked = try await database.unresolvedRecoveryWork()
        let retained = try await database.sessions()
        XCTAssertTrue(blocked.reconciliationPaths.contains(ancestor))
        XCTAssertEqual(retained.count, 1)
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        XCTAssertEqual(acknowledgments.withLock { $0 }, 0)

        // Discovery can see the nested owner and still lack coverage in a sibling.
        var subtreeFailure = DiscoveryFailure(agent: scanner.agent, root: outer, path: linkDirectory.path,
            message: "Could not open another file", requestedScopePath: linkDirectory.path)
        subtreeFailure.pathIssue = .descriptorLimit
        scanner.fault.withLock { [subtreeFailure] in $0 = .additionalFailure(subtreeFailure) }
        await clock.advance(by: .seconds(9))
        await scheduler.waitUntilIdle()
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        await clock.advance(by: .seconds(1) + .nanoseconds(1))
        try await waitForCondition { failedRetries.withLock { $0 } == 3 }
        await scheduler.waitUntilIdle()
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        XCTAssertEqual(acknowledgments.withLock { $0 }, 0)
        let stillRetained = try await database.sessions()
        XCTAssertEqual(stillRetained.count, 1)

        scanner.fault.withLock { $0 = .none }
        await clock.advance(by: .seconds(20) + .nanoseconds(1))
        try await waitForCondition { checkpoints.withLock { $0 == [42] } }
        await scheduler.waitUntilIdle()
        let recovered = try await database.unresolvedRecoveryWork()
        let remaining = try await database.sessions()
        XCTAssertTrue(recovered.reconciliationPaths.isEmpty)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(acknowledgments.withLock { $0 }, 1)
        let receipts = await scheduler.retainedOrdinaryReceiptCountForTesting
        XCTAssertEqual(receipts, 0)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testWholeAncestorScanReplacesDeferredOwnersAfterPartialScanKeepsThem() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let visible = outer.appendingPathComponent("visible")
        let a = visible.appendingPathComponent("a")
        let b = outer.appendingPathComponent("b")
        for owner in [a, b] { try FileManager.default.createDirectory(at: owner, withIntermediateDirectories: true) }
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [outer, a, b])
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [source], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        let aPath = TraceFileIO.canonicalPath(a.path).path
        let bPath = TraceFileIO.canonicalPath(b.path).path
        let calls = OSAllocatedUnfairLock<[String]>(initialState: [])
        await scheduler.setNestedDirectoryProbeForTesting { path in
            calls.withLock { $0.append(path) }
            return NestedDirectoryStatus.observe(path).isDirectory
        }
        try FileManager.default.removeItem(at: a)
        await scheduler.request(reconciliationPaths: [a.path])
        await scheduler.waitUntilIdle()
        try FileManager.default.removeItem(at: b)
        await scheduler.request(reconciliationPaths: [b.path])
        await scheduler.waitUntilIdle()
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        await clock.advance(by: .seconds(5))
        try await waitForCondition { await scheduler.nestedAvailabilityProbeCountForTesting == 1 }
        await scheduler.waitUntilIdle()
        XCTAssertTrue(calls.withLock { $0.contains(aPath) }, "The partial scan must retain owner A")
        let stillBlocked = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(stillBlocked.reconciliationPaths.contains(source.roots[0].scanPath.path))

        try FileManager.default.removeItem(at: b)
        var hidden = URLResourceValues()
        hidden.isHidden = true
        var directory = visible
        try directory.setResourceValues(hidden)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isHiddenKey]).isHidden, true)
        await scheduler.request(reconciliationPaths: [outer.path])
        await scheduler.waitUntilIdle()
        let partialProbeCalls = calls.withLock { $0.count }
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        await clock.advance(by: .seconds(10))
        try await waitForCondition { await scheduler.nestedAvailabilityProbeCountForTesting == 2 }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(calls.withLock { Array($0.dropFirst(partialProbeCalls)) }, [bPath])
        let recovered = try await database.unresolvedRecoveryWork()
        XCTAssertFalse(recovered.reconciliationPaths.contains(source.roots[0].scanPath.path))
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testBlockedProbeDoesNotDelayAnotherDeferredAncestor() async throws {
        let parent = try directory()
        let a = parent.appendingPathComponent("a"), b = parent.appendingPathComponent("b")
        let aOwner = a.appendingPathComponent("owner"), bOwner = b.appendingPathComponent("owner")
        for root in [a, b] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database,
            sources: [ClaudeCodeSource(roots: [a, aOwner, b, bOwner])], clock: clock)
        let started = OSAllocatedUnfairLock(initialState: false)
        let released = DispatchSemaphore(value: 0)
        defer { released.signal() }
        let finished = OSAllocatedUnfairLock(initialState: false)
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "b", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock,
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let value = updates["b"] { checkpoints.withLock { $0.append(value.value) } }
            })
        let aPath = TraceFileIO.canonicalPath(aOwner.path).path
        await scheduler.setNestedDirectoryProbeForTesting { path in
            if path == aPath {
                started.withLock { $0 = true }
                _ = released.wait(timeout: .now() + 10)
                finished.withLock { $0 = true }
            }
            return NestedDirectoryStatus.observe(path).isDirectory
        }
        await scheduler.request(reconciliationPaths: [aOwner.path])
        await scheduler.waitUntilIdle()
        await clock.advance(by: .seconds(5))
        try await waitForCondition { started.withLock { $0 } }
        await scheduler.request(reconciliationPaths: [bOwner.path], watermarks: ["b": 12], streamRoots: ["b": [b.path]])
        await scheduler.waitUntilIdle()
        try FileManager.default.createDirectory(at: bOwner, withIntermediateDirectories: true)
        await clock.advance(by: .seconds(5))
        try await waitForCondition { checkpoints.withLock { $0 == [12] } }
        XCTAssertFalse(finished.withLock { $0 })
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(recovery.reconciliationPaths.contains(TraceFileIO.canonicalPath(a.path).path))
        XCTAssertFalse(recovery.reconciliationPaths.contains(TraceFileIO.canonicalPath(b.path).path))
        await scheduler.stop()
        released.signal()
        try await waitForCondition { finished.withLock { $0 } }
        try await clock.checkSuspension()
    }

    func testInvalidatedNestedProbeDefersRecheckForFiveSeconds() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let a = outer.appendingPathComponent("a"), b = outer.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer, a, b])], clock: clock)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        let calls = OSAllocatedUnfairLock<[String]>(initialState: [])
        let handled = OSAllocatedUnfairLock(initialState: 0)
        let released = DispatchSemaphore(value: 0)
        defer { released.signal() }
        let aPath = TraceFileIO.canonicalPath(a.path).path, bPath = TraceFileIO.canonicalPath(b.path).path
        await scheduler.setNestedDirectoryProbeForTesting { path in
            let first = calls.withLock {
                $0.append(path)
                return $0.count == 1
            }
            if first { _ = released.wait(timeout: .now() + 10) }
            return true
        }
        await scheduler.setNestedProbeHandledForTesting { handled.withLock { $0 += 1 } }
        await scheduler.request(reconciliationPaths: [a.path])
        await scheduler.waitUntilIdle()
        await clock.advance(by: .seconds(5))
        try await waitForCondition { calls.withLock { $0 == [aPath] } }
        await scheduler.request(reconciliationPaths: [b.path])
        await scheduler.waitUntilIdle()
        released.signal()
        try await waitForCondition { handled.withLock { $0 } == 1 }
        await clock.advance(by: .seconds(4))
        await scheduler.request(reconciliationPaths: [b.path])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(calls.withLock { $0 }, [aPath])
        await clock.advance(by: .seconds(1))
        try await waitForCondition { handled.withLock { $0 } == 2 }
        XCTAssertEqual(calls.withLock { Array($0.dropFirst()).sorted() }, [aPath, bPath].sorted())
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testNestedRetryRunsImmediatelyWhenWholeRootViewClearsOwners() async throws {
        enum State: CaseIterable { case waiting, probing, ready }

        for state in State.allCases {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let clock = TestClock<Duration>()
            let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer, inner])], clock: clock)
            let ledger = IndexCheckpointLedger()
            ledger.seed(stream: "outer", checkpoint: nil)
            let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
            let pauseNext = OSAllocatedUnfairLock(initialState: false)
            let probeStarted = OSAllocatedUnfairLock(initialState: false)
            let probeHandled = OSAllocatedUnfairLock(initialState: false)
            let probeGate = DispatchSemaphore(value: 0)
            let scanGate = BatchLatch()
            defer {
                probeGate.signal()
                Task { await scanGate.release() }
            }
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
                if update.phase == .complete, pauseNext.withLock({ $0 }) { await scanGate.pauseOnce() }
            }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let value = updates["outer"] { checkpoints.withLock { $0.append(value.value) } }
            })
            await scheduler.setNestedDirectoryProbeForTesting { path in
                probeStarted.withLock { $0 = true }
                guard probeGate.wait(timeout: .now() + 10) == .success else { return false }
                return NestedDirectoryStatus.observe(path).isDirectory
            }
            await scheduler.setNestedProbeHandledForTesting { probeHandled.withLock { $0 = true } }
            let reservation = ledger.reserve(watermarks: ["outer": 42], streamRoots: ["outer": [outer.path]],
                hasIndexWork: true, reconciliationPaths: [inner.path])
            await scheduler.request(reconciliationPaths: [inner.path], checkpointReservations: [reservation])
            await scheduler.waitUntilIdle()
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            if state != .waiting {
                await clock.advance(by: .seconds(5) + .nanoseconds(1))
                try await waitForCondition { probeStarted.withLock { $0 } }
            }
            pauseNext.withLock { $0 = state == .ready }
            await scheduler.request(paths: [outer.path])
            if state == .ready {
                try await scanGate.waitForPause()
                probeGate.signal()
                try await waitForCondition { probeHandled.withLock { $0 } }
                XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
                await scanGate.release()
            }
            try await waitForCondition { checkpoints.withLock { $0 == [42] } }
            await scheduler.waitUntilIdle()
            if state == .probing {
                XCTAssertFalse(probeHandled.withLock { $0 })
                probeGate.signal()
                try await waitForCondition { probeHandled.withLock { $0 } }
                await scheduler.waitUntilIdle()
            }
            let acceptedProbes = await scheduler.nestedAvailabilityProbeCountForTesting
            XCTAssertEqual(acceptedProbes, state == .ready ? 1 : 0)
            XCTAssertEqual(checkpoints.withLock { $0 }, [42])
            await scheduler.stop()
            try await clock.checkSuspension()
        }
    }

    func testReadableNestedFailurePreservesBackoffUntilQualifiedRecovery() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let marker = outer.appendingPathComponent("whole-scan.jsonl")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: marker)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let owner = ProvenanceRaceSource(root: inner)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [outer]), owner], clock: clock)
        owner.fault.withLock { $0 = .throwing(.EACCES) }
        let wholeScans = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let acknowledgements = OSAllocatedUnfairLock(initialState: 0)
        let markerPath = TraceFileIO.canonicalPath(marker.path).path
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "nested", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .indexing, update.currentPath == markerPath {
                wholeScans.withLock { _ = $0.insert(update.passID) }
            }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            if let checkpoint = updates["nested"] { checkpoints.withLock { $0.append(checkpoint.value) } }
        })
        let reservation = ledger.reserve(watermarks: ["nested": 42], streamRoots: ["nested": [outer.path]],
            hasIndexWork: true, reconciliationPaths: [inner.path])
        await scheduler.request(reconciliationPaths: [inner.path], onRebuildReset: {}, onRebuildDeferred: {},
            onOrdinaryWorkCompleted: { acknowledgements.withLock { $0 += 1 } }, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        let initiallyRetained = await scheduler.retainedOrdinaryReceiptCountForTesting
        XCTAssertEqual(initiallyRetained, 1)

        for (index, delay) in [5, 10, 20, 40, 60, 60].enumerated() {
            await clock.advance(by: .seconds(delay - 1))
            await scheduler.request(reconciliationPaths: [inner.path])
            await scheduler.waitUntilIdle()
            XCTAssertEqual(wholeScans.withLock { $0.count }, index, "retry ran before the \(delay)s deadline")
            await clock.advance(by: .seconds(1) + .nanoseconds(1))
            try await waitForCondition { wholeScans.withLock { $0.count == index + 1 } }
            await scheduler.waitUntilIdle()
            XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
            XCTAssertEqual(acknowledgements.withLock { $0 }, 0)
        }
        await scheduler.request(reconciliationPaths: [outer.path])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(wholeScans.withLock { $0.count }, 7, "An independent scan still finds the unreadable owner")
        owner.fault.withLock { $0 = .none }
        await clock.advance(by: .seconds(5))
        await scheduler.request(reconciliationPaths: [inner.path])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(wholeScans.withLock { $0.count }, 7)
        let pending = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(pending.reconciliationPaths.contains(TraceFileIO.canonicalPath(outer.path).path))
        await clock.advance(by: .seconds(55) + .nanoseconds(1))
        try await waitForCondition { checkpoints.withLock { $0 == [42] } }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(wholeScans.withLock { $0.count }, 8)
        XCTAssertEqual(acknowledgements.withLock { $0 }, 1)
        let finalRetained = await scheduler.retainedOrdinaryReceiptCountForTesting
        XCTAssertEqual(finalRetained, 0)
        let recovered = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(recovered.reconciliationPaths.isEmpty)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testBlockedNestedProbeLeavesSchedulerResponsiveAndCannotOutliveConfiguration() async throws {
        for replaceScope in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            let independent = parent.appendingPathComponent("independent")
            let file = independent.appendingPathComponent("session.jsonl")
            for root in [outer, independent] {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            }
            let clock = TestClock<Duration>()
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database,
                sources: [ClaudeCodeSource(roots: [outer, inner, independent])], clock: clock)
            let entered = OSAllocatedUnfairLock(initialState: false)
            let returned = OSAllocatedUnfairLock(initialState: false)
            let handled = OSAllocatedUnfairLock(initialState: false)
            let released = DispatchSemaphore(value: 0)
            defer { released.signal() }
            let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
            let ledger = IndexCheckpointLedger()
            ledger.seed(stream: "independent", checkpoint: nil)
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
                clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if let value = updates["independent"] { checkpoints.withLock { $0.append(value.value) } }
                })
            await scheduler.setNestedDirectoryProbeForTesting { _ in
                entered.withLock { $0 = true }
                _ = released.wait(timeout: .now() + 10)
                returned.withLock { $0 = true }
                return true
            }
            await scheduler.setNestedProbeHandledForTesting { handled.withLock { $0 = true } }
            await scheduler.request(reconciliationPaths: [inner.path])
            await scheduler.waitUntilIdle()
            await clock.advance(by: .seconds(5))
            try await waitForCondition { entered.withLock { $0 } }
            try Data(line(1).utf8).write(to: file)
            let independentWork = Task {
                await scheduler.request(paths: [file.path], watermarks: ["independent": 1],
                    streamRoots: ["independent": [independent.path]])
            }
            try await waitForCondition { checkpoints.withLock { $0 == [1] } }
            await independentWork.value
            XCTAssertFalse(returned.withLock { $0 })

            let finished = OSAllocatedUnfairLock(initialState: false)
            if replaceScope { try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true) }
            let transition = Task {
                if replaceScope {
                    await scheduler.request(scope: .proseAndToolInvocations)
                    await scheduler.waitUntilIdle()
                } else {
                    await scheduler.stop()
                }
                finished.withLock { $0 = true }
            }
            try await waitForCondition { finished.withLock { $0 } }
            XCTAssertFalse(returned.withLock { $0 })
            released.signal()
            await transition.value
            try await waitForCondition { handled.withLock { $0 } }
            await scheduler.waitUntilIdle()
            let acceptedProbes = await scheduler.nestedAvailabilityProbeCountForTesting
            XCTAssertEqual(acceptedProbes, 0)
            await scheduler.stop()
            try await clock.checkSuspension()
        }
    }

    func testReplacementSchedulerRecoversOnMatchingRequestWhileProbesAreSaturated() async throws {
        let parent = try directory()
        let roots = ["a", "b", "c", "d", "e", "f"].map { parent.appendingPathComponent($0) }
        let owners = roots.map { $0.appendingPathComponent("owner") }
        for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: roots + owners)], clock: clock)
        let started = OSAllocatedUnfairLock(initialState: 0)
        let handled = OSAllocatedUnfairLock(initialState: 0)
        let released = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { released.signal() } }
        let oldScheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        await oldScheduler.setNestedDirectoryProbeForTesting { _ in
            started.withLock { $0 += 1 }
            return released.wait(timeout: .now() + 15) == .success
        }
        await oldScheduler.setNestedProbeHandledForTesting { handled.withLock { $0 += 1 } }
        await oldScheduler.request(reconciliationPaths: Set(owners.prefix(2).map(\.path)))
        await oldScheduler.waitUntilIdle()
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { started.withLock { $0 } == 2 }
        await oldScheduler.stop()

        let middle = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        await middle.setNestedDirectoryProbeForTesting { _ in
            started.withLock { $0 += 1 }
            return released.wait(timeout: .now() + 15) == .success
        }
        await middle.setNestedProbeHandledForTesting { handled.withLock { $0 += 1 } }
        await middle.request(reconciliationPaths: Set(owners[2..<4].map(\.path)))
        await middle.waitUntilIdle()
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { started.withLock { $0 } == 4 }
        // Replacing the scheduler stays responsive while all four slots are held.
        await middle.stop()

        let checkpoints = OSAllocatedUnfairLock<[String: UInt64]>(initialState: [:])
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "matching", checkpoint: nil)
        ledger.seed(stream: "polling", checkpoint: nil)
        let replacement = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock,
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                checkpoints.withLock { $0.merge(updates.mapValues(\.value), uniquingKeysWith: max) }
            })
        await replacement.setNestedDirectoryProbeForTesting { path in
            started.withLock { $0 += 1 }
            return NestedDirectoryStatus.observe(path).isDirectory
        }
        let matching = ledger.reserve(watermarks: ["matching": 42], streamRoots: ["matching": [roots[4].path]],
            hasIndexWork: true, reconciliationPaths: [owners[4].path])
        let polling = ledger.reserve(watermarks: ["polling": 43], streamRoots: ["polling": [roots[5].path]],
            hasIndexWork: true, reconciliationPaths: [owners[5].path])
        await replacement.request(reconciliationPaths: [owners[4].path, owners[5].path],
            checkpointReservations: [matching, polling])
        await replacement.waitUntilIdle()
        try FileManager.default.createDirectory(at: owners[4], withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: owners[5], withIntermediateDirectories: true)
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { await replacement.waitingForNestedProbeAdmissionForTesting }
        let activeReplacementProbes = await replacement.nestedProbeOperationCountForTesting
        XCTAssertEqual(activeReplacementProbes, 0)
        await replacement.request(paths: [parent.appendingPathComponent("unrelated").path])
        await replacement.waitUntilIdle()
        XCTAssertEqual(started.withLock { $0 }, 4)
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        XCTAssertEqual(handled.withLock { $0 }, 0)

        await replacement.request(reconciliationPaths: [owners[4].path])
        try await waitForCondition { checkpoints.withLock { $0 == ["matching": 42] } }
        XCTAssertEqual(started.withLock { $0 }, 4)
        XCTAssertEqual(handled.withLock { $0 }, 0)

        released.signal()
        try await waitForCondition { handled.withLock { $0 == 1 } }
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { checkpoints.withLock { $0 == ["matching": 42, "polling": 43] } }
        XCTAssertEqual(started.withLock { $0 }, 5)

        for _ in 0..<3 { released.signal() }
        try await waitForCondition { handled.withLock { $0 } == 4 }
        let acceptedOldProbes = await oldScheduler.nestedAvailabilityProbeCountForTesting
        let acceptedMiddleProbes = await middle.nestedAvailabilityProbeCountForTesting
        XCTAssertEqual(acceptedOldProbes, 0)
        XCTAssertEqual(acceptedMiddleProbes, 0)
        let pending = try await database.unresolvedRecoveryWork()
        for root in roots.prefix(4) {
            XCTAssertTrue(pending.reconciliationPaths.contains(TraceFileIO.canonicalPath(root.path).path))
        }
        for recovered in roots.suffix(2) + owners.suffix(2) {
            XCTAssertFalse(pending.reconciliationPaths.contains(TraceFileIO.canonicalPath(recovered.path).path))
        }
        await replacement.stop()
        try await clock.checkSuspension()
    }

    func testFailedCoveringPassKeepsDeferredExternalTargetsOutOfDormantWork() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let external = parent.appendingPathComponent("external.jsonl")
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: outer.appendingPathComponent("link.jsonl"), withDestinationURL: external)
        let database = try IndexDatabase(url: databaseURL)
        let clock = TestClock<Duration>()
        let failures = MutableFailureSelection([])
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [outer, inner]), failures: failures)
        let coordinator = IndexCoordinator(database: database, sources: [source], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: inner)

        let externalPath = TraceFileIO.canonicalPath(external.path).path
        let outerPath = TraceFileIO.canonicalPath(outer.path).path
        let externalFailures = OSAllocatedUnfairLock(initialState: 0)
        let failedPasses = OSAllocatedUnfairLock(initialState: 0)
        let reportsAvailable = OSAllocatedUnfairLock(initialState: true)
        let acknowledgements = OSAllocatedUnfairLock(initialState: 0)
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "outer", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .complete, update.failedPaths.contains(externalPath) { externalFailures.withLock { $0 += 1 } }
            if update.phase == .failed { failedPasses.withLock { $0 += 1 } }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            if let checkpoint = updates["outer"] { checkpoints.withLock { $0.append(checkpoint.value) } }
        })
        // A probe that reports the missing owner lets a nested scan with a spent
        // ordinary budget take the failed external target into deferred work.
        await scheduler.setNestedDirectoryProbeForTesting { _ in reportsAvailable.withLock { $0 } }
        await scheduler.request(reconciliationPaths: [inner.path])
        await scheduler.waitUntilIdle()
        failures.replace(with: [external.lastPathComponent])
        try Data((line(1) + line(2)).utf8).write(to: external)
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { externalFailures.withLock { $0 } == 1 }
        await scheduler.waitUntilIdle()
        reportsAvailable.withLock { $0 = false }
        let dormantBeforeFailure = await scheduler.dormantFilePathsForTesting
        XCTAssertTrue(dormantBeforeFailure.isEmpty)

        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_covering_pass BEFORE UPDATE OF is_default ON source_root
                BEGIN SELECT RAISE(ABORT, 'forced covering failure'); END
                """)
        }
        let reservation = ledger.reserve(watermarks: ["outer": 42], streamRoots: ["outer": [outer.path]],
            hasIndexWork: true, reconciliationPaths: [outer.path])
        await scheduler.request(reconciliationPaths: [outer.path], onRebuildReset: {}, onRebuildDeferred: {},
            onOrdinaryWorkCompleted: { acknowledgements.withLock { $0 += 1 } }, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(failedPasses.withLock { $0 }, 1)
        await clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { failedPasses.withLock { $0 } == 2 }
        await scheduler.waitUntilIdle()
        let dormantPaths = await scheduler.dormantFilePathsForTesting
        let dormantScopes = await scheduler.dormantReconciliationPathsForTesting
        XCTAssertFalse(dormantPaths.contains(externalPath), "Deferred targets belong to the execution only")
        XCTAssertTrue(dormantScopes.contains(outerPath))
        XCTAssertEqual(acknowledgements.withLock { $0 }, 0)
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })

        try await raw.write { db in try db.execute(sql: "DROP TRIGGER fail_covering_pass") }
        failures.replace(with: [])
        await scheduler.request(reconciliationPaths: [outer.path])
        await scheduler.waitUntilIdle()
        let reactivatedPaths = await scheduler.dormantFilePathsForTesting
        let reactivatedScopes = await scheduler.dormantReconciliationPathsForTesting
        XCTAssertTrue(reactivatedPaths.isEmpty)
        XCTAssertTrue(reactivatedScopes.isEmpty, "The covering request reactivates work while the owner is missing")
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(recovery.reconciliationPaths.contains(outerPath))
        XCTAssertEqual(acknowledgements.withLock { $0 }, 0)
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })

        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        await scheduler.request(reconciliationPaths: [outer.path])
        await scheduler.waitUntilIdle()
        let remainingRecovery = try await database.unresolvedRecoveryWork()
        XCTAssertFalse(remainingRecovery.reconciliationPaths.contains(outerPath))
        let messageCount = try await database.statistics().messageCount
        XCTAssertEqual(messageCount, 2)
        XCTAssertEqual(acknowledgements.withLock { $0 }, 1)
        XCTAssertEqual(checkpoints.withLock { $0 }, [42])
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testMatchingEventsWaitForHealthyLocalProbesBeforeVerifying() async throws {
        for waitForStall in [false, true] {
            let fixture = try await nestedRetryFixture(heldOwners: [0, 1])
            defer { fixture.probes.releaseAll() }
            await fixture.deferOwners([0, 1, 2])
            await fixture.sendEvent(for: 2)
            let otherScans = [0, 1].map(fixture.wholeScans)
            let initialScans = fixture.wholeScans(2)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            try await waitForCondition { fixture.probes.paths.count == 2 }
            XCTAssertEqual(Set(fixture.probes.paths), Set(fixture.ownerPaths.prefix(2)))
            XCTAssertEqual(fixture.wholeScans(2), initialScans)

            if waitForStall {
                await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
                try await waitForCondition { fixture.wholeScans(2) == initialScans + 1 }
                XCTAssertFalse(fixture.probes.paths.contains(fixture.ownerPaths[2]))
            } else {
                fixture.probes.releaseAll()
                try await waitForCondition { fixture.probes.paths.contains(fixture.ownerPaths[2]) }
                await fixture.scheduler.waitUntilIdle()
                XCTAssertEqual(fixture.wholeScans(2), initialScans)
            }
            await fixture.scheduler.waitUntilIdle()
            XCTAssertEqual([0, 1].map(fixture.wholeScans), otherScans)
            try await finishNestedRetryFixture(fixture, probes: waitForStall ? 2 : 3)
        }
    }

    func testMatchingEventsForAllOwnersWaitForProbeStall() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1])
        defer { fixture.probes.releaseAll() }
        await fixture.deferOwners([0, 1, 2])
        await fixture.scheduler.request(paths: Set(fixture.owners.map { $0.appendingPathComponent("session.jsonl").path }))
        await fixture.scheduler.waitUntilIdle()
        let initialScans = [0, 1, 2].map(fixture.wholeScans)
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.paths.count == 2 }
        await fixture.clock.advance(by: .seconds(4))
        await fixture.scheduler.waitUntilIdle()
        XCTAssertEqual([0, 1, 2].map(fixture.wholeScans), initialScans)

        await fixture.clock.advance(by: .seconds(1) + .nanoseconds(1))
        try await waitForCondition { [0, 1, 2].map(fixture.wholeScans) == initialScans.map { $0 + 1 } }
        try await finishNestedRetryFixture(fixture, probes: 2)
    }

    func testCoveringScanSatisfiesPendingNestedVerification() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1])
        defer { fixture.probes.releaseAll() }
        try await holdNestedProbesThroughStall(fixture)
        let initialScans = fixture.wholeScans(2)

        await fixture.scheduler.request(reconciliationPaths: [fixture.roots[2].path])
        await fixture.scheduler.waitUntilIdle()
        XCTAssertEqual(fixture.wholeScans(2), initialScans + 1)
        await fixture.clock.advance(by: .seconds(5))
        await fixture.evaluateDueWork()
        XCTAssertEqual(fixture.wholeScans(2), initialScans + 1, "A refreshed blocker view satisfies the request")
        XCTAssertFalse(fixture.probes.paths.contains(fixture.ownerPaths[2]))
        try await finishNestedRetryFixture(fixture, probes: 2)
    }

    func testCoveringScanKeepsIndependentNestedRetryArmed() async throws {
        let fixture = try await nestedRetryFixture(names: ["a", "b"], heldOwners: [0])
        defer { fixture.probes.releaseAll() }
        await fixture.deferOwners([0])
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.paths == [fixture.ownerPaths[0]] }

        await fixture.clock.advance(by: .seconds(1))
        await fixture.deferOwners([1], checkpoints: [1])
        try fixture.restoreOwner(1)
        await fixture.clock.advance(by: .seconds(1))
        await fixture.scheduler.request(reconciliationPaths: [fixture.roots[0].path])
        await fixture.scheduler.waitUntilIdle()
        let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
        XCTAssertEqual(armedDelay, .seconds(4), "The shared timer should now point to the independent retry")

        await fixture.clock.advance(by: .seconds(4) + .nanoseconds(1))
        try await waitForCondition { fixture.published(1) == [42] }
        XCTAssertTrue(fixture.probes.paths.contains(fixture.ownerPaths[1]))
        XCTAssertEqual(fixture.probes.handled.withLock { $0 }, 1)
        try await finishNestedRetryFixture(fixture, probes: 2)
    }

    func testCoveringScanWithDescriptorLimitRearmsEarlierNestedReconciliation() async throws {
        let fixture = try await nestedRetryFixture(names: ["a", "b", "c", "d"], heldOwners: [2, 3], faultingRoot: 0)
        defer { fixture.probes.releaseAll() }
        await fixture.deferOwners([0], checkpoints: [0])
        await fixture.clock.advance(by: .seconds(1))
        await fixture.deferOwners([1])
        await fixture.clock.advance(by: .seconds(1))
        await fixture.deferOwners([2, 3])

        // Queue an ordinary covering retry that will run after both slots are held.
        await fixture.clock.advance(by: .seconds(1))
        let databaseURL = fixture.roots[0].deletingLastPathComponent().appendingPathComponent("index.sqlite")
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_covering_pass BEFORE UPDATE OF is_default ON source_root
                BEGIN SELECT RAISE(ABORT, 'forced covering failure'); END
                """)
        }
        await fixture.scheduler.request(reconciliationPaths: [fixture.roots[0].path])
        await fixture.scheduler.waitUntilIdle()
        try await raw.write { db in try db.execute(sql: "DROP TRIGGER fail_covering_pass") }

        await fixture.clock.advance(by: .seconds(2) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 1 }
        let expectedDeadline = fixture.clock.now.advanced(by: .seconds(10))
        await fixture.clock.advance(by: .seconds(1))
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
        await fixture.clock.advance(by: .seconds(1))
        try await waitForCondition { Set(fixture.probes.paths.suffix(2)) == Set(fixture.ownerPaths.suffix(2)) }
        await fixture.sendEvent(for: 1)

        try fixture.restoreOwner(0)
        let source = try injectNestedDescriptorLimit(fixture, root: 0)
        let initialScans = fixture.wholeScans(0)
        await fixture.clock.advance(by: .seconds(1))
        try await waitForCondition { fixture.wholeScans(0) == initialScans + 1 }
        await fixture.scheduler.waitUntilIdle()
        let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
        let remaining = fixture.clock.now.duration(to: expectedDeadline)
        let tolerance: Duration = .microseconds(1)
        let expectedDelay = (remaining - tolerance)...(remaining + tolerance)
        XCTAssertTrue(expectedDelay.contains(try XCTUnwrap(armedDelay)), "The timer must move to the earlier reconcile deadline")
        XCTAssertTrue(fixture.published(0).isEmpty)

        source.fault.withLock { $0 = .none }
        await fixture.clock.advance(by: remaining + .nanoseconds(1))
        try await waitForCondition { fixture.published(0) == [42] }
        XCTAssertEqual(fixture.probes.handled.withLock { $0 }, 2, "Reconciliation runs while both probes are still held")
        try await finishNestedRetryFixture(fixture, probes: 4)
    }

    func testVerificationScanKeepsMatchingEventsAbleToAdvanceProbe() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1])
        defer { fixture.probes.releaseAll() }
        try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
        try await verifyNestedBlockers(fixture)
        fixture.probes.releaseAll()
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }

        try fixture.restoreOwner(2)
        await fixture.sendEvent(for: 2)
        XCTAssertTrue(fixture.published(2).isEmpty)
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.published(2) == [42] }
        XCTAssertTrue(fixture.probes.paths.contains(fixture.ownerPaths[2]))
        try await finishNestedRetryFixture(fixture, probes: 3)
    }

    func testRepeatedMatchingEventsPreserveWholeRootVerificationBackoff() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1])
        defer { fixture.probes.releaseAll() }
        try await holdNestedProbesThroughStall(fixture)
        try await verifyNestedBlockers(fixture)
        let lastScan = fixture.wholeScans(2)

        for _ in 0..<2 {
            await fixture.clock.advance(by: .seconds(1))
            await fixture.sendEvent(for: 2)
        }
        await fixture.clock.advance(by: .seconds(3) + .nanoseconds(1))
        await fixture.evaluateDueWork()
        XCTAssertEqual(fixture.wholeScans(2), lastScan, "The probe interval cannot shorten the whole-root backoff")

        await fixture.clock.advance(by: .seconds(5))
        try await waitForCondition { fixture.wholeScans(2) == lastScan + 1 }
        XCTAssertFalse(fixture.probes.paths.contains(fixture.ownerPaths[2]))
        try await finishNestedRetryFixture(fixture, probes: 2)
    }

    func testVerificationWithDescriptorLimitPreservesProbeBackoff() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1], faultingRoot: 2)
        defer { fixture.probes.releaseAll() }
        try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
        let source = try injectNestedDescriptorLimit(fixture)
        try await verifyNestedBlockers(fixture)
        fixture.probes.releaseAll()
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }

        source.fault.withLock { $0 = .none }
        try fixture.restoreOwner(2)
        await fixture.sendEvent(for: 2)
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        await fixture.evaluateDueWork()
        XCTAssertFalse(fixture.probes.paths.contains(fixture.ownerPaths[2]))
        XCTAssertTrue(fixture.published(2).isEmpty)

        await fixture.clock.advance(by: .seconds(5))
        try await waitForCondition { fixture.published(2) == [42] }
        try await finishNestedRetryFixture(fixture, probes: 3)
    }

    func testBlockerOnlyVerificationRestoresEventProbeAdvancementAfterFailure() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1], faultingRoot: 2)
        defer { fixture.probes.releaseAll() }
        try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
        let source = try injectNestedDescriptorLimit(fixture)
        try await verifyNestedBlockers(fixture)
        let failedScanCount = fixture.wholeScans(2)

        source.fault.withLock { $0 = .none }
        await fixture.sendEvent(for: 2)
        await fixture.clock.advance(by: .seconds(10) + .nanoseconds(1))
        try await waitForCondition { fixture.wholeScans(2) == failedScanCount + 1 }
        await fixture.scheduler.waitUntilIdle()
        XCTAssertTrue(fixture.published(2).isEmpty)

        fixture.probes.releaseAll()
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
        try fixture.restoreOwner(2)
        await fixture.sendEvent(for: 2)
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        await fixture.evaluateDueWork()
        XCTAssertTrue(fixture.probes.paths.contains(fixture.ownerPaths[2]), "A clean verification re-enables the earlier probe")
        try await waitForCondition { fixture.published(2) == [42] }
        try await finishNestedRetryFixture(fixture, probes: 3)
    }

    func testCleanCoveringScanRestoresEarlyProbeWithFreeSlots() async throws {
        for coversAncestor in [false, true] {
            let fixture = try await nestedRetryFixture(names: ["a", "spare"], heldOwners: [], faultingRoot: 0)
            let probeCount = OSAllocatedUnfairLock(initialState: 0)
            await fixture.scheduler.setNestedDirectoryProbeForTesting { path in
                let first = probeCount.withLock { count in
                    count += 1
                    return count == 1
                }
                // The first probe reports availability just before discovery finds the owner missing.
                return first || NestedDirectoryStatus.observe(path).isDirectory
            }
            await fixture.deferOwners([0], checkpoints: [0])
            await fixture.scheduler.request(reconciliationPaths: [fixture.roots[0].path])
            await fixture.scheduler.waitUntilIdle()
            let initialDelay = await fixture.scheduler.armedRetryDelayForTesting
            XCTAssertEqual(initialDelay, .seconds(5))
            let source = try injectNestedDescriptorLimit(fixture, root: 0)
            let initialScans = fixture.wholeScans(0)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            await fixture.evaluateDueWork()
            do {
                try await waitForCondition { fixture.wholeScans(0) == initialScans + 1 }
            } catch {
                XCTFail("Expected the first probe-triggered scan (probe count: \(probeCount.withLock { $0 }))")
                throw error
            }
            await fixture.scheduler.waitUntilIdle()
            XCTAssertTrue(fixture.published(0).isEmpty)

            source.fault.withLock { $0 = .none }
            if coversAncestor {
                await fixture.scheduler.request(reconciliationPaths: [fixture.roots[0].path])
                await fixture.scheduler.waitUntilIdle()
                XCTAssertEqual(fixture.wholeScans(0), initialScans + 2)
            } else {
                await fixture.sendEvent(for: 0)
                XCTAssertEqual(fixture.wholeScans(0), initialScans + 1)
            }
            XCTAssertTrue(fixture.published(0).isEmpty)
            try fixture.restoreOwner(0)
            await fixture.sendEvent(for: 0)
            let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
            let deadline: Duration = .seconds(coversAncestor ? 5 : 10)
            let tolerance: Duration = .microseconds(1)
            XCTAssertTrue(((deadline - tolerance)...(deadline + tolerance)).contains(try XCTUnwrap(armedDelay)))

            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            if !coversAncestor {
                XCTAssertEqual(probeCount.withLock { $0 }, 1)
                XCTAssertTrue(fixture.published(0).isEmpty)
                await fixture.clock.advance(by: .seconds(5))
            }
            do {
                try await waitForCondition { fixture.published(0) == [42] }
            } catch {
                XCTFail("Expected recovery after the covering request: \(coversAncestor), probes: \(probeCount.withLock { $0 })")
                throw error
            }
            XCTAssertEqual(probeCount.withLock { $0 }, 2)
            try await finishNestedRetryFixture(fixture, probes: 2)
        }
    }

    func testVerificationBackoffUsesDescendantReadFailuresIndependentlyOfRetryRouting() async throws {
        enum FailureRoute: CaseIterable {
            case sharedWithOrdinary, deeperBlocker, routedFromSibling, unrelatedAncestor
        }

        for route in FailureRoute.allCases {
            let fileName = route == .routedFromSibling ? "rollout-external.jsonl" : "external.jsonl"
            let failures = MutableFailureSelection([fileName])
            let failedReads = OSAllocatedUnfairLock(initialState: 0)
            let contents = Data(line(2).utf8)
            let fixture = try await nestedRetryFixture(names: ["a", "b", "c", "d"], heldOwners: [0, 1],
                faultingRoot: 2, additionalSource: { parent, roots in
                    if route == .routedFromSibling {
                        let descendant = roots[2].appendingPathComponent(".codex-sessions")
                        let links = roots[3].appendingPathComponent(".external-links")
                        let external = descendant.appendingPathComponent(fileName)
                        for directory in [descendant, links] {
                            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        }
                        try contents.write(to: external)
                        try FileManager.default.createSymbolicLink(at: links.appendingPathComponent("rollout-link.jsonl"),
                            withDestinationURL: external)
                        // The descendant accepts the regular file and the sibling accepts its alias.
                        // Neither path is discovered by the deferred ancestor's Claude source.
                        let source = CodexSource(roots: [descendant, links])
                        let discovered = try source.discoverResult(scopedTo: [roots[2].path, roots[3].path])
                        let target = TraceFileIO.canonicalPath(external.path)
                        XCTAssertEqual(Set(discovered.files.filter { $0.canonicalPath == target }.map { $0.root.path }),
                            Set(source.roots.map { $0.url.path }))
                        return MutableSelectiveReadFailureSource(base: source,
                            failures: failures, readError: {
                                failedReads.withLock { $0 += 1 }
                                return POSIXError(.EIO)
                            })
                    }
                    let branch = roots[route == .unrelatedAncestor ? 3 : 2]
                    let nestedAncestor = branch.appendingPathComponent("nested")
                    let links = (route == .deeperBlocker ? nestedAncestor : branch).appendingPathComponent(".external-links")
                    let ordinary = parent.appendingPathComponent("ordinary")
                    let external = (route == .sharedWithOrdinary ? ordinary : parent).appendingPathComponent("external.jsonl")
                    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
                    if route == .sharedWithOrdinary {
                        try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: true)
                    }
                    try contents.write(to: external)
                    try FileManager.default.createSymbolicLink(at: links.appendingPathComponent("link.jsonl"),
                        withDestinationURL: external)
                    var configured = [links]
                    if route == .sharedWithOrdinary { configured.append(ordinary) }
                    if route == .deeperBlocker {
                        configured += [nestedAncestor, nestedAncestor.appendingPathComponent("owner")]
                    }
                    return MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: configured), failures: failures, readError: {
                        failedReads.withLock { $0 += 1 }
                        return POSIXError(.EIO)
                    })
                })
            defer { fixture.probes.releaseAll() }
            let requested = route == .unrelatedAncestor || route == .routedFromSibling ? [2, 3] : [2]
            let events = Set(requested.map { fixture.owners[$0].appendingPathComponent("session.jsonl").path })
            await fixture.deferOwners([0, 1] + requested, checkpoints: [2])
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            try await waitForCondition { fixture.probes.paths.count == 2 }
            await fixture.clock.advance(by: .seconds(5))
            await fixture.evaluateDueWork()

            let source = try injectNestedDescriptorLimit(fixture)
            for verification in 0..<2 {
                let initialScans = requested.map(fixture.wholeScans)
                let initialFailedReads = failedReads.withLock { $0 }
                await fixture.scheduler.request(paths: events)
                await fixture.scheduler.waitUntilIdle()
                if verification == 1 {
                    await fixture.clock.advance(by: .seconds(10) + .nanoseconds(1))
                }
                await fixture.evaluateDueWork()
                XCTAssertEqual(requested.map(fixture.wholeScans), initialScans.map { $0 + 1 },
                    "\(route) verification \(verification) must scan each selected ancestor")
                XCTAssertGreaterThan(failedReads.withLock { $0 }, initialFailedReads,
                    "\(route) verification \(verification) must observe the read failure")
                await fixture.scheduler.waitUntilIdle()
                XCTAssertTrue(fixture.published(2).isEmpty)
                let failureBackoff = await fixture.scheduler.nestedFailureBackoffForTesting(fixture.roots[2].path)
                XCTAssertEqual(failureBackoff, verification == 0 || route != .unrelatedAncestor,
                    "\(route) verification \(verification) must classify this ancestor's failure")
                source.fault.withLock { $0 = .none }
            }

            if route == .unrelatedAncestor {
                fixture.probes.releaseAll()
                try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
                try fixture.restoreOwner(2)
                await fixture.sendEvent(for: 2)
                await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
                await fixture.evaluateDueWork()
                try await waitForCondition { fixture.published(2) == [42] }
                XCTAssertTrue(fixture.probes.paths.contains(fixture.ownerPaths[2]))
            }
            try await finishNestedRetryFixture(fixture, probes: 2)
        }
    }

    func testDescendantDiscoveryFailureHoldsProbeBackoffOnlyForScanFailures() async throws {
        // Descriptor exhaustion is a scan failure. A non-directory ancestor below the
        // descendant root reports an absent subtree, which a rescan cannot repair.
        for pathIssue in [DiscoveryPathIssue.descriptorLimit, .ancestorNotDirectory] {
            let holdsBackoff = pathIssue == .descriptorLimit
            let nestedSource = OSAllocatedUnfairLock<ProvenanceRaceSource?>(initialState: nil)
            let fixture = try await nestedRetryFixture(heldOwners: [0, 1], additionalSource: { _, roots in
                let nested = roots[2].appendingPathComponent(".nested")
                let blocked = nested.appendingPathComponent("blocked")
                try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
                let source = ProvenanceRaceSource(root: nested)
                var failure = DiscoveryFailure(agent: source.agent, root: nested, path: blocked.path,
                    message: holdsBackoff ? "Could not open another file" : "A parent of the path is not a directory",
                    requestedScopePath: blocked.path)
                failure.pathIssue = pathIssue
                source.fault.withLock { [failure] in $0 = .additionalFailure(failure) }
                nestedSource.withLock { $0 = source }
                return source
            })
            let source = try XCTUnwrap(nestedSource.withLock { $0 })
            try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
            try await verifyNestedBlockers(fixture)
            let ancestor = fixture.roots[2].path
            let retainedBackoff = await fixture.scheduler.nestedFailureBackoffForTesting(ancestor)
            XCTAssertEqual(retainedBackoff, holdsBackoff, "\(pathIssue) in the descendant")

            fixture.probes.releaseAll()
            try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
            await fixture.sendEvent(for: 2)
            let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
            let delayedProbe = try XCTUnwrap(armedDelay)
            source.fault.withLock { $0 = .none }
            if holdsBackoff {
                XCTAssertGreaterThan(delayedProbe, .seconds(9))
                await fixture.scheduler.request(reconciliationPaths: [ancestor])
                await fixture.scheduler.waitUntilIdle()
                let clearedBackoff = await fixture.scheduler.nestedFailureBackoffForTesting(ancestor)
                XCTAssertEqual(clearedBackoff, false)
                XCTAssertTrue(fixture.published(2).isEmpty)
            } else {
                XCTAssertLessThanOrEqual(delayedProbe, .seconds(5), "A matching event advances the probe")
            }

            try fixture.restoreOwner(2)
            await fixture.sendEvent(for: 2)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            try await waitForCondition { fixture.published(2) == [42] }
            try await finishNestedRetryFixture(fixture, probes: 3)
        }
    }

    func testDescendantLinkBackoffRequiresCurrentConfiguredRootAbsence() async throws {
        enum LinkTarget: CaseIterable {
            case absentOwner, unconfigured, presentOwner, returningOwner, absentDefault, blockedOwner
            case unmountedAliasOwner, staleNestedOwner, caseSensitiveOwner, scannedPresentOwner
            case retargetedOwnerUnderMissingAncestor, caseChangedMountOwner, firmlinkOwner

            var keepsBackoff: Bool {
                switch self {
                case .unconfigured, .presentOwner, .returningOwner, .scannedPresentOwner,
                     .retargetedOwnerUnderMissingAncestor, .caseChangedMountOwner: true
                case .absentOwner, .absentDefault, .blockedOwner, .unmountedAliasOwner, .staleNestedOwner,
                     .caseSensitiveOwner, .firmlinkOwner: false
                }
            }
        }

        for scenario in LinkTarget.allCases {
            let target = OSAllocatedUnfairLock<URL?>(initialState: nil)
            let racingSource = OSAllocatedUnfairLock<ProvenanceRaceSource?>(initialState: nil)
            let fixture = try await nestedRetryFixture(heldOwners: [0, 1], additionalSource: { parent, roots in
                let ancestor = roots[2]
                let descendant = ancestor.appendingPathComponent(".nested")
                let targetRoot: URL
                switch scenario {
                case .absentOwner: targetRoot = ancestor.appendingPathComponent("owner")
                case .unconfigured: targetRoot = parent.appendingPathComponent("missing")
                case .presentOwner, .returningOwner, .scannedPresentOwner:
                    targetRoot = ancestor.appendingPathComponent("other-owner")
                case .absentDefault: targetRoot = ancestor.appendingPathComponent(".default-owner")
                case .blockedOwner: targetRoot = ancestor.appendingPathComponent("blocked/other-owner")
                case .unmountedAliasOwner, .firmlinkOwner, .caseChangedMountOwner:
                    targetRoot = ancestor.appendingPathComponent("volume/real/owner")
                case .staleNestedOwner: targetRoot = ancestor.appendingPathComponent("outer-owner/v1")
                case .retargetedOwnerUnderMissingAncestor:
                    targetRoot = parent.appendingPathComponent("offline/old-root")
                case .caseSensitiveOwner:
                    targetRoot = URL(fileURLWithPath: TraceFileIO.canonicalPath(
                        ancestor.appendingPathComponent("Case-Sensitive-Owner").path).path)
                }
                try FileManager.default.createDirectory(at: descendant, withIntermediateDirectories: true)
                switch scenario {
                case .presentOwner, .scannedPresentOwner, .unmountedAliasOwner, .firmlinkOwner, .caseChangedMountOwner:
                    try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
                default: break
                }
                if scenario == .blockedOwner {
                    try Data().write(to: targetRoot.deletingLastPathComponent())
                }
                let destination = targetRoot.appendingPathComponent("session.jsonl")
                try FileManager.default.createSymbolicLink(at: descendant.appendingPathComponent("link.jsonl"),
                    withDestinationURL: destination)
                target.withLock { $0 = destination }
                // The outer walk skips the hidden link. Configure its root separately.
                switch scenario {
                case .absentOwner, .unconfigured:
                    return ClaudeCodeSource(roots: [descendant])
                case .absentDefault:
                    return ClaudeCodeSource(roots: [targetRoot, descendant])
                case .presentOwner, .blockedOwner:
                    return ClaudeCodeSource(roots: [descendant, targetRoot])
                case .returningOwner:
                    let source = ProvenanceRaceSource(root: descendant, nestedRoots: [targetRoot])
                    racingSource.withLock { $0 = source }
                    return source
                case .scannedPresentOwner:
                    let source = ProvenanceRaceSource(root: descendant, nestedRoots: [targetRoot])
                    racingSource.withLock { $0 = source }
                    return source
                case .unmountedAliasOwner:
                    // The root is configured through a link on a volume that is later ejected.
                    let volume = ancestor.appendingPathComponent("volume")
                    let alias = volume.appendingPathComponent("alias")
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: volume.appendingPathComponent("real"))
                    return ClaudeCodeSource(roots: [descendant, alias.appendingPathComponent("owner")])
                case .firmlinkOwner:
                    let volume = ancestor.appendingPathComponent("volume")
                    let first = volume.appendingPathComponent("first")
                    let second = volume.appendingPathComponent("second")
                    try FileManager.default.createSymbolicLink(at: first, withDestinationURL: try Self.throughDataVolume(second))
                    try FileManager.default.createSymbolicLink(at: second, withDestinationURL: targetRoot)
                    return ClaudeCodeSource(roots: [descendant, first])
                case .caseChangedMountOwner:
                    let volume = ancestor.appendingPathComponent("volume")
                    let inner = volume.appendingPathComponent("alias")
                    let outer = parent.appendingPathComponent("case-link")
                    try FileManager.default.createSymbolicLink(at: inner, withDestinationURL: targetRoot)
                    try FileManager.default.createSymbolicLink(at: outer, withDestinationURL: inner)
                    let path = TraceFileIO.canonicalPath(targetRoot.path)
                    let source = SourceRoot(agent: .claudeCode, url: outer, isDefault: false,
                        frozenScanURL: URL(fileURLWithPath: path.path), frozenCaseSensitive: false,
                        hasSymlinkedComponent: true, probeOverrides: .init(caseSensitivity: { directory in
                            !directory.pathComponents.contains("volume")
                        }))
                    return ClaudeCodeSource(sourceRoots: [
                        SourceRoot(agent: .claudeCode, url: descendant, isDefault: false), source
                    ])
                case .staleNestedOwner:
                    // A deeper root was frozen inside the absent owner, then its link was repointed.
                    let link = parent.appendingPathComponent("stale-link")
                    let elsewhere = parent.appendingPathComponent("elsewhere")
                    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetRoot)
                    let source = ClaudeCodeSource(roots: [descendant, targetRoot.deletingLastPathComponent(), link])
                    try FileManager.default.removeItem(at: link)
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
                    return source
                case .retargetedOwnerUnderMissingAncestor:
                    let link = parent.appendingPathComponent("offline-root-link")
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetRoot)
                    let source = ClaudeCodeSource(roots: [descendant, link])
                    try FileManager.default.removeItem(at: link)
                    try FileManager.default.createSymbolicLink(at: link,
                        withDestinationURL: targetRoot.deletingLastPathComponent().appendingPathComponent("new-root"))
                    return source
                case .caseSensitiveOwner:
                    // The root was frozen while its case-sensitive volume was mounted.
                    return ClaudeCodeSource(sourceRoots: [
                        SourceRoot(agent: .claudeCode, url: descendant, isDefault: false),
                        SourceRoot(agent: .claudeCode, url: targetRoot, isDefault: false,
                            frozenScanURL: targetRoot, frozenCaseSensitive: true),
                    ])
                }
            })
            defer { fixture.probes.releaseAll() }
            let destination = try XCTUnwrap(target.withLock { $0 })
            let targetRoot = destination.deletingLastPathComponent()
            try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
            if scenario == .returningOwner {
                let source = try XCTUnwrap(racingSource.withLock { $0 })
                // The outer scan sees the owner missing before the descendant sees its broken link.
                source.fault.withLock {
                    $0 = .aroundDiscovery(before: {
                        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
                    }, after: { _ in })
                }
            }
            if scenario == .unmountedAliasOwner || scenario == .caseChangedMountOwner || scenario == .firmlinkOwner {
                try FileManager.default.removeItem(at: fixture.roots[2].appendingPathComponent("volume"))
            }
            if scenario == .caseChangedMountOwner {
                let outer = fixture.roots[2].deletingLastPathComponent().appendingPathComponent("case-link")
                try FileManager.default.removeItem(at: outer)
                try FileManager.default.createSymbolicLink(at: outer,
                    withDestinationURL: fixture.roots[2].appendingPathComponent("VOLUME/alias"))
            }
            if scenario == .scannedPresentOwner {
                let source = try XCTUnwrap(racingSource.withLock { $0 })
                // The descendant sees a broken link inside a present owner. The owner then
                // disappears before the failure is classified.
                source.fault.withLock {
                    $0 = .aroundDiscovery(before: {}, after: { _ in
                        try FileManager.default.removeItem(at: targetRoot)
                    })
                }
            }
            try await verifyNestedBlockers(fixture)
            if scenario == .returningOwner {
                XCTAssertTrue(NestedDirectoryStatus.observe(targetRoot.path).isDirectory)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            }
            if scenario == .scannedPresentOwner {
                XCTAssertTrue(NestedDirectoryStatus.observe(targetRoot.path).isAbsent)
            }
            let backoff = await fixture.scheduler.nestedFailureBackoffForTesting(fixture.roots[2].path)
            XCTAssertEqual(backoff, scenario.keepsBackoff, "\(scenario)")
            XCTAssertTrue(fixture.published(2).isEmpty)

            fixture.probes.releaseAll()
            try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
            await fixture.sendEvent(for: 2)
            let delay = await fixture.scheduler.armedRetryDelayForTesting
            XCTAssertEqual(delay, .seconds(scenario.keepsBackoff ? 10 : 5), "\(scenario)")

            try fixture.restoreOwner(2)
            if scenario == .blockedOwner {
                try FileManager.default.removeItem(at: targetRoot.deletingLastPathComponent())
            }
            try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
            if scenario == .unmountedAliasOwner {
                let volume = fixture.roots[2].appendingPathComponent("volume")
                try FileManager.default.createSymbolicLink(at: volume.appendingPathComponent("alias"),
                    withDestinationURL: volume.appendingPathComponent("real"))
            }
            if scenario == .firmlinkOwner {
                let volume = fixture.roots[2].appendingPathComponent("volume")
                let second = volume.appendingPathComponent("second")
                try FileManager.default.createSymbolicLink(at: volume.appendingPathComponent("first"),
                    withDestinationURL: try Self.throughDataVolume(second))
                try FileManager.default.createSymbolicLink(at: second, withDestinationURL: targetRoot)
            }
            if scenario == .caseChangedMountOwner {
                let outer = fixture.roots[2].deletingLastPathComponent().appendingPathComponent("case-link")
                let inner = fixture.roots[2].appendingPathComponent("volume/alias")
                try FileManager.default.removeItem(at: outer)
                try FileManager.default.createSymbolicLink(at: inner, withDestinationURL: targetRoot)
                try FileManager.default.createSymbolicLink(at: outer, withDestinationURL: inner)
            }
            if scenario == .staleNestedOwner || scenario == .retargetedOwnerUnderMissingAncestor {
                let name = scenario == .staleNestedOwner ? "stale-link" : "offline-root-link"
                let link = fixture.roots[2].deletingLastPathComponent().appendingPathComponent(name)
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: targetRoot)
            }
            try Data(line(2).utf8).write(to: destination)
            await fixture.sendEvent(for: 2)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            await fixture.evaluateDueWork()
            if scenario.keepsBackoff {
                XCTAssertFalse(fixture.probes.paths.contains(fixture.ownerPaths[2]), "\(scenario)")
                XCTAssertTrue(fixture.published(2).isEmpty)
                await fixture.clock.advance(by: .seconds(5))
            }
            try await waitForCondition { fixture.published(2) == [42] }
            try await finishNestedRetryFixture(fixture, probes: 3)
        }
    }

    func testOwnerDisappearancePreservesObservedDescriptorExhaustion() async throws {
        for observedDescriptorExhaustion in [false, true] {
            let fixture = try await nestedRetryFixture(heldOwners: [0, 1], faultingRoot: 2)
            let source = try XCTUnwrap(fixture.faultingSource)
            await fixture.deferOwners([0, 1, 2], checkpoints: [2])
            await fixture.sendEvent(for: 2)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            try await waitForCondition { fixture.probes.heldProbePaths == Set(fixture.ownerPaths.prefix(2)) }
            let initialScans = fixture.wholeScans(2)
            try fixture.restoreOwner(2)
            let owner = fixture.ownerPaths[2]
            let observedOwner = OSAllocatedUnfairLock(initialState: false)
            source.fault.withLock {
                $0 = .observingNestedDirectories({ path in
                    let status = NestedDirectoryStatus.observe(path)
                    guard path == owner, status.isDirectory else { return status }
                    observedOwner.withLock { $0 = true }
                    return observedDescriptorExhaustion ? .descriptorLimit : status
                }, after: {
                    if observedOwner.withLock({ $0 }), NestedDirectoryStatus.observe(owner).isDirectory {
                        try FileManager.default.removeItem(atPath: owner)
                    }
                })
            }
            // The event's narrow scan has finished, so only verification observes the fault.
            await fixture.clock.advance(by: .seconds(5))
            await fixture.evaluateDueWork()
            source.fault.withLock { $0 = .none }
            XCTAssertEqual(fixture.wholeScans(2), initialScans + 1)
            XCTAssertTrue(observedOwner.withLock { $0 }, "Discovery must see the owner before it disappears")
            XCTAssertEqual(NestedDirectoryStatus.observe(owner), .missing)
            let health = try await fixture.database.sourceHealth()
            let ownerHealth = try XCTUnwrap(health.first { $0.rootPath == fixture.owners[2].path })
            XCTAssertEqual(ownerHealth.error, "The configured source root is not currently available")
            let retainedBackoff = await fixture.scheduler.nestedFailureBackoffForTesting(fixture.roots[2].path)
            XCTAssertEqual(retainedBackoff, observedDescriptorExhaustion)

            fixture.probes.releaseAll()
            try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
            try fixture.restoreOwner(2)
            await fixture.sendEvent(for: 2)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            await fixture.evaluateDueWork()
            if observedDescriptorExhaustion {
                XCTAssertFalse(fixture.probes.paths.contains(owner))
                XCTAssertTrue(fixture.published(2).isEmpty)
                await fixture.clock.advance(by: .seconds(5))
            }
            try await waitForCondition { fixture.published(2) == [42] }
            try await finishNestedRetryFixture(fixture, probes: 3)
        }
    }

    func testVerificationWithTransferredExternalFailurePreservesProbeBackoff() async throws {
        let failures = MutableFailureSelection(["external.jsonl"])
        let failedReads = OSAllocatedUnfairLock(initialState: 0)
        let contents = Data(line(2).utf8)
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1], additionalSource: { parent, roots in
            let descendant = roots[2].appendingPathComponent(".external-links")
            let external = parent.appendingPathComponent("external.jsonl")
            try FileManager.default.createDirectory(at: descendant, withIntermediateDirectories: true)
            try contents.write(to: external)
            try FileManager.default.createSymbolicLink(at: descendant.appendingPathComponent("link.jsonl"),
                withDestinationURL: external)
            // The outer walk excludes this hidden path. Its configured root alone owns the link.
            return MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [descendant]), failures: failures, readError: {
                failedReads.withLock { $0 += 1 }
                return POSIXError(.EIO)
            })
        })
        defer { fixture.probes.releaseAll() }
        try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
        XCTAssertEqual(failedReads.withLock { $0 }, 0)
        try await verifyNestedBlockers(fixture)
        XCTAssertEqual(failedReads.withLock { $0 }, 1)
        let failedScanCount = fixture.wholeScans(2)

        fixture.probes.releaseAll()
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
        try fixture.restoreOwner(2)
        await fixture.sendEvent(for: 2)
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        await fixture.evaluateDueWork()
        XCTAssertFalse(fixture.probes.paths.contains(fixture.ownerPaths[2]), "A transferred failure preserves probe backoff")
        XCTAssertEqual(fixture.wholeScans(2), failedScanCount)
        XCTAssertTrue(fixture.published(2).isEmpty)

        failures.replace(with: [])
        await fixture.clock.advance(by: .seconds(5))
        try await waitForCondition { fixture.published(2) == [42] }
        try await finishNestedRetryFixture(fixture, probes: 3)
    }

    private func injectNestedDescriptorLimit(_ fixture: NestedRetryFixture, root: Int = 2) throws -> ProvenanceRaceSource {
        let source = try XCTUnwrap(fixture.faultingSource)
        let sibling = fixture.roots[root].appendingPathComponent("sibling")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        var failure = DiscoveryFailure(agent: source.agent, root: fixture.roots[root], path: sibling.path,
            message: "Could not open another file", requestedScopePath: sibling.path)
        failure.pathIssue = .descriptorLimit
        source.fault.withLock { [failure] in $0 = .additionalFailure(failure) }
        return source
    }

    func testMatchingEventVerifiesAfterSingleProbeOutlivesInterval() async throws {
        for eventBeforeAdmission in [false, true] {
            let fixture = try await nestedRetryFixture(names: ["a"], heldOwners: [0])
            defer { fixture.probes.releaseAll() }
            await fixture.deferOwners([0], checkpoints: [0])
            await fixture.clock.advance(by: .seconds(1))
            if eventBeforeAdmission { await fixture.sendEvent(for: 0) }
            await fixture.clock.advance(by: .seconds(4) + .nanoseconds(1))
            try await waitForCondition { fixture.probes.paths.count == 1 }
            try fixture.restoreOwner(0)

            await fixture.clock.advance(by: .seconds(1))
            if !eventBeforeAdmission { await fixture.sendEvent(for: 0) }
            await fixture.clock.advance(by: .seconds(3))
            await fixture.evaluateDueWork()
            XCTAssertTrue(fixture.published(0).isEmpty, "A probe gets a full interval before verification")

            await fixture.clock.advance(by: .seconds(1) + .nanoseconds(1))
            try await waitForCondition { fixture.published(0) == [42] }
            XCTAssertEqual(fixture.probes.handled.withLock { $0 }, 0)
            try await finishNestedRetryFixture(fixture, probes: 1)
            XCTAssertEqual(fixture.published(0), [42])
        }
    }

    func testMatchingEventDuringUnavailableProbeAdvancesNextProbe() async throws {
        for sendFreshEvent in [false, true] {
            let fixture = try await nestedRetryFixture(names: ["a"], heldOwners: [0])
            defer { fixture.probes.releaseAll() }
            try await fixture.probes.install(on: fixture.scheduler, reportUnavailableOnFirstProbeOf: fixture.ownerPaths[0],
                holdFirstUnavailable: true)
            await fixture.deferOwners([0], checkpoints: [0])
            await fixture.sendEvent(for: 0)
            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            try await waitForCondition { fixture.probes.heldProbePaths == [fixture.ownerPaths[0]] }
            let inheritedVerification = await fixture.scheduler.hasPendingNestedVerificationForTesting(fixture.roots[0].path)
            XCTAssertTrue(inheritedVerification)

            await fixture.clock.advance(by: .seconds(1))
            if sendFreshEvent { await fixture.sendEvent(for: 0) }
            XCTAssertEqual(fixture.probes.handled.withLock { $0 }, 0, "The test must release the negative result")
            try fixture.restoreOwner(0)
            fixture.probes.releaseAll()
            try await waitForCondition { fixture.probes.handled.withLock { $0 } == 1 }
            let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
            XCTAssertEqual(armedDelay, .seconds(sendFreshEvent ? 5 : 10))

            await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
            if !sendFreshEvent {
                await fixture.scheduler.waitUntilIdle()
                XCTAssertEqual(fixture.probes.paths.count, 1)
                XCTAssertTrue(fixture.published(0).isEmpty)
                await fixture.clock.advance(by: .seconds(5))
            }
            try await waitForCondition { fixture.published(0) == [42] }
            XCTAssertEqual(fixture.probes.paths, [fixture.ownerPaths[0], fixture.ownerPaths[0]])
            try await finishNestedRetryFixture(fixture, probes: 2)
        }
    }

    func testMatchingEventDuringUnavailableProbeKeepsFailureBackoff() async throws {
        let fixture = try await nestedRetryFixture(heldOwners: [0, 1], faultingRoot: 2)
        let targetProbe = NestedProbeGate(heldPaths: [fixture.ownerPaths[2]])
        addTeardownBlock {
            fixture.probes.releaseAll()
            try await Self.stopAndDrainNestedProbeScheduler(fixture.scheduler, gate: targetProbe)
        }
        try await holdNestedProbesThroughStall(fixture, checkpoints: [2])
        let source = try injectNestedDescriptorLimit(fixture)
        try await verifyNestedBlockers(fixture)
        source.fault.withLock { $0 = .none }
        fixture.probes.releaseAll()
        try await waitForCondition { fixture.probes.handled.withLock { $0 } == 2 }
        for index in [0, 1] { try fixture.restoreOwner(index) }
        await fixture.scheduler.request(reconciliationPaths: Set(fixture.roots.prefix(2).map(\.path)))
        await fixture.scheduler.waitUntilIdle()

        try await targetProbe.install(on: fixture.scheduler, reportUnavailableOnFirstProbeOf: fixture.ownerPaths[2],
            holdFirstUnavailable: true)
        await fixture.clock.advance(by: .seconds(10) + .nanoseconds(1))
        try await waitForCondition { targetProbe.heldProbePaths == [fixture.ownerPaths[2]] }
        await fixture.clock.advance(by: .seconds(1))
        await fixture.sendEvent(for: 2)
        XCTAssertEqual(targetProbe.handled.withLock { $0 }, 0, "The test must release the negative result")
        try fixture.restoreOwner(2)
        targetProbe.releaseAll()
        try await waitForCondition { targetProbe.handled.withLock { $0 } == 1 }
        let pending = await fixture.scheduler.hasPendingNestedVerificationForTesting(fixture.roots[2].path)
        let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
        XCTAssertTrue(pending)
        XCTAssertEqual(armedDelay, .seconds(20))
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        await fixture.scheduler.waitUntilIdle()
        XCTAssertEqual(targetProbe.paths.count, 1)
        XCTAssertTrue(fixture.published(2).isEmpty)
        await fixture.clock.advance(by: .seconds(15))
        try await waitForCondition { fixture.published(2) == [42] }
        try await finishNestedRetryFixture(fixture, probes: 2, gate: targetProbe)
    }

    func testMixedProcessSaturationVerifiesWaitingAndRunningAncestors() async throws {
        let fixture = try await nestedRetryFixture(names: ["a", "b", "c", "d", "e"], heldOwners: [0, 1, 2, 3])
        defer { fixture.probes.releaseAll() }
        let retired = IndexScheduler(coordinator: fixture.coordinator, scope: .proseOnly, progress: { _ in }, clock: fixture.clock)
        addTeardownBlock {
            try await Self.stopAndDrainNestedProbeScheduler(retired, gate: fixture.probes)
        }
        try await fixture.probes.install(on: retired)
        await retired.request(reconciliationPaths: Set(fixture.owners.prefix(2).map(\.path)))
        await retired.waitUntilIdle()
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.paths.count == 2 }
        await retired.stop()

        await fixture.deferOwners([2, 3, 4], checkpoints: [2, 4])
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.paths.count == 4 }
        for index in [2, 4] {
            try fixture.restoreOwner(index)
            await fixture.sendEvent(for: index)
            try await waitForCondition { fixture.published(index) == [42] }
        }
        XCTAssertEqual(fixture.probes.handled.withLock { $0 }, 0)
        XCTAssertEqual(Set(fixture.probes.paths), Set(fixture.ownerPaths.prefix(4)))
        try await finishNestedRetryFixture(fixture, probes: 4)
    }

    func testRemoteProbeReleaseAfterRetryWakeRearmsVerification() async throws {
        let fixture = try await nestedRetryFixture(names: ["a", "b", "c", "d"], heldOwners: [2, 3])
        let retired = IndexScheduler(coordinator: fixture.coordinator, scope: .proseOnly, progress: { _ in }, clock: fixture.clock)
        let retiredProbes = NestedProbeGate(heldPaths: Set(fixture.ownerPaths.prefix(2)))
        let workerStart = BatchLatch()
        addTeardownBlock {
            await workerStart.release()
            fixture.probes.releaseAll()
            try await Self.stopAndDrainNestedProbeScheduler(retired, gate: retiredProbes)
        }
        try await retiredProbes.install(on: retired)
        try await fixture.probes.install(on: fixture.scheduler, reportUnavailableOnFirstProbeOf: fixture.ownerPaths[2])
        await retired.request(reconciliationPaths: Set(fixture.owners.prefix(2).map(\.path)))
        await retired.waitUntilIdle()
        await fixture.deferOwners([2], checkpoints: [2])
        // The first local check misses at t=5, setting the verification floor to t=15.
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { retiredProbes.paths.count == 2 && fixture.probes.handled.withLock { $0 } == 1 }
        await retired.stop()

        await fixture.clock.advance(by: .seconds(1))
        await fixture.deferOwners([3])
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.paths.contains(fixture.ownerPaths[3]) }
        // The matching event admits the target early at t=11, filling the process.
        await fixture.sendEvent(for: 2)
        try await waitForCondition { fixture.probes.paths.filter { $0 == fixture.ownerPaths[2] }.count == 2 }
        try fixture.restoreOwner(2)
        await fixture.scheduler.setScheduledRetryWorkerStartForTesting { await workerStart.pauseOnce() }
        await fixture.clock.advance(by: .seconds(4))
        try await workerStart.waitForPause()

        // Release capacity after the timer starts a worker, before that worker sees its first due action.
        retiredProbes.releaseAll()
        try await waitForCondition { retiredProbes.handled.withLock { $0 } == 2 }
        await workerStart.release()
        await fixture.scheduler.waitUntilIdle()
        let armedDelay = await fixture.scheduler.armedRetryDelayForTesting
        XCTAssertEqual(armedDelay, .seconds(1))
        XCTAssertTrue(fixture.published(2).isEmpty)

        await fixture.clock.advance(by: .seconds(1) + .nanoseconds(1))
        try await waitForCondition { fixture.published(2) == [42] }
        XCTAssertEqual(fixture.probes.handled.withLock { $0 }, 1)
        try await finishNestedRetryFixture(fixture, probes: 3)
        XCTAssertEqual(fixture.published(2), [42])
    }

    private func holdNestedProbesThroughStall(_ fixture: NestedRetryFixture, checkpoints: [Int] = []) async throws {
        await fixture.deferOwners([0, 1, 2], checkpoints: checkpoints)
        await fixture.clock.advance(by: .seconds(5) + .nanoseconds(1))
        try await waitForCondition { fixture.probes.paths.count == 2 }
        await fixture.clock.advance(by: .seconds(5))
        await fixture.evaluateDueWork()
    }

    private func verifyNestedBlockers(_ fixture: NestedRetryFixture) async throws {
        let initialScans = fixture.wholeScans(2)
        await fixture.sendEvent(for: 2)
        try await waitForCondition { fixture.wholeScans(2) == initialScans + 1 }
        await fixture.scheduler.waitUntilIdle()
    }

    private func finishNestedRetryFixture(_ fixture: NestedRetryFixture, probes: Int,
                                          gate: NestedProbeGate? = nil) async throws {
        let gate = gate ?? fixture.probes
        gate.releaseAll()
        try await waitForCondition { gate.handled.withLock { $0 } >= probes }
        try await Self.stopAndDrainNestedProbeScheduler(fixture.scheduler, gate: gate)
        // A canceled retry sleep removes itself from the clock asynchronously.
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            do {
                try await fixture.clock.checkSuspension()
                return
            } catch is Clocks.SuspensionError where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private static func stopAndDrainNestedProbeScheduler(_ scheduler: IndexScheduler, gate: NestedProbeGate) async throws {
        gate.releaseAll()
        if !(await scheduler.stoppingForTesting) { await scheduler.stop() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await scheduler.nestedProbeOperationCountForTesting > 0 {
            guard ContinuousClock.now < deadline else {
                XCTFail("Nested probes did not finish during teardown")
                throw BatchLatchError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(gate.timedOutPaths, [], "The test must release every held nested probe")
    }

    private func nestedRetryFixture(names: [String] = ["a", "b", "c"], heldOwners: Set<Int>, faultingRoot: Int? = nil,
                                    additionalSource: ((URL, [URL]) throws -> any SessionSource)? = nil)
        async throws -> NestedRetryFixture {
        let parent = try directory()
        let roots = names.map { parent.appendingPathComponent($0) }
        let owners = roots.map { $0.appendingPathComponent("owner") }
        let markers = roots.map { $0.appendingPathComponent("whole-scan.jsonl") }
        for (root, marker) in zip(roots, markers) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data(line(1).utf8).write(to: marker)
        }
        let faultingSource = faultingRoot.map { ProvenanceRaceSource(root: roots[$0]) }
        let regularRoots = roots.indices.filter { $0 != faultingRoot }.map { roots[$0] }
        var sources: [any SessionSource] = [ClaudeCodeSource(roots: regularRoots + owners)]
        if let faultingSource { sources.append(faultingSource) }
        if let additionalSource { sources.append(try additionalSource(parent, roots)) }

        let clock = TestClock<Duration>()
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: sources, clock: clock)
        let ledger = IndexCheckpointLedger()
        for name in names { ledger.seed(stream: name, checkpoint: nil) }
        let scans = OSAllocatedUnfairLock<[String: Set<UUID>]>(initialState: [:])
        let checkpoints = OSAllocatedUnfairLock<[String: [UInt64]]>(initialState: [:])
        let markerPaths = markers.map { TraceFileIO.canonicalPath($0.path).path }
        let ownerPaths = owners.map { TraceFileIO.canonicalPath($0.path).path }
        let probes = NestedProbeGate(heldPaths: Set(heldOwners.map { ownerPaths[$0] }))
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .indexing, let path = update.currentPath, markerPaths.contains(path) {
                scans.withLock { _ = $0[path, default: []].insert(update.passID) }
            }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            checkpoints.withLock { values in
                for (stream, checkpoint) in updates { values[stream, default: []].append(checkpoint.value) }
            }
        })
        addTeardownBlock {
            try await Self.stopAndDrainNestedProbeScheduler(scheduler, gate: probes)
        }
        try await probes.install(on: scheduler)
        return NestedRetryFixture(roots: roots, owners: owners, ownerPaths: ownerPaths, markerPaths: markerPaths,
            clock: clock, database: database, coordinator: coordinator, scheduler: scheduler, ledger: ledger, probes: probes,
            scans: scans, checkpoints: checkpoints, faultingSource: faultingSource)
    }

    func testNestedReconciliationWaitsForAvailabilityAndKeepsIndependentRetry() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("nested")
        let parked = parent.appendingPathComponent("offline")
        let marker = outer.appendingPathComponent("whole-scan.jsonl")
        let ordinary = outer.appendingPathComponent("ordinary.jsonl")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: marker)
        let clock = TestClock<Duration>()
        let failures = MutableFailureSelection([])
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [outer, inner]), failures: failures)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        try FileManager.default.moveItem(at: inner, to: parked)
        try Data(line(2, project: "/tmp/independent").utf8).write(to: ordinary)
        failures.replace(with: [ordinary.lastPathComponent])

        let markerPath = TraceFileIO.canonicalPath(marker.path).path
        let wholeScans = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])
        let checkpoints = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let acknowledgements = OSAllocatedUnfairLock(initialState: 0)
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "nested-stream", checkpoint: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .indexing, update.currentPath == markerPath {
                wholeScans.withLock { _ = $0.insert(update.passID) }
            }
        }, clock: clock, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
            if let checkpoint = updates["nested-stream"] {
                checkpoints.withLock { $0.append(checkpoint.value) }
            }
        })
        await scheduler.waitUntilIdle()

        let reservation = ledger.reserve(watermarks: ["nested-stream": 100], streamRoots: ["nested-stream": [outer.path]],
            hasIndexWork: true, paths: [ordinary.path], reconciliationPaths: [inner.path])
        await scheduler.request(paths: [ordinary.path], reconciliationPaths: [inner.path],
            onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {
                acknowledgements.withLock { $0 += 1 }
            }, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        let failed = try await database.unresolvedSourceFailureCounts()
        XCTAssertEqual(failed.fileFailures, 1)
        XCTAssertEqual(failed.discoveryFailures, 1)
        failures.replace(with: [])

        await clock.advance(by: .seconds(5))
        try await waitForCondition {
            let pending = try await database.unresolvedSourceFailureCounts()
            return await scheduler.nestedAvailabilityProbeCountForTesting == 1 && pending.fileFailures == 0
        }
        await scheduler.waitUntilIdle()
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        XCTAssertTrue(wholeScans.withLock { $0.isEmpty })
        XCTAssertEqual(acknowledgements.withLock { $0 }, 0)

        await clock.advance(by: .seconds(5))
        await scheduler.request(paths: [ordinary.path])
        await scheduler.waitUntilIdle()
        let afterSibling = await scheduler.nestedAvailabilityProbeCountForTesting
        XCTAssertEqual(afterSibling, 1)
        for _ in 0..<3 {
            await scheduler.request(reconciliationPaths: [inner.path])
            await scheduler.waitUntilIdle()
        }
        try await waitForCondition { await scheduler.nestedAvailabilityProbeCountForTesting == 2 }
        for (interval, count) in [(20, 3), (40, 4), (60, 5)] {
            await clock.advance(by: .seconds(interval))
            try await waitForCondition { await scheduler.nestedAvailabilityProbeCountForTesting == count }
            await scheduler.waitUntilIdle()
        }
        XCTAssertTrue(wholeScans.withLock { $0.isEmpty })
        XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
        let pending = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(pending.reconciliationPaths.contains(source.roots[0].scanPath.path))

        try FileManager.default.moveItem(at: parked, to: inner)
        await clock.advance(by: .seconds(60))
        try await waitForCondition { checkpoints.withLock { $0 == [100] } }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(wholeScans.withLock { $0.count }, 1)
        XCTAssertEqual(acknowledgements.withLock { $0 }, 1)
        let recovered = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(recovered.reconciliationPaths.isEmpty)

        try FileManager.default.moveItem(at: inner, to: parked)
        let nextReservation = ledger.reserve(watermarks: ["nested-stream": 200], streamRoots: ["nested-stream": [outer.path]],
            hasIndexWork: true, reconciliationPaths: [inner.path])
        await scheduler.request(reconciliationPaths: [inner.path], checkpointReservations: [nextReservation])
        await scheduler.waitUntilIdle()
        try FileManager.default.moveItem(at: parked, to: inner)
        let probesBeforeWholeRootScan = await scheduler.nestedAvailabilityProbeCountForTesting
        await scheduler.request(paths: [outer.path])
        try await waitForCondition { checkpoints.withLock { $0 == [100, 200] } }
        await scheduler.waitUntilIdle()
        let probesAfterWholeRootScan = await scheduler.nestedAvailabilityProbeCountForTesting
        XCTAssertEqual(probesAfterWholeRootScan, probesBeforeWholeRootScan)

        try FileManager.default.moveItem(at: inner, to: parked)
        await scheduler.request(reconciliationPaths: [inner.path])
        await scheduler.waitUntilIdle()
        let probesBeforeStop = await scheduler.nestedAvailabilityProbeCountForTesting
        await scheduler.stop()
        await clock.advance(by: .seconds(60))
        let probesAfterStop = await scheduler.nestedAvailabilityProbeCountForTesting
        XCTAssertEqual(probesAfterStop, probesBeforeStop)
        try await clock.checkSuspension()
    }
    #endif

    func testV20MigrationBackfillsNestedRecoveryAndIndexResetClearsIt() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let inner = outer.appendingPathComponent("inner")
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: outer.appendingPathComponent("local.jsonl"))
        let source = ClaudeCodeSource(roots: [outer, inner])
        let database = try IndexDatabase(url: databaseURL)
        _ = await IndexCoordinator(database: database, sources: [source]).indexAllResult(scope: .proseOnly)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try rollbackV20NestedReconciliation(in: db)
            try db.execute(sql: "UPDATE trace_meta SET value='19' WHERE key='schema_version'")
        }

        let migrated = try IndexDatabase(url: databaseURL)
        XCTAssertFalse(migrated.contentWasResetOnOpen)
        let recovery = try await migrated.unresolvedRecoveryWork()
        XCTAssertEqual(recovery.reconciliationPaths, [outer.path, inner.path])
        let health = try await migrated.unresolvedSourceFailureCounts()
        XCTAssertEqual(health.discoveryFailures, 1)
        let rows = try await migrated.sessions()
        XCTAssertEqual(rows.count, 1)
        try await migrated.clearIndex()
        let afterReset = try await migrated.unresolvedRecoveryWork()
        XCTAssertTrue(afterReset.reconciliationPaths.isEmpty)
    }

    #if DEBUG
    func testEquivalentCoverageObservationsWalkHistoryOnce() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        let fixture = try makeExternalAncestryFixture(in: root, targetDirectory: parent)
        for index in 0..<30 {
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("alias-\(index).jsonl"), withDestinationURL: fixture.capturedTarget)
        }
        let source = ProvenanceRaceSource(root: root)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let configured = try XCTUnwrap(source.roots.first)
        let before = await coordinator.linkMembershipStateForTesting(root: configured)
        XCTAssertEqual(before.count, 32)

        let failures = (0..<5_000).map {
            DiscoveryFailure(agent: source.agent, root: root, path: root.path, message: "Discovery diagnostic \($0)")
        }
        source.fault.withLock { $0 = .result(.init(failures: failures)) }
        let result = await coordinator.indexAllResult(scope: .proseOnly)
        let after = await coordinator.linkMembershipStateForTesting(root: configured)
        XCTAssertEqual(result.failedFiles, 1)
        XCTAssertEqual(after.coverageHistoryEntries - before.coverageHistoryEntries, before.count)
        XCTAssertEqual(after.count, before.count)
    }
    #endif

    func testAliasRetargetAfterEarlyFrozenIdentityWithholdsAbsence() throws {
        let parent = try directory(), alias = parent.appendingPathComponent("alias")
        let frozen = parent.appendingPathComponent("frozen"), hop = frozen.appendingPathComponent("hop")
        let original = parent.appendingPathComponent("original"), intermediate = parent.appendingPathComponent("intermediate")
        let empty = parent.appendingPathComponent("empty")
        for directory in [frozen, original, intermediate, empty] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for directory in [original, intermediate] { try Data().write(to: directory.appendingPathComponent("a.jsonl")) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: frozen)
        try FileManager.default.createSymbolicLink(at: hop, withDestinationURL: original)
        let root = SourceRoot(agent: .claudeCode, url: alias), context = root.mappingContext
        let candidate = DiscoveredSourceFile(agent: root.agent, root: alias,
            url: alias.appendingPathComponent("hop/a.jsonl"), format: .claudeJSONL)
        try FileManager.default.removeItem(at: hop)
        try FileManager.default.createSymbolicLink(at: hop, withDestinationURL: intermediate)
        let expected = TraceFileIO.canonicalPath(intermediate.appendingPathComponent("a.jsonl").path)
        let observed = OSAllocatedUnfairLock<TraceFileIO.CanonicalPath?>(initialState: nil)
        let result = verifiedDiscoveryResult(.init(files: [candidate]), agent: root.agent, root: root,
            capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)],
            frozenIdentityProbe: { _, identity in
                do {
                    try FileManager.default.removeItem(at: hop)
                    try FileManager.default.createSymbolicLink(at: hop, withDestinationURL: empty)
                    observed.withLock { $0 = identity }
                } catch { XCTFail("Could not retarget fixture: \(error)") }
            })
        XCTAssertEqual(observed.withLock { $0 }, expected)
        let failure = try XCTUnwrap(result.failures.first)
        guard case let .changedLink(evidence) = failure.failure.evidence else { return XCTFail("Missing link evidence") }
        XCTAssertEqual(evidence.currentState, .unavailable)
        XCTAssertNil(evidence.currentTarget)
    }

    func testForeignLinkFailureDoesNotRecordHistoryAtItsTarget() async throws {
        let parent = try directory(), origin = parent.appendingPathComponent("a"), receiver = parent.appendingPathComponent("b")
        let link = origin.appendingPathComponent("alias.jsonl"), target = receiver.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let adapter = ClaudeCodeSource(roots: [origin, receiver]), receiving = adapter.roots[1]
        let context = receiving.mappingContext
        let snapshot = try adapter.discoverResult(scopedTo: nil)
        let checked = verifiedDiscoveryResult(snapshot, agent: adapter.agent, root: receiving,
            capturedContext: context, currentContext: context, configuredRoots: adapter.roots,
            scopes: [receiving.rootScope(in: context)])
        let failure = try XCTUnwrap(checked.failures.first)
        XCTAssertEqual(failure.relativeScope.path, "target")
        XCTAssertNil(failure.linkLocation)
        #if DEBUG
        let source = ProvenanceRaceSource(root: origin)
        source.additionalRoots.withLock { $0 = [receiving] }
        source.fault.withLock { $0 = .result(snapshot) }
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let ownHistory = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
        let foreignHistory = await coordinator.linkMembershipStateForTesting(root: receiving)
        XCTAssertEqual(ownHistory.count, 1)
        XCTAssertEqual(foreignHistory.count, 0)
        #endif
    }

    func testFrozenFailureSpellingIsNotMappedThroughItsAliasAgain() throws {
        let frozen = try directory(), alias = frozen.appendingPathComponent("configured")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: frozen)
        let root = SourceRoot(agent: .claudeCode, url: alias), context = root.mappingContext
        let relative = "configured/a.jsonl"
        let raw = alias.appendingPathComponent(relative)
        let captured = TraceFileIO.canonicalPath(frozen.appendingPathComponent("former.txt").path)
        var failure = DiscoveryFailure(agent: root.agent, root: alias, path: raw.path, message: "Changed link")
        failure.evidence = .changedLink(.init(capturedTarget: captured, currentTarget: nil, currentState: .unavailable))
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
        let leaf = frozen.appendingPathComponent(relative)
        try Data(line(1).utf8).write(to: leaf)

        let result = verifiedDiscoveryResult(.init(failures: [failure]), agent: root.agent, root: root,
            capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
        let checked = try XCTUnwrap(result.failures.first)
        XCTAssertEqual(checked.relativeScope.path, relative)
        XCTAssertEqual(checked.scanPath, TraceFileIO.canonicalPath(leaf.path))
    }

    // An unmounted volume removes the source root itself. Its missing-root failure
    // and an in-flight changed-link failure together must not prove deletion.
    func testMissingRootRetainsExternalRowsUntilRecovery() async throws {
        for incremental in [false, true] {
            for knownOwnership in [false, true] {
                let parent = try directory(), root = parent.appendingPathComponent("root")
                let (link, alias, other, capturedTarget, _) = try makeExternalAncestryFixture(in: root)
                let source = ProvenanceRaceSource(root: root), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                let warmed = IndexCoordinator(database: database, sources: [source])
                await warmed.indexAll(scope: .proseOnly)
                let warmedRows = try await database.sessions()
                XCTAssertEqual(warmedRows.count, 2)
                try FileManager.default.removeItem(at: other)
                let unmounted = parent.appendingPathComponent("unmounted-root")
                try FileManager.default.moveItem(at: root, to: unmounted)
                var failure = DiscoveryFailure(agent: source.agent, root: root, path: alias.path,
                    message: "Captured ancestor changed", requestedScopePath: root.path)
                failure.origin = .link
                failure.evidence = .changedLink(.init(capturedTarget: TraceFileIO.canonicalPath(capturedTarget.path), currentTarget: nil, currentState: .unavailable))
                let provided = failure
                source.fault.withLock { $0 = .additionalFailure(provided) }
                let coordinator = knownOwnership ? warmed : IndexCoordinator(database: database, sources: [source])
                _ = incremental
                    ? await coordinator.reconcile(paths: [root.path], scope: .proseOnly, activity: .fileChanges)
                    : await coordinator.indexAllResult(scope: .proseOnly)
                let retained = try await database.sessions()
                XCTAssertEqual(retained.count, 2, "Known=\(knownOwnership), incremental=\(incremental)")
                try FileManager.default.moveItem(at: unmounted, to: root)
                try FileManager.default.removeItem(at: link)
                source.fault.withLock { $0 = .none }
                let recovered = await coordinator.indexAllResult(scope: .proseOnly)
                XCTAssertEqual(recovered.failedFiles, 0)
                let final = try await database.sessions()
                XCTAssertTrue(final.isEmpty, "Known=\(knownOwnership), incremental=\(incremental)")
            }
        }
    }

    func testHigherDanglingAncestorRetainsExternalRowsUntilRecovery() async throws {
        for incremental in [false, true] {
            for knownOwnership in [false, true] {
                let parent = try directory(), root = parent.appendingPathComponent("root")
                let (link, alias, other, capturedTarget, unrelatedTarget) = try makeExternalAncestryFixture(in: root)
                let source = ProvenanceRaceSource(root: root), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                let warmed = IndexCoordinator(database: database, sources: [source])
                await warmed.indexAll(scope: .proseOnly)
                let rows = try await database.sessions()
                XCTAssertEqual(rows.count, 2)
                let reference = try XCTUnwrap(rows.first { $0.sourcePath == TraceFileIO.canonicalPath(unrelatedTarget.path).path }?.navigationReference)
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: parent.appendingPathComponent("unmounted"))
                try FileManager.default.removeItem(at: other)
                var failure = DiscoveryFailure(agent: source.agent, root: root, path: alias.path,
                    message: "Captured ancestor changed", requestedScopePath: root.path)
                failure.origin = .link
                failure.evidence = .changedLink(.init(capturedTarget: TraceFileIO.canonicalPath(capturedTarget.path), currentTarget: nil, currentState: .unavailable))
                let provided = failure
                source.fault.withLock { $0 = .providedFailure(provided) }
                let coordinator = knownOwnership ? warmed : IndexCoordinator(database: database, sources: [source])
                let update = incremental
                    ? await coordinator.reconcile(paths: [root.path], scope: .proseOnly, activity: .fileChanges)
                    : await coordinator.indexAllResult(scope: .proseOnly)
                XCTAssertEqual(update.failedFiles, 1)
                let retained = try await database.sessions()
                XCTAssertEqual(retained.count, 2, "Known=\(knownOwnership), incremental=\(incremental)")
                XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
                try FileManager.default.removeItem(at: link)
                source.fault.withLock { $0 = .none }
                let recovered = await coordinator.indexAllResult(scope: .proseOnly)
                XCTAssertEqual(recovered.failedFiles, 0)
                let final = try await database.sessions()
                XCTAssertTrue(final.isEmpty)
                XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
            }
        }
    }

    func testAdmissionStatusRequiresConfirmedLeafAbsence() {
        let path = "/fixture/file.jsonl"
        for code in [EACCES, ELOOP, ENOTDIR] {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            XCTAssertEqual(discoveryAdmissionStatus(at: path, attributes: { _ in throw error }), .unavailable)
            let wrapped = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileReadNoSuchFile.rawValue,
                userInfo: [NSUnderlyingErrorKey: error])
            XCTAssertEqual(discoveryAdmissionStatus(at: path, attributes: { _ in throw wrapped }), .unavailable)
        }
        XCTAssertEqual(discoveryAdmissionStatus(at: path, attributes: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }), .missing)
        XCTAssertEqual(discoveryAdmissionStatus(at: path, attributes: { _ in [.type: FileAttributeType.typeRegular] }), .present(.typeRegular))
        XCTAssertEqual(discoveryAdmissionStatus(at: path, attributes: { _ in [:] }), .unavailable)
        let unavailable = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileReadNoPermission.rawValue)
        let misleadingMissing = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileReadNoSuchFile.rawValue,
            userInfo: [NSUnderlyingErrorKey: unavailable])
        XCTAssertEqual(discoveryAdmissionStatus(at: path, attributes: { _ in throw misleadingMissing }), .unavailable)
    }

    func testRetargetAfterIdentityCaptureKeepsReachableExternalRowsUncovered() async throws {
        for incremental in [false, true] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            let original = parent.appendingPathComponent("original"), intermediate = parent.appendingPathComponent("intermediate")
            let current = parent.appendingPathComponent("current")
            for path in [root, original, intermediate, current] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            for (target, id) in [(original, "original"), (intermediate, "intermediate"), (current, "current")] {
                try Data(line(1).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"\(id)\"").utf8)
                    .write(to: target.appendingPathComponent("a.jsonl"))
            }
            let sub = root.appendingPathComponent("sub"), alias = sub.appendingPathComponent("a.jsonl")
            let other = root.appendingPathComponent("b.jsonl")
            try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: original)
            try FileManager.default.createSymbolicLink(at: other, withDestinationURL: current.appendingPathComponent("a.jsonl"))
            let source = ProvenanceRaceSource(root: root)
            let captured = DiscoveredSourceFile(agent: source.agent, root: root, url: alias, format: .claudeJSONL)
            let second = DiscoveredSourceFile(agent: source.agent, root: root, url: other, format: .claudeJSONL)
            source.fault.withLock { $0 = .declared([captured, second]) }
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [source])
            await coordinator.indexAll(scope: .proseOnly)
            let seed = try await database.sessions()
            XCTAssertEqual(seed.count, 2)
            let currentPath = TraceFileIO.canonicalPath(current.appendingPathComponent("a.jsonl").path).path
            let reference = try XCTUnwrap(seed.first { $0.sourcePath == currentPath }?.navigationReference)
            try FileManager.default.removeItem(at: other)
            try FileManager.default.removeItem(at: sub)
            try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: intermediate)
            source.fault.withLock { $0 = .declared([captured]) }
            let outcome = OSAllocatedUnfairLock(initialState: (calls: 0, error: Optional<String>.none))
            let expectedIdentity = TraceFileIO.canonicalPath(intermediate.appendingPathComponent("a.jsonl").path)
            await coordinator.probeFailedAdmissionForTesting { path, identity in
                guard path.hasSuffix("/sub/a.jsonl") else { return }
                outcome.withLock { $0.calls += 1 }
                do {
                    guard identity == expectedIdentity else { throw NSError(domain: "Wrong capture boundary", code: 1) }
                    try FileManager.default.removeItem(at: sub)
                    try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: current)
                    try FileManager.default.removeItem(at: intermediate)
                } catch { outcome.withLock { $0.error = String(describing: error) } }
            }
            let update: IndexProgress
            if incremental {
                update = await coordinator.refreshResult(paths: [alias.path], scope: .proseOnly)
            } else {
                update = await coordinator.indexAllResult(scope: .proseOnly)
            }
            XCTAssertEqual(outcome.withLock { $0.calls }, 1)
            XCTAssertNil(outcome.withLock { $0.error })
            XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path))
            XCTAssertEqual(update.failedFiles, 1)
            let retained = try await database.sessions()
            XCTAssertTrue(retained.contains { $0.sourcePath == currentPath })
            XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
            await coordinator.probeFailedAdmissionForTesting(nil)
            let fresh = DiscoveredSourceFile(agent: source.agent, root: root, url: alias, format: .claudeJSONL)
            source.fault.withLock { $0 = .declared([fresh]) }
            let recovered = await coordinator.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(recovered.failedFiles, 0)
            let final = try await database.sessions()
            XCTAssertEqual(final.map(\.sourcePath), [currentPath])
            XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
        }
    }

    func testMissingChangedParentPreservesNarrowKnownCoverage() async throws {
        for knownOwnership in [true, false] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            let sub = root.appendingPathComponent("sub")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let capturedTarget = parent.appendingPathComponent("captured.txt")
            let unrelatedTarget = parent.appendingPathComponent("unrelated.txt")
            for (target, id) in [(capturedTarget, "captured"), (unrelatedTarget, "unrelated")] {
                try Data(line(1).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"\(id)\"").utf8).write(to: target)
            }
            try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("a.jsonl"), withDestinationURL: capturedTarget)
            let unrelatedAlias = root.appendingPathComponent("b.jsonl")
            try FileManager.default.createSymbolicLink(at: unrelatedAlias, withDestinationURL: unrelatedTarget)
            let source = ProvenanceRaceSource(root: root)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let warmed = IndexCoordinator(database: database, sources: [source])
            await warmed.indexAll(scope: .proseOnly)
            let rows = try await database.sessions()
            XCTAssertEqual(rows.count, 2)
            let capturedPath = TraceFileIO.canonicalPath(capturedTarget.path).path
            let unrelatedPath = TraceFileIO.canonicalPath(unrelatedTarget.path).path
            let captured = try XCTUnwrap(rows.first { $0.sourcePath == capturedPath }?.navigationReference)
            let unrelated = try XCTUnwrap(rows.first { $0.sourcePath == unrelatedPath }?.navigationReference)
            try FileManager.default.removeItem(at: unrelatedAlias)
            source.fault.withLock { $0 = .mutation { try FileManager.default.removeItem(at: sub) } }
            let coordinator = knownOwnership ? warmed : IndexCoordinator(database: database, sources: [source])
            let failed = await coordinator.indexAllResult(scope: .proseOnly)
            let remaining = try await database.sessions()
            XCTAssertEqual(failed.failedFiles, 1)
            XCTAssertTrue(remaining.contains { $0.sourcePath == capturedPath })
            XCTAssertEqual(remaining.contains { $0.sourcePath == unrelatedPath }, !knownOwnership)
            let coverage = try XCTUnwrap(failed.navigationCoverage)
            XCTAssertFalse(coverage.covers(captured))
            XCTAssertEqual(coverage.covers(unrelated), knownOwnership)
            let recovered = await coordinator.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(recovered.failedFiles, 0)
            let final = try await database.sessions()
            XCTAssertTrue(final.isEmpty)
            XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(captured))
            XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(unrelated))
        }
    }

    func testChangedParentMissingAndUnavailableRemainDistinct() throws {
        for mode in ["missing", "unavailable", "non-directory", "dangling"] {
            let parent = try directory(), rootURL = parent.appendingPathComponent("root")
            let sub = rootURL.appendingPathComponent("sub"), external = parent.appendingPathComponent("external")
            for directory in [sub, external] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data(line(1).utf8).write(to: directory.appendingPathComponent("a.jsonl"))
            }
            let source = ClaudeCodeSource(roots: [rootURL]), root = source.roots[0], context = root.mappingContext
            let captured = try source.discoverResult(scopedTo: nil)
            try FileManager.default.moveItem(at: sub, to: rootURL.appendingPathComponent("old-sub"))
            try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: external)
            let first = verifiedDiscoveryResult(captured, agent: source.agent, root: root,
                capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
            let failure = try XCTUnwrap(first.failures.first).failure
            guard case let .changedLink(original) = failure.evidence else { return XCTFail("Expected changed ancestor") }
            try FileManager.default.removeItem(at: sub)
            if mode == "unavailable" {
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sub.path)
            } else if mode == "non-directory" {
                try Data().write(to: sub)
            } else if mode == "dangling" {
                try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: parent.appendingPathComponent("absent"))
            }
            defer { if mode == "unavailable" { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub.path) } }
            let repeated = verifiedDiscoveryResult(.init(failures: [failure]), agent: source.agent, root: root,
                capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
            guard case let .changedLink(current) = try XCTUnwrap(repeated.failures.first).failure.evidence else { return XCTFail("Expected revalidated ancestor") }
            XCTAssertEqual(current.capturedTarget, original.capturedTarget)
            XCTAssertNil(current.currentTarget)
            XCTAssertEqual(current.currentState, mode == "missing" ? .missing : .unavailable)
            XCTAssertTrue(repeated.files.isEmpty)
        }
    }

    func testParentRetargetWithKnownOwnershipRetainsCurrentTargetAndCoverage() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), external = parent.appendingPathComponent("external")
        let sub = root.appendingPathComponent("sub"), previousSub = root.appendingPathComponent("old-sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let oldTarget = parent.appendingPathComponent("old.txt"), currentTarget = external.appendingPathComponent("a.jsonl")
        let firstAlias = sub.appendingPathComponent("a.jsonl"), otherAlias = root.appendingPathComponent("b.jsonl")
        try Data(line(1).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"old\"").utf8).write(to: oldTarget)
        try Data(line(2).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"new\"").utf8).write(to: currentTarget)
        try FileManager.default.createSymbolicLink(at: firstAlias, withDestinationURL: oldTarget)
        try FileManager.default.createSymbolicLink(at: otherAlias, withDestinationURL: currentTarget)
        let source = ProvenanceRaceSource(root: root), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: db, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let oldPath = TraceFileIO.canonicalPath(oldTarget.path).path, currentPath = TraceFileIO.canonicalPath(currentTarget.path).path
        let seed = try await db.sessions()
        XCTAssertEqual(Set(seed.map(\.sourcePath)), [oldPath, currentPath])
        let oldReference = try XCTUnwrap(seed.first { $0.sourcePath == oldPath }?.navigationReference)
        let currentReference = try XCTUnwrap(seed.first { $0.sourcePath == currentPath }?.navigationReference)
        try FileManager.default.removeItem(at: firstAlias)
        try Data(line(3).utf8).write(to: firstAlias)
        try FileManager.default.removeItem(at: otherAlias)
        source.fault.withLock { $0 = .mutation {
            try FileManager.default.moveItem(at: sub, to: previousSub)
            try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: external)
        } }
        let failed = await coordinator.indexAllResult(scope: .proseOnly)
        let retained = try await db.sessions()
        XCTAssertEqual(Set(retained.map(\.sourcePath)), [oldPath, currentPath])
        XCTAssertEqual(failed.failedFiles, 1)
        XCTAssertFalse(try XCTUnwrap(failed.navigationCoverage).covers(oldReference))
        XCTAssertFalse(try XCTUnwrap(failed.navigationCoverage).covers(currentReference))
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentTarget.path))
        var unavailable = DiscoveryFailure(agent: source.agent, root: root, path: firstAlias.path,
            message: "Changed ancestor became unavailable", requestedScopePath: root.path)
        unavailable.evidence = .changedLink(.init(capturedTarget: TraceFileIO.canonicalPath(oldTarget.path),
            currentTarget: TraceFileIO.canonicalPath(currentTarget.path), currentState: .unavailable))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: external.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: external.path) }
        let unavailableFailure = unavailable
        source.fault.withLock { $0 = .providedFailure(unavailableFailure) }
        let unavailableUpdate = await coordinator.indexAllResult(scope: .proseOnly)
        let unavailableRows = try await db.sessions()
        XCTAssertTrue(unavailableRows.contains { $0.sourcePath == currentPath })
        XCTAssertFalse(try XCTUnwrap(unavailableUpdate.navigationCoverage).covers(currentReference))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: external.path)
        source.fault.withLock { $0 = .none }
        try FileManager.default.removeItem(at: sub)
        try FileManager.default.removeItem(at: previousSub)
        try FileManager.default.createSymbolicLink(at: otherAlias, withDestinationURL: currentTarget)
        let recovered = await coordinator.indexAllResult(scope: .proseOnly)
        let final = try await db.sessions()
        XCTAssertEqual(final.map(\.sourcePath), [currentPath])
        XCTAssertEqual(recovered.failedFiles, 0)
        XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(oldReference))
        XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(currentReference))
    }

    func testChangedAncestorFailureRevalidationRetainsActualTarget() throws {
        let parent = try directory(), rootURL = parent.appendingPathComponent("root"), sub = rootURL.appendingPathComponent("sub")
        let first = parent.appendingPathComponent("first"), second = parent.appendingPathComponent("second")
        for path in [sub, first, second] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        for path in [sub, first, second] { try Data(line(1).utf8).write(to: path.appendingPathComponent("a.jsonl")) }
        let source = ClaudeCodeSource(roots: [rootURL]), root = source.roots[0], context = root.mappingContext
        let captured = try source.discoverResult(scopedTo: nil)
        let original = try XCTUnwrap(captured.files.first).canonicalPath
        try FileManager.default.moveItem(at: sub, to: rootURL.appendingPathComponent("old-sub"))
        try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: first)
        let result = verifiedDiscoveryResult(captured, agent: source.agent, root: root,
            capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
        let failure = try XCTUnwrap(result.failures.first).failure
        guard case let .changedLink(initial) = failure.evidence else { return XCTFail("Expected changed ancestor evidence") }
        XCTAssertEqual(initial.capturedTarget, original)
        XCTAssertEqual(initial.currentTarget, TraceFileIO.canonicalPath(first.appendingPathComponent("a.jsonl").path))
        try FileManager.default.removeItem(at: sub)
        try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: second)
        let repeated = verifiedDiscoveryResult(.init(failures: [failure]), agent: source.agent, root: root,
            capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
        guard case let .changedLink(updated) = try XCTUnwrap(repeated.failures.first).failure.evidence else { return XCTFail("Expected revalidated changed ancestor") }
        XCTAssertEqual(updated.capturedTarget, original)
        XCTAssertEqual(updated.currentTarget, TraceFileIO.canonicalPath(second.appendingPathComponent("a.jsonl").path))
        XCTAssertTrue(repeated.files.isEmpty)
    }

    func testHealthySiblingCannotRetireUnresolvedExternalOwnership() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let first = parent.appendingPathComponent("first.txt"), second = parent.appendingPathComponent("second.txt")
        try Data(line(1).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"first\"").utf8).write(to: first)
        try Data(line(2).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"second\"").utf8).write(to: second)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("a.jsonl"), withDestinationURL: first)
        let failedAlias = sub.appendingPathComponent("b.jsonl")
        try FileManager.default.createSymbolicLink(at: failedAlias, withDestinationURL: second)
        let source = ProvenanceRaceSource(root: root), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let seed = try await database.sessions()
        XCTAssertEqual(seed.count, 2)
        let reference = try XCTUnwrap(seed.first { $0.sourcePath == second.path }?.navigationReference)
        source.fault.withLock { $0 = .externalFailure(second, sub) }
        let admitted = try source.discoverResult(scopedTo: [root.path])
        XCTAssertEqual(admitted.files.count, 1, "The fixture must omit the failed canonical target")
        XCTAssertEqual(admitted.files.first?.canonicalPath, TraceFileIO.canonicalPath(first.path))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        for pass in 1...3 {
            let update = await coordinator.indexAllResult(scope: .proseOnly)
            let rows = try await database.sessions()
            XCTAssertEqual(rows.count, 2, "pass=\(pass)")
            XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
            #if DEBUG
            let history = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
            XCTAssertEqual(history.count, 1)
            #endif
        }
        source.fault.withLock { $0 = .none }
        let healthy = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertTrue(try XCTUnwrap(healthy.navigationCoverage).covers(reference))
        try FileManager.default.removeItem(at: failedAlias)
        let removed = await coordinator.indexAllResult(scope: .proseOnly)
        let rows = try await database.sessions()
        XCTAssertEqual(rows.map(\.sourcePath), [first.path])
        XCTAssertTrue(try XCTUnwrap(removed.navigationCoverage).covers(reference))
    }

    func testAncestorLinkAdmissionFailurePreservesFormerExternalTarget() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let target = parent.appendingPathComponent("former.txt"), file = sub.appendingPathComponent("file.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let source = ProvenanceRaceSource(root: root), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: db, sources: [source]).indexAll(scope: .proseOnly)
        let seed = try await db.sessions(), reference = try XCTUnwrap(seed.first?.navigationReference)
        XCTAssertEqual(seed.map(\.sourcePath), [target.path])
        try FileManager.default.removeItem(at: file)
        try Data(line(2).utf8).write(to: file)
        let outside = parent.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(line(3).utf8).write(to: outside.appendingPathComponent("file.jsonl"))
        source.fault.withLock { $0 = .mutation {
            try FileManager.default.moveItem(at: sub, to: root.appendingPathComponent("old-sub"))
            try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: outside)
        } }
        let update = await IndexCoordinator(database: db, sources: [source]).indexAllResult(scope: .proseOnly)
        let held = try await db.sessions()
        XCTAssertEqual(held.map(\.sourcePath), [target.path])
        XCTAssertEqual(update.failedFiles, 1)
        XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
    }

    func testUnavailableAdmissionDoesNotBecomeOrdinaryDisappearance() throws {
        for kind in ["permission", "not-directory", "loop"] {
            let rootURL = try directory(), sub = rootURL.appendingPathComponent("sub"), file = sub.appendingPathComponent("file.jsonl")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data(line(1).utf8).write(to: file)
            let base = ClaudeCodeSource(roots: [rootURL]), root = base.roots[0], context = root.mappingContext
            let captured = try base.discoverResult(scopedTo: [rootURL.path])
            defer { if kind == "permission" { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sub.path) } }
            if kind == "permission" {
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sub.path)
            } else {
                try FileManager.default.moveItem(at: sub, to: rootURL.appendingPathComponent("old-sub"))
                if kind == "loop" { try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: sub) }
                else { try Data("not a directory".utf8).write(to: sub) }
            }
            let result = verifiedDiscoveryResult(captured, agent: base.agent, root: root,
                capturedContext: context, currentContext: root.mappingContext, scopes: [root.rootScope(in: context)])
            XCTAssertTrue(result.files.isEmpty)
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertNotEqual(result.failures.first?.failure.origin, .ordinaryFile, kind)
        }
    }

    func testStableNonRegularAdmissionDoesNotFenceUnrelatedExternalDeletion() async throws {
        for kind in ["directory", "fifo", "socket"] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ordinary = root.appendingPathComponent("ordinary.jsonl"), alias = root.appendingPathComponent("alias.jsonl"), target = parent.appendingPathComponent("external.txt")
            try Data(line(1).utf8).write(to: target)
            try Data(line(2).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"ordinary\"").utf8).write(to: ordinary)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
            let base = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            await IndexCoordinator(database: db, sources: [base]).indexAll(scope: .proseOnly)
            let seed = try await db.sessions(), reference = try XCTUnwrap(seed.first { $0.sourcePath == target.path }?.navigationReference)
            try FileManager.default.removeItem(at: alias)
            let captured = try base.discoverResult(scopedTo: [root.path]).files
            XCTAssertEqual(captured.count, 1)
            try FileManager.default.removeItem(at: ordinary)
            if kind == "directory" { try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: false) }
            else if kind == "fifo" { XCTAssertEqual(mkfifo(ordinary.path, 0o600), 0) }
            else {
                // Bind a relative name in an owned child: AF_UNIX has a short
                // path limit, and a socket cannot be copied across volumes.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = ["-c", "import signal,socket; signal.alarm(5); s=socket.socket(socket.AF_UNIX); s.bind('ordinary.jsonl'); s.close()"]
                process.currentDirectoryURL = root
                let status: Int32 = try await withCheckedThrowingContinuation { continuation in
                    process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                    do { try process.run() } catch { continuation.resume(throwing: error) }
                }
                XCTAssertEqual(status, 0)

            }
            let update = await IndexCoordinator(database: db, sources: [CapturedDiscoverySource(base: base, files: captured)]).indexAllResult(scope: .proseOnly)
            let rows = try await db.sessions()
            XCTAssertEqual(rows.map(\.sourcePath), [ordinary.path], kind)
            XCTAssertEqual(update.failedFiles, 1)
            XCTAssertTrue(try XCTUnwrap(update.navigationCoverage).covers(reference))
        }
    }

    func testRegularToLinkAdmissionFailurePreservesExternalRows() async throws {
        for warm in [false, true] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let target = parent.appendingPathComponent("external.txt"), alias = root.appendingPathComponent("alias.jsonl")
            try Data(line(1).utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
            let source = ProvenanceRaceSource(root: root)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let initial = IndexCoordinator(database: database, sources: [source])
            await initial.indexAll(scope: .proseOnly)
            let seed = try await database.sessions()
            let reference = try XCTUnwrap(seed.first?.navigationReference)
            XCTAssertEqual(seed.map(\.sourcePath), [target.path])
            try FileManager.default.removeItem(at: alias)
            try Data(line(2).utf8).write(to: alias)
            source.fault.withLock { $0 = .replaceWithLink(alias, target) }
            let coordinator = warm ? initial : IndexCoordinator(database: database, sources: [source])
            let failed = await coordinator.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(failed.failedFiles, 1)
            let held = try await database.sessions()
            XCTAssertEqual(held.map(\.sourcePath), [target.path], "warm=\(warm)")
            XCTAssertFalse(try XCTUnwrap(failed.navigationCoverage).covers(reference))
            source.fault.withLock { $0 = .none }
            try FileManager.default.removeItem(at: alias)
            let recovered = await coordinator.indexAllResult(scope: .proseOnly)
            let gone = try await database.sessions()
            XCTAssertTrue(gone.isEmpty)
            XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
        }
    }

    func testUnresolvedExternalFileFailurePreservesColdOwnership() async throws {
        for warm in [false, true] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            let subdirectory = root.appendingPathComponent("sub")
            try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
            let target = parent.appendingPathComponent("external.txt"), alias = subdirectory.appendingPathComponent("alias.jsonl")
            try Data(line(1).utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
            let source = ProvenanceRaceSource(root: root)
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let initial = IndexCoordinator(database: database, sources: [source])
            await initial.indexAll(scope: .proseOnly)
            let seed = try await database.sessions()
            let reference = try XCTUnwrap(seed.first?.navigationReference)
            XCTAssertEqual(seed.map(\.sourcePath), [target.path])
            source.fault.withLock { $0 = .externalFailure(target, subdirectory) }
            let coordinator = warm ? initial : IndexCoordinator(database: database, sources: [source])
            let failed = await coordinator.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(failed.failedFiles, 1)
            let held = try await database.sessions()
            XCTAssertEqual(held.map(\.sourcePath), [target.path], "warm=\(warm)")
            XCTAssertFalse(try XCTUnwrap(failed.navigationCoverage).covers(reference))
            source.fault.withLock { $0 = .none }
            try FileManager.default.removeItem(at: alias)
            let recovered = await coordinator.indexAllResult(scope: .proseOnly)
            let gone = try await database.sessions()
            XCTAssertTrue(gone.isEmpty)
            XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
        }
    }

    func testDiscoveryFailureDeduplicationPreservesLinkProvenance() throws {
        let directory = try directory()
        let source = ClaudeCodeSource(roots: [directory]), root = source.roots[0]
        let path = directory.appendingPathComponent("alias.jsonl").path
        let scope = try XCTUnwrap(root.lexicalDiscoveryScope(path, in: root.mappingContext))
        var ordinary = DiscoveryFailure(agent: source.agent, root: directory, path: path,
            message: "A ordinary failure", requestedScope: scope)
        ordinary.origin = .ordinaryFile
        var link = DiscoveryFailure(agent: source.agent, root: directory, path: path,
            message: "Z link failure", requestedScope: scope)
        link.evidence = .fileLink(target: nil, state: .unavailable)
        for downgraded in [false, true] {
            if downgraded { link.evidence = .unknown }
            for failures in [[ordinary, link], [link, ordinary]] {
                let result = deduplicatedNormalizedDiscoveryFailures(failures.map { .init(failure: $0, scope: scope) })
                XCTAssertEqual(result.count, 1)
                XCTAssertEqual(result.first?.failure.origin, .link)
                XCTAssertEqual(result.first?.failure.message, "Z link failure")
            }
        }
    }

    func testOrdinaryDiscoveryFailureDoesNotFenceUnrelatedExternalDeletion() async throws {
        for warm in [false, true] {
            for publicFailure in [false, true] {
                let parent = try directory(), root = parent.appendingPathComponent("root")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let target = parent.appendingPathComponent("external.txt")
                let alias = root.appendingPathComponent("alias.jsonl")
                let ordinary = root.appendingPathComponent("ordinary.jsonl")
                try Data(line(1).utf8).write(to: target)
                try Data(line(2).replacingOccurrences(of: "\"sessionId\":\"session\"", with: "\"sessionId\":\"ordinary\"").utf8).write(to: ordinary)
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
                let source = OrdinaryDiscoveryFailureSource(root: root)
                let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                let initial = IndexCoordinator(database: database, sources: [source])
                await initial.indexAll(scope: .proseOnly)
                let seed = try await database.sessions()
                XCTAssertEqual(Set(seed.map(\.sourcePath)), [target.path, ordinary.path])
                let reference = try XCTUnwrap(seed.first { $0.sourcePath == target.path }?.navigationReference)
                try FileManager.default.removeItem(at: alias)
                let coordinator = warm ? initial : IndexCoordinator(database: database, sources: [source])
                for _ in 0..<3 {
                    if !publicFailure { try Data(line(2).utf8).write(to: ordinary) }
                    source.fail(ordinary, publicFailure: publicFailure)
                    let update = await coordinator.indexAllResult(scope: .proseOnly)
                    XCTAssertEqual(update.failedFiles, 1)
                    let rows = try await database.sessions()
                    XCTAssertEqual(rows.map(\.sourcePath), [ordinary.path], "warm=\(warm) public=\(publicFailure)")
                    XCTAssertTrue(try XCTUnwrap(update.navigationCoverage).covers(reference))
                }
            }
        }
    }

    func testFailedOrdinaryAdmissionThroughConfiguredAliasDoesNotCreateLeafLinkHistory() async throws {
        let parent = try directory()
        let actual = parent.appendingPathComponent("actual")
        let configured = parent.appendingPathComponent("configured")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: actual)
        let file = actual.appendingPathComponent("ordinary.jsonl")
        try Data(line(1).utf8).write(to: file)
        let source = ClaudeCodeSource(roots: [configured])
        let root = source.roots[0], context = root.mappingContext
        let captured = DiscoveredSourceFile(agent: source.agent, root: configured,
            url: configured.appendingPathComponent("ordinary.jsonl"), format: .claudeJSONL)
        XCTAssertNotEqual(captured.discoveryPath, captured.canonicalPath.path)
        XCTAssertEqual(root.lexicalDiscoveryScope(captured.discoveryPath, in: context)?.scanPath.path,
            captured.canonicalPath.path)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let seeded = try await database.sessions()
        XCTAssertEqual(seeded.count, 1)
        XCTAssertEqual(seeded.first?.navigationReference?.externalSessionID, "session")
        XCTAssertEqual(seeded.first?.sourcePath, file.path)
        try FileManager.default.removeItem(at: file)
        let verified = verifiedDiscoveryResult(.init(files: [captured]), agent: source.agent, root: root,
            capturedContext: context, currentContext: context, configuredRoots: [root], scopes: [root.rootScope(in: context)])
        XCTAssertTrue(verified.files.isEmpty)
        let failure = try XCTUnwrap(verified.failures.first)
        if case .changedLink = failure.failure.evidence {
            XCTFail("A configured-root alias is not a changed leaf link")
        }
        let coordinator = IndexCoordinator(database: database, sources: [CapturedDiscoverySource(base: source, file: captured)])
        let update = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(update.failedFiles, 1)
        #if DEBUG
        let state = await coordinator.linkMembershipStateForTesting(root: root)
        XCTAssertEqual(state.count, 0)
        #endif
        // A later real discovery can settle the missing ordinary file.
        let settled = await IndexCoordinator(database: database, sources: [source]).indexAllResult(scope: .proseOnly)
        XCTAssertEqual(settled.failedFiles, 0)
        let remaining = try await database.sessions()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testKnownLexicalAdmissionFailureDoesNotBlockSiblingDeletion() async throws {
        let parent = try directory()
        let actual = parent.appendingPathComponent("actual")
        let configured = parent.appendingPathComponent("configured")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: actual)
        let ordinary = actual.appendingPathComponent("ordinary.jsonl")
        let gone = actual.appendingPathComponent("gone.jsonl")
        try Data(line(1).utf8).write(to: ordinary)
        try Data(line(2).replacingOccurrences(of: "\"sessionId\":\"session\"",
            with: "\"sessionId\":\"gone\"").utf8).write(to: gone)
        let source = ClaudeCodeSource(roots: [configured])
        let root = source.roots[0], context = root.mappingContext
        // A public adapter reconstruction has no private enumeration evidence.
        let captured = DiscoveredSourceFile(agent: source.agent, root: configured,
            url: configured.appendingPathComponent("ordinary.jsonl"), format: .claudeJSONL)
        XCTAssertFalse(captured.capturedRegularNonLink)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let seeded = try await database.sessions()
        XCTAssertEqual(Set(seeded.map(\.sourcePath)), [ordinary.path, gone.path])
        try FileManager.default.removeItem(at: ordinary)
        try FileManager.default.removeItem(at: gone)
        let verified = verifiedDiscoveryResult(.init(files: [captured]), agent: source.agent, root: root,
            capturedContext: context, currentContext: context, configuredRoots: [root], scopes: [root.rootScope(in: context)])
        let failure = try XCTUnwrap(verified.failures.first)
        XCTAssertEqual(failure.relativeScope.components, ["ordinary.jsonl"])
        let coordinator = IndexCoordinator(database: database, sources: [CapturedDiscoverySource(base: source, file: captured)])
        let update = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(update.failedFiles, 1)
        let remaining = try await database.sessions()
        XCTAssertEqual(remaining.map(\.sourcePath), [ordinary.path])
        XCTAssertEqual(remaining.first?.navigationReference?.externalSessionID, "session")
    }

    func testConfiguredAliasStillPreservesCapturedLeafLinkTarget() throws {
        let parent = try directory()
        let actual = parent.appendingPathComponent("actual")
        let configured = parent.appendingPathComponent("configured")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: actual)
        let target = parent.appendingPathComponent("external.txt")
        try Data(line(1).utf8).write(to: target)
        let leaf = actual.appendingPathComponent("alias.jsonl")
        try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: target)
        let source = ClaudeCodeSource(roots: [configured]), root = source.roots[0], context = root.mappingContext
        let captured = DiscoveredSourceFile(agent: source.agent, root: configured,
            url: configured.appendingPathComponent("alias.jsonl"), format: .claudeJSONL)
        try FileManager.default.removeItem(at: leaf)
        let verified = verifiedDiscoveryResult(.init(files: [captured]), agent: source.agent, root: root,
            capturedContext: context, currentContext: context, configuredRoots: [root], scopes: [root.rootScope(in: context)])
        let failure = try XCTUnwrap(verified.failures.first)
        guard case let .changedLink(evidence) = failure.failure.evidence else {
            return XCTFail("A real changed leaf link must preserve its captured target")
        }
        XCTAssertEqual(evidence.capturedTarget.path, target.path)
        XCTAssertEqual(failure.relativeScope.components, ["alias.jsonl"])
    }

    func testUnknownRevalidatedLinkFailureRetainsExternalRowsAndWithholdsAbsence() async throws {
        for warm in [false, true] {
            let parent = try directory()
            let root = parent.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let original = parent.appendingPathComponent("original.txt")
            let missing = parent.appendingPathComponent("missing.txt")
            let alias = root.appendingPathComponent("alias.jsonl")
            let gone = root.appendingPathComponent("gone.jsonl")
            try Data(line(1).utf8).write(to: original)
            try Data(line(3).utf8).write(to: gone)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
            let source = AdmissionRaceSource(base: ClaudeCodeSource(roots: [root]))
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let initial = IndexCoordinator(database: database, sources: [source])
            await initial.indexAll(scope: .proseOnly)
            let before = try await database.sessions()
            let reference = try XCTUnwrap(before.first { $0.sourcePath == original.path }?.navigationReference)
            try FileManager.default.removeItem(at: alias)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: missing)
            try FileManager.default.removeItem(at: gone)
            let replacement = Data(line(2).utf8)
            source.arm {
                // Discovery captures a missing link; revalidation sees a regular
                // file and downgrades that evidence to .unknown.
                try FileManager.default.removeItem(at: alias)
                try replacement.write(to: alias)
            }
            let coordinator = warm ? initial : IndexCoordinator(database: database, sources: [source])
            let update = await coordinator.indexAllResult(scope: .proseOnly)
            let retained = try await database.sessions()
            XCTAssertEqual(update.failedFiles, 1, "warm=\(warm)")
            XCTAssertTrue(retained.contains { $0.sourcePath == original.path }, "warm=\(warm)")
            XCTAssertFalse(retained.contains { $0.sourcePath == gone.path })
            XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
            let settled = await coordinator.indexAllResult(scope: .proseOnly)
            let final = try await database.sessions()
            XCTAssertFalse(final.contains { $0.sourcePath == original.path })
            XCTAssertTrue(final.contains { $0.sourcePath == alias.path })
            XCTAssertTrue(try XCTUnwrap(settled.navigationCoverage).covers(reference))
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        }
    }

    func testUnknownExternalOwnershipSurvivesRepeatedAdmissionsAndRootRefresh() async throws {
        for warm in [false, true] {
            for refresh in [false, true] {
                let parent = try directory()
                let firstRoot = parent.appendingPathComponent("first")
                let nextRoot = parent.appendingPathComponent("next")
                let configured = parent.appendingPathComponent("configured")
                for root in [firstRoot, nextRoot] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
                try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: firstRoot)
                let original = parent.appendingPathComponent("original.txt")
                let captured = parent.appendingPathComponent("captured.txt")
                let gone = firstRoot.appendingPathComponent("gone.jsonl")
                for file in [original, captured, gone] { try Data(line(1).utf8).write(to: file) }
                var alias = firstRoot.appendingPathComponent("alias.jsonl")
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
                let source = AdmissionRaceSource(base: ClaudeCodeSource(roots: [configured]))
                let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                let initial = IndexCoordinator(database: database, sources: [source])
                await initial.indexAll(scope: .proseOnly)
                let rows = try await database.sessions()
                let reference = try XCTUnwrap(rows.first { $0.sourcePath == original.path }?.navigationReference)
                try FileManager.default.removeItem(at: gone)
                try FileManager.default.removeItem(at: alias)
                let coordinator = warm ? initial : IndexCoordinator(database: database, sources: [source])
                for pass in 0..<3 {
                    if refresh && pass == 1 {
                        try FileManager.default.removeItem(at: configured)
                        try FileManager.default.createSymbolicLink(at: configured, withDestinationURL: nextRoot)
                        alias = nextRoot.appendingPathComponent("alias.jsonl")
                        source.refreshRoots([configured])
                    }
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: captured)
                    let currentAlias = alias
                    source.arm { try FileManager.default.removeItem(at: currentAlias) }
                    let update = await coordinator.indexAllResult(scope: .proseOnly)
                    let retained = try await database.sessions()
                    XCTAssertEqual(update.failedFiles, 1)
                    XCTAssertTrue(retained.contains { $0.sourcePath == original.path }, "warm=\(warm), refresh=\(refresh), pass=\(pass)")
                    XCTAssertFalse(retained.contains { $0.sourcePath == gone.path })
                    XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(reference))
                }
                let settled = await coordinator.indexAllResult(scope: .proseOnly)
                let final = try await database.sessions()
                XCTAssertFalse(final.contains { $0.sourcePath == original.path })
                XCTAssertTrue(try XCTUnwrap(settled.navigationCoverage).covers(reference))
                XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
                #if DEBUG
                let state = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
                XCTAssertEqual(state.count, 0)
                #endif
            }
        }
    }

    func testCapturedAliasOnlyTargetSurvivesColdAndWarmAdmissionRaces() async throws {
        for warm in [false, true] {
            for external in [false, true] {
                for retarget in ["removed", "file", "directory"] {
                    let parent = try directory()
                    let root = parent.appendingPathComponent("root")
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    let target = (external ? parent : root).appendingPathComponent("payload.txt")
                    let replacement = parent.appendingPathComponent("replacement.txt")
                    let alias = root.appendingPathComponent("alias.jsonl")
                    let gone = root.appendingPathComponent("gone.jsonl")
                    for file in [target, replacement, gone] { try Data(line(1).utf8).write(to: file) }
                    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
                    let source = AdmissionRaceSource(base: ClaudeCodeSource(roots: [root]))
                    let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                    let initial = IndexCoordinator(database: database, sources: [source])
                    await initial.indexAll(scope: .proseOnly)
                    let before = try await database.sessions()
                    let captured = try XCTUnwrap(before.first { $0.sourcePath == target.path })
                    try FileManager.default.removeItem(at: gone)
                    source.arm {
                        try FileManager.default.removeItem(at: alias)
                        if retarget != "removed" {
                            try FileManager.default.createSymbolicLink(at: alias,
                                withDestinationURL: retarget == "file" ? replacement : parent)
                        }
                    }
                    let coordinator = warm ? initial : IndexCoordinator(database: database, sources: [source])
                    let update = await coordinator.indexAllResult(scope: .proseOnly)
                    let rows = try await database.sessions()
                    XCTAssertEqual(update.failedFiles, 1, "\(warm), \(external), \(retarget)")
                    XCTAssertTrue(rows.contains { $0.sourcePath == target.path })
                    XCTAssertFalse(rows.contains { $0.sourcePath == gone.path })
                    XCTAssertFalse(try XCTUnwrap(update.navigationCoverage).covers(try XCTUnwrap(captured.navigationReference)))
                    // The next real discovery, rather than cached admission evidence,
                    // can settle a removed/retargeted alias and compact its history.
                    let settled = await coordinator.indexAllResult(scope: .proseOnly)
                    let finalRows = try await database.sessions()
                    XCTAssertFalse(finalRows.contains { $0.sourcePath == target.path })
                    XCTAssertTrue(try XCTUnwrap(settled.navigationCoverage).covers(try XCTUnwrap(captured.navigationReference)))
                    XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
                }
            }
        }
    }

    func testInternalLinkRaceDoesNotWithholdUnrelatedDeletionOrCoverage() async throws {
        for retarget in [false, true] {
            let parent = try directory()
            let root = parent.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let real = root.appendingPathComponent("real.jsonl")
            let other = root.appendingPathComponent("other.jsonl")
            let gone = root.appendingPathComponent("gone.jsonl"), alias = root.appendingPathComponent("alias.jsonl")
            for file in [real, other, gone] { try Data(line(1).utf8).write(to: file) }
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
            let base = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            await IndexCoordinator(database: db, sources: [base]).indexAll(scope: .proseOnly)
            let before = try await db.sessions()
            XCTAssertTrue(before.contains { $0.sourcePath == TraceFileIO.canonicalPath(gone.path).path })
            try FileManager.default.removeItem(at: gone)
            let captured = try base.discoverResult(scopedTo: nil).files
            try FileManager.default.removeItem(at: alias)
            if retarget { try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other) }
            let coordinator = IndexCoordinator(database: db, sources: [CapturedDiscoverySource(base: base, files: captured)])
            let update = await coordinator.indexAllResult(scope: .proseOnly)
            let rows = try await db.sessions()
            XCTAssertEqual(update.failedFiles, 1)
            XCTAssertFalse(rows.contains { $0.sourcePath == TraceFileIO.canonicalPath(gone.path).path })
            XCTAssertTrue(rows.contains { $0.sourcePath == TraceFileIO.canonicalPath(real.path).path })
            let reference = SessionNavigationReference(agent: base.agent.rawValue, root: root.path, path: gone.path,
                externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
            XCTAssertTrue(try XCTUnwrap(update.navigationCoverage).covers(reference))
        }
    }

    func testVerifiedNonRegularRetargetRetiresFormerExternalTarget() async throws {
        for otherAlias in [false, true] {
            let parent = try directory(), root = parent.appendingPathComponent("root"), external = parent.appendingPathComponent("external")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
            let target = external.appendingPathComponent("a.jsonl"), alias = root.appendingPathComponent("alias.jsonl")
            let other = root.appendingPathComponent("other.jsonl")
            try Data(line(1).utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
            if otherAlias { try FileManager.default.createSymbolicLink(at: other, withDestinationURL: target) }
            let source = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: db, sources: [source])
            await coordinator.indexAll(scope: .proseOnly)
            let before = try await db.sessions(); XCTAssertEqual(before.count, 1)
            try FileManager.default.removeItem(at: alias)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: external)
            let first = await coordinator.indexAllResult(scope: .proseOnly)
            let after = try await db.sessions(); XCTAssertEqual(after.count, otherAlias ? 1 : 0)
            XCTAssertEqual(first.failedFiles, 1)
            if otherAlias { try FileManager.default.removeItem(at: other) }
            for _ in 0..<2 {
                let update = await coordinator.indexAllResult(scope: .proseOnly)
                let rows = try await db.sessions(); XCTAssertTrue(rows.isEmpty)
                let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: target.path,
                    externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
                XCTAssertTrue(try XCTUnwrap(update.navigationCoverage).covers(reference))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testExhaustiveNonRegularLinkDiscoverySettlesUnknownExternalOwnership() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), external = parent.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let target = external.appendingPathComponent("a.jsonl"), alias = root.appendingPathComponent("alias.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let source = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: db, sources: [source]).indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: external)
        let reader = IndexCoordinator(database: db, sources: [source])
        for _ in 0..<2 {
            let update = await reader.indexAllResult(scope: .proseOnly)
            let rows = try await db.sessions(); XCTAssertTrue(rows.isEmpty)
            let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: target.path,
                externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
            XCTAssertTrue(try XCTUnwrap(update.navigationCoverage).covers(reference))
        }
    }

    func testCachedOrdinaryDiscoveryRejectsReplacementSymlinkAndDirectory() async throws {
        for directoryTarget in [false, true] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("x.jsonl"), external = parent.appendingPathComponent("external.jsonl")
            try Data(line(1).utf8).write(to: file)
            try Data(line(2).utf8).write(to: external)
            let base = ClaudeCodeSource(roots: [root])
            let cached = try XCTUnwrap(base.discoverResult(scopedTo: nil).files.first)
            try FileManager.default.removeItem(at: file)
            if directoryTarget { try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false) }
            else { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: external) }
            let db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let result = await IndexCoordinator(database: db, sources: [CapturedDiscoverySource(base: base, file: cached)]).indexAllResult(scope: .proseOnly)
            let rows = try await db.sessions()
            XCTAssertTrue(rows.isEmpty)
            XCTAssertEqual(result.indexedFiles, 0)
            XCTAssertEqual(result.failedFiles, 1)
        }
    }

    func testUncertainAliasStillWithholdsUnknownExternalCleanup() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), target = parent.appendingPathComponent("external.jsonl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: target)
        let alias = root.appendingPathComponent("alias.jsonl"), missing = root.appendingPathComponent("missing.jsonl")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let base = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: db, sources: [base]).indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent)
        try FileManager.default.createSymbolicLink(at: missing, withDestinationURL: parent.appendingPathComponent("unavailable.jsonl"))
        let restarted = IndexCoordinator(database: db, sources: [base])
        _ = await restarted.indexAllResult(scope: .proseOnly)
        let held = try await db.sessions(); XCTAssertEqual(held.count, 1)
        try FileManager.default.removeItem(at: missing)
        _ = await restarted.indexAllResult(scope: .proseOnly)
        let settled = try await db.sessions(); XCTAssertTrue(settled.isEmpty)
    }

    func testPartialNonRegularDiscoveryRetainsUnknownExternalOwnership() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), target = parent.appendingPathComponent("external.jsonl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: target)
        let alias = root.appendingPathComponent("alias.jsonl")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let base = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: db, sources: [base]).indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent)
        let reader = IndexCoordinator(database: db, sources: [base])
        _ = await reader.reconcile(paths: [], changedPaths: [alias.path], scope: .proseOnly, activity: .fileChanges)
        let rows = try await db.sessions(); XCTAssertEqual(rows.count, 1)
        _ = await reader.indexAllResult(scope: .proseOnly)
        let settled = try await db.sessions(); XCTAssertTrue(settled.isEmpty)
    }

    func testCapturedOrdinaryFileDeletionDoesNotWithholdUnrelatedCleanup() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("x.jsonl"), other = root.appendingPathComponent("y.jsonl")
        try Data(line(1).utf8).write(to: file); try Data(line(2).utf8).write(to: other)
        let base = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: db, sources: [base]).indexAll(scope: .proseOnly)
        let initial = try await db.sessions(); XCTAssertEqual(initial.count, 2)
        let captured = try XCTUnwrap(base.discoverResult(scopedTo: nil).files.first { $0.url.path == file.path })
        XCTAssertTrue(captured.capturedRegularNonLink)
        try FileManager.default.removeItem(at: file); try FileManager.default.removeItem(at: other)
        let context = base.roots[0].mappingContext
        let verified = verifiedDiscoveryResult(.init(files: [captured]), agent: base.agent, root: base.roots[0],
            capturedContext: context, currentContext: context, configuredRoots: base.roots, scopes: [base.roots[0].rootScope(in: context)])
        XCTAssertTrue(verified.files.isEmpty)
        XCTAssertEqual(verified.failures.count, 1, "Historical evidence localizes the missing file without admitting it")
        XCTAssertFalse(verified.failures[0].relativeScope.isRoot)
        let reader = IndexCoordinator(database: db, sources: [CapturedDiscoverySource(base: base, file: captured)])
        let update = await reader.indexAllResult(scope: .proseOnly)
        let remaining = try await db.sessions(); XCTAssertEqual(remaining.map(\.sourcePath), [file.path])
        XCTAssertEqual(update.failedFiles, 1)
        let reference = SessionNavigationReference(agent: base.agent.rawValue, root: root.path, path: other.path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertTrue(try XCTUnwrap(update.navigationCoverage).covers(reference))
    }


    func testDirectoryRetargetSettlesProvenMissingFormerInternalFile() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("a.jsonl"), alias = root.appendingPathComponent("alias.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let source = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: db, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let before = try await db.sessions(); XCTAssertEqual(before.count, 1)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let rows = try await db.sessions(); XCTAssertTrue(rows.isEmpty)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: target.path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertTrue(try XCTUnwrap(terminal.navigationCoverage).covers(reference))
        XCTAssertEqual(terminal.failedFiles, 1)
    }

    func testDirectoryLinkFailureCannotWithholdWholeTargetDirectory() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("a.jsonl")
        try Data(line(1).utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("bad.jsonl"), withDestinationURL: root)
        let source = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: db, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let initial = try await db.sessions(); XCTAssertEqual(initial.count, 1)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: file.path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        try FileManager.default.removeItem(at: file)
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let rows = try await db.sessions(); XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(terminal.failedFiles, 1)
        XCTAssertTrue(try XCTUnwrap(terminal.navigationCoverage).covers(reference))
    }

    func testLostIntermediateExternalAliasRetainsLastSuccessfulTarget() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), external = parent.appendingPathComponent("external")
        let actual = external.appendingPathComponent("2026")
        for dir in [root, actual] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let file = actual.appendingPathComponent("s.jsonl"), current = external.appendingPathComponent("current")
        let alias = root.appendingPathComponent("alias.jsonl")
        try Data(line(1).utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: current, withDestinationURL: actual)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: current.appendingPathComponent("s.jsonl"))
        let source = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: db, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: file.path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        try FileManager.default.removeItem(at: current)
        for reader in [coordinator, IndexCoordinator(database: db, sources: [source])] {
            let terminal = await reader.indexAllResult(scope: .proseOnly)
            let rows = try await db.sessions(); XCTAssertEqual(rows.count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            XCTAssertFalse(try XCTUnwrap(terminal.navigationCoverage).covers(reference))
        }
        try FileManager.default.createSymbolicLink(at: current, withDestinationURL: actual)
        let recovered = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(recovered.failedFiles, 0)
        XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
        try FileManager.default.removeItem(at: alias)
        let removed = await coordinator.indexAllResult(scope: .proseOnly)
        let rows = try await db.sessions(); XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(try XCTUnwrap(removed.navigationCoverage).covers(reference))
    }

    func testPubliclyRebuiltLegacyCandidatesRetainUnavailableSource() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        let actual = root.appendingPathComponent(".hidden/2026")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        let current = root.appendingPathComponent("current"), file = actual.appendingPathComponent("s.jsonl")
        try Data(line(1).utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: current, withDestinationURL: actual)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.jsonl"), withDestinationURL: current.appendingPathComponent("s.jsonl"))
        let source = WholeDiscoveryFallbackSource(base: ClaudeCodeSource(roots: [root]), rebuildPublicValues: true)
        let db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite")), coordinator = IndexCoordinator(database: db, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let initial = try await db.sessions(); XCTAssertEqual(initial.count, 1)
        try FileManager.default.removeItem(at: current)
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let rows = try await db.sessions(); XCTAssertEqual(rows.count, 1)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: file.path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertFalse(try XCTUnwrap(terminal.navigationCoverage).covers(reference))
        XCTAssertEqual(terminal.failedFiles, 1)
    }

    func testFailedCandidateCannotFallThroughIntoAnotherRoot() throws {
        let parent = try directory(), a = parent.appendingPathComponent("A"), b = parent.appendingPathComponent("B")
        let sub = a.appendingPathComponent("sub")
        for dir in [sub, b] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: b.appendingPathComponent("x.jsonl"), withDestinationURL: sub)
        let source = ClaudeCodeSource(roots: [a, b])
        let root = try XCTUnwrap(source.roots.first { $0.url.path == a.path }), context = root.mappingContext
        let files = try source.discover()
        XCTAssertEqual(files.filter { $0.discoveryFailure != nil }.count, 1)
        let result = verifiedDiscoveryResult(.init(files: files), agent: source.agent, root: root,
            capturedContext: context, currentContext: context, configuredRoots: source.roots, scopes: [root.rootScope(in: context)])
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertTrue(result.failures.isEmpty, "The failure belongs to B and must not contaminate A")
    }

    func testIncrementalLinkMembershipTouchesOnlyAffectedScope() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), target = parent.appendingPathComponent("external.jsonl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: target)
        for index in 0..<1000 {
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link-\(index).jsonl"), withDestinationURL: target)
        }
        let selected = root.appendingPathComponent("selected.jsonl")
        try Data(line(2).utf8).write(to: selected)
        let source = ClaudeCodeSource(roots: [root]), db = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: db, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        #if DEBUG
        let before = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
        XCTAssertEqual(before.count, 1000)
        #endif
        let handle = try FileHandle(forWritingTo: selected); try handle.seekToEnd(); try handle.write(contentsOf: Data(line(3).utf8)); try handle.close()
        let update = await coordinator.refreshResult(paths: [selected.path], scope: .proseOnly)
        XCTAssertEqual(update.failedFiles, 0); XCTAssertEqual(update.indexedFiles, 1)
        #if DEBUG
        let after = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
        XCTAssertEqual(after.count, 1000); XCTAssertLessThan(after.visits - before.visits, 32)
        #endif
        for index in 0..<500 { try FileManager.default.removeItem(at: root.appendingPathComponent("link-\(index).jsonl")) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("bad.jsonl"), withDestinationURL: parent.appendingPathComponent("missing"))
        let full = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(full.failedFiles, 1)
        #if DEBUG
        let pruned = await coordinator.linkMembershipStateForTesting(root: source.roots[0])
        XCTAssertEqual(pruned.count, 501, "An unrelated failure must not retain vanished aliases")
        #endif
        let rows = try await db.sessions(); XCTAssertFalse(rows.isEmpty)
    }

    func testFixtureRootValidationRejectsInvalidOverrides() throws {
        let root = try directory(), key = "TRACE_TEST_FIXTURE_ROOT"
        XCTAssertEqual(try TraceTestHooks.fixtureRoot(for: key, environment: [:]), FileManager.default.temporaryDirectory)
        XCTAssertEqual(try TraceTestHooks.fixtureRoot(for: key, environment: [key: root.path]).path, root.path)
        let file = root.appendingPathComponent("file"); try Data().write(to: file)
        for value in ["", "relative", root.appendingPathComponent("missing").path, file.path, "/bad\0root"] {
            XCTAssertThrowsError(try TraceTestHooks.fixtureRoot(for: key, environment: [key: value]))
        }
        let protected = root.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: protected.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protected.path) }
        XCTAssertThrowsError(try TraceTestHooks.fixtureRoot(for: key, environment: [key: protected.path]))
    }

    func testLegacyDiscoveryKeepsHealthyFilesAndDefersUnavailableLinkReads() throws {
        let parent = try directory()
        for agent in AgentKind.allCases {
            let root = parent.appendingPathComponent(agent.rawValue)
            let files = agent == .gemini ? root.appendingPathComponent("chats") : root
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let prefix = agent == .codex ? "rollout-" : agent == .gemini ? "session-" : ""
            try line(1).data(using: .utf8)!.write(to: files.appendingPathComponent(prefix + "good.jsonl"))
            let bad = files.appendingPathComponent(prefix + "bad.jsonl")
            try FileManager.default.createSymbolicLink(at: bad, withDestinationURL: parent.appendingPathComponent("missing"))
            let source: any SessionSource
            switch agent {
            case .claudeCode: source = ClaudeCodeSource(roots: [root])
            case .codex: source = CodexSource(root: root)
            case .gemini: source = GeminiSource(root: root)
            }
            XCTAssertEqual(try source.discover().count, 2, "Legacy enumeration defers a candidate's read failure")
            XCTAssertEqual(try source.discover(scopedTo: [root.path]).count, 2)
            let partial = try source.discoverResult(scopedTo: nil)
            XCTAssertEqual(partial.files.count, 1); XCTAssertEqual(partial.failures.count, 1)
            try FileManager.default.removeItem(at: bad)
            try FileManager.default.createSymbolicLink(at: bad, withDestinationURL: root)
            XCTAssertEqual(try source.discover().count, 2)
            XCTAssertEqual(try source.discoverResult(scopedTo: nil).failures.count, 1)
        }
    }

    func testIsolatedBrokenLinkDoesNotProtectAnUnrelatedRemovedExternalLink() async throws {
        for legacy in [false, true] {
            for fresh in [false, true] {
                let parent = try directory(), root = parent.appendingPathComponent("root")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let removed = parent.appendingPathComponent("removed.jsonl"), unavailable = parent.appendingPathComponent("unavailable.jsonl")
                try Data(line(1).utf8).write(to: removed); try Data(line(2).utf8).write(to: unavailable)
                let removedLink = root.appendingPathComponent("removed.jsonl"), badLink = root.appendingPathComponent("bad.jsonl")
                try FileManager.default.createSymbolicLink(at: removedLink, withDestinationURL: removed)
                try FileManager.default.createSymbolicLink(at: badLink, withDestinationURL: unavailable)
                let base = ClaudeCodeSource(roots: [root])
                let source: any SessionSource = legacy ? WholeDiscoveryFallbackSource(base: base) : base
                let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
                let initial = IndexCoordinator(database: database, sources: [source])
                await initial.indexAll(scope: .proseOnly)
                let before = try await database.sessions(); XCTAssertEqual(before.count, 2)
                try FileManager.default.removeItem(at: removedLink); try FileManager.default.removeItem(at: unavailable)
                let coordinator = fresh ? IndexCoordinator(database: database, sources: [source]) : initial
                let terminal = await coordinator.indexAllResult(scope: .proseOnly)
                let rows = try await database.sessions()
                if fresh {
                    XCTAssertEqual(rows.count, 2, "Without prior ownership, an unavailable external chain cannot prove unrelated absence")
                } else {
                    XCTAssertEqual(rows.map(\.sourcePath), [TraceFileIO.canonicalPath(unavailable.path).path])
                }
                let coverage = try XCTUnwrap(terminal.navigationCoverage)
                func reference(_ url: URL) -> SessionNavigationReference {
                    .init(agent: source.agent.rawValue, root: root.path, path: TraceFileIO.canonicalPath(url.path).path,
                        externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
                }
                XCTAssertEqual(coverage.covers(reference(removed)), !fresh)
                XCTAssertFalse(coverage.covers(reference(unavailable)))
                XCTAssertEqual(terminal.failedFiles, 1)
            }
        }
    }

    func testDeletedInternalTargetSettlesDespiteRemainingBrokenAlias() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent("real.jsonl"), alias = root.appendingPathComponent("alias.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let source = ClaudeCodeSource(roots: [root]), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: TraceFileIO.canonicalPath(target.path).path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        try FileManager.default.removeItem(at: target)
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let rows = try await database.sessions()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(try XCTUnwrap(terminal.navigationCoverage).covers(reference))
        XCTAssertEqual(terminal.failedFiles, 1)
    }

    func testReconciliationRejectsMismatchedRootAgentForEveryQueryPolicy() async throws {
        let parent = try directory(), file = parent.appendingPathComponent("source.jsonl")
        try Data(line(1).utf8).write(to: file)
        let url = parent.appendingPathComponent("index.sqlite"), database = try IndexDatabase(url: url)
        let source = ClaudeCodeSource(roots: [parent])
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let rootID = try await database.register(root: source.roots[0])
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in try db.execute(sql: "UPDATE source_file SET agent=?", arguments: [AgentKind.codex.rawValue]) }
        for captured: [TraceFileIO.CanonicalPath]? in [nil,
            [.init(path: file.path, comparisonKey: file.path, isCaseSensitive: true)],
            [.init(path: file.path, comparisonKey: file.path.lowercased(), isCaseSensitive: false)],
            [.init(path: parent.path + "/café", comparisonKey: parent.path + "/café", isCaseSensitive: true)]] {
            let rows = try await database.paths(agent: .codex, rootID: rootID, capturedScopes: captured)
            XCTAssertTrue(rows.isEmpty)
        }
    }

    func testUnreadableIntermediateLinkCannotAuthorizeExternalAbsence() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), protected = parent.appendingPathComponent("protected")
        for folder in [root, protected] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let target = parent.appendingPathComponent("real.jsonl"), intermediate = protected.appendingPathComponent("through.jsonl"), alias = root.appendingPathComponent("alias.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: intermediate, withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: intermediate)
        let source = ClaudeCodeSource(roots: [root]), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let before = try await database.sessions(); XCTAssertEqual(before.count, 1)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: TraceFileIO.canonicalPath(target.path).path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: protected.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protected.path) }
        XCTAssertNil(SourceRoot.discoveryLinkTarget(alias))
        XCTAssertNil(SourceRoot.discoveryLinkTarget(root.appendingPathComponent("not-a-link.jsonl")))
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let retained = try await database.sessions()
        XCTAssertEqual(retained.map(\.id), before.map(\.id))
        XCTAssertFalse(try XCTUnwrap(terminal.navigationCoverage).covers(reference))
        XCTAssertEqual(terminal.failedFiles, 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protected.path)
        let recovered = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(recovered.failedFiles, 0)
        XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference))
    }

    func testRetargetedFailedLinkCannotReuseCapturedFailureQualification() throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias.jsonl"), old = parent.appendingPathComponent("missing.jsonl"), new = parent.appendingPathComponent("other-missing.jsonl")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: old)
        let source = ClaudeCodeSource(roots: [root]), captured = try source.discoverResult(scopedTo: nil)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: new)
        let owner = source.roots[0], context = owner.mappingContext
        let verified = verifiedDiscoveryResult(captured, agent: source.agent, root: owner,
            capturedContext: context, currentContext: context, scopes: [owner.rootScope(in: context)])
        XCTAssertEqual(verified.failures.count, 1)
        XCTAssertEqual(verified.failures.first?.failure.evidence, .unknown)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: alias)
        XCTAssertNil(SourceRoot.discoveryLinkTarget(alias))
        XCTAssertEqual(try source.discover().count, 1)
        XCTAssertEqual(try source.discoverResult(scopedTo: nil).failures.count, 1)
    }

    func testDuplicateConfiguredRootsCannotTrapVerification() throws {
        let parent = try directory(), root = SourceRoot(agent: .claudeCode, url: parent)
        let other = SourceRoot(agent: .claudeCode, url: parent.appendingPathComponent("other"))
        let context = root.mappingContext
        let result = verifiedDiscoveryResult(.init(), agent: .claudeCode, root: root,
            capturedContext: context, currentContext: context, configuredRoots: [root, other, other], scopes: [root.rootScope(in: context)])
        XCTAssertTrue(result.files.isEmpty); XCTAssertTrue(result.failures.isEmpty)
    }

    func testLexicalDiscoveryMappingPreservesLiteralComponentsAndCapturedCase() throws {
        let url = URL(fileURLWithPath: "/UPPER", isDirectory: true)
        let root = SourceRoot(agent: .claudeCode, url: url, isDefault: false, frozenScanURL: url, frozenCaseSensitive: false)
        let context = root.mappingContext
        let mapped = try XCTUnwrap(root.lexicalDiscoveryScope("/upper/a %23/café/record.jsonl", in: context))
        XCTAssertEqual(mapped.scanPath.path, "/UPPER/a %23/café/record.jsonl")
        XCTAssertEqual(mapped.scanPath.comparisonKey, "/upper/a %23/café/record.jsonl")
        XCTAssertNil(root.lexicalDiscoveryScope("/upper-sibling/a", in: context))
    }

    func testAncestorDirectoryEventsRetireExternalLinkRowsWithoutAffectingSiblings() async throws {
        for rename in [false, true] {
            let parent = try directory(), root = parent.appendingPathComponent("root")
            let sub = root.appendingPathComponent("sub"), sibling = root.appendingPathComponent("sub-other")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            let target = parent.appendingPathComponent("target.jsonl"), other = parent.appendingPathComponent("other.jsonl")
            try Data(line(1).utf8).write(to: target); try Data(line(2).utf8).write(to: other)
            try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("link.jsonl"), withDestinationURL: target)
            try FileManager.default.createSymbolicLink(at: sibling.appendingPathComponent("link.jsonl"), withDestinationURL: other)
            let source = ClaudeCodeSource(roots: [root]), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [source])
            await coordinator.indexAll(scope: .proseOnly)
            let initial = try await database.sessions()
            XCTAssertEqual(initial.count, 2)
            if rename { try FileManager.default.moveItem(at: sub, to: parent.appendingPathComponent("moved")) }
            else { try FileManager.default.removeItem(at: sub) }
            let result = await coordinator.reconcile(paths: [sub.path], scope: .proseOnly, activity: .eventStreamRecovery)
            XCTAssertEqual(result.phase, .complete)
            let remaining = try await database.sessions()
            XCTAssertEqual(remaining.map(\.sourcePath), [TraceFileIO.canonicalPath(other.path).path])
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
            // The successful root discovery also retires the removed ancestry.
            let repeated = await coordinator.reconcile(paths: [sub.path], scope: .proseOnly, activity: .eventStreamRecovery)
            let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
                path: TraceFileIO.canonicalPath(other.path).path, externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
            XCTAssertFalse(try XCTUnwrap(repeated.navigationCoverage).covers(reference), "A stale ancestor must not keep broadening later requests")
        }
    }

    func testDefaultScopedDiscoveryPreservesLexicalExternalLinkUntilVerification() async throws {
        let parent = try directory(), rootURL = parent.appendingPathComponent("root"), alias = parent.appendingPathComponent("alias")
        let sub = rootURL.appendingPathComponent("sub"), sibling = rootURL.appendingPathComponent("sibling")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: rootURL)
        let target = parent.appendingPathComponent("outside.jsonl"), other = parent.appendingPathComponent("other.jsonl")
        try Data(line(1).utf8).write(to: target); try Data(line(2).utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("link.jsonl"), withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: sibling.appendingPathComponent("link.jsonl"), withDestinationURL: other)
        let source = WholeDiscoveryFallbackSource(base: .init(roots: [alias]))
        XCTAssertFalse(source.supportsFileScopedDiscovery)
        XCTAssertEqual(try source.discover().count, 2)
        let raw = try source.discoverResult(scopedTo: [alias.appendingPathComponent("sub").path])
        XCTAssertEqual(raw.files.map(\.url.path), [TraceFileIO.canonicalPath(target.path).path])
        let root = source.roots[0], context = root.mappingContext
        let verified = verifiedDiscoveryResult(raw, agent: source.agent, root: root, capturedContext: context,
            currentContext: context, scopes: [try XCTUnwrap(root.lexicalDiscoveryScope(sub.path, in: context))])
        XCTAssertEqual(verified.files.count, 1); XCTAssertTrue(verified.failures.isEmpty)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let initial = try await database.sessions()
        XCTAssertEqual(initial.count, 2, "The public compatibility default must reach verification during a full scan")
        let refreshed = await coordinator.indexAllResult(scope: .proseOnly)
        let after = try await database.sessions()
        XCTAssertEqual(Set(after.map(\.id)), Set(initial.map(\.id)))
        XCTAssertEqual(refreshed.failedFiles, 0)
    }

    func testUnknownFailedSubtreeWithholdsExternalAbsenceButObservedSiblingQualifies() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root"), sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let target = parent.appendingPathComponent("outside.jsonl"), other = parent.appendingPathComponent("other.jsonl")
        try Data(line(1).utf8).write(to: target); try Data(line(2).utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("link.jsonl"), withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("other.jsonl"), withDestinationURL: other)
        let source = ClaudeCodeSource(roots: [root]), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let initial = IndexCoordinator(database: database, sources: [source])
        await initial.indexAll(scope: .proseOnly)
        let reference: (URL) -> SessionNavigationReference = { path in
            .init(agent: source.agent.rawValue, root: root.path, path: TraceFileIO.canonicalPath(path.path).path,
                externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        }
        for missing in [false, true] {
            if missing { try FileManager.default.removeItem(at: sub) }
            // Fresh installations cannot rely on an in-memory link map.
            let failed = IndexCoordinator(database: database, sources: [SubtreeDiscoveryFailureSource(base: source, failurePath: sub)])
            let result = await failed.indexAllResult(scope: .proseOnly)
            let coverage = try XCTUnwrap(result.navigationCoverage)
            XCTAssertEqual(result.failedFiles, 1)
            XCTAssertFalse(coverage.covers(reference(target)))
            XCTAssertTrue(coverage.covers(reference(other)), "An actual successful file observation overrides only its own external failure")
            let sessions = try await database.sessions()
            XCTAssertEqual(sessions.count, 2)
        }
        let recovered = await initial.indexAllResult(scope: .proseOnly)
        XCTAssertTrue(try XCTUnwrap(recovered.navigationCoverage).covers(reference(target)), "Authoritative discovery can now settle the removed link")
        let sessions = try await database.sessions()
        XCTAssertEqual(sessions.map(\.sourcePath), [TraceFileIO.canonicalPath(other.path).path])
    }

    func testDefaultScopedDiscoveryCannotTurnUnprovenMembershipIntoDeletion() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let existing = root.appendingPathComponent("existing.jsonl"), unproven = parent.appendingPathComponent("outside.jsonl")
        try Data(line(1).utf8).write(to: existing); try Data(line(2).utf8).write(to: unproven)
        let base = ClaudeCodeSource(roots: [root]), database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: database, sources: [base]).indexAll(scope: .proseOnly)
        let source = WholeDiscoveryFallbackSource(base: base, replacement: [.init(agent: .claudeCode, root: root, url: unproven, format: .claudeJSONL)])
        XCTAssertEqual(try source.discover(scopedTo: [root.path]).count, 1, "Identity validation must see the adapter's claim")
        let result = await IndexCoordinator(database: database, sources: [source]).indexAllResult(scope: .proseOnly)
        XCTAssertEqual(result.failedFiles, 1)
        let retained = try await database.sessions()
        XCTAssertEqual(retained.map(\.sourcePath), [TraceFileIO.canonicalPath(existing.path).path])
    }

    func testExternalReferenceUsesNormalizedRootAndSensitiveTargetQualification() throws {
        let url = URL(fileURLWithPath: "/UPPER-ROOT")
        let root = SourceRoot(agent: .claudeCode, url: url, isDefault: false, frozenScanURL: url, frozenCaseSensitive: false)
        let context = root.mappingContext, generation = IndexContentGeneration(value: "family:content")
        let upper = SessionNavigationReference(agent: root.agent.rawValue, root: root.url.path, path: "/outside/A.jsonl",
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        let lower = SessionNavigationReference(agent: root.agent.rawValue, root: root.url.path, path: "/outside/a.jsonl",
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        let broad = root.rootScope(in: context).relativeScope
        func coverage(_ failed: Bool) -> IndexNavigationCoverage {
            .init(contentGeneration: generation, scope: .proseOnly, regions: [.init(root: root, context: context,
                facts: [broad: .init(order: 0, covered: true), root.navigationScope(forStoredPath: upper.path, in: context): .init(order: 0, covered: !failed)])])
        }
        let ledger = IndexNavigationWorkLedger(), work = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [context.scanPath])
        let accepted = coverage(false)
        XCTAssertFalse(ledger.permitsAbsence(upper, coverage: accepted), "An unpaid insensitive root also fences its external references")
        let failed = coverage(true), execution = IndexNavigationWork.begin(work)
        IndexNavigationWork.observe(failed, executions: execution); IndexNavigationWork.finish(execution)
        XCTAssertFalse(ledger.permitsAbsence(upper, coverage: failed))
        XCTAssertTrue(ledger.permitsAbsence(lower, coverage: failed), "External target suffixes must not inherit root case folding")
        let recovery = IndexNavigationWork.begin(work)
        IndexNavigationWork.observe(accepted, executions: recovery); IndexNavigationWork.finish(recovery)
        XCTAssertTrue(ledger.permitsAbsence(upper, coverage: accepted))
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        #endif
    }

    func testDanglingExternalLinkRetainsRowsAndWithholdsAbsenceUntilRecovery() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = parent.appendingPathComponent("outside.jsonl"), link = root.appendingPathComponent("link.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root]), terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        let progress: @Sendable (IndexProgress) async -> Void = { value in if value.phase == .complete { terminal.withLock { $0 = value } } }
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
            path: TraceFileIO.canonicalPath(target.path).path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly, progress: progress)
        try FileManager.default.removeItem(at: target)
        for current in [coordinator, IndexCoordinator(database: database, sources: [source])] {
            await current.indexAll(scope: .proseOnly, progress: progress)
            let sessions = try await database.sessions()
            XCTAssertEqual(sessions.count, 1, "A temporarily missing target is not authoritative deletion")
            XCTAssertFalse(try XCTUnwrap(terminal.withLock { $0?.navigationCoverage }).covers(reference))
            XCTAssertEqual(terminal.withLock { $0?.failedFiles }, 1)
        }
        try Data(line(2).utf8).write(to: target)
        await coordinator.refresh(paths: [link.path], scope: .proseOnly, progress: progress)
        XCTAssertTrue(try XCTUnwrap(terminal.withLock { $0?.navigationCoverage }).covers(reference))
        XCTAssertEqual(terminal.withLock { $0?.failedFiles }, 0)
    }

    func testExternalReadFailureFencesRootCheckpointUntilOrdinaryRetry() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = parent.appendingPathComponent("outside.jsonl"), link = root.appendingPathComponent("link.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let failures = MutableFailureSelection([target.lastPathComponent]), clock = TestClock<Duration>()
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        ledger.seed(stream: "s", checkpoint: nil)
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        let values = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock,
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let update = updates["s"] { values.withLock { $0.append(update.value) } }
            })
        // This regression owns a settled scheduler installation; initialization
        // overlap is exercised separately by the activation/ownership tests.
        await scheduler.waitUntilIdle()
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: true,
            reconciliationPaths: [root.path])
        await scheduler.request(reconciliationPaths: [root.path], onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertTrue(values.withLock { $0.isEmpty })
        failures.replace(with: [])
        await clock.advance(by: .seconds(5))
        let deadline = ContinuousClock.now + .seconds(5)
        while values.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(values.withLock { $0 }, [100], "Ordinary retry must publish the held checkpoint")
        await scheduler.waitUntilIdle(); await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testNestedMissingDefaultRootDoesNotBorrowAvailabilityFailure() async throws {
        let outer = try directory(), inner = outer.appendingPathComponent("projects")
        let database = try IndexDatabase(url: outer.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [inner, outer])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        for _ in 0..<2 {
            await coordinator.indexAll(scope: .proseOnly, progress: { value in if value.phase == .complete { terminal.withLock { $0 = value } } })
            let counts = try await database.unresolvedSourceFailureCounts()
            XCTAssertEqual(counts.discoveryFailures, 0)
            XCTAssertEqual(terminal.withLock { $0?.failedFiles }, 0)
            XCTAssertNil(terminal.withLock { $0?.error })
        }
    }

    func testPreviouslyScannedNestedRootFailureIsCountedOnlyOnce() async throws {
        let outer = try directory(), inner = outer.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: outer.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [inner, outer])])
        await coordinator.indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: inner)
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        await coordinator.indexAll(scope: .proseOnly, progress: { value in
            if value.phase == .complete { terminal.withLock { $0 = value } }
        })
        XCTAssertEqual(terminal.withLock { $0?.failedFiles }, 1)
        let counts = try await database.unresolvedSourceFailureCounts()
        XCTAssertEqual(counts.discoveryFailures, 1)
    }

    func testExternalTranscriptLinkSurvivesRefreshRetargetAndDeletion() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = parent.appendingPathComponent("outside.jsonl"), other = parent.appendingPathComponent("other.jsonl")
        try Data(line(1).utf8).write(to: target); try Data(line(3).utf8).write(to: other)
        let link = root.appendingPathComponent("session.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root]), coordinator = IndexCoordinator(database: database, sources: [source])
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        let progress: @Sendable (IndexProgress) async -> Void = { value in if value.phase == .complete { terminal.withLock { $0 = value } } }
        await coordinator.indexAll(scope: .proseOnly, progress: progress)
        let initial = try await database.sessions()
        _ = try XCTUnwrap(initial.first)
        XCTAssertEqual(initial.count, 1)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
            path: TraceFileIO.canonicalPath(target.path).path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertTrue(try XCTUnwrap(terminal.withLock { $0?.navigationCoverage }).covers(reference))
        try Data(line(2).utf8).write(to: target, options: .atomic)
        await coordinator.refresh(paths: [link.path], scope: .proseOnly, progress: progress)
        let refreshed = try await database.sessions()
        let messages = try await database.messages(sessionID: XCTUnwrap(refreshed.first).id)
        XCTAssertTrue(try XCTUnwrap(messages.first).prefix.contains("searchable message 2"))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        await coordinator.refresh(paths: [link.path], scope: .proseOnly, progress: progress)
        let previous = try await database.sourceState(agent: .claudeCode, path: TraceFileIO.canonicalPath(target.path).path)
        XCTAssertNil(previous)
        let retargeted = try await database.sessions()
        XCTAssertEqual(retargeted.count, 1)
        try FileManager.default.removeItem(at: link)
        await coordinator.refresh(paths: [link.path], scope: .proseOnly, progress: progress)
        let deleted = try await database.sessions()
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testExternalLinkFailureWithholdsCoverageAndRecoveryPaysFullScan() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = parent.appendingPathComponent("outside.jsonl"), link = root.appendingPathComponent("link.jsonl")
        try Data(line(1).utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([])
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [root]), failures: failures)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        let progress: @Sendable (IndexProgress) async -> Void = { value in if value.phase == .complete { terminal.withLock { $0 = value } } }
        await coordinator.indexAll(scope: .proseOnly, progress: progress)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
            path: TraceFileIO.canonicalPath(target.path).path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
        let first = try XCTUnwrap(terminal.withLock { $0?.navigationCoverage })
        XCTAssertTrue(first.covers(reference))
        failures.replace(with: [target.lastPathComponent])
        try Data(line(2).utf8).write(to: target, options: .atomic)
        await coordinator.refresh(paths: [link.path], scope: .proseOnly, progress: progress)
        let failed = try XCTUnwrap(terminal.withLock { $0?.navigationCoverage })
        XCTAssertFalse(failed.covers(reference));XCTAssertFalse(first.merging(failed).covers(reference))
        let ledger = IndexNavigationWorkLedger()
        let work = ledger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true))
        let failedExecution = IndexNavigationWork.begin(work)
        IndexNavigationWork.observe(failed, executions: failedExecution)
        IndexNavigationWork.finish(failedExecution)
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: failed))
        failures.replace(with: [])
        await coordinator.indexAll(scope: .proseOnly, progress: progress)
        let recovered = try XCTUnwrap(terminal.withLock { $0?.navigationCoverage })
        XCTAssertTrue(first.merging(failed).merging(recovered).covers(reference))
        let recoveredExecution = IndexNavigationWork.begin(work)
        IndexNavigationWork.observe(recovered, executions: recoveredExecution)
        IndexNavigationWork.finish(recoveredExecution)
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: recovered))
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        #endif
    }

    func testIncompatibleIdentityFailureIsFileScopedAndSiblingsStayCovered() throws {
        let rootURL = try directory(), root = SourceRoot(agent: .claudeCode, url: rootURL)
        let context = root.mappingContext
        let file = DiscoveredSourceFile(agent: .codex, root: rootURL, url: rootURL.appendingPathComponent("bad.jsonl"), format: .codexJSONL)
        let result = verifiedDiscoveryResult(.init(files: [file]), agent: .claudeCode, root: root,
            capturedContext: context, currentContext: context, configuredRoots: [root], scopes: [root.rootScope(in: context)])
        let failure = try XCTUnwrap(result.failures.first)
        XCTAssertEqual(result.failures.count, 1); XCTAssertFalse(failure.relativeScope.isRoot)
        XCTAssertEqual(failure.relativeScope.path, "bad.jsonl")
    }

    func testUnprovenExternalDiscoveryCannotAuthorizeWholeRootDeletion() throws {
        let parent = try directory(), root = SourceRoot(agent: .claudeCode, url: parent.appendingPathComponent("root"))
        let context = root.mappingContext
        let file = DiscoveredSourceFile(agent: .claudeCode, root: root.url, url: parent.appendingPathComponent("external.jsonl"), format: .claudeJSONL)
        let result = verifiedDiscoveryResult(.init(files: [file]), agent: .claudeCode, root: root,
            capturedContext: context, currentContext: context, scopes: [root.rootScope(in: context)])
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertTrue(try XCTUnwrap(result.failures.first).relativeScope.isRoot)
        let narrow = root.lexicalDiscoveryScope(root.url.appendingPathComponent("unrelated.jsonl").path, in: context)!
        let filtered = verifiedDiscoveryResult(.init(files: [file]), agent: .claudeCode, root: root,
            capturedContext: context, currentContext: context, scopes: [narrow])
        XCTAssertTrue(filtered.files.isEmpty);XCTAssertTrue(filtered.failures.isEmpty)
    }

    func testExternalDirectoryLinkCannotPretendToBeTranscriptCoverage() throws {
        let parent = try directory(), rootURL = parent.appendingPathComponent("root"), target = parent.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = rootURL.appendingPathComponent("not-a-file.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let source = ClaudeCodeSource(roots: [rootURL]), root = source.roots[0], context = root.mappingContext
        let raw = try source.discoverResult(scopedTo: [root.scanPath.path])
        let result = verifiedDiscoveryResult(raw, agent: source.agent, root: root, capturedContext: context,
            currentContext: context, scopes: [root.rootScope(in: context)])
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertNil(root.reconciliationScope(forRawPath: link.path, in: context))
    }

    func testDiscoveryScopeLookupPreservesPrefixCaseAndBoundaryRules() {
        let scopes = (0..<2_000).map { index in SourceRootScope(scanPath: .init(path: "/Root/p-\(index)",
            comparisonKey: "/root/p-\(index)", isCaseSensitive: false), relativeScope: .init(components: ["p-\(index)"], caseSensitive: false)) }
        let matcher = DiscoveryScopeMatcher(scopes)
        for index in 0..<2_000 {
            XCTAssertTrue(matcher.contains(.init(path: "/ROOT/P-\(index)/file", comparisonKey: "unused", isCaseSensitive: true)))
        }
        XCTAssertFalse(matcher.contains(.init(path: "/ROOT/P-2000/file", comparisonKey: "unused", isCaseSensitive: true)))
        XCTAssertFalse(matcher.contains(.init(path: "/ROOT/P-1-sibling/file", comparisonKey: "unused", isCaseSensitive: true)))
        let unicode = DiscoveryScopeMatcher([.init(scanPath: .init(path: "/ROOT/cafe\u{301}", comparisonKey: "/root/cafe\u{301}", isCaseSensitive: false),
            relativeScope: .init(components: ["cafe\u{301}"], caseSensitive: false))])
        XCTAssertTrue(unicode.contains(.init(path: "/root/caf\u{00e9}/file", comparisonKey: "unused", isCaseSensitive: true)))
    }

    func testConcurrentReconciliationReadersKeepConnectionLocalMatchers() async throws {
        #if DEBUG
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let read: @Sendable (String) async throws -> Bool = { path in
            try await withCheckedThrowingContinuation { continuation in
                // Blocking gates run on dedicated queues, never on the Swift
                // cooperative pool. Both connection contexts must be installed.
                DispatchQueue(label: "Trace.matcher." + path).async {
                    continuation.resume(with: Result {
                        try database.withReconciliationMatcherForTesting(path: path) { db in
                            entered.signal()
                            guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
                            let own = try Bool.fetchOne(db, sql: "SELECT trace_reconciliation_matches(?)", arguments: [path])
                            let other = try Bool.fetchOne(db, sql: "SELECT trace_reconciliation_matches(?)", arguments: [path == "/first" ? "/second" : "/first"])
                            return own == true && other == false
                        }
                    })
                }
            }
        }
        async let first = read("/first"), second = read("/second")
        let ready = await withCheckedContinuation { continuation in
            DispatchQueue(label: "Trace.matcher.release").async {
                let first = entered.wait(timeout: .now() + 5) == .success
                let second = entered.wait(timeout: .now() + 5) == .success
                release.signal();release.signal()
                continuation.resume(returning: first && second)
            }
        }
        let results = try await (first, second)
        XCTAssertTrue(ready);XCTAssertTrue(results.0);XCTAssertTrue(results.1)
        #endif
    }

    func testReconciliationFunctionContextRestoresWithoutStatementInvalidation() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        #if DEBUG
        let result = try await database.reconciliationFunctionReuseForTesting()
        XCTAssertEqual(result.before, result.after)
        XCTAssertTrue(result.restored); XCTAssertEqual(result.reprepares, 0)
        #endif
    }

    private func cacheSource(_ database: IndexDatabase, root: URL, rootID: Int64,
                             name: String, agent: AgentKind = .claudeCode) async throws -> Int64 {
        try await database.createSource(rootID: rootID,
            file: .init(agent: agent, root: root, url: root.appendingPathComponent(name),
                        format: agent == .codex ? .codexJSONL : .claudeJSONL),
            fingerprint: .init(device: 0, inode: 0, size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
    }

    func testSensitiveASCIIPathCacheSkipsWarmFallbackThroughContentAppends() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: .init(agent: .claudeCode, url: root))
        let id = try await cacheSource(database, root: root, rootID: rootID, name: "K.jsonl")
        for index in 0..<100 { _ = try await cacheSource(database, root: root, rootID: rootID, name: "unrelated-\(index).jsonl") }
        for index in 0..<10 {
            let rows = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
            XCTAssertEqual(rows.map(\.id), [id])
            try await database.finishSource(id: id, fingerprint: .init(device: 0, inode: 0, size: Int64(index),
                modificationNanoseconds: Int64(index), headHash: Data(), headLength: 0), scannedBytes: Int64(index))
        }
        #if DEBUG
        XCTAssertEqual(database.reconciliationClassificationsForTesting, 1)
        XCTAssertEqual(database.reconciliationFallbacksForTesting, 0)
        let count = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: rootID)
        XCTAssertEqual(count, 0)
        #endif
    }

    func testPathCacheTracksCommittedMembershipAndCanonicalFallback() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: .init(agent: .claudeCode, url: root))
        let codexRootID = try await database.register(root: .init(agent: .codex, url: root))
        let id = try await cacheSource(database, root: root, rootID: rootID, name: "K.jsonl")
        let codexID = try await cacheSource(database, root: root, rootID: codexRootID, name: "K.jsonl", agent: .codex)
        for (agent, key) in [(AgentKind.claudeCode, rootID), (.codex, codexRootID)] {
            _ = try await database.paths(agent: agent, rootID: key, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        }
        // String SQL bindings preserve this canonical variant without NSURL
        // rewriting it. It must invalidate the ASCII-only permission immediately.
        try await database.moveSource(id: id, rootID: rootID, path: root.path + "/\u{212a}.jsonl")
        let matched = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertEqual(matched.map(\.id), [id])
        let codex = try await database.paths(agent: .codex, rootID: codexRootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertEqual(codex.map(\.id), [codexID])
        #if DEBUG
        XCTAssertEqual(database.reconciliationClassificationsForTesting, 2)
        XCTAssertEqual(database.reconciliationFallbacksForTesting, 1)
        #endif
        try await database.moveSource(id: id, rootID: rootID, path: root.path + "/K.jsonl")
        let ascii = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertEqual(ascii.map(\.id), [id])
        #if DEBUG
        XCTAssertEqual(database.reconciliationFallbacksForTesting, 1)
        #endif
    }

    func testPathCachePlaceholderPromotionReplacementAndRootRetirement() async throws {
        let outer = try directory(), inner = outer.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: outer.appendingPathComponent("index.sqlite"))
        let roots = [SourceRoot(agent: .claudeCode, url: outer), .init(agent: .claudeCode, url: inner)]
        let first = try await database.register(root: roots[0]), second = try await database.register(root: roots[1])
        for key in [first, second] { _ = try await database.paths(agent: .claudeCode, rootID: key, scopes: [outer.path + "/K.jsonl"], caseSensitive: true) }
        let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, url: inner.appendingPathComponent("caf\u{00e9}.jsonl"), format: .claudeJSONL)
        try await database.recordSourceError(file: file, rootID: first, error: "fixture failure")
        let state = try await database.sourceState(agent: .claudeCode, path: file.url.path)
        let placeholder = try XCTUnwrap(state)
        try await database.promotePlaceholder(id: placeholder.id, rootID: second,
            file: .init(agent: .claudeCode, root: inner, url: file.url, format: .claudeJSONL),
            fingerprint: .init(device: 0, inode: 0, size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
        #if DEBUG
        let firstCount = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: first)
        let secondCount = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: second)
        XCTAssertEqual(firstCount, 0); XCTAssertEqual(secondCount, 1)
        #endif
        try await database.deleteSource(id: placeholder.id)
        try await database.recordSourceError(file: file, rootID: second, error: "replacement placeholder")
        let replacementState = try await database.sourceState(agent: .claudeCode, path: file.url.path)
        let replacement = try XCTUnwrap(replacementState)
        let moved = try await cacheSource(database, root: outer, rootID: first, name: "K.jsonl")
        try await database.replacePlaceholderWithMovedSource(placeholderID: replacement.id, movedID: moved, rootID: second, path: file.url.path)
        let rows = try await database.paths(agent: .claudeCode, rootID: second, scopes: [file.url.path], caseSensitive: true)
        XCTAssertEqual(rows.map(\.id), [moved])
        try await database.recordSourceError(file: file, rootID: first, error: "reassigned error")
        #if DEBUG
        let reassigned = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: first)
        let previous = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: second)
        XCTAssertEqual(reassigned, 1); XCTAssertEqual(previous, 0)
        #endif
        _ = try await database.synchronizeConfiguredRoots([roots[1]])
        #if DEBUG
        let retained = await database.reconciliationCachedRootsForTesting
        XCTAssertEqual(retained, 1)
        #endif
        let empty = try await database.paths(agent: .claudeCode, rootID: second, scopes: [outer.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertTrue(empty.isEmpty)
        let stale = try await database.paths(agent: .claudeCode, rootID: first, scopes: [outer.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertTrue(stale.isEmpty)
        #if DEBUG
        let afterStaleRead = await database.reconciliationCachedRootsForTesting
        XCTAssertEqual(afterStaleRead, 1, "A retired root cannot recreate a cache entry")
        #endif
    }

    func testPathCacheRollbackAndCommittedCheckpointFailure() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: .init(agent: .claudeCode, url: root))
        let id = try await cacheSource(database, root: root, rootID: rootID, name: "caf\u{00e9}.jsonl")
        _ = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        #if DEBUG
        await database.setResetFaultForTesting(.rollback)
        do { try await database.clearIndex(); XCTFail("Expected rollback") } catch { }
        let retained = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: rootID)
        XCTAssertEqual(retained, 1)
        let original = try await database.paths(agent: .claudeCode, rootID: rootID, capturedScopes: nil)
        XCTAssertEqual(original.map(\.id), [id], "Rollback must preserve the original source row")
        await database.setResetFaultForTesting(.checkpoint)
        do { try await database.clearIndex(); XCTFail("Expected post-commit checkpoint failure") } catch { }
        let cleared = await database.reconciliationCachedRootsForTesting
        XCTAssertEqual(cleared, 0)
        #else
        _ = id
        try await database.clearIndex()
        #endif
        let empty = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertTrue(empty.isEmpty)
        #if DEBUG
        let count = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: rootID)
        XCTAssertEqual(count, 0)
        #endif
    }

    func testPathCacheFailedMembershipTransactionPreservesCounts() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: .init(agent: .claudeCode, url: root))
        let unicode = try await cacheSource(database, root: root, rootID: rootID, name: "caf\u{00e9}.jsonl")
        let ascii = try await cacheSource(database, root: root, rootID: rootID, name: "other.jsonl")
        _ = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/other.jsonl"], caseSensitive: true)
        let asciiState = try await database.paths(agent: .claudeCode, rootID: rootID, capturedScopes: nil)
        let target = try XCTUnwrap(asciiState.first(where: { $0.id == ascii }))
        do { try await database.moveSource(id: unicode, rootID: rootID, path: target.path); XCTFail("Expected unique-path rollback") }
        catch let error as DatabaseError { XCTAssertEqual(error.resultCode, .SQLITE_CONSTRAINT) }
        let preserved = try await database.paths(agent: .claudeCode, rootID: rootID, capturedScopes: nil)
        XCTAssertEqual(Set(preserved.map(\.id)), [unicode, ascii])
        #if DEBUG
        let count = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: rootID)
        XCTAssertEqual(count, 1)
        #endif
    }

    func testPathCacheExternalCommitDuringSnapshotCannotHideUnicode() async throws {
        let root = try directory(), url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let rootID = try await database.register(root: .init(agent: .claudeCode, url: root))
        let id = try await cacheSource(database, root: root, rootID: rootID, name: "K.jsonl")
        _ = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        let external = try DatabaseQueue(path: url.path)
        let newPath = root.path + "/\u{212a}.jsonl"
        #if DEBUG
        let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
        await database.setReconciliationSnapshotHookForTesting {
            do { try external.write { db in try db.execute(sql: "UPDATE source_file SET path=? WHERE id=?", arguments: [newPath, id]) } }
            catch { failure.withLock { $0 = String(describing: error) } }
        }
        let previous = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        await database.setReconciliationSnapshotHookForTesting(nil)
        XCTAssertNil(failure.withLock { $0 })
        XCTAssertTrue(try XCTUnwrap(previous.first).path.utf8.elementsEqual((root.path + "/K.jsonl").utf8))
        #else
        try await external.write { db in try db.execute(sql: "UPDATE source_file SET path=? WHERE id=?", arguments: [newPath, id]) }
        #endif
        let current = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [root.path + "/K.jsonl"], caseSensitive: true)
        XCTAssertEqual(current.map(\.id), [id])
        XCTAssertTrue(try XCTUnwrap(current.first).path.utf8.elementsEqual(newPath.utf8))
        #if DEBUG
        XCTAssertEqual(database.reconciliationClassificationsForTesting, 2)
        let count = await database.reconciliationCachedCountForTesting(agent: .claudeCode, rootID: rootID)
        XCTAssertEqual(count, 1)
        #endif
    }

    func testDiscoveryValidationPreservesAliasFailuresAndRejectsWrongProvider() throws {
        let parent = try directory(), target = parent.appendingPathComponent("target"), alias = parent.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let root = SourceRoot(agent: .claudeCode, url: alias), context = root.mappingContext
        let scope = root.rootScope(in: context), file = target.appendingPathComponent("session.jsonl")
        let result = verifiedDiscoveryResult(.init(failures: [.init(agent: .claudeCode, root: target,
            path: file.path, message: "failed", requestedScopePath: file.path)]), agent: .claudeCode, root: root,
            capturedContext: context, currentContext: context, scopes: [scope])
        XCTAssertEqual(result.failures.count, 1)
        let incompatible = verifiedDiscoveryResult(.init(files: [.init(agent: .codex, root: alias,
            url: file, format: .codexJSONL)]), agent: .claudeCode, root: root,
            capturedContext: context, currentContext: context, scopes: [scope])
        XCTAssertTrue(incompatible.files.isEmpty)
        XCTAssertEqual(incompatible.failures.count, 1)
    }

    func testOverlappingConfiguredRootDiscoverySharesReadFailures() async throws {
        let outer = try directory(), inner = outer.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let file = inner.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: outer.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([file.lastPathComponent])
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [outer, inner]), failures: failures)
        XCTAssertEqual(source.roots.count, 2)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        for failing in [true, false] {
            if !failing { failures.replace(with: []) }
            await coordinator.refresh(paths: [file.path], scope: .proseOnly, progress: { value in
                if value.phase == .complete { terminal.withLock { $0 = value } }
            })
            let result = try XCTUnwrap(terminal.withLock { $0 })
            XCTAssertEqual(result.failedFiles, failing ? 1 : 0)
            for root in source.roots {
                let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.url.path,
                    path: file.path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
                XCTAssertEqual(try XCTUnwrap(result.navigationCoverage).covers(reference), !failing)
            }
        }
        let total = try await database.statistics().sessionCount
        XCTAssertEqual(total, 1)
    }


    func testLegacyDirectoryAdapterPreservesFileRefreshAndDeletion() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = DirectoryOnlyDiscoverySource(base: ClaudeCodeSource(roots: [root]))
        XCTAssertFalse(source.supportsFileScopedDiscovery)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let initial = try await database.sessions()
        let original = try XCTUnwrap(initial.first)
        try Data(line(2).utf8).write(to: file, options: .atomic)
        let phases = OSAllocatedUnfairLock(initialState: [IndexProgress.Phase]())
        await coordinator.refresh(paths: [file.path], scope: .proseOnly, progress: { value in phases.withLock { $0.append(value.phase) } })
        let refreshed = try await database.sessions()
        XCTAssertEqual(refreshed.count, 1)
        XCTAssertEqual(refreshed.first?.id, original.id)
        let messages = try await database.messages(sessionID: original.id)
        XCTAssertTrue(try XCTUnwrap(messages.first).prefix.contains("searchable message 2"))
        XCTAssertFalse(phases.withLock { $0.contains(.reconciling) })
        try FileManager.default.removeItem(at: file)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let deleted = try await database.sessions()
        XCTAssertTrue(deleted.isEmpty)
    }

    func testDiscoveryCanonicalAliasBindsRootAndIncompatibleRootRemainsUncovered() async throws {
        let parent = try directory(), root = parent.appendingPathComponent("target"), alias = parent.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        for incompatible in [false, true] {
            let database = try IndexDatabase(url: parent.appendingPathComponent(incompatible ? "bad.sqlite" : "good.sqlite"))
            let source = DirectoryOnlyDiscoverySource(base: ClaudeCodeSource(roots: [root]), configuredRoot: alias,
                returnedRoot: incompatible ? parent : root)
            let coordinator = IndexCoordinator(database: database, sources: [source])
            let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
            await coordinator.indexAll(scope: .proseOnly, progress: { value in if value.phase == .complete { terminal.withLock { $0 = value } } })
            let result = try XCTUnwrap(terminal.withLock { $0 })
            let reference = SessionNavigationReference(agent: source.agent.rawValue, root: alias.path, path: file.path,
                externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
            XCTAssertEqual(try XCTUnwrap(result.navigationCoverage).covers(reference), !incompatible)
            let sessions = try await database.sessions()
            XCTAssertEqual(sessions.count, incompatible ? 0 : 1)
            XCTAssertEqual(result.failedFiles, incompatible ? 1 : 0)
            XCTAssertEqual(result.completedFiles, incompatible ? 0 : 1)
        }
    }

    func testIncompatibleDiscoveryUsesCapturedScopePolicyForFailures() {
        let path = TraceFileIO.CanonicalPath(path: "/ROOT", comparisonKey: "/root", isCaseSensitive: false)
        let context = SourceRootPathContext(scanPath: path, configuredComponents: ["/", "ROOT"])
        let scope = SourceRootScope(scanPath: path, relativeScope: .init(components: [], caseSensitive: false))
        let file = DiscoveredSourceFile(agent: .claudeCode, root: URL(fileURLWithPath: "/other"),
            canonicalPath: .init(path: "/ROOT/UPPER.jsonl", comparisonKey: "/ROOT/UPPER.jsonl", isCaseSensitive: true),
            format: .claudeJSONL)
        let result = verifiedDiscoveryResult(.init(files: [file], failures: []), agent: .claudeCode,
            root: .init(agent: .claudeCode, url: URL(fileURLWithPath: "/ROOT")),
            capturedContext: context, currentContext: context, scopes: [scope])
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.failures.count, 1, "A different child-volume policy cannot turn rejection into successful coverage")
    }

    func testDirectDiscoveryHonorsHiddenAndPackageAncestors() throws {
        let root = try directory()
        for name in [".hidden", "Fixture.app"] {
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("session.jsonl")
            try Data(line(1).utf8).write(to: file)
            let source = ClaudeCodeSource(roots: [root])
            XCTAssertTrue(try source.discover().isEmpty)
            XCTAssertTrue(try source.discover(scopedTo: [file.path]).isEmpty)
            XCTAssertTrue(try source.discover(scopedTo: [directory.path]).isEmpty)
            let explicit = ClaudeCodeSource(roots: [directory])
            XCTAssertEqual(try explicit.discover().count, 1, "An explicitly configured root is eligible")
        }
    }

    func testInsensitiveScopeMatcherVisitsEachCandidateOnce() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: .init(agent: .claudeCode, url: root))
        for index in 0..<100 {
            _ = try await database.createSource(rootID: rootID,
                file: .init(agent: .claudeCode, root: root, url: root.appendingPathComponent("file-\(index).jsonl"), format: .claudeJSONL),
                fingerprint: .init(device: 0, inode: 0, size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
        }
        #if DEBUG
        let before = database.reconciliationPredicatesForTesting
        #endif
        let rows = try await database.paths(agent: .claudeCode, rootID: rootID,
            scopes: (0..<1000).map { root.path + "/missing-\($0)" }, caseSensitive: false)
        XCTAssertTrue(rows.isEmpty)
        #if DEBUG
        XCTAssertEqual(database.reconciliationPredicatesForTesting - before, 100)
        #endif
        let wholeRoot = try await database.paths(agent: .claudeCode, rootID: rootID,
            scopes: ["/"], caseSensitive: false)
        XCTAssertEqual(wholeRoot.count, 100, "Length pruning must preserve the filesystem-root scope")
    }



    func testReconciliationLivePathsPreserveCapturedVolumePolicy() {
        func path(_ name: String, _ sensitive: Bool) -> TraceFileIO.CanonicalPath {
            .init(path: name, comparisonKey: TraceFileIO.comparisonKey(name, caseSensitive: sensitive),
                isCaseSensitive: sensitive)
        }
        let sensitive = ReconciliationLivePaths([path("/root/mount/UPPER.jsonl", true)])
        XCTAssertTrue(sensitive.contains(storedPath: "/root/mount/UPPER.jsonl"))
        XCTAssertFalse(sensitive.contains(storedPath: "/root/mount/upper.jsonl"),
            "A case-insensitive parent cannot collapse sensitive child names")
        let insensitive = ReconciliationLivePaths([path("/ROOT/mount/UPPER.jsonl", false)])
        XCTAssertTrue(insensitive.contains(storedPath: "/root/mount/upper.jsonl"),
            "A sensitive parent cannot override an insensitive child's captured identity")
        XCTAssertFalse(insensitive.contains(storedPath: "/root/mount/UPPER.jsonl.extra"))
        let siblings = ReconciliationLivePaths([path("/root/A.jsonl", true), path("/root/a.jsonl", true)])
        XCTAssertTrue(siblings.contains(storedPath: "/root/A.jsonl"))
        XCTAssertTrue(siblings.contains(storedPath: "/root/a.jsonl"))
    }

    func testReconciliationPreservesLiveRowsAcrossCapturedCasePolicy() async throws {
        let root = try directory(), file = root.appendingPathComponent("UPPER.jsonl")
        try Data(line(1).utf8).write(to: file)
        let base = ClaudeCodeSource(roots: [root])
        let policy = !base.roots[0].scanPath.isCaseSensitive
        let source = CapturedCasePolicySource(base: base, caseSensitive: policy)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let initial = try await database.sessions()
        let selected = try XCTUnwrap(initial.first)
        XCTAssertEqual(initial.count, 1, "Reconciliation must retain the row it just indexed")
        let state = try await database.sourceState(agent: .claudeCode, path: file.path)
        let sourceID = try XCTUnwrap(state?.id)
        let writer = try FileHandle(forWritingTo: file)
        try writer.seekToEnd(); try writer.write(contentsOf: Data(line(2).utf8)); try writer.close()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let refreshed = try await database.sessions()
        XCTAssertEqual(refreshed.first?.id, selected.id)
        XCTAssertEqual(refreshed.first?.messageCount, 2)
        let updated = try await database.sourceState(agent: .claudeCode, path: file.path)
        XCTAssertEqual(updated?.id, sourceID)
        try FileManager.default.removeItem(at: file)
        await coordinator.indexAll(scope: .proseOnly)
        let removed = try await database.sessions()
        XCTAssertTrue(removed.isEmpty, "Exact live identity must not preserve genuinely deleted rows")
    }

    func testScopedStoredPathsCanonicalEquivalenceAndCapturedPolicies() async throws {
        let root = try directory(), url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let rootID = try await database.register(root: SourceRoot(agent: .claudeCode, url: root))
        let sourceID = try await database.createSource(rootID: rootID,
            file: .init(agent: .claudeCode, root: root, url: root.appendingPathComponent("seed.jsonl"), format: .claudeJSONL),
            fingerprint: .init(device: 0, inode: 0, size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
        let raw = try DatabaseQueue(path: url.path)
        // Bypass Foundation URL normalization so both persisted spellings are tested.
        for storedName in ["caf\u{00e9}", "cafe\u{0301}", "K", "\u{212a}"] {
            let group = storedName == "K" || storedName == "\u{212a}" ? ["K", "\u{212a}"] : ["caf\u{00e9}", "cafe\u{0301}"]
            let storedPath = root.path + "/" + storedName + "/one.jsonl"
            try await raw.write { db in
                try db.execute(sql: "UPDATE source_file SET path=? WHERE id=?", arguments: [storedPath, sourceID])
            }
            for spelling in group {
                for exact in [false, true] {
                    let scope = root.path + "/" + spelling + (exact ? "/one.jsonl" : "")
                    for sensitive in [true, false] {
                        let rows = try await database.paths(agent: .claudeCode, rootID: rootID,
                            scopes: [scope], caseSensitive: sensitive)
                        XCTAssertEqual(rows.map(\.id), [sourceID], "\(storedName) / \(spelling), exact=\(exact)")
                    }
                }
            }
            let sibling = try await database.paths(agent: .claudeCode, rootID: rootID,
                scopes: [root.path + "/" + storedName + "extra"], caseSensitive: true)
            XCTAssertTrue(sibling.isEmpty)
        }
        let storedPath = root.path + "/UPPER/one.jsonl"
        try await raw.write { db in
            try db.execute(sql: "UPDATE source_file SET path=? WHERE id=?", arguments: [storedPath, sourceID])
        }
        func scope(_ sensitive: Bool) -> TraceFileIO.CanonicalPath {
            .init(path: root.path + "/upper", comparisonKey: root.path + "/upper", isCaseSensitive: sensitive)
        }
        let narrow = try await database.paths(agent: .claudeCode, rootID: rootID, capturedScopes: [scope(true)])
        XCTAssertTrue(narrow.isEmpty)
        let matching = try await database.paths(agent: .claudeCode, rootID: rootID,
            capturedScopes: [scope(true), scope(false)])
        XCTAssertEqual(matching.map(\.id), [sourceID])
    }

    func testIncrementalReconciliationDecodesOnlyAttemptedScope() async throws {
        let root = try directory(), file = root.appendingPathComponent("selected.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let rootID = try await database.register(root: XCTUnwrap(source.roots.first))
        for index in 0..<1000 {
            let unrelated = DiscoveredSourceFile(agent: .claudeCode, root: root,
                url: root.appendingPathComponent("unrelated-\(index).jsonl"), format: .claudeJSONL)
            _ = try await database.createSource(rootID: rootID, file: unrelated, fingerprint: .init(
                device: 0, inode: UInt64(index), size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
        }
        #if DEBUG
        let before = database.reconciliationRowsForTesting
        #endif
        try Data(line(2).utf8).write(to: file, options: .atomic)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        #if DEBUG
        XCTAssertEqual(database.reconciliationRowsForTesting - before, 1)
        #endif
        let unrelated = try await database.sourceState(agent: .claudeCode, path: root.appendingPathComponent("unrelated-999.jsonl").path)
        XCTAssertNotNil(unrelated, "A leaf append must not reconcile unrelated stored inventory")
        try FileManager.default.removeItem(at: file)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let deleted = try await database.sourceState(agent: .claudeCode, path: file.path)
        XCTAssertNil(deleted)
        let sessions = try await database.sessions()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testScopedStoredPathsBatchLargeInputWithoutDuplicateRows() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: SourceRoot(agent: .claudeCode, url: root))
        var paths: [String] = []
        for index in 0..<1100 {
            let file = root.appendingPathComponent("file-\(index).jsonl")
            paths.append(file.path)
            _ = try await database.createSource(rootID: rootID,
                file: .init(agent: .claudeCode, root: root, url: file, format: .claudeJSONL),
                fingerprint: .init(device: 0, inode: 0, size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
        }
        for sensitive in [true, false] {
            let rows = try await database.paths(agent: .claudeCode, rootID: rootID,
                scopes: paths + Array(paths.prefix(10)), caseSensitive: sensitive)
            XCTAssertEqual(rows.count, 1100)
            XCTAssertEqual(Set(rows.map(\.id)).count, 1100)
        }
    }

    func testScopedStoredPathsRespectCaseComponentsAndLiteralWildcards() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = SourceRoot(agent: .claudeCode, url: root)
        let rootID = try await database.register(root: source)
        for name in ["Ä_%/one.jsonl", "Ä_%/two.jsonl", "Ä_%extra/other.jsonl", "unrelated.jsonl"] {
            _ = try await database.createSource(rootID: rootID, file: .init(agent: .claudeCode, root: root,
                url: root.appendingPathComponent(name), format: .claudeJSONL), fingerprint: .init(
                    device: 0, inode: 0, size: 0, modificationNanoseconds: 0, headHash: Data(), headLength: 0))
        }
        for sensitive in [false, true] {
            let scope = root.appendingPathComponent(sensitive ? "Ä_%" : "ä_%").path
            let rows = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [scope], caseSensitive: sensitive)
            XCTAssertEqual(Set(rows.map { URL(fileURLWithPath: $0.path).lastPathComponent }), ["one.jsonl", "two.jsonl"])
            let exact = try await database.paths(agent: .claudeCode, rootID: rootID,
                scopes: [scope + "/one.jsonl"], caseSensitive: sensitive)
            XCTAssertEqual(exact.count, 1)
        }
        let empty = try await database.paths(agent: .claudeCode, rootID: rootID, scopes: [], caseSensitive: true)
        XCTAssertTrue(empty.isEmpty)
    }

    func testIncrementalAdapterDeclarationOwnsReadAndFailure() async throws {
        let root = try directory(), file = root.appendingPathComponent("declared.trace")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = DeclaredFormatSource(base: ClaudeCodeSource(roots: [root]), file: file, fails: false)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        try Data(line(2).utf8).write(to: file, options: .atomic)
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        let failing = IndexCoordinator(database: database, sources: [DeclaredFormatSource(base: source.base, file: file, fails: true)])
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
            path: file.path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
        for fail in [true, false] {
            await (fail ? failing : coordinator).refresh(paths: [file.path], scope: .proseOnly, progress: { update in
                if update.phase == .complete { terminal.withLock { $0 = update } }
            })
            let result = try XCTUnwrap(terminal.withLock { $0 }), coverage = try XCTUnwrap(result.navigationCoverage)
            XCTAssertEqual(result.totalFiles, 1)
            XCTAssertEqual(result.failedFiles, fail ? 1 : 0)
            XCTAssertEqual(coverage.covers(reference), !fail)
        }
        let sessions = try await database.sessions()
        let session = try XCTUnwrap(sessions.first)
        let messages = try await database.messages(sessionID: session.id)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(try XCTUnwrap(messages.first).prefix.contains("searchable message 2"), "Incremental adapter recovery must replace the actual indexed rows")
    }

    func testDeletedNonSessionScopePaysWithoutFullScan() async throws {
        let root = try directory(), file = root.appendingPathComponent("tool-output.tmp")
        try Data("temporary".utf8).write(to: file); try FileManager.default.removeItem(at: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let ledger = IndexNavigationWorkLedger()
        let work = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(file.path)], canonicalReconciliationPaths: [])
        let execution = IndexNavigationWork.begin(work), terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly, progress: { update in
            if update.phase == .complete { terminal.withLock { $0 = update } }
        })
        let result = try XCTUnwrap(terminal.withLock { $0 }), coverage = try XCTUnwrap(result.navigationCoverage)
        XCTAssertFalse(coverage.performedFullScan)
        IndexNavigationWork.observe(coverage, executions: execution); IndexNavigationWork.finish(execution)
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        #endif
    }

    func testCoverageUsesAdapterDiscoveryForNonstandardFilename() async throws {
        let root = try directory(), file = root.appendingPathComponent("declared.trace")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = DeclaredFormatSource(base: ClaudeCodeSource(roots: [root]), file: file, fails: true)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
        await coordinator.indexAll(scope: .proseOnly, progress: { update in
            if update.phase == .complete { terminal.withLock { $0 = update } }
        })
        let result = try XCTUnwrap(terminal.withLock { $0 }), coverage = try XCTUnwrap(result.navigationCoverage)
        XCTAssertEqual(result.failedFiles, 1)
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
            path: file.path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertFalse(coverage.covers(reference), "discovered file failures override broad successful discovery regardless of filename")
    }

    func testAcceptingAliasesShareFailureAndRecovery() async throws {
        for nested in [false, true] {
            let root = try directory(), target = root.appendingPathComponent("target"), alias = root.appendingPathComponent("alias")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            if !nested { try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target) }
            let file = target.appendingPathComponent("one.jsonl")
            try Data(line(1).utf8).write(to: file)
            let configured = nested ? [root, target] : [target, alias]
            let failures = MutableFailureSelection(["one.jsonl"])
            let sources = configured.map { MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [$0]), failures: failures) }
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: sources)
            let ledger = IndexNavigationWorkLedger(), terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
            let work = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(file.path)], canonicalReconciliationPaths: [])
            for fail in [true, false] {
                failures.replace(with: fail ? ["one.jsonl"] : [])
                let execution = IndexNavigationWork.begin(work)
                await coordinator.refresh(paths: [file.path], scope: .proseOnly, progress: { update in
                    if update.phase == .complete { terminal.withLock { $0 = update } }
                })
                let result = try XCTUnwrap(terminal.withLock { $0 }), coverage = try XCTUnwrap(result.navigationCoverage)
                IndexNavigationWork.observe(coverage, executions: execution); IndexNavigationWork.finish(execution)
                XCTAssertEqual(result.failedFiles, fail ? 1 : 0, "only one reader ingests overlapping roots")
                for root in configured {
                    let reference = SessionNavigationReference(agent: AgentKind.claudeCode.rawValue, root: root.path,
                        path: file.path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
                    XCTAssertEqual(coverage.covers(reference), !fail)
                    XCTAssertEqual(ledger.permitsAbsence(reference, coverage: coverage), !fail)
                }
            }
            #if DEBUG
            XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
            #endif
        }
    }

    func testDirectoryInputDiscoversDescendantsInsteadOfPayingUnscannedWork() async throws {
        for symlink in [false, true] {
            let root = try directory(), target = root.appendingPathComponent("target"), alias = root.appendingPathComponent("alias")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            if symlink { try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target) }
            let file = target.appendingPathComponent("one.jsonl")
            try Data(line(1).utf8).write(to: file)
            let failures = MutableFailureSelection(["one.jsonl"])
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [root]), failures: failures)])
            let ledger = IndexNavigationWorkLedger(), terminal = OSAllocatedUnfairLock<IndexProgress?>(initialState: nil)
            let work = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(file.path)], canonicalReconciliationPaths: [])
            let reference = SessionNavigationReference(agent: AgentKind.claudeCode.rawValue, root: root.path,
                path: file.path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
            for fail in [true, false] {
                failures.replace(with: fail ? ["one.jsonl"] : [])
                let execution = IndexNavigationWork.begin(work)
                await coordinator.refresh(paths: [(symlink ? alias : target).path], scope: .proseOnly, progress: { update in
                    if update.phase == .complete { terminal.withLock { $0 = update } }
                })
                let result = try XCTUnwrap(terminal.withLock { $0 }), coverage = try XCTUnwrap(result.navigationCoverage)
                IndexNavigationWork.observe(coverage, executions: execution); IndexNavigationWork.finish(execution)
                XCTAssertGreaterThan(result.totalFiles, 0, "directory notification must actually discover files")
                XCTAssertEqual(result.failedFiles, fail ? 1 : 0)
                XCTAssertEqual(ledger.permitsAbsence(reference, coverage: coverage), !fail)
            }
        }
    }

    func testOlderRosterPreservesNewerAndUnmatchedGenericAdmissions() throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let a = SourceRoot(agent: .claudeCode, url: root.appendingPathComponent("old"))
        let b = SourceRoot(agent: .claudeCode, url: root.appendingPathComponent("new"))
        let ledger = IndexNavigationWorkLedger()
        let first = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(a.url.appendingPathComponent("a.jsonl").path)], canonicalReconciliationPaths: [])
        let old = IndexNavigationWork.begin(first)
        let next = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(b.url.appendingPathComponent("b.jsonl").path)], canonicalReconciliationPaths: [])
        func coverage(_ roots: [SourceRoot]) -> IndexNavigationCoverage {
            .init(contentGeneration: database.contentGeneration, scope: .proseOnly,
                regions: roots.map { .init(root: $0, context: $0.mappingContext, facts: [$0.rootScope.relativeScope: .init(order: 0, covered: true)]) })
        }
        IndexNavigationWork.observe(coverage([a]), executions: old); IndexNavigationWork.finish(old)
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 1)
        #endif
        let unmatched = IndexNavigationWork.begin(next)
        IndexNavigationWork.observe(coverage([a]), executions: unmatched); IndexNavigationWork.finish(unmatched)
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 1, "unknown generic input is not a removed source")
        #endif
        let current = IndexNavigationWork.begin(next)
        IndexNavigationWork.observe(coverage([a, b]), executions: current); IndexNavigationWork.finish(current)
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        #endif
    }

    func testNavigationRemovedSourceDebtRetiresAndOlderRosterCannotReturn() throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let a = SourceRoot(agent: .claudeCode, url: root), b = SourceRoot(agent: .codex, url: root)
        let path = TraceFileIO.canonicalPath(root.appendingPathComponent("rollout-shared.jsonl").path)
        func coverage(_ roots: [SourceRoot], covered: Bool) -> IndexNavigationCoverage {
            .init(contentGeneration: database.contentGeneration, scope: .proseOnly,
                regions: roots.map { .init(root: $0, context: $0.mappingContext,
                    facts: [$0.rootScope.relativeScope: .init(order: 0, covered: covered)]) })
        }
        let ledger = IndexNavigationWorkLedger()
        let first = ledger.reserve(canonicalPaths: [path], canonicalReconciliationPaths: [])
        let old = IndexNavigationWork.begin(first)
        let initial = IndexNavigationWork.begin(first)
        IndexNavigationWork.observe(coverage([a, b], covered: false), executions: initial)
        IndexNavigationWork.finish(initial)
        let next = ledger.reserve(canonicalPaths: [path], canonicalReconciliationPaths: [])
        let current = IndexNavigationWork.begin(next)
        IndexNavigationWork.observe(coverage([b], covered: true), executions: current)
        IndexNavigationWork.finish(current)
        IndexNavigationWork.observe(coverage([a, b], covered: false), executions: old)
        IndexNavigationWork.finish(old)
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        XCTAssertEqual(ledger.countsForTesting["observedScopeFacts"], 0)
        XCTAssertEqual(ledger.retainedConfiguredSourcesForTesting, 1)
        #endif
    }

    func testIncrementalAliasClassificationPaysBothConfiguredRoots() async throws {
        let root = try directory(), target = root.appendingPathComponent("target"), alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let file = target.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        // Separate source instances preserve both configured aliases; the built-in
        // adapter intentionally deduplicates aliases within a single instance.
        let sources = [ClaudeCodeSource(roots: [target]), ClaudeCodeSource(roots: [alias])]
        XCTAssertEqual(sources.flatMap(\.roots).count, 2)
        let coordinator = IndexCoordinator(database: database, sources: sources)
        await coordinator.indexAll(scope: .proseOnly)
        let ledger = IndexNavigationWorkLedger(), terminal = OSAllocatedUnfairLock<IndexNavigationCoverage?>(initialState: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: {
            if $0.phase == .complete { let coverage = $0.navigationCoverage; terminal.withLock { $0 = coverage } }
        })
        let work = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(file.path)], canonicalReconciliationPaths: [])
        await scheduler.request(paths: [file.path], checkpointReservations: [], navigationWork: work)
        await scheduler.waitUntilIdle()
        let coverage = try XCTUnwrap(terminal.withLock { $0 })
        for configured in [target, alias] {
            let reference = SessionNavigationReference(agent: AgentKind.claudeCode.rawValue, root: configured.path,
                path: file.path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
            XCTAssertTrue(coverage.covers(reference))
            XCTAssertTrue(ledger.permitsAbsence(reference, coverage: coverage))
        }
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        #endif
        await scheduler.stop()
    }

    func testMissingNeverScannedDefaultRootPaysButPreviouslyScannedRootDoesNot() async throws {
        let root = try directory().resolvingSymlinksInPath(), missing = root.appendingPathComponent("missing")
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [CodexSource(root: missing)])
        let ledger = IndexNavigationWorkLedger(), terminal = OSAllocatedUnfairLock<IndexNavigationCoverage?>(initialState: nil)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: {
            if $0.phase == .complete { let coverage = $0.navigationCoverage; terminal.withLock { $0 = coverage } }
        })
        let work = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
        await scheduler.request(reconcile: true, checkpointReservations: [], navigationWork: work)
        await scheduler.waitUntilIdle()
        let reference = SessionNavigationReference(agent: AgentKind.codex.rawValue, root: missing.path,
            path: missing.appendingPathComponent("rollout-one.jsonl").path, externalSessionID: "one", anchorSourceKey: nil, anchorExternalID: nil)
        let absent = try XCTUnwrap(terminal.withLock { $0 })
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: absent))
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        #endif
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        await scheduler.request(reconcile: true)
        await scheduler.waitUntilIdle()
        try FileManager.default.removeItem(at: missing)
        let next = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
        await scheduler.request(reconcile: true, checkpointReservations: [], navigationWork: next)
        await scheduler.waitUntilIdle()
        let unavailable = try XCTUnwrap(terminal.withLock { $0 })
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: unavailable))
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 1)
        #endif
        await scheduler.stop()
    }

    func testNavigationCoveragePaysCanonicalFilesystemRootRequirements() throws {
        for rootPath in ["/", "/tmp"] {
            let directory = (try TraceTestHooks.fixtureRoot(for: "TRACE_TEST_FIXTURE_ROOT")).appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let database = try IndexDatabase(url: directory.appendingPathComponent("index.sqlite"))
            let root = SourceRoot(agent: .claudeCode, url: URL(fileURLWithPath: rootPath))
            let context = root.mappingContext
            let relative = RootRelativeScope(components: [], caseSensitive: context.scanPath.isCaseSensitive)
            let coverage = IndexNavigationCoverage(contentGeneration: database.contentGeneration, scope: .proseOnly,
                regions: [.init(root: root, context: context, facts: [relative: .init(order: 0, covered: true)])],
                performedFullScan: true)
            let reference = SessionNavigationReference(agent: AgentKind.claudeCode.rawValue, root: rootPath,
                path: "/tmp/navigation-root.jsonl", externalSessionID: "root", anchorSourceKey: nil, anchorExternalID: nil)
            let ledger = IndexNavigationWorkLedger()
            let work = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(reference.path)],
                canonicalReconciliationPaths: [context.scanPath])
                + ledger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true))
            XCTAssertFalse(ledger.permitsAbsence(reference, coverage: coverage))
            let executions = IndexNavigationWork.begin(work)
            IndexNavigationWork.observe(coverage, executions: executions)
            IndexNavigationWork.finish(executions)
            XCTAssertTrue(coverage.covers(reference))
            XCTAssertTrue(ledger.permitsAbsence(reference, coverage: coverage), rootPath)
            #if DEBUG
            XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0, rootPath)
            XCTAssertEqual(ledger.countsForTesting["requiredScopeFacts"], 0, rootPath)
            XCTAssertEqual(ledger.countsForTesting["activeExecutions"], 0, rootPath)
            #endif
        }
    }
    func testNavigationObservationsQualifyProviderAndConfiguredRoot() throws {
        for reverse in [false, true] {
            for fullScan in [false, true] {
                let directory = (try TraceTestHooks.fixtureRoot(for: "TRACE_TEST_FIXTURE_ROOT")).appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let database = try IndexDatabase(url: directory.appendingPathComponent("index.sqlite"))
                let claude = SourceRoot(agent: .claudeCode, url: directory), codex = SourceRoot(agent: .codex, url: directory)
                let contexts = [claude.mappingContext, codex.mappingContext]
                let path = TraceFileIO.canonicalPath(directory.appendingPathComponent("shared.jsonl").path)
                func reference(_ root: SourceRoot) -> SessionNavigationReference {
                    .init(agent: root.agent.rawValue, root: root.url.path, path: path.path,
                          externalSessionID: "shared", anchorSourceKey: nil, anchorExternalID: nil)
                }
                func coverage(_ values: [Bool?]) -> IndexNavigationCoverage {
                    var regions = zip([claude, codex], contexts).enumerated().map { index, pair in
                        IndexNavigationCoverage.Region(root: pair.0, context: pair.1,
                            facts: values[index].map { [pair.0.rootScope.relativeScope: .init(order: 0, covered: $0)] } ?? [:])
                    }
                    if reverse { regions.reverse() }
                    return .init(contentGeneration: database.contentGeneration, scope: .proseOnly,
                        regions: regions, performedFullScan: fullScan)
                }
                let ledger = IndexNavigationWorkLedger(), prior = coverage([true, true])
                let work = ledger.reserve(canonicalPaths: [path], canonicalReconciliationPaths: [], fullScan: fullScan)
                let execution = IndexNavigationWork.begin(work), first = coverage([false, true])
                IndexNavigationWork.observe(first, executions: execution); IndexNavigationWork.finish(execution)
                XCTAssertTrue(ledger.permitsAbsence(reference(codex), coverage: first), "A different provider's failure must not contaminate healthy coverage")
                XCTAssertFalse(ledger.permitsAbsence(reference(claude), coverage: prior), "Old healthy coverage cannot pay current failed work")
                // A configured provider with no facts is still a member of the
                // execution. The other provider cannot retire its obligation.
                let nextWork = ledger.reserve(canonicalPaths: [path], canonicalReconciliationPaths: [])
                let next = IndexNavigationWork.begin(nextWork), partial = coverage([nil, true])
                IndexNavigationWork.observe(partial, executions: next); IndexNavigationWork.finish(next)
                XCTAssertFalse(ledger.permitsAbsence(reference(claude), coverage: prior.merging(partial)))
                XCTAssertTrue(ledger.permitsAbsence(reference(codex), coverage: prior.merging(partial)))
                let recovery = IndexNavigationWork.begin(nextWork), success = coverage([true, true])
                IndexNavigationWork.observe(success, executions: recovery); IndexNavigationWork.finish(recovery)
                XCTAssertTrue(ledger.permitsAbsence(reference(claude), coverage: success))
                XCTAssertTrue(ledger.permitsAbsence(reference(codex), coverage: success))
                #if DEBUG
                XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
                XCTAssertEqual(ledger.countsForTesting["observedScopeFacts"], 0)
                #endif
            }
        }
    }

    func testNavigationObservationsKeepConfiguredAliasesIndependent() throws {
        let directory = (try TraceTestHooks.fixtureRoot(for: "TRACE_TEST_FIXTURE_ROOT")).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target"), alias = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let database = try IndexDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let roots = [target, alias].map { SourceRoot(agent: .claudeCode, url: $0) }
        let ledger = IndexNavigationWorkLedger()
        let work = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [TraceFileIO.canonicalPath(target.path)])
        let coverage = IndexNavigationCoverage(contentGeneration: database.contentGeneration, scope: .proseOnly,
            regions: roots.enumerated().map { index, root in
                .init(root: root, context: root.mappingContext, facts: [root.rootScope.relativeScope: .init(order: 0, covered: index == 1)])
            })
        let execution = IndexNavigationWork.begin(work)
        IndexNavigationWork.observe(coverage, executions: execution); IndexNavigationWork.finish(execution)
        let reference = SessionNavigationReference(agent: roots[1].agent.rawValue, root: alias.path,
            path: target.appendingPathComponent("shared.jsonl").path, externalSessionID: "same", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertTrue(coverage.covers(reference))
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: coverage))
        #if DEBUG
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 1)
        #endif
    }

    func testNavigationEmptyFullScanRetiresGlobalEnrollmentAndDisplacedRoster() throws {
        let directory = (try TraceTestHooks.fixtureRoot(for: "TRACE_TEST_FIXTURE_ROOT")).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try IndexDatabase(url: directory.appendingPathComponent("index.sqlite"))
        let root = SourceRoot(agent: .claudeCode, url: directory)
        let ledger = IndexNavigationWorkLedger()
        let populated = IndexNavigationCoverage(contentGeneration: database.contentGeneration, scope: .proseOnly,
            regions: [.init(root: root, context: root.mappingContext,
                facts: [root.rootScope.relativeScope: .init(order: 0, covered: true)])], performedFullScan: true)
        let empty = IndexNavigationCoverage(contentGeneration: database.contentGeneration, scope: .proseOnly,
            regions: [], performedFullScan: true)
        for coverage in [empty, populated, empty] {
            let work = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
            let execution = IndexNavigationWork.begin(work)
            IndexNavigationWork.observe(coverage, executions: execution); IndexNavigationWork.finish(execution)
            #if DEBUG
            XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
            XCTAssertEqual(ledger.countsForTesting["observedScopeFacts"], 0)
            #endif
        }
        #if DEBUG
        XCTAssertEqual(ledger.retainedConfiguredSourcesForTesting, 0)
        #endif
    }

    #if DEBUG
    func testEnrolledResetAndScopeScansRetireStartupNavigationDebt() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexNavigationWorkLedger(), coverage = OSAllocatedUnfairLock<IndexNavigationCoverage?>(initialState: nil)
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { update in if update.phase == .complete { coverage.withLock { $0 = update.navigationCoverage } } })
        let startup = ledger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [TraceFileIO.canonicalPath(root.path)]))
        await scheduler.request(reconcile: true, checkpointReservations: [], navigationWork: startup)
        await scheduler.waitUntilIdle()
        let sessions = try await database.sessions()
        let captured = try await database.captureNavigationReference(sessionID: sessions[0].id)
        let reference = try XCTUnwrap(captured)
        try FileManager.default.removeItem(at: file)
        for scope in [IndexScope.proseOnly, .everything] {
            let work = ledger.reserve(.init(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true))
            await scheduler.request(reconcile: true, rebuild: scope == .proseOnly, scope: scope,
                checkpointReservations: [], navigationWork: work)
            await scheduler.waitUntilIdle()
            let accepted = try XCTUnwrap(coverage.withLock { $0 })
            XCTAssertTrue(accepted.covers(reference))
            XCTAssertTrue(ledger.permitsAbsence(reference, coverage: accepted))
            XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
            XCTAssertEqual(ledger.countsForTesting["activeExecutions"], 0)
        }
        await scheduler.stop()
    }

    func testScheduledCoveragePaysDefinitivelyUnclaimedProvider() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database,
            sources: [ClaudeCodeSource(roots: [root]), CodexSource(root: root)])
        let terminal = OSAllocatedUnfairLock<IndexNavigationCoverage?>(initialState: nil)
        await coordinator.indexAll(scope: .proseOnly, progress: { update in if update.phase == .complete { terminal.withLock { $0 = update.navigationCoverage } } })
        let prior = try XCTUnwrap(terminal.withLock { $0 })
        let ledger = IndexNavigationWorkLedger()
        let work = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(file.path)], canonicalReconciliationPaths: [])
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly,
            progress: { update in if update.phase == .complete { terminal.withLock { $0 = update.navigationCoverage } } })
        await scheduler.request(paths: [file.path], checkpointReservations: [], navigationWork: work)
        await scheduler.waitUntilIdle()
        let partial = try XCTUnwrap(terminal.withLock { $0 })
        let reference = SessionNavigationReference(agent: AgentKind.codex.rawValue, root: root.path,
            path: file.path, externalSessionID: "provisional", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertTrue(prior.covers(reference))
        XCTAssertTrue(partial.covers(reference), "Codex definitively classified this non-rollout input as unclaimed")
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: prior.merging(partial)))
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        await scheduler.request(reconcile: true, checkpointReservations: [], navigationWork: work)
        await scheduler.waitUntilIdle()
        let full = try XCTUnwrap(terminal.withLock { $0 })
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: full))
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        await scheduler.stop()
    }

    func testNavigationObservationDoesNotBlockOrConsumeNewAdmission() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = SourceRoot(agent: .claudeCode, url: root), context = source.mappingContext
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path,
            path: root.appendingPathComponent("one.jsonl").path, externalSessionID: "s", anchorSourceKey: nil, anchorExternalID: nil)
        let coverage = IndexNavigationCoverage(contentGeneration: database.contentGeneration, scope: .proseOnly,
            regions: [.init(root: source, context: context, facts: [source.rootScope.relativeScope: .init(order: 0, covered: true)])], performedFullScan: true)
        let ledger = IndexNavigationWorkLedger()
        let first = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
        let executions = IndexNavigationWork.begin(first)
        let arrived = OSAllocatedUnfairLock(initialState: false), release = DispatchSemaphore(value: 0)
        defer { release.signal(); ledger.setObservationHookForTesting(nil) }
        ledger.setObservationHookForTesting { arrived.withLock { $0 = true }; _ = release.wait(timeout: .now() + 5) }
        let completed = expectation(description: "dedicated observation queue completes")
        DispatchQueue(label: "TraceTests.navigation-observation").async {
            IndexNavigationWork.observe(coverage, executions: executions)
            IndexNavigationWork.finish(executions); completed.fulfill()
        }
        try await waitForCondition { arrived.withLock { $0 } }
        let newer = ledger.reserve(.init(canonicalPaths: [TraceFileIO.canonicalPath(reference.path)], canonicalReconciliationPaths: []))
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: coverage))
        ledger.setObservationHookForTesting(nil); release.signal()
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: coverage), "The admitted source change is newer than the held scan")
        let next = IndexNavigationWork.begin(newer)
        IndexNavigationWork.observe(coverage, executions: next); IndexNavigationWork.finish(next)
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: coverage))
    }

    func testNavigationRadixCompactsPaidPathsBehindPersistentFailure() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = SourceRoot(agent: .claudeCode, url: root), context = source.mappingContext
        func coverage(_ facts: [RootRelativeScope: IndexNavigationCoverage.Fact], full: Bool = false) -> IndexNavigationCoverage {
            .init(contentGeneration: database.contentGeneration, scope: .proseOnly,
                regions: [.init(root: source, context: context, facts: facts)], performedFullScan: full)
        }
        let ledger = IndexNavigationWorkLedger()
        let rootWork = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
        let bad = RootRelativeScope(components: ["bad.jsonl"], caseSensitive: true)
        let old = coverage([source.rootScope.relativeScope: .init(order: 0, covered: true), bad: .init(order: 0, covered: false)], full: true)
        let first = IndexNavigationWork.begin(rootWork)
        IndexNavigationWork.observe(old, executions: first); IndexNavigationWork.finish(first)
        for index in 0..<1000 {
            let name = "long-shared-component-abcdefghijklmnopqrstuvwxyz-\(index).jsonl"
            let path = TraceFileIO.canonicalPath(root.appendingPathComponent(name).path)
            let work = ledger.reserve(.init(canonicalPaths: [path], canonicalReconciliationPaths: []))
            let execution = IndexNavigationWork.begin(work)
            IndexNavigationWork.observe(coverage([.init(components: [name], caseSensitive: true): .init(order: 0, covered: true)]), executions: execution)
            IndexNavigationWork.finish(execution)
        }
        let counts = ledger.countsForTesting
        XCTAssertLessThanOrEqual(counts["pendingReceipts"] ?? .max, 1)
        XCTAssertLessThanOrEqual(counts["observedScopeFacts"] ?? .max, 2)
        XCTAssertLessThanOrEqual(counts["scopeNodes"] ?? .max, 8)
        let paid = IndexNavigationWork.begin(rootWork)
        IndexNavigationWork.observe(coverage([source.rootScope.relativeScope: .init(order: 0, covered: true)], full: true), executions: paid)
        IndexNavigationWork.finish(paid)
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 0)
        XCTAssertFalse(old.covers(.init(agent: source.agent.rawValue, root: root.path, path: root.appendingPathComponent("bad.jsonl").path,
            externalSessionID: "s", anchorSourceKey: nil, anchorExternalID: nil)), "Captured snapshots remain immutable")
    }

    func testRetiringUnsentNavigationWorkDoesNotRetireSuccessor() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexNavigationWorkLedger(), path = TraceFileIO.canonicalPath(root.appendingPathComponent("one.jsonl").path)
        let old = ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: [], fullScan: true)
        let newer = ledger.reserve(.init(canonicalPaths: [path], canonicalReconciliationPaths: []))
        old.forEach { $0.retire() }; old.forEach { $0.retire() }
        XCTAssertEqual(ledger.countsForTesting["pendingReceipts"], 1)
        let source = SourceRoot(agent: .claudeCode, url: root)
        let coverage = IndexNavigationCoverage(contentGeneration: database.contentGeneration, scope: .proseOnly,
            regions: [.init(root: source, context: source.mappingContext,
                facts: [source.rootScope.relativeScope: .init(order: 0, covered: true)])])
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: path.path,
            externalSessionID: "s", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: coverage))
        let execution = IndexNavigationWork.begin(newer)
        IndexNavigationWork.observe(coverage, executions: execution); IndexNavigationWork.finish(execution)
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: coverage))
    }

    func testScopeOnlyReplacementRejectsReturnedCheckpointQualification() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        let updates = OSAllocatedUnfairLock(initialState: [UInt64]())
        defer { Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        func scheduler(_ scope: IndexScope) -> IndexScheduler {
            IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: scope,
                progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { marks in
                    if let mark = marks["s"] { updates.withLock { $0.append(mark.value) } }
                })
        }
        let first = scheduler(.proseOnly); await first.waitUntilIdle()
        await first.setCheckpointPublicationHookForTesting { await gate.wait() }
        await first.request(watermarks: ["s": 100])
        try await waitForCondition { await gate.entered }
        let generation = database.contentGeneration
        try await database.setIndexScope(.everything)
        XCTAssertEqual(database.contentGeneration, generation, "Scope-only public transition intentionally does not reset rows")
        let second = scheduler(.everything); await second.waitUntilIdle()
        await gate.open(); await first.waitUntilIdle(); await second.waitUntilIdle()
        XCTAssertTrue(updates.withLock { $0.isEmpty }, "The returned old-scope envelope must not acquire the successor's scope")
        await second.request(reconcile: true); await second.waitUntilIdle()
        XCTAssertEqual(updates.withLock { $0 }, [100], "Fresh compatible coverage pays the retained qualification")
        await first.stop(); await second.stop()
    }

    func testStopClosesPublicationAdmissionBeforeLatePermitEnrollment() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        let delivered = OSAllocatedUnfairLock(initialState: [UInt64]())
        defer { Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        let first = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { marks in
                if let mark = marks["s"] { delivered.withLock { $0.append(mark.value) } }
            })
        await first.waitUntilIdle()
        await first.setCheckpointPermitEnrollmentHookForTesting { await gate.wait() }
        await first.request(watermarks: ["s": 100])
        try await waitForCondition { await gate.entered }
        let stopping = Task { await first.stop() }
        try await waitForCondition { await first.stoppingForTesting }
        await gate.open(); await stopping.value
        XCTAssertTrue(delivered.withLock { $0.isEmpty })
        let second = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { marks in
                if let mark = marks["s"] { delivered.withLock { $0.append(mark.value) } }
            })
        await second.waitUntilIdle()
        XCTAssertEqual(delivered.withLock { $0 }, [100])
        await second.stop(); await first.stop()
    }

    func testFilteredLegacyPublicationRetainsActivityWithoutRegressiveValues() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        let values = OSAllocatedUnfairLock(initialState: [(IndexActivity, [String: UInt64])]())
        defer { Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        func make() -> IndexScheduler {
            IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                progress: { _ in }, didComplete: { activity, marks in values.withLock { $0.append((activity, marks)) } },
                checkpointLedger: ledger)
        }
        let first = make(); await first.waitUntilIdle()
        await first.setCheckpointPublicationHookForTesting { await gate.wait() }
        await first.request(activity: .eventStreamRecovery, watermarks: ["s": 100])
        try await waitForCondition { await gate.entered }
        let second = make(); await second.request(watermarks: ["s": 200]); await second.waitUntilIdle()
        await gate.open(); await first.waitUntilIdle(); await second.waitUntilIdle()
        XCTAssertEqual(values.withLock { $0.compactMap { $0.1["s"] } }, [200])
        XCTAssertEqual(values.withLock { $0.filter { $0.0 == .eventStreamRecovery && $0.1.isEmpty }.count }, 1)
        await first.stop(); await first.stop(); await second.waitUntilIdle()
        XCTAssertEqual(values.withLock { $0.filter { $0.0 == .eventStreamRecovery }.count }, 1)
        await second.stop()
    }

    func testLegacyActivityOnlyCompletionIsDeliveredOnce() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let activities = OSAllocatedUnfairLock(initialState: [IndexActivity]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, didComplete: { activity, marks in
                XCTAssertTrue(marks.isEmpty); activities.withLock { $0.append(activity) }
            })
        await scheduler.request(reconcile: true, activity: .eventStreamRecovery)
        await scheduler.waitUntilIdle(); await scheduler.waitUntilIdle()
        XCTAssertEqual(activities.withLock { $0 }, [.eventStreamRecovery])
        await scheduler.stop()
    }

    func testNavigationObligationsWithholdOlderCoverageUntilActualSourceSuccess() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = SourceRoot(agent: .claudeCode, url: root), context = source.mappingContext
        let path = root.appendingPathComponent("a.jsonl").path, other = root.appendingPathComponent("b.jsonl").path
        let reference = SessionNavigationReference(agent: source.agent.rawValue, root: root.path, path: path,
            externalSessionID: "session", anchorSourceKey: nil, anchorExternalID: nil)
        func coverage(_ paths: [String: Bool]) -> IndexNavigationCoverage {
            .init(contentGeneration: database.contentGeneration, scope: .proseOnly, regions: [.init(root: source, context: context,
                facts: Dictionary(uniqueKeysWithValues: paths.map { path, covered in
                    (source.relativeScope(forStoredPath: path, in: context)!, .init(order: 0, covered: covered))
                }))])
        }
        let old = coverage([path: true]), ledger = IndexNavigationWorkLedger()
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: old))
        let first = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(path)], canonicalReconciliationPaths: [])
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: old))
        let execution = IndexNavigationWork.begin(first)
        let later = ledger.reserve(canonicalPaths: [TraceFileIO.canonicalPath(path)], canonicalReconciliationPaths: [])
        IndexNavigationWork.observe(old, executions: execution)
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: old), "A pass terminal cannot retire newer queued source work")
        let next = IndexNavigationWork.begin(later)
        IndexNavigationWork.observe(coverage([other: true, path: false]), executions: next)
        XCTAssertFalse(ledger.permitsAbsence(reference, coverage: old), "Failed same-source work invalidates old authority")
        IndexNavigationWork.observe(old, executions: IndexNavigationWork.begin(later))
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: old))
        IndexNavigationWork.observe(coverage([path: false]), executions: execution)
        XCTAssertTrue(ledger.permitsAbsence(reference, coverage: old), "An obsolete execution cannot undo the later success")
        XCTAssertTrue(ledger.reserve(canonicalPaths: [], canonicalReconciliationPaths: []).isEmpty)
    }

    func testPersistentNavigationCoverageRetainsOldSnapshotsAndBroadScopePrecedence() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = SourceRoot(agent: .claudeCode, url: root), context = source.mappingContext
        func fact(_ name: String, _ covered: Bool) -> IndexNavigationCoverage {
            .init(contentGeneration: database.contentGeneration, scope: .proseOnly, regions: [.init(root: source, context: context,
                facts: [RootRelativeScope(components: name.isEmpty ? [] : name.split(separator: "/").map(String.init), caseSensitive: true): .init(order: 0, covered: covered)])])
        }
        func ref(_ name: String) -> SessionNavigationReference {
            .init(agent: source.agent.rawValue, root: root.path, path: root.appendingPathComponent(name).path,
                externalSessionID: "x", anchorSourceKey: nil, anchorExternalID: nil)
        }
        let initial = fact("", true), failed = initial.merging(fact("a.jsonl", false))
        XCTAssertTrue(initial.covers(ref("a.jsonl"))); XCTAssertFalse(failed.covers(ref("a.jsonl")))
        XCTAssertTrue(failed.covers(ref("b.jsonl")))
        let merged = failed.merging(fact("b.jsonl", false).merging(fact("c.jsonl", true)))
        XCTAssertFalse(merged.covers(ref("a.jsonl"))); XCTAssertFalse(merged.covers(ref("b.jsonl")))
        XCTAssertTrue(merged.covers(ref("c.jsonl"))); XCTAssertTrue(merged.merging(fact("", true)).covers(ref("a.jsonl")))
    }

    func testAdmittedCheckpointCallbacksStayOrderedAcrossTakeover() async throws {
        for qualified in [false, true] {
            let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
            let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
            defer { Task { await gate.open() } }
            ledger.seed(stream: "s", checkpoint: nil)
            let completion: @Sendable ([String: UInt64]) async -> Void = { updates in
                guard let mark = updates["s"] else { return }
                if mark == 100 { await gate.wait() }
                marks.withLock { $0.append(mark) }
            }
            let qualifiedCallback: @Sendable ([String: IndexEventCheckpoint]) async -> Void = { updates in
                await completion(updates.mapValues(\.value))
                try? await database.saveQualifiedEventCheckpoints(updates)
            }
            func make() -> IndexScheduler {
                IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                    progress: { _ in }, didComplete: { _, marks in await completion(marks) }, checkpointLedger: ledger,
                    didCompleteCheckpoints: qualified ? qualifiedCallback : nil)
            }
            let first = make(); await first.waitUntilIdle()
            await first.request(watermarks: ["s": 100])
            try await waitForCondition { await gate.entered }
            let second = make()
            await second.request(watermarks: ["s": 200])
            try await waitForCondition { ledger.initializationForTesting(stream: "s").floor == 200 }
            XCTAssertEqual(marks.withLock { $0 }, [], "A successor cannot deliver while the admitted callback is held")
            let stopping = Task { await first.stop() }
            await gate.open(); await stopping.value; await second.waitUntilIdle()
            XCTAssertEqual(marks.withLock { $0 }, [100, 200])
            if qualified { let saved = try await database.eventCheckpoint(volumeID: "s"); XCTAssertEqual(saved, 200) }
            await second.stop(); await first.stop()
        }
    }

    func testQueuedPublicationStopReturnsWorkBeforeAdmittedCallbackFinishes() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        defer { Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        func make() -> IndexScheduler {
            IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if updates["s"]?.value == 100 { await gate.wait() }
                    if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } }
                    try? await database.saveQualifiedEventCheckpoints(updates)
                })
        }
        let first = make(); await first.waitUntilIdle(); await first.request(watermarks: ["s": 100])
        try await waitForCondition { await gate.entered }
        let second = make(); await second.request(watermarks: ["s": 200])
        try await waitForCondition { ledger.initializationForTesting(stream: "s").floor == 200 }
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let stopping = Task { await second.stop(); stopped.withLock { $0 = true } }
        try await waitForCondition { stopped.withLock { $0 } }
        XCTAssertTrue(marks.withLock { $0.isEmpty })
        await gate.open(); await stopping.value; await first.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [100, 200])
        let saved = try await database.eventCheckpoint(volumeID: "s"); XCTAssertEqual(saved, 200)
        await first.stop()
    }

    func testLateInitializationFailureCannotPauseSeededStream() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate(), held = Task { await gate.wait() }
        defer { held.cancel(); Task { await gate.open() } }
        let notices = OSAllocatedUnfairLock(initialState: [Set<String>]())
        let coordinator = IndexCoordinator(database: database, sources: [])
        await coordinator.gateCheckpointReadResultForTesting(stream: "s", task: held)
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "s")
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in try? await database.saveQualifiedEventCheckpoints(updates) },
            didChangePausedCheckpointStreams: { streams in notices.withLock { $0.append(streams) } })
        try await waitForCondition { await coordinator.checkpointReadResultWaitingForTesting }
        ledger.seed(stream: "s", checkpoint: nil)
        await gate.open(); await scheduler.waitUntilIdle()
        XCTAssertTrue(ledger.initializationForTesting(stream: "s").initialized)
        XCTAssertTrue(ledger.pausedStateIsConsistentForTesting)
        XCTAssertFalse(notices.withLock { $0.contains(["s"]) })
        await scheduler.request(watermarks: ["s": 200]); await scheduler.waitUntilIdle()
        let saved = try await database.eventCheckpoint(volumeID: "s"); XCTAssertEqual(saved, 200)
        await scheduler.stop()
    }

    func testNavigationCoverageExcludesOnlyFailedOrIncompleteSources() async throws {
        let root = try directory(), good = root.appendingPathComponent("good.jsonl"), bad = root.appendingPathComponent("bad.jsonl")
        try Data(line(1).utf8).write(to: good); try Data(line(2).utf8).write(to: bad)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root])
        let failing = IndexCoordinator(database: database, sources: [SelectiveReadFailureSource(base: source, failedName: "bad.jsonl")])
        let updates = OSAllocatedUnfairLock(initialState: [IndexProgress]())
        await failing.indexAll(scope: .proseOnly, progress: { update in updates.withLock { $0.append(update) } })
        let complete = try XCTUnwrap(updates.withLock { $0.last }), coverage = try XCTUnwrap(complete.navigationCoverage)
        let sessions = try await database.sessions(), session = try XCTUnwrap(sessions.first)
        let reference = try XCTUnwrap(session.navigationReference)
        XCTAssertGreaterThan(complete.unresolvedFailedFiles, 0)
        XCTAssertTrue(coverage.covers(reference))
        let missing = SessionNavigationReference(agent: reference.agent, root: reference.root,
            path: bad.path, externalSessionID: "missing", anchorSourceKey: nil, anchorExternalID: nil)
        XCTAssertFalse(coverage.covers(missing))
        let healthy = IndexCoordinator(database: database, sources: [source])
        let recovery = OSAllocatedUnfairLock(initialState: IndexProgress(phase: .waiting))
        await healthy.refresh(paths: [bad.path], scope: .proseOnly, progress: { update in recovery.withLock { $0 = update } })
        let next = try XCTUnwrap(recovery.withLock { $0.navigationCoverage })
        XCTAssertTrue(coverage.merging(next).covers(missing))
    }

    func testMultiAnchorCapturePreservesStableTargetDespiteReusedMessageID() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        func row(_ uuid: String, _ text: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": "user", "uuid": uuid, "sessionId": "one", "cwd": "/tmp/Capture",
                "timestamp": 1_700_000_000_000, "message": ["content": text]]) + Data([10])
        }
        try (row("bookmark", "Saved bookmark") + row("target", "StableTargetNeedle")).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let matches = try await database.search(query: "StableTargetNeedle"), old = try XCTUnwrap(matches.results.first)
        let stable = try XCTUnwrap(old.navigationReference)
        let generation = database.contentGeneration
        try (row("bookmark", "Saved bookmark") + row("decoy", "Wrong reused row") + row("target", "StableTargetNeedle")).write(to: file)
        await coordinator.indexAll(scope: .proseOnly, rebuild: true)
        let sessions = try await database.sessions(), session = try XCTUnwrap(sessions.first)
        let rows = try await database.messages(sessionID: session.id), target = try XCTUnwrap(rows.first { $0.prefix.contains("StableTargetNeedle") })
        XCTAssertNotEqual(target.id, old.id)
        let before = await database.navigationReadCountsForTesting()
        let captured = try await database.captureNavigationReferences([
            NavigationCaptureRequest(sessionID: session.id, anchorMessageID: rows.first?.id, expectedReference: stable, anchorGeneration: database.contentGeneration),
            NavigationCaptureRequest(sessionID: session.id, anchorMessageID: old.id, expectedReference: stable, stableAnchor: stable, anchorGeneration: generation)
        ], expectedGeneration: database.contentGeneration)
        let after = await database.navigationReadCountsForTesting()
        XCTAssertEqual(after.capture - before.capture, 1)
        XCTAssertEqual(captured.count, 2)
        let anchored = try XCTUnwrap(captured[1]), resolved = try await database.resolveNavigationReference(anchored)
        XCTAssertEqual(resolved?.anchorMessageID, target.id)
        XCTAssertNotEqual(captured[0], captured[1])
        await database.failNavigationCaptureOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY))
        do { _ = try await database.captureNavigationReferences([NavigationCaptureRequest(sessionID: session.id)], expectedGeneration: database.contentGeneration); XCTFail("Capture must surface read failure") }
        catch is DatabaseError { }
        do { _ = try await database.captureNavigationReferences([NavigationCaptureRequest(sessionID: session.id)], expectedGeneration: generation); XCTFail("Old generation must be rejected") }
        catch is CancellationError { }
    }

    func testReturnedOlderPublicationCannotFollowNewerFrontier() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let gate = CheckpointFailureGate(), marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        defer { Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        func make() -> IndexScheduler {
            IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if let value = updates["s"]?.value { marks.withLock { $0.append(value) } }
                    try? await database.saveQualifiedEventCheckpoints(updates)
                })
        }
        let old = make(); await old.waitUntilIdle()
        await old.setCheckpointPublicationHookForTesting { await gate.wait() }
        let first = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        await old.request(checkpointReservations: [first])
        try await waitForCondition { await gate.entered }
        let successor = make()
        let later = ledger.reserve(watermarks: ["s": 200], streamRoots: [:], hasIndexWork: false)
        await successor.request(checkpointReservations: [later]); await successor.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [200])
        await gate.open(); await old.waitUntilIdle(); await successor.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [200], "A late return must not emit a regressive callback, even when persistence clamps it")
        let persisted = try await database.eventCheckpoint(volumeID: "s")
        XCTAssertEqual(persisted, 200)
        await old.stop(); await successor.stop()
    }

    func testPausedCacheTracksFailureSeedRestartAndHandback() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let notices = OSAllocatedUnfairLock(initialState: [Set<String>]())
        _ = ledger.reserve(watermarks: ["a": 100, "b": 200], streamRoots: [:], hasIndexWork: false)
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "a")
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didChangePausedCheckpointStreams: { streams in notices.withLock { $0.append(streams) } })
        await scheduler.waitUntilIdle()
        XCTAssertTrue(ledger.pausedStateIsConsistentForTesting)
        XCTAssertEqual(notices.withLock { $0 }, [["a"]])
        let failedRevision = ledger.pausedRevisionForTesting
        XCTAssertGreaterThan(failedRevision, 0)
        for _ in 0..<5 { await scheduler.waitUntilIdle() }
        XCTAssertEqual(ledger.pausedRevisionForTesting, failedRevision)
        let attempts = await database.checkpointReadCountForTesting(stream: "a")
        XCTAssertEqual(attempts, 1)
        ledger.seed(stream: "a", checkpoint: nil); await scheduler.waitUntilIdle()
        XCTAssertTrue(ledger.pausedStateIsConsistentForTesting)
        XCTAssertGreaterThan(ledger.pausedRevisionForTesting, failedRevision)
        XCTAssertEqual(notices.withLock { $0 }, [["a"], []])
        let stable = ledger.pausedRevisionForTesting
        ledger.seed(stream: "a", checkpoint: nil); await scheduler.waitUntilIdle()
        XCTAssertEqual(ledger.pausedRevisionForTesting, stable)
        let successor = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger)
        await successor.waitUntilIdle(); await successor.stop(); await scheduler.waitUntilIdle()
        XCTAssertTrue(ledger.pausedStateIsConsistentForTesting)
        XCTAssertEqual(ledger.pausedRevisionForTesting, stable)
        _ = ledger.reserve(watermarks: ["c": 300], streamRoots: [:], hasIndexWork: false)
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "c")
        let transient = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger)
        await transient.waitUntilIdle()
        ledger.seed(stream: "c", checkpoint: nil); await transient.waitUntilIdle()
        await transient.stop(); await scheduler.waitUntilIdle()
        XCTAssertTrue(ledger.pausedStateIsConsistentForTesting)
        XCTAssertEqual(notices.withLock { $0 }, [["a"], []], "An unobserved pause/recovery cycle must not republish an unchanged set")
        await scheduler.stop(); await scheduler.stop()
    }

    func testRealResetWorkerRetainsSchedulerUntilFenceRetires() async throws {
        for rebuild in [false, true] {
            let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
            let gate = CheckpointFailureGate(), marks = OSAllocatedUnfairLock(initialState: [UInt64]())
            defer { Task { await gate.open() } }
            ledger.seed(stream: "s", checkpoint: nil)
            var scheduler: IndexScheduler? = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                progress: { update in if update.phase == .discovering { await gate.wait() } }, checkpointLedger: ledger)
            await scheduler?.request(reconcile: true, rebuild: rebuild, scope: rebuild ? .proseOnly : .everything, watermarks: ["s": 100])
            try await waitForCondition { await gate.entered }
            weak var released = scheduler; scheduler = nil
            XCTAssertNotNil(released, "The running task owns the actor until synchronous reset work retires")
            let successor = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: rebuild ? .proseOnly : .everything,
                progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } }
                })
            await gate.open()
            try await waitForCondition { released == nil }
            await successor.waitUntilIdle()
            XCTAssertEqual(marks.withLock { $0 }, [100])
            await successor.stop(); await successor.stop()
        }
    }

    func testNewestSchedulerStopHandsDrainingBackToLiveOwner() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let marks = OSAllocatedUnfairLock(initialState: [String: [UInt64]]())
        func make(_ name: String) -> IndexScheduler {
            IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                progress: { _ in }, checkpointLedger: ledger,
                didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { marks.withLock { $0[name, default: []].append(mark) } } })
        }
        ledger.seed(stream: "s", checkpoint: nil)
        let first = make("first"), second = make("second"), third = make("third")
        await first.waitUntilIdle(); await second.waitUntilIdle(); await third.waitUntilIdle()
        await third.stop()
        let path = root.appendingPathComponent("x").path
        let one = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
        ledger.retainProofForTesting(ledger.prepareProofForTesting([one], paths: [path], content: database.contentGeneration))
        await second.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, ["second": [100]])
        await second.stop()
        let metadata = ledger.reserve(watermarks: ["s": 200], streamRoots: [:], hasIndexWork: false)
        await first.request(checkpointReservations: [metadata]); await first.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, ["second": [100], "first": [200]])
        await third.stop(); await second.stop(); await first.stop()
    }

    func testHandbackReportsPausedStreamsWithoutRetryingInitialization() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let notices = OSAllocatedUnfairLock(initialState: [Set<String>]())
        let older = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in XCTFail("Paused notice must not fabricate a pass") }, checkpointLedger: ledger,
            didChangePausedCheckpointStreams: { streams in notices.withLock { $0.append(streams) } })
        await older.waitUntilIdle()
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "s")
        let newest = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger)
        await newest.waitUntilIdle(); await newest.stop(); await older.waitUntilIdle()
        XCTAssertEqual(notices.withLock { $0 }, [["s"]])
        await older.waitUntilIdle()
        let reads = await database.checkpointReadCountForTesting(stream: "s")
        XCTAssertEqual(reads, 1, "Ownership handback is not a monitoring restart")
        await older.stop()
    }

    func testNewestSchedulerDeallocationHandsDrainingBack() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        ledger.seed(stream: "s", checkpoint: nil)
        let older = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } }
            })
        var newest: IndexScheduler? = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { _ in XCTFail("Retired owner published") })
        await older.waitUntilIdle(); await newest?.waitUntilIdle()
        weak var released = newest; newest = nil
        try await waitForCondition { released == nil }
        let path = root.appendingPathComponent("x").path
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
        ledger.retainProofForTesting(ledger.prepareProofForTesting([reservation], paths: [path], content: database.contentGeneration))
        await older.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [100])
        await older.stop()
    }

    func testReturnedPublicationRetainsActivityThroughStopAndTakeover() async throws {
        for activity in [IndexActivity.rebuild, .eventStreamRecovery] {
            for stop in [false, true] {
                let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
                let gate = CheckpointFailureGate(), recorded = OSAllocatedUnfairLock(initialState: [(String, IndexActivity, UInt64)]())
                defer { Task { await gate.open() } }
                ledger.seed(stream: "s", checkpoint: nil)
                func make(_ name: String) -> IndexScheduler {
                    IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                        progress: { _ in }, didComplete: { activity, updates in
                            if let mark = updates["s"] { recorded.withLock { $0.append((name, activity, mark)) } }
                        }, checkpointLedger: ledger, didCompleteCheckpoints: nil)
                }
                let older = make("older"), current = make("current")
                await older.waitUntilIdle(); await current.waitUntilIdle()
                await current.setCheckpointPublicationHookForTesting { await gate.wait() }
                let path = root.appendingPathComponent("x").path
                let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
                ledger.retainProofForTesting(ledger.prepareProofForTesting([reservation], paths: [path], content: database.contentGeneration, activity: activity))
                try await waitForCondition { await gate.entered }
                let successor = stop ? nil : make("successor")
                let stopping = stop ? Task { await current.stop() } : nil
                if stop { try await waitForCondition { await current.stoppingForTesting } }
                await gate.open(); await stopping?.value
                await current.waitUntilIdle(); await successor?.waitUntilIdle(); await older.waitUntilIdle()
                let values = recorded.withLock { $0 }
                XCTAssertEqual(values.count, 1)
                XCTAssertEqual(values.first?.0, stop ? "older" : "successor")
                XCTAssertEqual(values.first?.1, activity); XCTAssertEqual(values.first?.2, 100)
                await current.stop(); await successor?.stop(); await older.stop()
            }
        }
    }

    func testReturnedPublicationCannotCrossEpochOrCommittedGeneration() async throws {
        for wrap in [true, false] {
            let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
            let gate = CheckpointFailureGate(), recorded = OSAllocatedUnfairLock(initialState: [(IndexActivity, UInt64)]())
            defer { Task { await gate.open() } }
            ledger.seed(stream: "s", checkpoint: nil)
            func make() -> IndexScheduler {
                IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
                    progress: { _ in }, didComplete: { activity, updates in
                        if let mark = updates["s"] { recorded.withLock { $0.append((activity, mark)) } }
                    }, checkpointLedger: ledger)
            }
            let old = make(); await old.waitUntilIdle()
            await old.setCheckpointPublicationHookForTesting { await gate.wait() }
            let path = root.appendingPathComponent("x").path, before = IndexEventStreamEpoch()
            let original = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true,
                paths: [path], streamEpochs: ["s": before])
            ledger.retainProofForTesting(ledger.prepareProofForTesting([original], paths: [path], content: database.contentGeneration, activity: .rebuild))
            try await waitForCondition { await gate.entered }
            if wrap {
                _ = ledger.reserve(watermarks: ["s": 3], streamRoots: [:], hasIndexWork: true,
                    wrappedStreams: ["s"], paths: [path], streamEpochs: ["s": before.advanced()])
            } else { try await database.clearIndex() }
            let successor = make(); await successor.waitUntilIdle()
            await gate.open(); await old.waitUntilIdle(); await successor.waitUntilIdle()
            XCTAssertTrue(recorded.withLock { $0.isEmpty }, "An extracted old publication is not accepted coverage in a new epoch/generation")
            ledger.retainProofForTesting(ledger.prepareProofForTesting([], fullScan: true,
                content: database.contentGeneration, activity: .eventStreamRecovery, allCoverable: true))
            await successor.waitUntilIdle()
            let values = recorded.withLock { $0 }
            XCTAssertEqual(values.count, 1); XCTAssertEqual(values.first?.0, .eventStreamRecovery)
            XCTAssertEqual(values.first?.1, wrap ? 3 : 100)
            await old.stop(); await successor.stop()
        }
    }

    func testHandbackRejectsRegistrationFromAnotherDatabaseFamily() async throws {
        let root = try directory(), first = try IndexDatabase(url: root.appendingPathComponent("first.sqlite")), second = try IndexDatabase(url: root.appendingPathComponent("second.sqlite")), ledger = IndexCheckpointLedger()
        let old = IndexScheduler(coordinator: IndexCoordinator(database: first, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { _ in XCTFail("Wrong-family owner published") })
        let latest = IndexScheduler(coordinator: IndexCoordinator(database: second, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { _ in })
        await old.waitUntilIdle(); await latest.waitUntilIdle(); await latest.stop()
        ledger.seed(stream: "s", checkpoint: nil)
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        await old.waitUntilIdle()
        let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        let replacement = IndexScheduler(coordinator: IndexCoordinator(database: second, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } }
            })
        await replacement.waitUntilIdle(); XCTAssertEqual(marks.withLock { $0 }, [100])
        await old.stop(); await replacement.stop()
    }

    func testSuccessorDrainsProofWhileObsoleteSchedulerIsStillRegistered() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let gate = CheckpointFailureGate(), oldMarks = OSAllocatedUnfairLock(initialState: [UInt64]()), newMarks = OSAllocatedUnfairLock(initialState: [UInt64]())
        defer { Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        let old = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { oldMarks.withLock { $0.append(mark) } } })
        await old.waitUntilIdle()
        await old.setDeferredCheckpointAcceptanceHookForTesting { await gate.wait() }
        let path = root.appendingPathComponent("x").path
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
        ledger.retainProofForTesting(ledger.prepareProofForTesting([reservation], paths: [path], content: database.contentGeneration))
        try await waitForCondition { await gate.entered }
        let successor = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { newMarks.withLock { $0.append(mark) } } })
        await successor.waitUntilIdle()
        XCTAssertEqual(newMarks.withLock { $0 }, [100]); XCTAssertTrue(oldMarks.withLock { $0.isEmpty })
        await gate.open(); await old.waitUntilIdle(); await old.stop()
        _ = ledger.reserve(watermarks: ["s": 200], streamRoots: [:], hasIndexWork: false)
        ledger.seed(stream: "wake", checkpoint: nil)
        await successor.waitUntilIdle()
        XCTAssertEqual(newMarks.withLock { $0 }, [100, 200]); XCTAssertTrue(oldMarks.withLock { $0.isEmpty })
        XCTAssertEqual(ledger.retainedProofCountForTesting, 0)
        await successor.stop()
    }

    func testOwnershipChangeDuringProofCommitPreservesSuccessorPublication() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let automatic = CheckpointFailureGate()
        let release = DispatchSemaphore(value: 0), entered = OSAllocatedUnfairLock(initialState: false)
        defer { release.signal(); ledger.setAcceptanceCommitHookForTesting(nil); Task { await automatic.open() } }
        let oldMarks = OSAllocatedUnfairLock(initialState: [UInt64]()), newMarks = OSAllocatedUnfairLock(initialState: [UInt64]())
        ledger.seed(stream: "s", checkpoint: nil)
        let old = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { oldMarks.withLock { $0.append(mark) } } })
        await old.waitUntilIdle()
        await old.setDeferredCheckpointAcceptanceHookForTesting { await automatic.wait() }
        let path = root.appendingPathComponent("x").path
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
        ledger.setAcceptanceCommitHookForTesting {
            entered.withLock { $0 = true }
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        ledger.retainProofForTesting(ledger.prepareProofForTesting([reservation], paths: [path], content: database.contentGeneration))
        try await waitForCondition { await automatic.entered }
        let execution = Task { await old.drainCheckpointProofOnQueueForTesting() }
        try await waitForCondition { entered.withLock { $0 } }
        ledger.setAcceptanceCommitHookForTesting(nil)
        let successor = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { newMarks.withLock { $0.append(mark) } } })
        await successor.waitUntilIdle()
        XCTAssertTrue(newMarks.withLock { $0.isEmpty })
        release.signal(); await execution.value; await automatic.open()
        await old.waitUntilIdle(); await successor.waitUntilIdle()
        XCTAssertTrue(oldMarks.withLock { $0.isEmpty }); XCTAssertEqual(newMarks.withLock { $0 }, [100])
        XCTAssertEqual(ledger.retainedProofCountForTesting, 0)
        await old.stop(); await successor.stop()
    }

    func testRetiredResetFenceWakesSuccessorWithoutAnotherRequest() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let gate = CheckpointFailureGate(), held = Task { await gate.wait() }, marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        defer { held.cancel(); Task { await gate.open() } }
        ledger.seed(stream: "s", checkpoint: nil)
        let coordinator = IndexCoordinator(database: database, sources: [])
        let old = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { _ in XCTFail("Displaced scheduler published") })
        await old.waitUntilIdle(); await coordinator.gatePreparationForTesting(held)
        await old.request(rebuild: true)
        try await waitForCondition { await coordinator.preparationWaitingForTesting }
        let successor = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } } })
        let path = root.appendingPathComponent("x").path
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
        ledger.retainProofForTesting(ledger.prepareProofForTesting([reservation], paths: [path], content: database.contentGeneration))
        await successor.waitUntilIdle(); XCTAssertTrue(marks.withLock { $0.isEmpty })
        let stop = Task { await old.stop() }
        try await waitForCondition { await old.stoppingForTesting }
        await gate.open(); await stop.value; await successor.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [100])
        await successor.stop()
    }

    func testStopJoinsHeldReadinessListener() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let gate = CheckpointFailureGate(), finished = OSAllocatedUnfairLock(initialState: false)
        defer { Task { await gate.open() } }
        ledger.setActivationHookForTesting { await gate.wait() }
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { _ in XCTFail("Stopped listener published") })
        try await waitForCondition { await gate.entered }
        let stop = Task { await scheduler.stop(); finished.withLock { $0 = true } }
        try await waitForCondition { await scheduler.stoppingForTesting }
        XCTAssertFalse(finished.withLock { $0 }, "Closure of readiness tickets is not listener-task completion")
        await gate.open(); await stop.value
        XCTAssertTrue(finished.withLock { $0 }); await scheduler.waitUntilIdle()
    }

    func testCanonicalInputOverloadKeepsPreparedIdentityAcrossRetarget() async throws {
        let root = try directory(), a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b"), link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        let canonical = TraceFileIO.canonicalPath(link.appendingPathComponent("file").path)
        try FileManager.default.removeItem(at: link); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
        let prepared = IndexCheckpointInputs(watermarks: ["s": 100], canonicalStreamRoots: [:], hasIndexWork: true, canonicalPaths: [canonical])
        let ledger = IndexCheckpointLedger(), reservation = ledger.reserve(prepared)
        XCTAssertEqual(ledger.remainingPathsForTesting([reservation]), [a.appendingPathComponent("file").path])
    }

    func testRootlessResetRetainsUnrelatedFullScanFailure() async throws {
        let root = try directory(), good = root.appendingPathComponent("x.jsonl"), bad = root.appendingPathComponent("y.jsonl")
        try Data(line(1).utf8).write(to: good); try Data(line(2).utf8).write(to: bad)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        ledger.seed(stream: "s", checkpoint: nil)
        let reservation = ledger.reserve(.init(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [good.path]))
        let failures = MutableFailureSelection(["y.jsonl"])
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [root]), failures: failures)
        let accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [source]), scope: .proseOnly,
            progress: { _ in }, clock: TestClock(), checkpointLedger: ledger,
            didCompleteCheckpoints: { if let mark = $0["s"]?.value { accepted.withLock { $0.append(mark) } } })
        await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertTrue(accepted.withLock { $0.isEmpty })
        XCTAssertEqual(ledger.remainingPathsForTesting([reservation]), [TraceFileIO.canonicalPath(bad.path).path])
        XCTAssertTrue(ledger.outcomeCountsAreConsistentForTesting)
        failures.replace(with: [])
        await scheduler.request(paths: [bad.path]); await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100])
        XCTAssertTrue(ledger.outcomeCountsAreConsistentForTesting)
        await scheduler.stop()
    }

    func testLateSeedWakesRegisteredSchedulerWithoutAnIndexRequest() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let passes = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in passes.withLock { $0 += 1 } }, checkpointLedger: ledger,
            didCompleteCheckpoints: { if let mark = $0["s"]?.value { accepted.withLock { $0.append(mark) } } })
        await scheduler.waitUntilIdle()
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        await scheduler.waitUntilIdle()
        XCTAssertTrue(accepted.withLock { $0.isEmpty })
        ledger.seed(stream: "s", checkpoint: nil)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100]); XCTAssertEqual(passes.withLock { $0 }, 0)
        ledger.seed(stream: "s", checkpoint: nil); await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100])
        await scheduler.stop()
        _ = ledger.reserve(watermarks: ["s": 200], streamRoots: [:], hasIndexWork: false)
        ledger.seed(stream: "other", checkpoint: nil); await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100])
    }

    func testLateCompletedProofWakesRegisteredSchedulerAndReleasesOwner() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        ledger.seed(stream: "s", checkpoint: nil)
        var scheduler: IndexScheduler? = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { if let mark = $0["s"]?.value { accepted.withLock { $0.append(mark) } } })
        await scheduler?.waitUntilIdle()
        let path = root.appendingPathComponent("file").path
        let reserved = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [path])
        let proof = ledger.prepareProofForTesting([reserved], paths: [path], content: database.contentGeneration)
        ledger.retainProofForTesting(proof)
        await scheduler?.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100])
        weak var released = scheduler
        await scheduler?.stop(); scheduler = nil
        try await waitForCondition { released == nil }
    }

    func testMaintainedOutcomeTotalsSurviveProofOrderingWrapAndReset() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), path = root.appendingPathComponent("x").path
        ledger.seed(stream: "s", checkpoint: nil)
        _ = ledger.drainProofsForTesting(content: database.contentGeneration)
        let work = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [path])
        let older = ledger.prepareProofForTesting([work], paths: [path], content: database.contentGeneration)
        let newer = ledger.prepareProofForTesting([work], paths: [path], failures: [path], content: database.contentGeneration)
        ledger.retainProofForTesting(newer); _ = ledger.drainProofsForTesting(content: database.contentGeneration)
        XCTAssertGreaterThan(ledger.retainedOutcomeCountForTesting, 0)
        XCTAssertTrue(ledger.outcomeCountsAreConsistentForTesting)
        ledger.retainProofForTesting(older); _ = ledger.drainProofsForTesting(content: database.contentGeneration)
        XCTAssertEqual(ledger.remainingPathsForTesting([work]), [TraceFileIO.canonicalPath(path).path])
        XCTAssertTrue(ledger.outcomeCountsAreConsistentForTesting)
        _ = ledger.reserve(watermarks: ["s": 1], streamRoots: ["s": [root.path]], hasIndexWork: true, wrappedStreams: ["s"])
        XCTAssertEqual(ledger.retainedOutcomeCountForTesting, 0)
        XCTAssertTrue(ledger.outcomeCountsAreConsistentForTesting)
        try await database.clearIndex()
        _ = ledger.drainProofsForTesting(content: database.contentGeneration)
        XCTAssertTrue(ledger.outcomeCountsAreConsistentForTesting)
    }

    func testPreparedReservationKeepsCanonicalIdentityWithoutEnrollingEarly() async throws {
        let root = try directory(), a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b"), link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        let ledger = IndexCheckpointLedger()
        let prepared = IndexCheckpointInputs(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: true, paths: [link.appendingPathComponent("file").path])
        XCTAssertEqual(ledger.retainedRecordCount, 0)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
        let reservation = ledger.reserve(prepared)
        XCTAssertEqual(ledger.remainingPathsForTesting([reservation]), [a.appendingPathComponent("file").path])
    }

    func testScheduledResultReportsActualScanQualification() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        try await database.setIndexScope(.proseOnly)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let canonical = Set([TraceFileIO.canonicalPath(file.path)])
        let resets = OSAllocatedUnfairLock(initialState: 0)
        let incremental = await coordinator.executeScheduled(paths: [file.path], reconciliationPaths: [],
            canonicalPaths: canonical, canonicalReconciliation: [], fullScan: false, rebuild: false,
            preservingCommittedScope: false, scope: .proseOnly, activity: .fileChanges,
            satisfiesSafetyReconciliation: false, onRebuildReset: {}, onIndexReset: { _ in resets.withLock { $0 += 1 } }, progress: { _ in })
        XCTAssertEqual(incremental.progress.phase, .complete); XCTAssertFalse(incremental.performedFullScan)
        let implicit = await coordinator.executeScheduled(paths: [file.path], reconciliationPaths: [],
            canonicalPaths: canonical, canonicalReconciliation: [], fullScan: false, rebuild: false,
            preservingCommittedScope: false, scope: .everything, activity: .fileChanges,
            satisfiesSafetyReconciliation: false, onRebuildReset: {}, onIndexReset: { _ in resets.withLock { $0 += 1 } }, progress: { _ in })
        XCTAssertEqual(implicit.progress.phase, .complete); XCTAssertTrue(implicit.performedFullScan)
        let full = await coordinator.executeScheduled(paths: [], reconciliationPaths: [],
            canonicalPaths: [], canonicalReconciliation: [], fullScan: true, rebuild: false,
            preservingCommittedScope: false, scope: .everything, activity: .initialBuild,
            satisfiesSafetyReconciliation: false, onRebuildReset: {}, onIndexReset: { _ in resets.withLock { $0 += 1 } }, progress: { _ in })
        XCTAssertEqual(full.progress.phase, .complete); XCTAssertTrue(full.performedFullScan)
        XCTAssertEqual(resets.withLock { $0 }, 1, "Explicit full scans do not need a reset callback to report their coverage")
    }

    func testResetExpandedRootsRetainFailuresOutsideOriginalQualification() async throws {
        let root = try directory(), a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let good = a.appendingPathComponent("good.jsonl"), bad = b.appendingPathComponent("bad.jsonl")
        try Data(line(1).utf8).write(to: good); try Data(line(2).utf8).write(to: bad)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        ledger.seed(stream: "s", checkpoint: nil)
        let whole = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [a.path]], hasIndexWork: true)
        _ = ledger.reserve(watermarks: ["s": 200], streamRoots: ["s": [b.path]], hasIndexWork: false)
        let failures = MutableFailureSelection(["bad.jsonl"]), clock = TestClock()
        let source = MutableSelectiveReadFailureSource(base: ClaudeCodeSource(roots: [a, b]), failures: failures)
        let accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [source]), scope: .proseOnly,
            progress: { _ in }, clock: clock, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in
                try? await database.saveQualifiedEventCheckpoints(updates)
                if let mark = updates["s"]?.value { accepted.withLock { $0.append(mark) } }
            })
        await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: {},
            onOrdinaryWorkCompleted: {}, checkpointReservations: [whole])
        await scheduler.waitUntilIdle()
        XCTAssertTrue(accepted.withLock { $0.isEmpty })
        let persisted = try await database.eventCheckpoint(volumeID: "s")
        XCTAssertNil(persisted)
        XCTAssertEqual(ledger.remainingPathsForTesting([whole]), [TraceFileIO.canonicalPath(bad.path).path])
        failures.replace(with: [])
        await scheduler.request(paths: [bad.path]); await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [200])
        await scheduler.stop()
    }

    func testActivationPublishesPausedStreamsWithoutAnotherRequest() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), notices = OSAllocatedUnfairLock(initialState: [Set<String>]())
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "s")
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didChangePausedCheckpointStreams: { streams in notices.withLock { $0.append(streams) } })
        await scheduler.waitUntilIdle()
        XCTAssertEqual(notices.withLock { $0 }, [["s"]])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(notices.withLock { $0 }, [["s"]])
        let reads = await database.checkpointReadCountForTesting(stream: "s")
        XCTAssertEqual(reads, 1)
        await scheduler.stop()
    }

    func testIdleWaitDoesNotActivateNewLedgerIngress() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { accepted.withLock { $0.append(mark) } } })
        await scheduler.waitUntilIdle()
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        await scheduler.waitUntilIdle()
        let before = await database.checkpointReadCountForTesting(stream: "s")
        XCTAssertEqual(before, 0); XCTAssertTrue(accepted.withLock { $0.isEmpty })
        await scheduler.request(); await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100])
        await scheduler.stop()
    }

    func testStopBeforeActivationSettlesIdleWithoutReadOrPublication() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        defer { Task { await gate.open() } }
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: [:], hasIndexWork: false)
        ledger.setActivationHookForTesting { await gate.wait() }
        let callbacks = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { _ in callbacks.withLock { $0 += 1 } },
            didChangePausedCheckpointStreams: { _ in callbacks.withLock { $0 += 1 } })
        try await waitForCondition { await gate.entered }
        let stopped = Task { await scheduler.stop() }
        try await waitForCondition { await scheduler.stoppingForTesting }
        await gate.open(); await stopped.value; await scheduler.waitUntilIdle()
        let reads = await database.checkpointReadCountForTesting(stream: "s")
        XCTAssertEqual(reads, 0); XCTAssertEqual(callbacks.withLock { $0 }, 0)
    }

    func testImplicitScopeResetPaysActualFullScanCoverage() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        try await database.setIndexScope(.proseOnly)
        let ledger = IndexCheckpointLedger(), marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .everything, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } } })
        await scheduler.request(paths: [file.path], watermarks: ["s": 100], streamRoots: ["s": [root.path]])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [100])
        XCTAssertEqual(ledger.retainedRecordCount, 0)
        await scheduler.stop()
    }

    func testUnrelatedReconciliationDoesNotAttachFailureToPathObligation() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), a = root.appendingPathComponent("a/file").path, b = root.appendingPathComponent("b/file").path
        ledger.seed(stream: "s", checkpoint: nil)
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [a])
        let unrelated = ledger.prepareProofForTesting([reservation], reconciliation: [root.appendingPathComponent("b").path], failures: [b], content: database.contentGeneration)
        ledger.retainProofForTesting(unrelated)
        XCTAssertTrue(ledger.drainProofsForTesting(content: database.contentGeneration).isEmpty)
        XCTAssertEqual(ledger.remainingPathsForTesting([reservation]), [TraceFileIO.canonicalPath(a).path])
        let own = ledger.prepareProofForTesting([reservation], paths: [a], content: database.contentGeneration)
        ledger.retainProofForTesting(own)
        XCTAssertEqual(ledger.drainProofsForTesting(content: database.contentGeneration)["s"]?.value, 100)
    }

    func testFullScanFailureDoesNotContaminateSuccessfulPathObligation() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), a = root.appendingPathComponent("a").path, b = root.appendingPathComponent("b").path
        ledger.seed(stream: "s", checkpoint: nil)
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [a])
        let proof = ledger.prepareProofForTesting([reservation], paths: [a, b], failures: [b], fullScan: true, content: database.contentGeneration)
        ledger.retainProofForTesting(proof)
        XCTAssertEqual(ledger.drainProofsForTesting(content: database.contentGeneration)["s"]?.value, 100)
        XCTAssertEqual(ledger.retainedRecordCount, 0)
    }

    func testPaidRunAndPartialOutcomeHistoryRemainBounded() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let a = root.appendingPathComponent("a").path, b = root.appendingPathComponent("b").path
        let ledger = IndexCheckpointLedger(); ledger.seed(stream: "s", checkpoint: nil)
        let stuck = ledger.reserve(watermarks: ["s": 1], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [a, b])
        let old = ledger.prepareProofForTesting([stuck], paths: [a, b], failures: [a, b], content: database.contentGeneration)
        for mark in 2...2_000 {
            let paid = ledger.reserve(watermarks: ["s": UInt64(mark)], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [a])
            let proof = ledger.prepareProofForTesting([stuck, paid], paths: [a, b], failures: [b], content: database.contentGeneration)
            ledger.retainProofForTesting(proof)
            XCTAssertTrue(ledger.drainProofsForTesting(content: database.contentGeneration).isEmpty)
        }
        XCTAssertEqual(ledger.retainedRecordCount, 1)
        XCTAssertLessThanOrEqual(ledger.paidBoundaryCountForTesting, 2)
        XCTAssertLessThanOrEqual(ledger.retainedOutcomeCountForTesting, 2)
        ledger.retainProofForTesting(old); _ = ledger.drainProofsForTesting(content: database.contentGeneration)
        XCTAssertEqual(ledger.remainingPathsForTesting([stuck]), [TraceFileIO.canonicalPath(b).path])
        let recovered = ledger.prepareProofForTesting([stuck], paths: [b], content: database.contentGeneration)
        ledger.retainProofForTesting(recovered)
        XCTAssertEqual(ledger.drainProofsForTesting(content: database.contentGeneration)["s"]?.value, 2_000)
        XCTAssertEqual(ledger.retainedRecordCount, 0)
    }

    func testCompactedPaidRunRespectsLateOlderReservation() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), path = root.appendingPathComponent("a").path
        ledger.seed(stream: "s", checkpoint: nil)
        let barrier = ledger.reserve(watermarks: ["s": 1], streamRoots: [:], hasIndexWork: true, paths: [path])
        for mark in [100, 200] { _ = ledger.reserve(watermarks: ["s": UInt64(mark)], streamRoots: [:], hasIndexWork: false) }
        let late = ledger.reserve(watermarks: ["s": 150], streamRoots: [:], hasIndexWork: true, paths: [root.appendingPathComponent("b").path])
        let first = ledger.prepareProofForTesting([barrier], paths: [path], content: database.contentGeneration)
        ledger.retainProofForTesting(first)
        XCTAssertEqual(ledger.drainProofsForTesting(content: database.contentGeneration)["s"]?.value, 100)
        let second = ledger.prepareProofForTesting([late], paths: [root.appendingPathComponent("b").path], content: database.contentGeneration)
        ledger.retainProofForTesting(second)
        XCTAssertEqual(ledger.drainProofsForTesting(content: database.contentGeneration)["s"]?.value, 200)
        XCTAssertEqual(ledger.retainedRecordCount, 0)
    }

    func testLargeUnpaidChainReleasesWithoutRecursiveDestruction() {
        weak var released: IndexCheckpointLedger?
        autoreleasepool {
            let ledger = IndexCheckpointLedger(); released = ledger
            for mark in 1...100_000 { _ = ledger.reserve(watermarks: ["s": UInt64(mark)], streamRoots: [:], hasIndexWork: true) }
            XCTAssertEqual(ledger.retainedRecordCount, 100_000)
        }
        XCTAssertNil(released)
    }

    func testCommittedResetRepublishesPreviouslyPaidCheckpointFloor() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in try? await database.saveQualifiedEventCheckpoints(updates) })
        await scheduler.request(watermarks: ["s": 100], streamRoots: ["s": [root.path]])
        await scheduler.waitUntilIdle()
        let before = try await database.eventCheckpoint(volumeID: "s")
        XCTAssertEqual(before, 100)
        await scheduler.request(rebuild: true); await scheduler.waitUntilIdle()
        let after = try await database.eventCheckpoint(volumeID: "s")
        XCTAssertEqual(after, 100)
        await scheduler.stop()
    }

    func testPausedInitializationReportsOnceAndReplacementPaysCompletedWork() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "s")
        let ledger = IndexCheckpointLedger(), coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let notices = OSAllocatedUnfairLock(initialState: [Set<String>]()), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let first = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didChangePausedCheckpointStreams: { paused in notices.withLock { $0.append(paused) } })
        await first.request(paths: [file.path], watermarks: ["s": 100], streamRoots: ["s": [root.path]])
        await first.waitUntilIdle()
        XCTAssertEqual(notices.withLock { $0 }, [["s"]])
        await first.request(paths: [file.path], watermarks: ["s": 200], streamRoots: ["s": [root.path]])
        await first.waitUntilIdle()
        let reads = await database.checkpointReadCountForTesting(stream: "s")
        XCTAssertEqual(reads, 1, "ordinary events cannot replay paused initialization")
        await first.stop()
        let next = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { accepted.withLock { $0.append(mark) } } },
            didChangePausedCheckpointStreams: { paused in notices.withLock { $0.append(paused) } })
        await next.request(); await next.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [200])
        XCTAssertEqual(notices.withLock { $0.last }, [])
        await next.stop()
    }

    func testRolledBackResetDoesNotAddRootDebtToOrdinaryPaths() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), ledger = IndexCheckpointLedger()
        let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [file.path])
        let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } } })
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(paths: [file.path], rebuild: true, onRebuildReset: {}, onRebuildDeferred: {},
            automaticallyRetryReset: false, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [100])
        let resets = await database.committedResetCountForTesting
        XCTAssertEqual(resets, 0)
        await scheduler.stop()
    }

    func testOlderProofCannotReintroduceFailuresOrEraseNewerFailure() async throws {
        for olderFails in [false, true] {
            let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let a = root.appendingPathComponent("a").path, b = root.appendingPathComponent("b").path
            let ledger = IndexCheckpointLedger()
            ledger.seed(stream: "s", checkpoint: nil)
            let reservation = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: true, paths: [a, b])
            let older = ledger.prepareProofForTesting([reservation], paths: [a, b], failures: olderFails ? [a, b] : [],
                fullScan: true, content: database.contentGeneration)
            let newer = ledger.prepareProofForTesting([reservation], paths: [a, b], failures: [b], fullScan: true, content: database.contentGeneration)
            ledger.retainProofForTesting(newer)
            XCTAssertTrue(ledger.drainProofsForTesting(content: database.contentGeneration).isEmpty)
            ledger.retainProofForTesting(older)
            XCTAssertTrue(ledger.drainProofsForTesting(content: database.contentGeneration).isEmpty)
            XCTAssertEqual(ledger.remainingPathsForTesting([reservation]), [TraceFileIO.canonicalPath(b).path])
            let retry = ledger.prepareProofForTesting([reservation], paths: [b], content: database.contentGeneration)
            ledger.retainProofForTesting(retry)
            XCTAssertEqual(ledger.drainProofsForTesting(content: database.contentGeneration)["s"]?.value, 100)
        }
    }

    func testProofCapturedBeforeInitializationRemainsPayableAfterSeed() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let file = root.appendingPathComponent("a").path, ledger = IndexCheckpointLedger()
        let reservation = ledger.reserve(watermarks: ["late": 20], streamRoots: ["late": [root.path]], hasIndexWork: true, paths: [file])
        let proof = ledger.prepareProofForTesting([reservation], paths: [file], content: database.contentGeneration)
        ledger.retainProofForTesting(proof)
        XCTAssertTrue(ledger.drainProofsForTesting(content: database.contentGeneration).isEmpty)
        ledger.seed(stream: "late", checkpoint: .init(value: 10, epoch: "persisted", replacingEpochs: []))
        let update = ledger.drainProofsForTesting(content: database.contentGeneration)["late"]
        XCTAssertEqual(update?.value, 20); XCTAssertEqual(update?.epoch, "persisted")
        XCTAssertEqual(ledger.retainedRecordCount, 0)
    }

    func testMetadataDuringCompletedScanKeepsItsCoverage() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { update in if update.phase == .complete { await gate.wait() } }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let value = updates["s"]?.value { marks.withLock { $0.append(value) } } })
        _ = ledger.reserve(watermarks: ["s": 100], streamRoots: ["s": [root.path]], hasIndexWork: false)
        await scheduler.request(rebuild: true)
        try await waitForCondition { await gate.entered }
        await scheduler.request(watermarks: ["s": 200], streamRoots: ["s": [root.path]])
        await gate.open(); await scheduler.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0.last }, 200)
        XCTAssertEqual(ledger.retainedRecordCount, 0)
        await scheduler.stop()
    }

    func testCompletedProofSurvivesSameScopeSchedulerRetirement() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let ledger = IndexCheckpointLedger(), gate = CheckpointFailureGate()
        let marks = OSAllocatedUnfairLock(initialState: [UInt64]())
        let first = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger)
        await first.setDeferredCheckpointAcceptanceHookForTesting { await gate.wait() }
        await first.request(paths: [file.path], watermarks: ["s": 100], streamRoots: ["s": [root.path]])
        try await waitForCondition { await gate.entered }
        let stopping = Task { await first.stop() }
        try await waitForCondition { await first.stoppingForTesting }
        await gate.open(); await stopping.value
        XCTAssertGreaterThan(ledger.retainedProofCountForTesting, 0)
        let next = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in if let mark = updates["s"]?.value { marks.withLock { $0.append(mark) } } })
        await next.waitUntilIdle()
        XCTAssertEqual(marks.withLock { $0 }, [100])
        XCTAssertEqual(ledger.retainedProofCountForTesting, 0)
        await next.stop()
    }

    func testUnrelatedIngressLineageCannotReplaceCheckpointEpoch() {
        let ledger = IndexCheckpointLedger()
        ledger.seed(stream: "s", checkpoint: .init(value: 1_000, epoch: "stored", replacingEpochs: []))
        let current = IndexEventStreamEpoch(), unrelated = IndexEventStreamEpoch(predecessors: [UUID()])
        _ = ledger.reserve(watermarks: ["s": 1_000], streamRoots: [:], hasIndexWork: false, streamEpochs: ["s": current])
        _ = ledger.reserve(watermarks: ["s": 2], streamRoots: [:], hasIndexWork: false, streamEpochs: ["s": unrelated])
        XCTAssertEqual(ledger.initializationForTesting(stream: "s").floor, 1_000)
        XCTAssertEqual(ledger.initializationForTesting(stream: "s").epoch, "stored")
    }

    func testEmptyOrdinaryObligationCompletesWithoutCoordinatorPass() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let passes = OSAllocatedUnfairLock(initialState: 0), completions = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { _ in passes.withLock { $0 += 1 } })
        await scheduler.request(onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: { completions.withLock { $0 += 1 } })
        await scheduler.waitUntilIdle()
        XCTAssertEqual(completions.withLock { $0 }, 1)
        XCTAssertEqual(passes.withLock { $0 }, 0)
        await scheduler.stop()
    }

    func testPartialWrappedReconciliationRetainsImplicitRootsThroughMetadataCoalescing() async throws {
        let root = try directory(), a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [a, b])])
        await coordinator.indexAll(scope: .proseOnly)
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        ledger.seed(stream: "stream", checkpoint: .init(value: 1_000, epoch: "before-wrap", replacingEpochs: []))
        let wrapped = ledger.reserve(watermarks: ["stream": 1], streamRoots: ["stream": [a.path, b.path]],
            hasIndexWork: false, wrappedStreams: ["stream"])
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let mark = updates["stream"]?.value { accepted.withLock { $0.append(mark) } }
            })
        await scheduler.request(reconciliationPaths: [a.path], checkpointReservations: [wrapped])
        await scheduler.waitUntilIdle()
        XCTAssertTrue(accepted.withLock { $0.isEmpty }, "one root cannot cover the other root's wrap debt")
        await scheduler.request(watermarks: ["stream": 20], streamRoots: ["stream": [a.path, b.path]])
        await scheduler.waitUntilIdle()
        XCTAssertTrue(accepted.withLock { $0.isEmpty }, "coalescing metadata must retain the unscanned root")
        await scheduler.request(reconciliationPaths: [b.path])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [20], "the second root completes the original obligation without rescanning the first")
        XCTAssertEqual(ledger.retainedRecordCount, 0)
        await scheduler.stop()
    }

    func testReorderedLedgerWrapAppliesTransitionBeforeFlaggedBatchArrives() async throws {
        for seeded in [false, true] {
            for wrapFirst in [false, true] {
                let root = try directory(), file = root.appendingPathComponent("session.jsonl")
                try Data(line(1).utf8).write(to: file)
                let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
                try await database.saveQualifiedEventCheckpoints(["stream": .init(value: 1_000, epoch: "before-wrap", replacingEpochs: [])])
                let ledger = IndexCheckpointLedger(), before = IndexEventStreamEpoch(), after = before.advanced()
                if seeded { ledger.seed(stream: "stream", checkpoint: try await database.eventCheckpointRecord(volumeID: "stream")) }
                _ = ledger.reserve(watermarks: ["stream": 1_000], streamRoots: ["stream": [root.path]],
                    hasIndexWork: false, streamEpochs: ["stream": before])
                var reservations: [IndexCheckpointReservation] = []
                for wrapped in wrapFirst ? [true, false] : [false, true] {
                    reservations.append(ledger.reserve(watermarks: ["stream": wrapped ? 1 : 20], streamRoots: ["stream": [root.path]],
                        hasIndexWork: true, wrappedStreams: wrapped ? ["stream"] : [],
                        paths: wrapped ? [] : [file.path], streamEpochs: ["stream": after]))
                }
                let accepted = OSAllocatedUnfairLock(initialState: [IndexEventCheckpoint]())
                let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
                    scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                        if let value = updates["stream"] { accepted.withLock { $0.append(value) } }
                        try? await database.saveQualifiedEventCheckpoints(updates)
                    })
                await scheduler.request(reconciliationPaths: [root.path], checkpointReservations: reservations)
                await scheduler.waitUntilIdle()
                let saved = try await database.eventCheckpointRecord(volumeID: "stream")
                XCTAssertEqual(saved?.value, 20, "seeded=\(seeded), wrapFirst=\(wrapFirst)")
                XCTAssertNotEqual(saved?.epoch, "before-wrap")
                let stale = ledger.reserve(watermarks: ["stream": 1_001], streamRoots: ["stream": [root.path]],
                    hasIndexWork: false, streamEpochs: ["stream": before])
                await scheduler.request(checkpointReservations: [stale])
                await scheduler.waitUntilIdle()
                XCTAssertEqual(accepted.withLock { $0.map(\.value) }, [20])
                await scheduler.stop()
            }
        }
    }

    func testAcceptanceConflictsRetainCoverageWithoutRepeatingIndexing() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), attempts = OSAllocatedUnfairLock(initialState: 0)
        let discoveries = OSAllocatedUnfairLock(initialState: 0), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        ledger.setAcceptanceCommitHookForTesting {
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt <= 3 { _ = ledger.reserve(watermarks: ["ingress": UInt64(attempt)], streamRoots: [:], hasIndexWork: false) }
        }
        defer { ledger.setAcceptanceCommitHookForTesting(nil) }
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { update in if update.phase == .discovering { discoveries.withLock { $0 += 1 } } },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let mark = updates["stream"]?.value { accepted.withLock { $0.append(mark) } }
            })
        await scheduler.request(paths: [file.path], watermarks: ["stream": 100], streamRoots: ["stream": [root.path]])
        try await waitForCondition { accepted.withLock { $0 == [100] } }
        await scheduler.waitUntilIdle()
        XCTAssertGreaterThan(attempts.withLock { $0 }, 0, "ingress during acceptance must not discard the proof")
        XCTAssertEqual(discoveries.withLock { $0 }, 1, "retry acceptance without another coordinator pass")
        await scheduler.stop()
    }

    func testConflictedAcceptanceLetsFreshIndexWorkProceed() async throws {
        let root = try directory(), a = root.appendingPathComponent("a.jsonl"), b = root.appendingPathComponent("b.jsonl")
        try Data(line(1).utf8).write(to: a); try Data(line(2).utf8).write(to: b)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), attempts = OSAllocatedUnfairLock(initialState: 0)
        let discoveries = OSAllocatedUnfairLock(initialState: 0), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let gate = CheckpointFailureGate()
        ledger.setAcceptanceCommitHookForTesting {
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt <= 6 { _ = ledger.reserve(watermarks: ["ingress": UInt64(attempt)], streamRoots: [:], hasIndexWork: false) }
        }
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { update in if update.phase == .discovering { discoveries.withLock { $0 += 1 } } },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let mark = updates["stream"]?.value { accepted.withLock { $0.append(mark) } }
            })
        defer {
            ledger.setAcceptanceCommitHookForTesting(nil)
            Task { await gate.open(); await scheduler.stop() }
        }
        await scheduler.setDeferredCheckpointAcceptanceHookForTesting { await gate.wait() }
        await scheduler.request(paths: [a.path], watermarks: ["stream": 100], streamRoots: ["stream": [root.path]])
        try await waitForCondition { await gate.entered }
        await scheduler.request(paths: [b.path], watermarks: ["stream": 200], streamRoots: ["stream": [root.path]])
        await gate.open()
        try await waitForCondition { accepted.withLock { $0.last == 200 } }
        await scheduler.waitUntilIdle()
        XCTAssertLessThan(attempts.withLock { $0 }, 20, "acceptance stays bounded while fresh work proceeds")
        XCTAssertEqual(discoveries.withLock { $0 }, 2, "fresh indexing must proceed while the older acceptance remains conflicted")
        let sessions = try await database.sessions()
        XCTAssertEqual(sessions.count, 2)
        await scheduler.stop()
    }

    func testQueuedCheckpointAcceptanceRetiresOnStopOrReset() async throws {
        for reset in [false, true] {
            let root = try directory(), file = root.appendingPathComponent("session.jsonl")
            try Data(line(1).utf8).write(to: file)
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let ledger = IndexCheckpointLedger(), attempts = OSAllocatedUnfairLock(initialState: 0)
            let accepted = OSAllocatedUnfairLock(initialState: [IndexEventCheckpoint]()), gate = CheckpointFailureGate()
            ledger.setAcceptanceCommitHookForTesting {
                let attempt = attempts.withLock { $0 += 1; return $0 }
                if attempt <= 3 { _ = ledger.reserve(watermarks: ["ingress": UInt64(attempt)], streamRoots: [:], hasIndexWork: false) }
            }
            let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
                scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if let value = updates["stream"] { accepted.withLock { $0.append(value) } }
                })
            defer {
                ledger.setAcceptanceCommitHookForTesting(nil)
                Task { await gate.open(); await scheduler.stop() }
            }
            await scheduler.setDeferredCheckpointAcceptanceHookForTesting { await gate.wait() }
            await scheduler.request(paths: [file.path], watermarks: ["stream": 100], streamRoots: ["stream": [root.path]])
            try await waitForCondition { await gate.entered }
            let oldGeneration = database.contentGeneration
            if reset {
                await scheduler.request(rebuild: true)
                await gate.open()
                try await waitForCondition { !accepted.withLock { $0.isEmpty } }
                await scheduler.waitUntilIdle()
                XCTAssertNotEqual(database.contentGeneration, oldGeneration)
                XCTAssertTrue(accepted.withLock { $0.allSatisfy { $0.contentGeneration == database.contentGeneration } })
            } else {
                let stopped = Task { await scheduler.stop() }
                try await waitForCondition { await scheduler.stoppingForTesting }
                await gate.open(); await stopped.value
                XCTAssertTrue(accepted.withLock { $0.isEmpty }, "stopping must discard the queued proof")
            }
            await scheduler.stop()
            ledger.setAcceptanceCommitHookForTesting(nil)
        }
    }

    func testLatestAnchorMatchUsesExternalIdentityBeforeChangedOffset() {
        let reference = SessionNavigationReference(agent: "claudeCode", root: "/tmp", path: "/tmp/a", externalSessionID: "session",
            anchorSourceKey: "old-offset", anchorExternalID: "message")
        XCTAssertTrue(reference.matchesAnchor(.init(sourceKey: "new-offset", externalID: "message")))
        XCTAssertFalse(reference.matchesAnchor(.init(sourceKey: "old-offset", externalID: "other-message")))
        let offsetOnly = SessionNavigationReference(agent: "claudeCode", root: "/tmp", path: "/tmp/a", externalSessionID: "session",
            anchorSourceKey: "offset", anchorExternalID: nil)
        XCTAssertTrue(offsetOnly.matchesAnchor(.init(sourceKey: "offset", externalID: nil)))
    }

    func testOrdinaryCompletionRetainsDiscoveryCoverageThroughFileRetry() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([file.lastPathComponent]), clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        let completed = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        await scheduler.request(reconciliationPaths: [root.path], onRebuildReset: {}, onRebuildDeferred: {},
            onOrdinaryWorkCompleted: { completed.withLock { $0 += 1 } })
        await scheduler.waitUntilIdle()
        XCTAssertEqual(completed.withLock { $0 }, 0)
        failures.replace(with: [])
        await clock.advance(by: .seconds(5))
        try await waitForCondition { completed.withLock { $0 } == 1 }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(completed.withLock { $0 }, 1)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testMetadataDrainCannotCompleteIndexedOrdinaryReservation() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), completed = OSAllocatedUnfairLock(initialState: 0)
        let reservation = ledger.reserve(watermarks: ["stream": 100], streamRoots: ["stream": [root.path]],
            hasIndexWork: true, paths: [file.path])
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger)
        await scheduler.request(onRebuildReset: {}, onRebuildDeferred: {},
            onOrdinaryWorkCompleted: { completed.withLock { $0 += 1 } }, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(completed.withLock { $0 }, 0)
        await scheduler.request(paths: [file.path])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(completed.withLock { $0 }, 1)
        await scheduler.stop()
    }

    func testFailedResetFallbackCannotAcknowledgeUntouchedPaths() async throws {
        let root = try directory(), a = root.appendingPathComponent("a.jsonl"), b = root.appendingPathComponent("b.jsonl")
        try Data(line(1).utf8).write(to: a); try Data(line(2).utf8).write(to: b)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let reservation = ledger.reserve(watermarks: ["stream": 100], streamRoots: ["stream": [root.path]],
            hasIndexWork: true, paths: [b.path])
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let mark = updates["stream"]?.value { accepted.withLock { $0.append(mark) } }
            })
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(paths: [a.path], rebuild: true, onRebuildReset: {}, onRebuildDeferred: {},
            automaticallyRetryReset: false, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertTrue(accepted.withLock { $0.isEmpty })
        let rows = try await database.sessions()
        XCTAssertEqual(rows.count, 1, "ordinary fallback must not scan the untouched file")
        await scheduler.request(paths: [b.path])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100])
        await scheduler.stop()
    }

    func testStopDoesNotDrainPendingMetadataOrIndexedReceipts() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let gate = CheckpointFailureGate(), updates = OSAllocatedUnfairLock(initialState: [UInt64]())
        let ledger = IndexCheckpointLedger()
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly,
            progress: { update in if update.phase == .discovering { await gate.wait() } }, checkpointLedger: ledger,
            didCompleteCheckpoints: { values in if let mark = values["stream"]?.value { updates.withLock { $0.append(mark) } } })
        await scheduler.request(reconcile: true)
        try await waitForCondition { await gate.entered }
        await scheduler.request(watermarks: ["stream": 100])
        let stop = Task { await scheduler.stop() }
        try await waitForCondition { await scheduler.stoppingForTesting }
        await gate.open(); await stop.value
        await scheduler.waitUntilIdle()
        XCTAssertTrue(updates.withLock { $0.isEmpty })
        XCTAssertEqual(ledger.retainedRecordCount, 0, "Metadata needs only a compact checkpoint boundary")
        XCTAssertEqual(ledger.paidBoundaryCountForTesting, 1)
    }

    func testCheckpointPersistenceRejectsResetDuringCallbackDelivery() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let gate = CheckpointFailureGate()
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]),
            scope: .proseOnly, progress: { _ in }, checkpointLedger: IndexCheckpointLedger(), didCompleteCheckpoints: { updates in
                await gate.wait()
                try? await database.saveQualifiedEventCheckpoints(updates)
            })
        await scheduler.request(paths: [file.path], watermarks: ["stream": 100], streamRoots: ["stream": [root.path]])
        try await waitForCondition { await gate.entered }
        try await database.clearIndex()
        await gate.open(); await scheduler.waitUntilIdle()
        let checkpoint = try await database.eventCheckpoint(volumeID: "stream")
        XCTAssertNil(checkpoint)
        await scheduler.stop()
    }

    func testFailedLegacyInitializationIndexesWithoutInventingEpoch() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        try await database.saveQualifiedEventCheckpoints(["stream": .init(value: 50, epoch: "persisted", replacingEpochs: [])])
        await database.failCheckpointReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY), stream: "stream")
        let ledger = IndexCheckpointLedger(), updates = OSAllocatedUnfairLock(initialState: [UInt64]())
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let first = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { values in if let mark = values["stream"]?.value { updates.withLock { $0.append(mark) } } })
        await first.request(paths: [file.path], watermarks: ["stream": 100], streamRoots: ["stream": [root.path]])
        await first.waitUntilIdle()
        XCTAssertFalse(ledger.initializationForTesting(stream: "stream").initialized)
        XCTAssertTrue(updates.withLock { $0.isEmpty })
        let rows = try await database.sessions(); XCTAssertEqual(rows.count, 1)
        await first.stop()
        let replacement = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger,
            didCompleteCheckpoints: { values in try? await database.saveQualifiedEventCheckpoints(values) })
        await replacement.request(paths: [file.path])
        await replacement.waitUntilIdle()
        let saved = try await database.eventCheckpointRecord(volumeID: "stream")
        XCTAssertEqual(saved?.value, 100); XCTAssertEqual(saved?.epoch, "persisted")
        await replacement.stop()
    }

    func testReorderedWrapBatchesKeepNewestSameStreamEpoch() {
        var wrapped = SourceChanges()
        wrapped.include(path: "/tmp/a", flags: UInt32(kFSEventStreamEventFlagEventIdsWrapped), eventID: 1,
            streamIdentifier: "A", streamRoots: ["/tmp/a"])
        var newer = wrapped
        newer.include(path: "/tmp/a", flags: 0, eventID: 20, streamIdentifier: "A", streamRoots: ["/tmp/a"])
        var earlierFirst = wrapped; earlierFirst.merge(newer)
        var newerFirst = newer; newerFirst.merge(wrapped)
        XCTAssertEqual(earlierFirst.watermarks["A"], 20)
        XCTAssertEqual(newerFirst.watermarks["A"], 20)
        var nextEpoch = newer
        nextEpoch.include(path: "/tmp/a", flags: UInt32(kFSEventStreamEventFlagEventIdsWrapped), eventID: 2,
            streamIdentifier: "A", streamRoots: ["/tmp/a"])
        newerFirst.merge(nextEpoch); nextEpoch.merge(newer)
        XCTAssertEqual(newerFirst.watermarks["A"], 2)
        XCTAssertEqual(nextEpoch.watermarks["A"], 2)
    }

    func testReservationOnlyMetadataDrainsWithoutIndexing() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let ledger = IndexCheckpointLedger(), checkpoints = OSAllocatedUnfairLock(initialState: [UInt64]())
        let passes = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = IndexCoordinator(database: database, sources: [])
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly,
            progress: { _ in passes.withLock { $0 += 1 } }, checkpointLedger: ledger,
            didCompleteCheckpoints: { updates in
                if let mark = updates["stream"]?.value { checkpoints.withLock { $0.append(mark) } }
                try? await database.saveQualifiedEventCheckpoints(updates)
            })
        let reservation = ledger.reserve(watermarks: ["stream": 100], streamRoots: [:], hasIndexWork: false)
        await scheduler.request(onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(checkpoints.withLock { $0 }, [100])
        XCTAssertEqual(passes.withLock { $0 }, 0)
        XCTAssertEqual(ledger.retainedRecordCount, 0)
        await scheduler.stop()
    }

    func testReservationOnlyIndexOrWrapRemainsUnpaidUntilCoveredAfterReplacement() async throws {
        for wrapped in [false, true] {
            let root = try directory(), file = root.appendingPathComponent("session.jsonl")
            try Data(line(1).utf8).write(to: file)
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            let ledger = IndexCheckpointLedger(), checkpoints = OSAllocatedUnfairLock(initialState: [UInt64]())
            let reservation = ledger.reserve(watermarks: ["stream": 100], streamRoots: ["stream": [root.path]],
                hasIndexWork: !wrapped, wrappedStreams: wrapped ? ["stream"] : [],
                paths: wrapped ? [] : [file.path])
            let first = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
                checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if let mark = updates["stream"]?.value { checkpoints.withLock { $0.append(mark) } }
                })
            await first.request(onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
            await first.waitUntilIdle()
            XCTAssertTrue(checkpoints.withLock { $0.isEmpty })
            XCTAssertEqual(ledger.retainedRecordCount, 1)
            await first.request(watermarks: ["stream": 200], streamRoots: ["stream": [root.path]])
            await first.waitUntilIdle()
            XCTAssertTrue(checkpoints.withLock { $0.isEmpty }, "newer metadata cannot cover the older indexed obligation")
            await first.stop()
            let replacement = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
                checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                    if let mark = updates["stream"]?.value { checkpoints.withLock { $0.append(mark) } }
                })
            if wrapped { await replacement.request(reconciliationPaths: [root.path]) }
            else { await replacement.request(paths: [file.path]) }
            await replacement.waitUntilIdle()
            XCTAssertEqual(checkpoints.withLock { $0 }, [200])
            XCTAssertEqual(ledger.retainedRecordCount, 0)
            await replacement.stop()
        }
    }

    func testWrappedStreamMergeCannotRegressSiblingOrReplaceItsEpoch() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        try await database.saveQualifiedEventCheckpoints([
            "A": .init(value: 500, epoch: "epoch-A", replacingEpochs: []),
            "B": .init(value: 900, epoch: "epoch-B", replacingEpochs: [])])
        var buffered = SourceChanges(); buffered.watermarks = ["A": 500, "B": 900]
        var wrapped = SourceChanges()
        wrapped.include(path: root.path, flags: UInt32(kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagItemIsDir),
            eventID: 1, streamIdentifier: "A", streamRoots: [root.path])
        var sibling = SourceChanges(); sibling.watermarks = ["B": 800]; sibling.streamRoots = ["B": [root.path]]
        wrapped.merge(sibling); buffered.merge(wrapped)
        XCTAssertEqual(buffered.watermarks, ["A": 1, "B": 900])
        XCTAssertEqual(buffered.wrappedStreams, ["A"])
        XCTAssertTrue(buffered.recoveryReasons.contains(.eventsDropped))
        XCTAssertTrue(buffered.recoveryReasons.contains(.eventIDsWrapped))
        sibling.watermarks = ["B": 1_000]; buffered.merge(sibling)
        XCTAssertEqual(buffered.watermarks["B"], 1_000)
        let ledger = IndexCheckpointLedger()
        for stream in ["A", "B"] { ledger.seed(stream: stream, checkpoint: try await database.eventCheckpointRecord(volumeID: stream)) }
        let reservation = ledger.reserve(watermarks: buffered.watermarks, streamRoots: ["A": [root.path], "B": [root.path]],
            hasIndexWork: true, wrappedStreams: buffered.wrappedStreams, reconciliationPaths: [root.path])
        let scheduler = IndexScheduler(coordinator: IndexCoordinator(database: database, sources: []), scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in try? await database.saveQualifiedEventCheckpoints(updates) })
        await scheduler.request(reconcile: true, onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [reservation])
        await scheduler.waitUntilIdle()
        let a = try await database.eventCheckpointRecord(volumeID: "A"), b = try await database.eventCheckpointRecord(volumeID: "B")
        XCTAssertEqual(a?.value, 1); XCTAssertNotEqual(a?.epoch, "epoch-A")
        XCTAssertEqual(b?.value, 1_000); XCTAssertEqual(b?.epoch, "epoch-B")
        await scheduler.stop()
    }

    func testStopCannotEnrollAnotherRetryAfterAConcurrentFailure() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>(), coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])], clock: clock)
        let gate = CheckpointFailureGate(), deferred = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .failed { await gate.wait() }
        }, clock: clock)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: { deferred.withLock { $0 += 1 } })
        try await waitForCondition { await gate.entered }
        let stopped = Task { await scheduler.stop() }
        try await waitForCondition { await scheduler.stoppingForTesting }
        await gate.open()
        await stopped.value
        try await clock.checkSuspension()
        XCTAssertEqual(deferred.withLock { $0 }, 0)
    }

    func testReplacementReconciliationAcceptsAbandonedCheckpointInputs() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        _ = ledger.reserve(watermarks: ["stream": 100], streamRoots: ["stream": [root.path]],
            hasIndexWork: true, paths: [file.path])
        let first = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, checkpointLedger: ledger)
        await first.stop()
        let replacement = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { marks in
                if let mark = marks["stream"]?.value { accepted.withLock { $0.append(mark) } }
            })
        await replacement.request(paths: [file.path])
        await replacement.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [100], "replayed paths cover the displaced execution lease")
        XCTAssertEqual(ledger.retainedRecordCount, 0)
        await replacement.stop()
    }

    func testBufferedWrappedChangesKeepTheNewEpochWatermark() {
        var changes = SourceChanges()
        changes.include(path: "/tmp/a/session.jsonl", flags: 0, eventID: 500, streamIdentifier: "stream", streamRoots: ["/tmp/a"])
        changes.include(path: "/tmp/a/session.jsonl", flags: UInt32(kFSEventStreamEventFlagEventIdsWrapped), eventID: 1,
            streamIdentifier: "stream", streamRoots: ["/tmp/a"])
        XCTAssertEqual(changes.watermarks["stream"], 1)
        var next = SourceChanges(); next.watermarks = ["stream": 2]
        changes.merge(next)
        XCTAssertEqual(changes.watermarks["stream"], 2)
        var before = SourceChanges(); before.watermarks = ["stream": 500]
        before.merge(changes)
        XCTAssertEqual(before.watermarks["stream"], 2)
    }

    func testReservedOlderWatermarkFencesLateDeliveryAndSurvivesSchedulerReplacement() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let ledger = IndexCheckpointLedger(), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let old = ledger.reserve(watermarks: ["stream": 100], streamRoots: ["stream": [root.path]], hasIndexWork: true, paths: [root.appendingPathComponent("older.jsonl").path])
        let newer = ledger.reserve(watermarks: ["stream": 200], streamRoots: ["stream": [root.path]], hasIndexWork: true, paths: [file.path])
        let first = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let value = updates["stream"]?.value { accepted.withLock { $0.append(value) } }
                try? await database.saveQualifiedEventCheckpoints(updates)
            })
        await first.request(paths: [file.path], watermarks: ["stream": 200], streamRoots: ["stream": [root.path]],
            onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [newer])
        await first.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [])
        let before = try await database.eventCheckpoint(volumeID: "stream")
        XCTAssertNil(before)
        await first.stop()
        let second = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { updates in
                if let value = updates["stream"]?.value { accepted.withLock { $0.append(value) } }
                try? await database.saveQualifiedEventCheckpoints(updates)
            })
        await second.request(paths: [root.appendingPathComponent("older.jsonl").path], watermarks: ["stream": 100], streamRoots: ["stream": [root.path]],
            onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [old])
        await second.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [200])
        let after = try await database.eventCheckpoint(volumeID: "stream")
        XCTAssertEqual(after, 200)
        await second.stop()
    }

    func testCheckpointsAreMonotonicForFullUnsignedRange() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        for value in [UInt64(9), 10, UInt64(Int64.max) + 1, UInt64.max - 1, 100] {
            try await database.saveEventCheckpoints(["stream": value])
        }
        let checkpoint = try await database.eventCheckpoint(volumeID: "stream")
        XCTAssertEqual(checkpoint, UInt64.max - 1)
    }

    func testWrappedEpochRequiresReconciliationAndRejectsOldCallbacks() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let ledger = IndexCheckpointLedger(), updates = OSAllocatedUnfairLock(initialState: [[String: IndexEventCheckpoint]]())
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in },
            checkpointLedger: ledger, didCompleteCheckpoints: { marks in
                updates.withLock { $0.append(marks) }; try? await database.saveQualifiedEventCheckpoints(marks)
            })
        await scheduler.request(paths: [file.path], watermarks: ["stream": 500], streamRoots: ["stream": [root.path]])
        await scheduler.waitUntilIdle()
        let old = try XCTUnwrap(updates.withLock { $0.first })
        let wrap = ledger.reserve(watermarks: ["stream": 10], streamRoots: ["stream": [root.path]],
            hasIndexWork: true, wrappedStreams: ["stream"])
        await scheduler.request(watermarks: ["stream": 10], streamRoots: ["stream": [root.path]],
            onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [wrap])
        await scheduler.waitUntilIdle()
        let held = try await database.eventCheckpoint(volumeID: "stream")
        XCTAssertEqual(held, 500, "watermark-only delivery cannot qualify a wrapped stream")
        await scheduler.request(reconciliationPaths: [root.path], watermarks: ["stream": 10], streamRoots: ["stream": [root.path]],
            onRebuildReset: {}, onRebuildDeferred: {}, onOrdinaryWorkCompleted: {}, checkpointReservations: [wrap])
        await scheduler.waitUntilIdle()
        try await database.saveQualifiedEventCheckpoints(old)
        let current = try await database.eventCheckpoint(volumeID: "stream")
        XCTAssertEqual(current, 10)
        await scheduler.stop()
    }

    func testWatermarkOnlyReservationsHaveBoundedTailStorage() {
        let ledger = IndexCheckpointLedger()
        _ = ledger.reserve(watermarks: ["stream": 1], streamRoots: ["stream": ["/tmp/a"]], hasIndexWork: true)
        for value in 2...10_001 {
            _ = ledger.reserve(watermarks: ["stream": UInt64(value)], streamRoots: ["stream": ["/tmp/a"]], hasIndexWork: false)
        }
        XCTAssertEqual(ledger.retainedRecordCount, 1, "Only the unpaid indexing obligation retains a record")
        XCTAssertEqual(ledger.paidBoundaryCountForTesting, 2, "One unpaid boundary and one compact paid run")
    }

    func testMoveAliasesSurviveReopeningAndContentReplacementRetiresThem() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl"), moved = root.appendingPathComponent("moved.jsonl")
        try Data((line(1) + line(2)).utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite"), database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let sessions = try await database.sessions(), session = try XCTUnwrap(sessions.first)
        let rows = try await database.messages(sessionID: session.id)
        let captured = try await database.captureNavigationReference(sessionID: session.id, anchorMessageID: rows.last?.id)
        let reference = try XCTUnwrap(captured)
        try FileManager.default.moveItem(at: file, to: moved)
        await coordinator.refresh(paths: [file.path, moved.path], scope: .proseOnly)
        let reopened = try IndexDatabase(url: url)
        let resolved = try await reopened.resolveNavigationReference(reference)
        XCTAssertEqual(resolved?.session.sourcePath, moved.path)
        XCTAssertEqual(resolved?.anchorMessageID, rows.last?.id)
        let state = try await reopened.sourceState(agent: .claudeCode, path: moved.path)
        try await reopened.replaceSourceContents(id: XCTUnwrap(state?.id))
        let absent = try await reopened.resolveNavigationReference(reference)
        XCTAssertNil(absent)
    }

    func testV19MigrationPreservesPopulatedIndexAndGeneration() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl"), url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: url), coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        try await database.saveEventCheckpoints(["stream": 42])
        let original = try await database.sessions(), generation = database.contentGeneration
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try rollbackV20NestedReconciliation(in: db)
            try db.execute(sql: "DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; UPDATE trace_meta SET value='18' WHERE key='schema_version'")
        }
        let migrated = try IndexDatabase(url: url)
        XCTAssertFalse(migrated.contentWasResetOnOpen)
        XCTAssertEqual(migrated.contentGeneration, generation)
        let after = try await migrated.sessions(), checkpoint = try await migrated.eventCheckpoint(volumeID: "stream")
        XCTAssertEqual(after.map(\.id), original.map(\.id))
        XCTAssertEqual(checkpoint, 42)
        let schema = try await raw.read { db in try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'") }
        XCTAssertEqual(schema, String(IndexDatabase.schemaVersion))
    }

    func testAnchorPreservationNeverCombinesTwoMessages() {
        let old = SessionNavigationReference(agent: "claudeCode", root: "/r", path: "/r/a", externalSessionID: "s", anchorSourceKey: "old", anchorExternalID: "uuid-old")
        let current = SessionNavigationReference(agent: "claudeCode", root: "/r", path: "/r/a", externalSessionID: "s", anchorSourceKey: "current", anchorExternalID: nil)
        let merged = current.preservingAnchor(from: old)
        XCTAssertEqual(merged.anchorSourceKey, "current")
        XCTAssertNil(merged.anchorExternalID)
        XCTAssertEqual(current.unanchored.preservingAnchor(from: old), old)
    }

    func testCommittedMoveLineageValidatesOldReferencesAndPreservesAnchors() async throws {
        let first = try directory(), second = try directory()
        let original = first.appendingPathComponent("original.jsonl")
        try Data((line(1) + line(2)).utf8).write(to: original)
        let database = try IndexDatabase(url: first.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [first, second])])
        await coordinator.indexAll(scope: .proseOnly)
        let sessions = try await database.sessions(), session = try XCTUnwrap(sessions.first)
        let rows = try await database.messages(sessionID: session.id)
        let captured = try await database.captureNavigationReference(sessionID: session.id, anchorMessageID: rows.last?.id)
        let reference = try XCTUnwrap(captured)
        var previous = original
        for target in [second.appendingPathComponent("moved.jsonl"), second.appendingPathComponent("renamed.jsonl")] {
            try FileManager.default.moveItem(at: previous, to: target)
            await coordinator.refresh(paths: [previous.path, target.path], scope: .proseOnly)
            let snapshot = try await database.transcriptSnapshot(sessionID: session.id,
                expectedGeneration: database.contentGeneration, expectedReference: reference)
            XCTAssertEqual(snapshot.session?.id, session.id)
            XCTAssertEqual(snapshot.session?.sourcePath, target.path)
            let anchored = try await database.captureNavigationReferences([session.id: rows.last?.id],
                expectedGeneration: database.contentGeneration, expectedReferences: [session.id: reference])
            let value = try XCTUnwrap(anchored[session.id])
            let resolved = try await database.resolveNavigationReference(value)
            XCTAssertEqual(resolved?.anchorMessageID, rows.last?.id)
            let oldResolved = try await database.resolveNavigationReference(reference)
            XCTAssertEqual(oldResolved?.session.sourcePath, target.path)
            previous = target
        }
        let state = try await database.sourceState(agent: .claudeCode, path: previous.path)
        try await database.replaceSourceContents(id: XCTUnwrap(state?.id))
        await coordinator.refresh(paths: [previous.path], scope: .proseOnly)
        let rejected = try await database.transcriptSnapshot(sessionID: session.id,
            expectedGeneration: database.contentGeneration, expectedReference: reference)
        XCTAssertNil(rejected.session, "content replacement retires old relocation proof")
    }

    func testRolledBackMoveCannotCreateRelocationProof() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite"), database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let stateValue = try await database.sourceState(agent: .claudeCode, path: file.path)
        let state = try XCTUnwrap(stateValue)
        let sessionRows = try await database.sessions(), session = try XCTUnwrap(sessionRows.first)
        let reference = try XCTUnwrap(session.navigationReference)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_move BEFORE UPDATE OF path ON source_file BEGIN SELECT RAISE(ABORT, 'move failed'); END")
        }
        do { try await database.moveSource(id: state.id, rootID: state.rootID, path: root.appendingPathComponent("other.jsonl").path); XCTFail("move must fail") }
        catch is DatabaseError { }
        let snapshot = try await database.transcriptSnapshot(sessionID: session.id,
            expectedGeneration: database.contentGeneration, expectedReference: reference)
        XCTAssertEqual(snapshot.session?.sourcePath, file.path)
        let resolved = try await database.resolveNavigationReference(reference)
        XCTAssertEqual(resolved?.session.id, session.id)
    }

    func testCompatibleWaitingOrdinaryRetriesCoalesceWithoutRenewingBudget() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([file.lastPathComponent]), clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        let terminals = OSAllocatedUnfairLock(initialState: 0), completed = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .complete || update.phase == .failed { terminals.withLock { $0 += 1 } }
        }, clock: clock)
        for _ in 0..<5 {
            await scheduler.requestOrdinaryRecovery(paths: [file.path], onOrdinaryWorkCompleted: { completed.withLock { $0 += 1 } })
            await scheduler.waitUntilIdle()
        }
        XCTAssertEqual(terminals.withLock { $0 }, 5)
        let retained = await scheduler.retainedOrdinaryReceiptCountForTesting
        XCTAssertEqual(retained, 5)
        failures.replace(with: [])
        await clock.advance(by: .seconds(5))
        try await waitForCondition { completed.withLock { $0 } == 5 }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(terminals.withLock { $0 }, 6, "one compatible waiting retry covers all five failed requests")
        await clock.advance(by: .seconds(20))
        XCTAssertEqual(terminals.withLock { $0 }, 6)
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testContinuousNewerWorkDoesNotBlockCompletedCheckpointPrefix() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let box = OSAllocatedUnfairLock<IndexScheduler?>(initialState: nil)
        let passes = OSAllocatedUnfairLock(initialState: 0), accepted = OSAllocatedUnfairLock(initialState: [UInt64]())
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            guard update.phase == .complete else { return }
            let next = passes.withLock { $0 += 1; return $0 }
            if next < 5, let scheduler = box.withLock({ $0 }) {
                await scheduler.request(paths: [file.path], watermarks: ["stream": UInt64(next + 1) * 10], streamRoots: ["stream": [root.path]])
            }
        }, didComplete: { _, marks in if let mark = marks["stream"] { accepted.withLock { $0.append(mark) } } })
        box.withLock { $0 = scheduler }
        await scheduler.request(paths: [file.path], watermarks: ["stream": 10], streamRoots: ["stream": [root.path]])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(accepted.withLock { $0 }, [10, 20, 30, 40, 50])
        box.withLock { $0 = nil }; await scheduler.stop()
    }

    func testSnapshotQueriesReadContentGenerationOnceAndShareItAcrossRows() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data((line(1) + line(2)).utf8).write(to: file)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { event in
                if event.expandedDescription == "SELECT value FROM trace_meta WHERE key='content_generation'" { reads.withLock { $0 += 1 } }
            }
        }
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"), configuration: configuration)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        reads.withLock { $0 = 0 }
        let sidebar = try await database.sidebarSnapshot(projectCanonicalKey: nil)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertTrue(sidebar.sessionList.sessions.allSatisfy { $0.contentGeneration == sidebar.contentGeneration })
        reads.withLock { $0 = 0 }
        let search = try await database.search(query: "searchable")
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertTrue(search.results.allSatisfy { $0.contentGeneration == search.contentGeneration })
        reads.withLock { $0 = 0 }
        let id = try XCTUnwrap(sidebar.sessionList.sessions.first?.id)
        let transcript = try await database.transcriptSnapshot(sessionID: id)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertEqual(transcript.session?.contentGeneration, transcript.contentGeneration)
    }

    func testBusyResetThenPermanentPathFailureHasBoundedRetryOwnership() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>(), failures = MutableFailureSelection([file.lastPathComponent])
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        let terminal = OSAllocatedUnfairLock(initialState: 0), committed = OSAllocatedUnfairLock(initialState: 0)
        let covered = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly,
            progress: { update in if update.phase == .complete || update.phase == .failed { terminal.withLock { $0 += 1 } } }, clock: clock)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: { committed.withLock { $0 += 1 } },
            onRebuildDeferred: {}, onOrdinaryWorkCompleted: { covered.withLock { $0 += 1 } })
        await scheduler.waitUntilIdle()
        XCTAssertEqual(terminal.withLock { $0 }, 1)
        await clock.advance(by: .seconds(5))
        try await waitForCondition { terminal.withLock { $0 } == 2 }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(committed.withLock { $0 }, 1)
        await clock.advance(by: .seconds(5))
        try await waitForCondition { terminal.withLock { $0 } == 3 }
        await scheduler.waitUntilIdle()
        await clock.advance(by: .seconds(60)); await scheduler.waitUntilIdle()
        XCTAssertEqual(terminal.withLock { $0 }, 3, "a completed reset cannot self-merge and renew ordinary retry budget")
        let resets = await database.resetAttemptCountForTesting
        XCTAssertEqual(resets, 2)
        let retained = await scheduler.retainedOrdinaryReceiptCountForTesting
        XCTAssertEqual(retained, 1, "continuations retain one ordinary receipt rather than doubling it")
        XCTAssertEqual(covered.withLock { $0 }, 0, "a permanent failure cannot acknowledge coverage")
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testOrdinaryEventsWithoutCallbacksRetainNoCompletionReceipts() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>(), failures = MutableFailureSelection([file.lastPathComponent])
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        let gate = BatchLatch(), held = Task { await gate.pauseOnce() }
        await coordinator.gatePreparationForTesting(held)
        await scheduler.requestOrdinaryRecovery(paths: [file.path])
        try await waitForPreparation(coordinator)
        for _ in 0..<20 { await scheduler.requestOrdinaryRecovery(paths: [file.path]) }
        await gate.release(); await scheduler.waitUntilIdle()
        let retained = await scheduler.retainedOrdinaryReceiptCountForTesting
        XCTAssertEqual(retained, 0, "live events without callbacks must not accumulate empty completion receipts on failure")
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testNewerCheckpointWaitsForOlderOrdinaryFallback() async throws {
        let root = try directory(), old = root.appendingPathComponent("old.jsonl"), new = root.appendingPathComponent("new.jsonl")
        try Data(line(1).utf8).write(to: old)
        try Data(line(2).utf8).write(to: new)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([]), clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        try Data((line(1) + line(3)).utf8).write(to: old)
        failures.replace(with: [old.lastPathComponent])
        let box = OSAllocatedUnfairLock<IndexScheduler?>(initialState: nil)
        let injected = OSAllocatedUnfairLock(initialState: false), completions = CompletionRecorder()
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { update in
            if update.phase == .failed, injected.withLock({ value in if value { return false }; value = true; return true }),
               let scheduler = box.withLock({ $0 }) {
                await scheduler.request(paths: [new.path], watermarks: ["stream": 20], streamRoots: ["stream": [root.path]])
            }
        }, clock: clock, didComplete: { activity, marks in await completions.receive(activity: activity, watermarks: marks) })
        box.withLock { $0 = scheduler }
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(paths: [old.path], rebuild: true, watermarks: ["stream": 10],
            streamRoots: ["stream": [root.path]], onRebuildReset: {}, onRebuildDeferred: {}, automaticallyRetryReset: false)
        await scheduler.waitUntilIdle()
        let premature = await completions.values
        XCTAssertTrue(premature.allSatisfy { $0.watermarks.isEmpty }, "Legacy activity may complete while checkpoint coverage remains blocked")
        failures.replace(with: [])
        await clock.advance(by: .seconds(5))
        try await waitForCondition { (await completions.values).contains { !$0.watermarks.isEmpty } }
        await scheduler.waitUntilIdle()
        let accepted = await completions.values
        XCTAssertEqual(accepted.last?.watermarks["stream"], 20)
        let sessions = try await database.sessions()
        let session = try XCTUnwrap(sessions.first { $0.sourcePath == old.path })
        let rows = try await database.messages(sessionID: session.id)
        XCTAssertEqual(rows.count, 2)
        box.withLock { $0 = nil }
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testCommittedScopeFullScanDominatesScopedReconciliation() async throws {
        let first = try directory(), second = try directory()
        try Data(line(1).utf8).write(to: first.appendingPathComponent("one.jsonl"))
        try Data(line(2).utf8).write(to: second.appendingPathComponent("two.jsonl"))
        let database = try IndexDatabase(url: first.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [first, second])])
        await coordinator.indexAll(scope: .proseOnly)
        try await database.clearIndex()
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .everything, progress: { _ in })
        await scheduler.requestOrdinaryRecovery(reconcile: true, reconciliationPaths: [first.path])
        await scheduler.waitUntilIdle()
        let statistics = try await database.statistics(), scope = try await database.storedIndexScope()
        XCTAssertEqual(statistics.messageCount, 2, "a full scan must cover both roots even with subtree provenance")
        XCTAssertEqual(scope, .proseOnly)
        let resets = await database.resetAttemptCountForTesting
        XCTAssertEqual(resets, 1, "ordinary recovery cannot switch requested scope or perform an implicit reset")
        await scheduler.stop()
    }

    func testContentGenerationTracksCommittedResetAndRejectsReusedNumericRead() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let original = database.contentGeneration
        let rows = try await database.sessions()
        let session = try XCTUnwrap(rows.first)
        XCTAssertEqual(session.contentGeneration, original)
        XCTAssertNotNil(session.navigationReference)
        await database.setResetFaultForTesting(.rollback)
        do { try await database.clearIndex(); XCTFail("rollback") } catch {}
        XCTAssertEqual(database.contentGeneration, original)
        await database.setResetFaultForTesting(.checkpoint)
        do { try await database.clearIndex(); XCTFail("checkpoint") } catch {}
        XCTAssertNotEqual(database.contentGeneration, original)
        let reopened = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        XCTAssertEqual(reopened.contentGeneration, database.contentGeneration)
        await coordinator.indexAll(scope: .proseOnly)
        do {
            _ = try await database.transcriptSnapshot(sessionID: session.id, expectedGeneration: original)
            XCTFail("old numeric IDs cannot read a replacement generation")
        } catch is CancellationError {} catch { throw error }
        let before = await database.navigationReadCountsForTesting()
        let captures = try await database.captureNavigationReferences([session.id: nil], expectedGeneration: database.contentGeneration)
        let mapped = try await database.resolveNavigationReferences(captures.values.reduce(into: [:]) { $0[$1] = .some(nil) })
        XCTAssertEqual(mapped.count, 1)
        let after = await database.navigationReadCountsForTesting()
        XCTAssertEqual(after.capture - before.capture, 1)
        XCTAssertEqual(after.resolution - before.resolution, 1)
    }

    func testSidebarReadRetainsItsSQLGenerationAcrossReset() async throws {
        let root = try directory()
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let original = database.contentGeneration
        let gate = BatchLatch(), held = Task { await gate.pauseOnce() }
        await database.gateSidebarSnapshotPublicationForTesting(held)
        let read = Task { try await database.sidebarSnapshot(projectCanonicalKey: nil) }
        try await waitForCondition { await database.sidebarSnapshotWaitingForTesting }
        try await database.clearIndex()
        await coordinator.indexAll(scope: .proseOnly)
        await gate.release()
        let snapshot = try await read.value
        XCTAssertEqual(snapshot.contentGeneration, original)
        XCTAssertEqual(snapshot.sessionList.contentGeneration, original)
        XCTAssertEqual(snapshot.sessionList.sessions.first?.contentGeneration, original)
        XCTAssertNotEqual(snapshot.contentGeneration, database.contentGeneration)
    }

    func testResetReceiptDistinguishesRollbackFromCheckpointFailure() async throws {
        let root = try directory()
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let callbacks = OSAllocatedUnfairLock(initialState: 0)
        await database.setResetFaultForTesting(.rollback)
        do {
            try await database.clearIndex(scope: .everything, onCommitted: { callbacks.withLock { $0 += 1 } })
            XCTFail("rollback fault must throw")
        } catch {}
        XCTAssertEqual(callbacks.withLock { $0 }, 0)
        let retained = try await database.statistics()
        XCTAssertEqual(retained.messageCount, 1)
        let rolledBackScope = try await database.storedIndexScope()
        XCTAssertEqual(rolledBackScope, .proseOnly)
        await database.setResetFaultForTesting(.checkpoint)
        do {
            try await database.clearIndex(scope: .everything, onCommitted: { callbacks.withLock { $0 += 1 } })
            XCTFail("checkpoint fault must throw")
        } catch {}
        XCTAssertEqual(callbacks.withLock { $0 }, 1)
        let empty = try await database.statistics()
        XCTAssertEqual(empty.messageCount, 0)
        let committedScope = try await database.storedIndexScope()
        XCTAssertEqual(committedScope, .everything, "scope and reset must commit together before checkpointing")
        let resets = await database.committedResetCountForTesting
        XCTAssertEqual(resets, 1)
    }

    func testSchedulerCoalescedRebuildsNotifyEachReceiptOnce() async throws {
        let root = try directory()
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let latch = BatchLatch(), held = Task { await latch.pauseOnce() }
        await coordinator.gatePreparationForTesting(held)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in })
        await scheduler.request(reconcile: true)
        try await waitForPreparation(coordinator)
        let first = OSAllocatedUnfairLock(initialState: 0), second = OSAllocatedUnfairLock(initialState: 0)
        await scheduler.request(rebuild: true, onRebuildReset: { first.withLock { $0 += 1 } })
        await scheduler.request(rebuild: true, onRebuildReset: { second.withLock { $0 += 1 } })
        await latch.release()
        await scheduler.waitUntilIdle()
        XCTAssertEqual(first.withLock { $0 }, 1)
        XCTAssertEqual(second.withLock { $0 }, 1)
        let resets = await database.committedResetCountForTesting
        XCTAssertEqual(resets, 1)
        await scheduler.stop()
    }

    func testBoundedRetryRetainsOnlyUncommittedReset() async throws {
        for fault in [IndexDatabase.ResetFaultForTesting.rollback, .checkpoint] {
            let root = try directory()
            try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let clock = TestClock<Duration>()
            let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])], clock: clock)
            await coordinator.indexAll(scope: .proseOnly)
            await database.setResetFaultForTesting(fault)
            let callbacks = OSAllocatedUnfairLock(initialState: 0)
            let completed = expectation(description: "bounded retry completes")
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .everything,
                progress: { update in if update.phase == .complete { completed.fulfill() } }, clock: clock)
            await scheduler.request(rebuild: true, onRebuildReset: { callbacks.withLock { $0 += 1 } })
            await scheduler.waitUntilIdle()
            XCTAssertEqual(callbacks.withLock { $0 }, fault == .rollback ? 0 : 1)
            await clock.advance(by: .milliseconds(4_999))
            XCTAssertEqual(callbacks.withLock { $0 }, fault == .rollback ? 0 : 1)
            await clock.advance(by: .milliseconds(1))
            await fulfillment(of: [completed], timeout: 5)
            await scheduler.waitUntilIdle()
            XCTAssertEqual(callbacks.withLock { $0 }, 1)
            let resets = await database.committedResetCountForTesting
            XCTAssertEqual(resets, 1, "retry cannot reset again because the requested scope was stored after commitment")
            let storedScope = try await database.storedIndexScope()
            XCTAssertEqual(storedScope, .everything)
            await scheduler.stop()
            try await clock.checkSuspension()
        }
    }

    func testLifecycleResetReturnsDebtOnceAndLaterEnrollmentHasNoTimerRetry() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])], clock: clock)
        let deferred = OSAllocatedUnfairLock(initialState: 0), committed = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: { committed.withLock { $0 += 1 } },
            onRebuildDeferred: { deferred.withLock { $0 += 1 } })
        await scheduler.waitUntilIdle()
        XCTAssertEqual(deferred.withLock { $0 }, 0)
        await database.setResetFaultForTesting(.rollback)
        await clock.advance(by: .seconds(5))
        let deadline = ContinuousClock.now + .seconds(5)
        while deferred.withLock({ $0 }) == 0 {
            guard ContinuousClock.now < deadline else { throw BatchLatchError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(deferred.withLock { $0 }, 1)
        await scheduler.request(reconcile: true)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(committed.withLock { $0 }, 0, "returned debt cannot be reactivated by ordinary scan work")
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: { committed.withLock { $0 += 1 } },
            onRebuildDeferred: { deferred.withLock { $0 += 1 } }, automaticallyRetryReset: false)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(deferred.withLock { $0 }, 2)
        await clock.advance(by: .seconds(10))
        await scheduler.waitUntilIdle()
        XCTAssertEqual(committed.withLock { $0 }, 0)
        await scheduler.request(rebuild: true, onRebuildReset: { committed.withLock { $0 += 1 } },
            onRebuildDeferred: { deferred.withLock { $0 += 1 } }, automaticallyRetryReset: false)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(committed.withLock { $0 }, 1)
        XCTAssertEqual(deferred.withLock { $0 }, 2)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testMixedLegacyAndLifecycleResetOwnershipSurvivesExhaustion() async throws {
        let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])], clock: clock)
        let deferred = OSAllocatedUnfairLock(initialState: 0), lifecycle = OSAllocatedUnfairLock(initialState: 0)
        let legacy = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        let gate = BatchLatch(), held = Task { await gate.pauseOnce() }
        await coordinator.gatePreparationForTesting(held)
        await scheduler.request(reconcile: true)
        try await waitForPreparation(coordinator)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: { lifecycle.withLock { $0 += 1 } },
            onRebuildDeferred: { deferred.withLock { $0 += 1 } }, automaticallyRetryReset: false)
        await scheduler.request(rebuild: true, onRebuildReset: { legacy.withLock { $0 += 1 } })
        await gate.release()
        await scheduler.waitUntilIdle()
        await database.setResetFaultForTesting(.rollback)
        await clock.advance(by: .seconds(5))
        let deadline = ContinuousClock.now + .seconds(5)
        while deferred.withLock({ $0 }) == 0 {
            guard ContinuousClock.now < deadline else { throw BatchLatchError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(deferred.withLock { $0 }, 1)
        await scheduler.request(reconcile: true)
        await scheduler.waitUntilIdle()
        XCTAssertEqual(lifecycle.withLock { $0 }, 0)
        XCTAssertEqual(legacy.withLock { $0 }, 1)
        let resets = await database.committedResetCountForTesting
        XCTAssertEqual(resets, 1)
        held.cancel()
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testFullScanCoalescesWithDelayedResetWithoutEarlyDiscovery() async throws {
        let root = try directory(), counter = ReadCounter()
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database,
            sources: [DiscoveryCountingSource(base: ClaudeCodeSource(roots: [root]), counter: counter)], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        let before = counter.value
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true)
        await scheduler.waitUntilIdle()
        await scheduler.request(reconcile: true, watermarks: ["source": 44], streamRoots: ["source": [root.path]])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(counter.value, before, "a fresh full scan must wait for the retained reset deadline")
        await clock.advance(by: .seconds(5))
        let deadline = ContinuousClock.now + .seconds(5)
        while counter.value == before {
            guard ContinuousClock.now < deadline else { throw BatchLatchError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        await scheduler.waitUntilIdle()
        XCTAssertEqual(counter.value, before + 1)
        let resets = await database.committedResetCountForTesting
        XCTAssertEqual(resets, 1)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testUncommittedResetKeepsRebuildActivityAcrossScopeReplacement() async throws {
        for inFlight in [false, true] {
            let root = try directory(), database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            let activities = OSAllocatedUnfairLock(initialState: [IndexActivity]())
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly,
                progress: { update in if update.phase == .complete { activities.withLock { $0.append(update.activity) } } })
            let gate = BatchLatch(), held = Task { await gate.pauseOnce() }
            if inFlight { await coordinator.gatePreparationForTesting(held) }
            else { await database.setResetFaultForTesting(.rollback) }
            await scheduler.request(rebuild: true)
            if inFlight { try await waitForPreparation(coordinator) }
            else { await scheduler.waitUntilIdle() }
            await scheduler.request(reconcile: true, scope: .everything)
            await gate.release()
            await scheduler.waitUntilIdle()
            XCTAssertEqual(activities.withLock { $0.last }, .rebuild)
            let resets = await database.committedResetCountForTesting
            XCTAssertEqual(resets, 1)
            held.cancel()
            await scheduler.stop()
        }
    }

    func testSingleAttemptResetKeepsOrdinaryUpdatesAndCommittedScope() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        try Data((line(1) + line(2)).utf8).write(to: file)
        let deferred = OSAllocatedUnfairLock(initialState: 0), covered = OSAllocatedUnfairLock(initialState: 0)
        let completions = CompletionRecorder()
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .everything, progress: { _ in }, clock: clock,
            didComplete: { activity, marks in await completions.receive(activity: activity, watermarks: marks) })
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(paths: [file.path], rebuild: true, scope: .everything,
            watermarks: ["ordinary": 9], streamRoots: ["ordinary": [root.path]], onRebuildReset: {},
            onRebuildDeferred: { deferred.withLock { $0 += 1 } }, automaticallyRetryReset: false,
            onOrdinaryWorkCompleted: { covered.withLock { $0 += 1 } })
        await scheduler.waitUntilIdle()
        let statistics = try await database.statistics(), scope = try await database.storedIndexScope()
        XCTAssertEqual(statistics.messageCount, 2)
        XCTAssertEqual(scope, .proseOnly, "ordinary fallback cannot infer another reset")
        XCTAssertEqual(deferred.withLock { $0 }, 1); XCTAssertEqual(covered.withLock { $0 }, 1)
        let entries = await completions.values
        XCTAssertEqual(entries.flatMap { $0.watermarks.values }, [9])
        let attempts = await database.resetAttemptCountForTesting
        XCTAssertEqual(attempts, 1)
        await clock.advance(by: .seconds(10)); await scheduler.waitUntilIdle()
        let after = await database.resetAttemptCountForTesting
        XCTAssertEqual(after, 1)
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testOrdinaryFailureAfterSingleResetStillHasFiveSecondRetry() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([]), clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        try Data((line(1) + line(2)).utf8).write(to: file)
        failures.replace(with: [file.lastPathComponent])
        let covered = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(paths: [file.path], rebuild: true, onRebuildReset: {}, onRebuildDeferred: {},
            automaticallyRetryReset: false, onOrdinaryWorkCompleted: { covered.withLock { $0 += 1 } })
        await scheduler.waitUntilIdle()
        XCTAssertEqual(covered.withLock { $0 }, 0)
        failures.replace(with: [])
        await clock.advance(by: .milliseconds(4_999)); await scheduler.waitUntilIdle()
        XCTAssertEqual(covered.withLock { $0 }, 0)
        await clock.advance(by: .milliseconds(1))
        try await waitForCondition { covered.withLock { $0 } == 1 }
        await scheduler.waitUntilIdle()
        let statistics = try await database.statistics(), resets = await database.resetAttemptCountForTesting
        XCTAssertEqual(statistics.messageCount, 2); XCTAssertEqual(resets, 1)
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testRunningResetRetryCannotConsumeFreshFullScanInputs() async throws {
        for fails in [false, true] {
            let root = try directory(), file = root.appendingPathComponent("session.jsonl"), counter = ReadCounter()
            try Data(line(1).utf8).write(to: file)
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), clock = TestClock<Duration>()
            let coordinator = IndexCoordinator(database: database,
                sources: [DiscoveryCountingSource(base: ClaudeCodeSource(roots: [root]), counter: counter)], clock: clock)
            await coordinator.indexAll(scope: .proseOnly)
            let before = counter.value, completions = CompletionRecorder(), safety = SafetyRecorder()
            let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock,
                didComplete: { activity, marks in await completions.receive(activity: activity, watermarks: marks) },
                didSatisfySafetyReconciliation: { await safety.receive() })
            await database.setResetFaultForTesting(.rollback)
            await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: {})
            await scheduler.waitUntilIdle()
            let gate = BatchLatch(), held = Task { await gate.pauseOnce() }
            await coordinator.gatePreparationForTesting(held)
            await clock.advance(by: .seconds(5)); try await waitForPreparation(coordinator)
            if fails { await database.setResetFaultForTesting(.rollback) }
            try Data((line(1) + line(2)).utf8).write(to: file)
            await scheduler.request(paths: [file.path], reconcile: true, satisfiesSafetyReconciliation: true,
                watermarks: ["fresh": 44], streamRoots: ["fresh": [root.path]])
            await gate.release(); await scheduler.waitUntilIdle()
            XCTAssertEqual(counter.value - before, fails ? 1 : 2)
            let entries = await completions.values, safetyCount = await safety.count
            XCTAssertEqual(entries.filter { $0.watermarks["fresh"] == 44 }.count, 1)
            XCTAssertEqual(safetyCount, 1)
            let count = try await database.statistics().messageCount
            XCTAssertEqual(count, 2)
            held.cancel(); await scheduler.stop(); try await clock.checkSuspension()
        }
    }

    func testWaitingResetFailureCannotParkIndependentPathlessScan() async throws {
        let root = try directory(), counter = ReadCounter()
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite")), clock = TestClock<Duration>()
        let coordinator = IndexCoordinator(database: database,
            sources: [DiscoveryCountingSource(base: ClaudeCodeSource(roots: [root]), counter: counter)], clock: clock)
        await coordinator.indexAll(scope: .proseOnly)
        let before = counter.value, completions = CompletionRecorder()
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly, progress: { _ in }, clock: clock,
            didComplete: { activity, marks in await completions.receive(activity: activity, watermarks: marks) })
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: {}, onRebuildDeferred: {})
        await scheduler.waitUntilIdle()
        await scheduler.request(reconcile: true, watermarks: ["scan": 71], streamRoots: ["scan": [root.path]])
        await scheduler.waitUntilIdle(); XCTAssertEqual(counter.value, before)
        await database.setResetFaultForTesting(.rollback); await clock.advance(by: .seconds(5))
        try await waitForCondition { counter.value == before + 1 }
        await scheduler.waitUntilIdle()
        let entries = await completions.values
        XCTAssertEqual(entries.filter { $0.watermarks["scan"] == 71 }.count, 1)
        let resets = await database.resetAttemptCountForTesting
        XCTAssertEqual(resets, 2)
        await scheduler.stop(); try await clock.checkSuspension()
    }

    func testNavigationReferenceRejectsReusedRowsAndMapsMessageIdentity() async throws {
        let root = try directory(), selected = root.appendingPathComponent("selected.jsonl")
        try Data((line(1) + line(2)).utf8).write(to: selected)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let oldRows = try await database.sessions(limit: 10)
        let old = try XCTUnwrap(oldRows.first)
        let messages = try await database.messages(sessionID: old.id)
        let captured = try await database.captureNavigationReference(sessionID: old.id, anchorMessageID: messages[1].id)
        let reference = try XCTUnwrap(captured)
        try await database.clearIndex()
        let other = root.appendingPathComponent("other.jsonl")
        try Data(line(9, project: "/tmp/Other").utf8).write(to: other)
        await coordinator.refresh(paths: [other.path], scope: .proseOnly)
        let wrong = try await database.session(id: old.id)
        XCTAssertEqual(wrong?.sourcePath, other.path)
        let absent = try await database.resolveNavigationReference(reference)
        XCTAssertNil(absent, "a reused numeric ID must not resolve to a different source")
        await coordinator.refresh(paths: [selected.path], scope: .proseOnly)
        let resolvedValue = try await database.resolveNavigationReference(reference)
        let resolved = try XCTUnwrap(resolvedValue)
        XCTAssertNotEqual(resolved.session.id, old.id)
        XCTAssertEqual(resolved.session.sourcePath, selected.path)
        let anchor = try XCTUnwrap(resolved.anchorMessageID)
        let hydrated = try await coordinator.hydrate(messageID: anchor)
        XCTAssertTrue(hydrated.sections.prose.contains("2"))
        try Data((line(1) + line(3)).utf8).write(to: selected)
        await coordinator.refresh(paths: [selected.path], scope: .proseOnly)
        let removedValue = try await database.resolveNavigationReference(reference)
        let removed = try XCTUnwrap(removedValue)
        XCTAssertNil(removed.anchorMessageID, "the old source offset must not select a different external UUID")
    }

    func testDiscoveryWrapperForwardsDurableTimestampContext() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        let prefix = line(1)
        let suffix = "{\"type\":\"user\",\"uuid\":\"second\",\"sessionId\":\"session\",\"message\":{\"content\":\"context\"}}\n"
        try Data((prefix + suffix).utf8).write(to: file)
        let source = DiscoveryCountingSource(base: ClaudeCodeSource(roots: [root]), counter: ReadCounter())
        let discovered = try XCTUnwrap(try source.discover().first)
        let context = SourceReadContext(sessionID: "session", fallbackTimestampMilliseconds: 123, lastValidTimestampMilliseconds: 456)
        var timestamps: [Int64] = []
        for try await record in source.records(in: discovered, from: Int64(prefix.utf8.count), through: nil, initialContext: context) {
            if case .message(let message) = record { timestamps.append(message.timestampMilliseconds) }
        }
        XCTAssertEqual(timestamps, [456], "the compatibility bridge would reread the prefix's different timestamp")
    }

    private func waitForCondition(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(try await condition()) {
            guard ContinuousClock.now < deadline else { throw BatchLatchError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testDistinctScopeDemandStillAppliesAfterResetDeferral() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .everything, progress: { _ in })
        let deferred = OSAllocatedUnfairLock(initialState: 0), committed = OSAllocatedUnfairLock(initialState: 0)
        await database.setResetFaultForTesting(.rollback)
        await scheduler.request(rebuild: true, onRebuildReset: { committed.withLock { $0 += 1 } },
            onRebuildDeferred: { deferred.withLock { $0 += 1 } }, automaticallyRetryReset: false)
        await scheduler.waitUntilIdle()
        await scheduler.request(reconcile: true, scope: .proseAndToolInvocations)
        await scheduler.waitUntilIdle()
        let scope = try await database.storedIndexScope()
        XCTAssertEqual(scope, .proseAndToolInvocations)
        XCTAssertEqual(deferred.withLock { $0 }, 1)
        XCTAssertEqual(committed.withLock { $0 }, 0, "independent scope change cannot acknowledge returned reset ownership")
        await scheduler.stop()
    }

    func testRecoveryFilenameClassificationMatchesDiscoveryWithoutDiskReads() {
        XCTAssertTrue(TraceFileIO.isSessionTranscript(URL(fileURLWithPath: "/deleted/session.jsonl"), agent: .claudeCode))
        XCTAssertTrue(TraceFileIO.isSessionTranscript(URL(fileURLWithPath: "/deleted/rollout-example.jsonl"), agent: .codex))
        XCTAssertTrue(TraceFileIO.isSessionTranscript(URL(fileURLWithPath: "/deleted/chats/session-example.json"), agent: .gemini))
        XCTAssertFalse(TraceFileIO.isSessionTranscript(URL(fileURLWithPath: "/watched/diagnostics.json"), agent: .claudeCode))
        XCTAssertFalse(TraceFileIO.isSessionTranscript(URL(fileURLWithPath: "/watched/index.sqlite-wal"), agent: .codex))
        XCTAssertFalse(TraceFileIO.isSessionTranscript(URL(fileURLWithPath: "/watched/session_index.jsonl"), agent: .codex))
    }

    func testResolvedReleaseTimeoutNamesItsPathAndLabel() async throws {
        let path = "/tmp/trace-never-released-\(UUID())"
        do {
            try await TraceTestHooks.waitForRelease(path: path, timeoutMilliseconds: 1, label: "owned-test-gate")
            XCTFail("missing release must time out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(path))
            XCTAssertTrue(error.localizedDescription.contains("owned-test-gate"))
        }
    }

    private func waitForPreparation(_ coordinator: IndexCoordinator) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await coordinator.preparationWaitingForTesting) {
            guard ContinuousClock.now < deadline else { throw BatchLatchError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testCancelledBeforePreparationCannotAnnounceOrClearIndex() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let latch = BatchLatch(), held = Task { await latch.pauseOnce() }
        await coordinator.gatePreparationForTesting(held)
        let recorder = ProgressRecorder()
        let run = Task { await coordinator.indexAllResult(scope: .everything, rebuild: true) { recorder.receive($0) } }
        try await waitForPreparation(coordinator)
        XCTAssertNil(recorder.initial, "there must be no data-bearing notification before index preparation")
        run.cancel()
        await latch.release()
        let terminal = await run.value
        XCTAssertEqual(terminal.phase, .cancelled)
        XCTAssertEqual(recorder.initial?.phase, .cancelled)
        XCTAssertFalse(terminal.indexChanged)
        let statistics = try await database.statistics()
        let scope = try await database.storedIndexScope()
        XCTAssertEqual(statistics.messageCount, 1)
        XCTAssertEqual(scope, .proseOnly)
    }

    func testSchedulerDropsSupersededPassBeforeItsFirstProgress() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let latch = BatchLatch(), held = Task { await latch.pauseOnce() }
        await coordinator.gatePreparationForTesting(held)
        let runs = RunRecorder()
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly,
            progress: { await runs.receive($0) })
        await scheduler.request(reconcile: true)
        try await waitForPreparation(coordinator)
        await scheduler.request(rebuild: true)
        await latch.release()
        await scheduler.waitUntilIdle()
        let phases = await runs.terminalPhases
        let activities = await runs.terminalActivities
        XCTAssertEqual(phases, [.complete])
        XCTAssertEqual(activities, [.rebuild])
        let count = try await database.statistics().messageCount
        XCTAssertEqual(count, 1)
        await scheduler.stop()
    }

    func testGeneralDiagnosticEpisodesDeduplicateAndResetByOperation() throws {
        let episodes = IndexFailureEpisodes()
        let error = DatabaseError(resultCode: .SQLITE_FULL, message: "private-full-message",
            sql: "INSERT INTO private_full_sql VALUES (?)", arguments: ["private-full-argument"],
            publicStatementArguments: true)
        for _ in 0..<500 { episodes.record(error, operation: "Index source") }
        XCTAssertEqual(episodes.recordedForTesting.count, 1)
        XCTAssertEqual(episodes.recordedForTesting.first?.1.primary, ResultCode.SQLITE_FULL.rawValue)
        episodes.record(error, operation: "Discovery")
        XCTAssertEqual(episodes.recordedForTesting.count, 2)
        XCTAssertEqual(IndexFailureDiagnostic.safeDescription(error, fallback: "safe"), "safe")
        XCTAssertEqual(episodes.recordedForTesting.count, 2, "presentation conversion must not log")
        episodes.succeeded("Index source")
        episodes.record(error, operation: "Index source")
        episodes.record(error, operation: "Discovery")
        XCTAssertEqual(episodes.recordedForTesting.count, 3)
        let replacement = IndexFailureEpisodes()
        replacement.record(error, operation: "Index source")
        XCTAssertEqual(replacement.recordedForTesting.count, 1)
    }

    func testCoordinatorGeneralFailureEpisodeResetsAfterSuccessfulPass() async throws {
        let root = try directory()
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let error = DatabaseError(resultCode: .SQLITE_BUSY, message: "private-scope-message",
            sql: "SELECT 'private-scope-sql'", arguments: ["private-scope-argument"], publicStatementArguments: true)
        for _ in 0..<2 {
            await database.failScopeReadOnceForTesting(error)
            let result = await coordinator.indexAllResult(scope: .proseOnly)
            XCTAssertEqual(result.error, "Could not update the index. Try again.")
        }
        let repeated = await coordinator.failureDiagnosticsForTesting
        XCTAssertEqual(repeated.count, 1)
        await coordinator.indexAll(scope: .proseOnly)
        await database.failScopeReadOnceForTesting(error)
        await coordinator.indexAll(scope: .proseOnly)
        let recovered = await coordinator.failureDiagnosticsForTesting
        XCTAssertEqual(recovered.count, 2)
        XCTAssertEqual(recovered.map { $0.1.primary }, [ResultCode.SQLITE_BUSY.rawValue, ResultCode.SQLITE_BUSY.rawValue])
    }
    #endif

    private func directory() throws -> URL {
        // Codex metadata lives beside its sessions root. Own that parent too,
        // rather than discovering metadata in the shared system temp directory.
        let namespace = (try TraceTestHooks.fixtureRoot(for: "TRACE_TEST_FIXTURE_ROOT")).appendingPathComponent("TraceRegressionNamespace-\(UUID())")
        let url = namespace.appendingPathComponent("TraceRegression-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: namespace) }
        return url
    }

    private func line(_ id: Int, project: String = "/tmp/TraceExample") -> String {
        "{\"type\":\"user\",\"uuid\":\"\(id)\",\"sessionId\":\"session\",\"cwd\":\"\(project)\",\"timestamp\":\"2026-09-14T10:00:00Z\",\"message\":{\"content\":\"searchable message \(id)\"}}\n"
    }

    func testScopedReconciliationDeletesOnlyFilesBelowAffectedDirectory() async throws {
        let root = try directory()
        let firstDirectory = root.appendingPathComponent("first")
        let secondDirectory = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        let first = firstDirectory.appendingPathComponent("first.jsonl")
        let second = secondDirectory.appendingPathComponent("second.jsonl")
        try Data(line(1).utf8).write(to: first)
        try Data(line(2).utf8).write(to: second)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: firstDirectory)

        let terminal = await coordinator.reconcile(
            paths: [firstDirectory.path], scope: .proseOnly, activity: .subtreeRecovery
        )

        XCTAssertEqual(terminal.activity, .subtreeRecovery)
        let statistics = try await database.statistics()
        let secondState = try await database.sourceState(agent: .claudeCode, path: second.path)
        XCTAssertEqual(statistics.sourceFileCount, 1)
        XCTAssertNotNil(secondState)
    }

    func testAncestorSymlinkRefreshUsesCanonicalContainment() async throws {
        let parent = try directory()
        let realParent = parent.appendingPathComponent("real")
        let realRoot = realParent.appendingPathComponent("sessions")
        let aliasParent = parent.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: aliasParent.path, withDestinationPath: realParent.lastPathComponent
        )
        let configuredRoot = aliasParent.appendingPathComponent("sessions")
        let file = realRoot.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [configuredRoot])]
        )
        await coordinator.indexAll(scope: .proseOnly)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()
        await coordinator.refresh(
            paths: [configuredRoot.appendingPathComponent("session.jsonl").path],
            scope: .proseOnly
        )

        let search = try await database.search(query: "message 2")
        XCTAssertEqual(search.results.count, 1)
    }

    func testPrivateVarConfiguredRootKeepsDatabaseIdentityDuringIndexing() async throws {
        let physicalRoot = try directory()
        guard physicalRoot.path.hasPrefix("/var/") else {
            throw XCTSkip("temporary directory is not exposed through the /private/var alias")
        }
        let configuredRoot = URL(fileURLWithPath: "/private" + physicalRoot.path)
        let file = physicalRoot.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: physicalRoot.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [configuredRoot])

        let result = await IndexCoordinator(database: database, sources: [source])
            .indexAllResult(scope: .proseOnly)

        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.indexedFiles, 1)
        let search = try await database.search(query: "searchable")
        let health = try await database.sourceHealth()
        XCTAssertEqual(search.results.count, 1)
        XCTAssertEqual(health.first?.rootPath, configuredRoot.path)
    }

    func testEquivalentClaudeRootsAreDeduplicatedWithDefaultPreferred() throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("target")
        let alias = parent.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: alias.path, withDestinationPath: target.lastPathComponent
        )

        let source = ClaudeCodeSource(roots: [target, alias, target])

        XCTAssertEqual(source.roots.count, 1)
        XCTAssertTrue(source.roots[0].isDefault)
        XCTAssertEqual(source.roots[0].url.path, target.path)
    }

    func testTrustedWholeFileDigestSkipsParsingIdenticalAtomicReplacement() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let content = Data(line(1).utf8)
        try content.write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let counter = ReadCounter()
        let coordinator = IndexCoordinator(
            database: database,
            sources: [CountingSource(base: ClaudeCodeSource(roots: [root]), counter: counter)]
        )
        await coordinator.indexAll(scope: .proseOnly)
        try content.write(to: file, options: .atomic)

        await coordinator.refresh(paths: [file.path], scope: .proseOnly)

        XCTAssertEqual(counter.value, 1)
        let statistics = try await database.statistics()
        XCTAssertEqual(statistics.messageCount, 1)
    }

    func testRootReconciliationRemovesFilesFromDetachedRoot() async throws {
        let directory = try directory()
        let removedRoot = directory.appendingPathComponent("removed")
        let retainedRoot = directory.appendingPathComponent("retained")
        try FileManager.default.createDirectory(at: removedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: retainedRoot, withIntermediateDirectories: true)
        let removedFile = removedRoot.appendingPathComponent("removed.jsonl")
        let retainedFile = retainedRoot.appendingPathComponent("retained.jsonl")
        try Data(line(1).utf8).write(to: removedFile)
        try Data(line(2).utf8).write(to: retainedFile)
        let database = try IndexDatabase(url: directory.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(
            database: database,
            sources: [ClaudeCodeSource(roots: [removedRoot, retainedRoot])]
        ).indexAll(scope: .proseOnly)

        let retainedSource = ClaudeCodeSource(roots: [retainedRoot])
        _ = try await database.synchronizeConfiguredRoots(retainedSource.roots)
        await IndexCoordinator(
            database: database, sources: [retainedSource]
        ).reconcile(
            paths: [removedRoot.path, retainedRoot.path], scope: .proseOnly,
            activity: .rootRecovery
        )

        let removedState = try await database.sourceState(agent: .claudeCode, path: removedFile.path)
        let retainedState = try await database.sourceState(agent: .claudeCode, path: retainedFile.path)
        XCTAssertNil(removedState)
        XCTAssertNotNil(retainedState)
    }

    func testConcurrentPassesSerializeAndUnchangedFilesAreNotParsed() async throws {
        let root = try directory()
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let counter = ReadCounter()
        let source = CountingSource(base: ClaudeCodeSource(roots: [root]), counter: counter)
        let coordinator = IndexCoordinator(database: database, sources: [source])
        async let first: Void = coordinator.indexAll(scope: .proseOnly)
        async let second: Void = coordinator.indexAll(scope: .proseOnly)
        _ = await (first, second)
        XCTAssertEqual(counter.value, 1)
        let count = try await database.statistics().messageCount
        XCTAssertEqual(count, 1)
    }

    func testProjectSessionsUseSessionIDToBreakActivityTies() async throws {
        let root = try directory()
        for name in ["alpha", "beta"] {
            let row = """
            {"type":"user","uuid":"\(name)-message","sessionId":"\(name)","cwd":"/tmp/TraceExample","timestamp":"2026-09-14T10:00:00Z","message":{"content":"\(name)"}}
            """
            try Data((row + "\n").utf8).write(
                to: root.appendingPathComponent("\(name).jsonl")
            )
        }
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(
            database: database,
            sources: [ClaudeCodeSource(roots: [root])]
        ).indexAll(scope: .proseOnly)

        let sessions = try await database.sessions(projectCanonicalKey: "/tmp/traceexample")
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(
            Set(sessions.map(\.lastActivityMilliseconds)).count, 1,
            "the fixture must exercise the session-ID tie-break"
        )
        XCTAssertEqual(sessions.map(\.id), sessions.map(\.id).sorted(by: >))
    }

    func testFiniteReaderDefersAppendsAndPartialLine() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let cursor = try JSONLineCursor(url: file, from: 0)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line(2) + "{\"type\":").utf8))
        try handle.close()
        XCTAssertNotNil(try cursor.next())
        XCTAssertNil(try cursor.next(), "a continuously growing file must not extend the captured pass")
        let next = try JSONLineCursor(url: file, from: cursor.checkpoint)
        XCTAssertNotNil(try next.next())
        XCTAssertNil(try next.next())
        XCTAssertEqual(next.checkpoint, Int64((line(1) + line(2)).utf8.count))
    }

    func testCancellationCommitsCheckpointAndResumesWithoutDuplicates() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data((0..<600).map { line($0) }.joined().utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let latch = BatchLatch()
        let run = Task {
            await coordinator.indexAll(scope: .proseOnly) { progress in
                if progress.phase == .indexing && progress.currentFileBytes > 0 { await latch.pauseOnce() }
            }
        }
        try await latch.waitForPause()
        let liveProjects = try await database.projects()
        XCTAssertEqual(liveProjects.count, 1, "committed projects must be readable before the pass completes")
        XCTAssertEqual(liveProjects.first?.displayName, "TraceExample")
        run.cancel()
        await latch.release()
        await run.value
        let state = try await database.sourceState(agent: .claudeCode, path: file.path)
        let checkpoint = try XCTUnwrap(state?.scannedBytes)
        XCTAssertEqual(state?.lastValidTimestampMilliseconds, 1_789_380_000_000)
        XCTAssertGreaterThan(checkpoint, 0)
        XCTAssertLessThan(checkpoint, Int64(try Data(contentsOf: file).count))
        let before = try await database.statistics().messageCount
        XCTAssertGreaterThan(before, 0)
        XCTAssertLessThan(before, 600)
        await coordinator.indexAll(scope: .proseOnly)
        let after = try await database.statistics().messageCount
        XCTAssertEqual(after, 600)
        let sessions = try await database.sessions()
        let messages = try await database.messages(sessionID: try XCTUnwrap(sessions.first?.id))
        XCTAssertEqual(Set(messages.map(\.id)).count, 600)
    }

    func testCancelledTimestampOnlyBatchCommitsContextWithItsByteBoundary() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let timestamp: Int64 = 1_700_006_399_000
        var data = Data()
        for index in 0..<250 {
            data.append(Data("{\"type\":\"unknown_metadata\",\"timestamp\":\(timestamp - 249 + Int64(index))}\n".utf8))
        }
        let boundary = Int64(data.count)
        data.append(Data("{\"type\":\"unknown_metadata\",\"timestamp\":\"invalid\"}\n{\"type\":\"user\",\"uuid\":\"undated\",\"sessionId\":\"session\",\"message\":{\"content\":\"undated\"}}\n".utf8))
        try data.write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let source = ClaudeCodeSource(roots: [root])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let latch = BatchLatch()
        let run = Task {
            await coordinator.indexAll(scope: .proseOnly) { progress in
                if progress.phase == .indexing && progress.currentFileBytes > 0 { await latch.pauseOnce() }
            }
        }
        try await latch.waitForPause()
        run.cancel()
        await latch.release()
        await run.value
        let state = try await database.sourceState(agent: .claudeCode, path: file.path)
        XCTAssertEqual(state?.scannedBytes, boundary)
        XCTAssertEqual(state?.lastValidTimestampMilliseconds, timestamp)
        let reopened = try IndexDatabase(url: url)
        await IndexCoordinator(database: reopened, sources: [source]).indexAll(scope: .proseOnly)
        let sessions = try await reopened.sessions()
        let messages = try await reopened.messages(sessionID: try XCTUnwrap(sessions.first?.id))
        XCTAssertEqual(messages.map(\.timestampMilliseconds), [timestamp])
    }

    func testSchedulerCoalescesEventsAndRebuildWaitsForCancellation() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data((0..<400).map { line($0) }.joined().utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        let latch = BatchLatch()
        let recorder = RunRecorder()
        let completions = CompletionRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { progress in
                await recorder.receive(progress)
                if progress.phase == .indexing && progress.currentFileBytes > 0 {
                    await latch.pauseOnce()
                }
            },
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            },
            didSatisfySafetyReconciliation: {
                try? await database.markSafetyReconciliationComplete()
            }
        )
        await scheduler.request(
            reconcile: true, activity: .safetyVerification, watermarks: ["volume": 1]
        )
        try await latch.waitForPause()
        for eventID in 2...30 {
            await scheduler.request(paths: [file.path], watermarks: ["volume": UInt64(eventID)])
        }
        await scheduler.request(
            rebuild: true, scope: .everything, watermarks: ["volume": 31]
        )
        await latch.release()
        await scheduler.waitUntilIdle()
        let phases = await recorder.terminalPhases
        XCTAssertEqual(phases, [.complete], "superseded cancellation must not escape the scheduler")
        let completed = await completions.values
        XCTAssertEqual(completed.count, 1, "the replacement full scan must absorb cancelled work")
        XCTAssertEqual(completed.first?.watermarks["volume"], 31)
        let terminalActivities = await recorder.terminalActivities
        XCTAssertEqual(terminalActivities, [.rebuild])
        let cancelledSafetyTimestamp = try await database.lastSafetyReconciliationMilliseconds()
        XCTAssertNil(cancelledSafetyTimestamp,
                     "a cancelled safety pass must not advance its timestamp")
        let count = try await database.statistics().messageCount
        XCTAssertEqual(count, 400)
        let scope = try await database.storedIndexScope()
        XCTAssertEqual(scope, .everything)
    }

    func testAdditiveMigrationAndRelaunchPreserveSearchAndIDs() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let initial = try IndexDatabase(url: url)
        await IndexCoordinator(database: initial, sources: [ClaudeCodeSource(roots: [root])]).indexAll(scope: .proseOnly)
        let original = try await initial.search(query: "searchable").results.map(\.id)
        // Recreate the previous schema without changing any content or FTS postings.
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "DROP TABLE session_failure")
            try db.execute(sql: "ALTER TABLE message DROP COLUMN section_flags")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v2-details'")
        }
        let reopened = try IndexDatabase(url: url)
        let counter = ReadCounter()
        await IndexCoordinator(database: reopened, sources: [CountingSource(base: ClaudeCodeSource(roots: [root]), counter: counter)]).indexAll(scope: .proseOnly)
        let results = try await reopened.search(query: "searchable").results.map(\.id)
        XCTAssertEqual(results, original)
        XCTAssertEqual(counter.value, 0)
    }

    func testVisibilityHandlesMixedMessagesAndCopy() {
        let visibility = TranscriptVisibility(tools: false, system: false, reasoning: false)
        let message = HydratedMessage(role: .assistant, sections: .init(prose: "Answer", toolInvocation: "Read", toolOutput: "Output", reasoning: "Reason"), toolName: "Read", hasError: false)
        XCTAssertEqual(visibility.text(message, expandedReasoning: true), "Answer")
        XCTAssertFalse(visibility.includes(role: .system))
        XCTAssertFalse(visibility.includes(role: .reasoning))
        XCTAssertFalse(visibility.includes(role: .toolResult))
        let all = TranscriptVisibility()
        XCTAssertFalse(all.text(message, expandedReasoning: false).contains("Reason"))
        XCTAssertTrue(all.text(message, expandedReasoning: true).contains("Reason"))

        let attachment = MessageSummary(
            id: 1, role: .user, timestampMilliseconds: 1, prefix: "", toolSummary: nil,
            characterCount: 0, hasError: false, sourcePath: "/tmp/source",
            sourceFormat: .claudeJSONL, locator: .byteRange(offset: 0, length: 1), sectionFlags: 8
        )
        let emptyError = MessageSummary(
            id: 2, role: .toolResult, timestampMilliseconds: 1, prefix: "", toolSummary: nil,
            characterCount: 0, hasError: true, sourcePath: "/tmp/source",
            sourceFormat: .claudeJSONL, locator: .byteRange(offset: 1, length: 1), sectionFlags: 0
        )
        XCTAssertTrue(visibility.includes(attachment))
        XCTAssertTrue(visibility.includes(emptyError), "error metadata must survive hidden tool content")
        let emptyAssistant = MessageSummary(
            id: 3, role: .assistant, timestampMilliseconds: 1, prefix: "", toolSummary: nil,
            characterCount: 0, hasError: false, sourcePath: "/tmp/source",
            sourceFormat: .claudeJSONL, locator: .byteRange(offset: 2, length: 1), sectionFlags: 0
        )
        let emptyReasoning = MessageSummary(
            id: 4, role: .reasoning, timestampMilliseconds: 1, prefix: "", toolSummary: nil,
            characterCount: 0, hasError: false, sourcePath: "/tmp/source",
            sourceFormat: .codexJSONL, locator: .byteRange(offset: 3, length: 1), sectionFlags: 0
        )
        XCTAssertFalse(all.includes(emptyAssistant))
        XCTAssertFalse(all.includes(emptyReasoning))
    }

    func testTranscriptSnapshotReusesUnchangedRowsAndReloadsAppendReplacementAndRename() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let sessions = try await database.sessions()
        let id = try XCTUnwrap(sessions.first?.id)
        let initial = try await database.transcriptSnapshot(sessionID: id)
        XCTAssertEqual(initial.messages?.count, initial.session?.messageCount)
        let unchanged = try await database.transcriptSnapshot(sessionID: id,
            knownSession: initial.session, knownMessageCount: initial.messages?.count)
        XCTAssertGreaterThan(unchanged.readRevision, initial.readRevision)
        XCTAssertNil(unchanged.messages, "unchanged refresh must not refetch the transcript")
        let writer = try FileHandle(forWritingTo: file)
        try writer.seekToEnd(); try writer.write(contentsOf: Data(line(2).utf8)); try writer.close()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let appended = try await database.transcriptSnapshot(sessionID: id,
            knownSession: initial.session, knownMessageCount: 1)
        XCTAssertGreaterThan(appended.readRevision, unchanged.readRevision)
        XCTAssertEqual(appended.messages?.count, 2)
        XCTAssertEqual(appended.session?.sourceGeneration, initial.session?.sourceGeneration)
        // Keep a larger row ID alive so replacement cannot accidentally reuse id.
        let otherFile = root.appendingPathComponent("other-session.jsonl")
        try Data(line(4).replacingOccurrences(of: "\"session\"", with: "\"other-session\"").utf8).write(to: otherFile)
        await coordinator.refresh(paths: [otherFile.path], scope: .proseOnly)
        try Data((line(1).replacingOccurrences(of: "searchable", with: "changed locator prefix") + line(3)).utf8).write(to: file, options: .atomic)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let replacementSessions = try await database.sessions()
        let replacementID = try XCTUnwrap(replacementSessions.first { $0.sourcePath == file.path }?.id)
        XCTAssertNotEqual(replacementID, id, "fixture must not rely on SQLite reusing a deleted row ID")
        let replaced = try await database.transcriptSnapshot(sessionID: replacementID,
            knownSession: appended.session, knownMessageCount: 2)
        XCTAssertEqual(replaced.messages?.count, 2, "same-count replacement must reload locators")
        XCTAssertNotEqual(replaced.session?.sourceGeneration, appended.session?.sourceGeneration)
        let renamed = root.appendingPathComponent("renamed.jsonl")
        try FileManager.default.moveItem(at: file, to: renamed)
        await coordinator.refresh(paths: [file.path, renamed.path], scope: .proseOnly)
        let movedSessions = try await database.sessions()
        let movedID = try XCTUnwrap(movedSessions.first { $0.sourcePath == renamed.path }?.id)
        let moved = try await database.transcriptSnapshot(sessionID: movedID,
            knownSession: replaced.session, knownMessageCount: 2)
        XCTAssertEqual(moved.session?.sourcePath, renamed.path)
        XCTAssertTrue(try XCTUnwrap(moved.messages).allSatisfy { $0.sourcePath == renamed.path })
        let missing = try await database.transcriptSnapshot(sessionID: Int64.max)
        XCTAssertGreaterThan(missing.readRevision, moved.readRevision)
        XCTAssertNil(missing.session)
        XCTAssertEqual(missing.messages?.count, 0)
    }

    func testSameIDAndSameCountReplacementReloadsGenerationAndLocators() async throws {
        let root = try directory(), file = root.appendingPathComponent("session.jsonl")
        let original = line(1) + line(2)
        try Data(original.utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let sessions = try await database.sessions()
        let id = try XCTUnwrap(sessions.first).id
        let initial = try await database.transcriptSnapshot(sessionID: id)
        try Data(original.replacingOccurrences(of: "searchable", with: "replacement with longer locators").utf8)
            .write(to: file, options: .atomic)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let current = try await database.transcriptSnapshot(sessionID: id)
        XCTAssertEqual(current.session?.id, initial.session?.id, "isolate the generation guard from the ID guard")
        XCTAssertEqual(current.session?.messageCount, initial.session?.messageCount)
        XCTAssertNotEqual(current.session?.sourceGeneration, initial.session?.sourceGeneration)
        expectNoDifference(initial.messages?.map(\.id), current.messages?.map(\.id))
        let refreshed = try await database.transcriptSnapshot(sessionID: id,
            knownSession: initial.session, knownMessageCount: initial.messages?.count)
        let rows = try XCTUnwrap(refreshed.messages, "same ID/count with a new generation must refetch locators")
        expectNoDifference(current.messages?.map(\.locator), rows.map(\.locator))
        XCTAssertNotEqual(rows.map(\.locator), initial.messages?.map(\.locator))
    }

    func testSourceGenerationChangesOnlyForReplacement() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let initialSessions = try await database.sessions()
        let initial = try XCTUnwrap(initialSessions.first)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let appendedSessions = try await database.sessions()
        let appended = try XCTUnwrap(appendedSessions.first)
        XCTAssertEqual(appended.id, initial.id)
        XCTAssertEqual(appended.sourceGeneration, initial.sourceGeneration)

        try Data(line(3).utf8).write(to: file, options: .atomic)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let replacedSessions = try await database.sessions()
        let replaced = try XCTUnwrap(replacedSessions.first)
        XCTAssertGreaterThan(replaced.sourceGeneration, appended.sourceGeneration)
    }

    func testInodeRenameKeepsSourceAndMessageIDsForBothPathOrders() async throws {
        for (originalName, renamedName) in [("a-session.jsonl", "z-session.jsonl"),
                                            ("z-session.jsonl", "a-session.jsonl")] {
            let root = try directory()
            let original = root.appendingPathComponent(originalName)
            let renamed = root.appendingPathComponent(renamedName)
            try Data(line(1).utf8).write(to: original)
            let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            await coordinator.indexAll(scope: .proseOnly)
            let initialState = try await database.sourceState(agent: .claudeCode, path: original.path)
            let sourceID = try XCTUnwrap(initialState?.id)
            let initialSearch = try await database.search(query: "searchable")
            let originalResult = try XCTUnwrap(initialSearch.results.first)

            try FileManager.default.moveItem(at: original, to: renamed)
            let recorder = ProgressRecorder()
            await coordinator.refresh(paths: [original.path, renamed.path], scope: .proseOnly) {
                recorder.receive($0)
            }
            let terminal = try XCTUnwrap(recorder.terminal)
            XCTAssertEqual(terminal.phase, .complete)
            XCTAssertTrue(terminal.indexChanged)
            XCTAssertGreaterThan(terminal.mutationRevision, 0)
            let oldState = try await database.sourceState(agent: .claudeCode, path: original.path)
            let newState = try await database.sourceState(agent: .claudeCode, path: renamed.path)
            XCTAssertNil(oldState)
            XCTAssertEqual(newState?.id, sourceID)
            let movedSearch = try await database.search(query: "searchable")
            let movedResult = try XCTUnwrap(movedSearch.results.first)
            XCTAssertEqual(movedResult.id, originalResult.id)
            XCTAssertEqual(movedResult.sourcePath, renamed.path)
            let hydrated = try await coordinator.hydrate(messageID: movedResult.id)
            XCTAssertTrue(hydrated.sections.prose.contains("searchable message 1"))
        }
    }

    func testCaseOnlyRenameKeepsSourceAndMessageIDs() async throws {
        let root = try directory()
        let original = root.appendingPathComponent("Session.jsonl")
        let renamed = root.appendingPathComponent("session.jsonl")
        let caseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames
        if caseSensitive != false { throw XCTSkip("Requires a case-insensitive volume") }
        try Data(line(1).utf8).write(to: original)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let oldState = try await database.sourceState(agent: .claudeCode, path: original.path)
        let oldID = try XCTUnwrap(oldState?.id)
        let oldResults = try await database.search(query: "searchable")
        let oldMessageID = try XCTUnwrap(oldResults.results.first?.id)

        try FileManager.default.moveItem(at: original, to: renamed)
        await coordinator.refresh(paths: [original.path, renamed.path], scope: .proseOnly)
        let missing = try await database.sourceState(agent: .claudeCode, path: original.path)
        let moved = try await database.sourceState(agent: .claudeCode, path: renamed.path)
        XCTAssertNil(missing)
        XCTAssertEqual(moved?.id, oldID)
        let results = try await database.search(query: "searchable")
        XCTAssertEqual(results.results.map(\.id), [oldMessageID])
        XCTAssertEqual(results.results.first?.sourcePath, renamed.path)
    }

    func testPlaceholderRecoveryMovesSameFormatInodeWithoutLosingIDs() async throws {
        let root = try directory()
        let original = root.appendingPathComponent("original.jsonl")
        let renamed = root.appendingPathComponent("renamed.jsonl")
        let usage = #"{"type":"assistant","uuid":"usage","sessionId":"session","cwd":"/tmp/TraceExample","timestamp":1700000000000,"message":{"id":"response","model":"claude-sonnet-5","content":"cost record","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data((line(1) + usage).utf8).write(to: original)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let indexedState = try await database.sourceState(agent: .claudeCode, path: original.path)
        let sourceID = try XCTUnwrap(indexedState?.id)
        let initialSearch = try await database.search(query: "searchable")
        let messageID = try XCTUnwrap(initialSearch.results.first?.id)
        let originalUsage = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertEqual(originalUsage.first?.inputTokens, 10)

        try FileManager.default.moveItem(at: original, to: renamed)
        let rootID = try await database.register(root: source.roots[0])
        try await database.recordSourceError(
            file: .init(agent: .claudeCode, root: root, url: renamed, format: .claudeJSONL),
            rootID: rootID, error: "synthetic error before recovery"
        )
        let placeholder = try await database.sourceState(agent: .claudeCode, path: renamed.path)
        XCTAssertTrue(try XCTUnwrap(placeholder).isPlaceholder)
        await coordinator.refresh(paths: [original.path, renamed.path], scope: .proseOnly)
        let recoveredState = try await database.sourceState(agent: .claudeCode, path: renamed.path)
        let recovered = try XCTUnwrap(recoveredState)
        XCTAssertEqual(recovered.id, sourceID)
        XCTAssertFalse(recovered.isPlaceholder)
        XCTAssertNil(recovered.lastError)
        let missing = try await database.sourceState(agent: .claudeCode, path: original.path)
        let recoveredSearch = try await database.search(query: "searchable")
        let failureCount = try await database.unresolvedSourceFailureCounts().fileFailures
        XCTAssertNil(missing)
        XCTAssertEqual(recoveredSearch.results.first?.id, messageID)
        XCTAssertEqual(failureCount, 0)
        let recoveredUsage = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertEqual(recoveredUsage.first?.inputTokens, 10)
    }

    func testPlaceholderPromotionIndexesNewFileWithoutContentReplacement() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("new.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root])
        let rootID = try await database.register(root: source.roots[0])
        try await database.recordSourceError(
            file: .init(agent: .claudeCode, root: root, url: file, format: .claudeJSONL),
            rootID: rootID, error: "synthetic transient error"
        )
        let placeholder = try await database.sourceState(agent: .claudeCode, path: file.path)
        let placeholderID = try XCTUnwrap(placeholder?.id)
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let indexedState = try await database.sourceState(agent: .claudeCode, path: file.path)
        let state = try XCTUnwrap(indexedState)
        XCTAssertEqual(state.id, placeholderID)
        XCTAssertFalse(state.isPlaceholder)
        XCTAssertEqual(state.contentGeneration, 0)
        XCTAssertNil(state.lastError)
        let search = try await database.search(query: "searchable")
        XCTAssertEqual(search.results.count, 1)
    }

    func testInodeRenameAcrossGeminiFormatsReindexesNewSource() async throws {
        let root = try directory()
        let chats = root.appendingPathComponent("project/chats")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        let original = chats.appendingPathComponent("session-switch.json")
        let renamed = chats.appendingPathComponent("session-switch.jsonl")
        let object: [String: Any] = ["sessionId": "switch", "messages": [[
            "id": "one", "type": "user", "timestamp": "2026-03-04T05:06:07Z", "content": "searchable switch"
        ]]]
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try data.write(to: original)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [GeminiSource(root: root)])
        await coordinator.indexAll(scope: .proseOnly)
        let originalState = try await database.sourceState(agent: .gemini, path: original.path)
        let oldID = try XCTUnwrap(originalState?.id)
        try FileManager.default.moveItem(at: original, to: renamed)
        await coordinator.refresh(paths: [original.path, renamed.path], scope: .proseOnly)
        let reindexedState = try await database.sourceState(agent: .gemini, path: renamed.path)
        let state = try XCTUnwrap(reindexedState)
        XCTAssertNotEqual(state.id, oldID)
        XCTAssertEqual(state.format, .geminiJSONL)
        let missing = try await database.sourceState(agent: .gemini, path: original.path)
        let search = try await database.search(query: "searchable")
        XCTAssertNil(missing)
        XCTAssertEqual(search.results.count, 1)
    }

    func testUnresolvedSourceErrorSurvivesQuietAndCancelledPasses() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(0).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let rootID = try await database.register(root: source.roots[0])
        let failedFile = root.appendingPathComponent("failed.jsonl")
        try await database.recordSourceError(
            file: .init(agent: .claudeCode, root: root, url: failedFile, format: .claudeJSONL),
            rootID: rootID, error: "synthetic unreadable file"
        )
        let quiet = ProgressRecorder()
        await coordinator.refresh(paths: [], scope: .proseOnly) { quiet.receive($0) }
        XCTAssertEqual(quiet.terminal?.phase, .complete)
        XCTAssertEqual(quiet.terminal?.unresolvedFailedFiles, 1)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((1..<601).map { line($0) }.joined().utf8))
        try handle.close()

        let latch = BatchLatch()
        let cancelled = ProgressRecorder()
        let run = Task {
            await coordinator.indexAll(scope: .proseOnly) { update in
                cancelled.receive(update)
                if update.phase == .indexing && update.currentFileBytes > 0 { await latch.pauseOnce() }
            }
        }
        try await latch.waitForPause()
        run.cancel()
        await latch.release()
        await run.value
        XCTAssertEqual(cancelled.terminal?.phase, .cancelled)
        XCTAssertEqual(cancelled.terminal?.unresolvedFailedFiles, 1)
        let unresolved = try await database.unresolvedSourceFailureCounts().fileFailures
        XCTAssertEqual(unresolved, 1)
    }

    func testSuccessfulQuietPassClearsAdapterHealthOnlyError() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "UPDATE adapter_health SET last_error='legacy error'")
            try db.execute(sql: "UPDATE source_file SET last_error=NULL")
        }
        let recordedError = try await database.sourceState(agent: .claudeCode, path: file.path)?.hadRecordedError
        XCTAssertEqual(recordedError, true)
        let unhealthy = try await database.sourceHealth()
        XCTAssertTrue(unhealthy.contains { $0.error != nil })
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let healthy = try await database.sourceHealth()
        let clearedError = try await database.sourceState(agent: .claudeCode, path: file.path)?.hadRecordedError
        XCTAssertEqual(clearedError, false)
        let clearedAgain = try await database.clearSourceError(agent: .claudeCode, path: file.path)
        XCTAssertFalse(healthy.contains { $0.error != nil })
        XCTAssertFalse(clearedAgain)
    }

    func testInitialPassIdentityPublicationRetainsStoredFailureCounts() async throws {
        let root = try directory()
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = MultiScopeFailureSource(root: root, isDefault: false,
            explicitFailures: [.init(path: root.appendingPathComponent("unreadable").path,
                                     message: "synthetic discovery failure")])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let failed = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(failed.unresolvedDiscoveryFailures, 1)
        let recorder = ProgressRecorder()
        await coordinator.indexAll(scope: .proseOnly) { recorder.receive($0) }
        XCTAssertEqual(recorder.initial?.phase, .discovering)
        XCTAssertEqual(recorder.initial?.unresolvedDiscoveryFailures, 1,
                       "announcing a replacement cannot briefly erase existing failure presentation")
    }

    func testQuietPassReportsDirtyRollupRepairWithoutIndexMutation() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { try $0.execute(sql: "UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty'") }
        let repaired = ProgressRecorder()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly) { repaired.receive($0) }
        XCTAssertEqual(repaired.terminal?.phase, .complete)
        XCTAssertEqual(repaired.terminal?.indexChanged, false)
        XCTAssertEqual(repaired.terminal?.rollupsChanged, true)
        let quiet = ProgressRecorder()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly) { quiet.receive($0) }
        XCTAssertEqual(quiet.terminal?.rollupsChanged, false)
    }

    func testRelevancePageMergeDropsRepeatedIDsAndPreservesCursor() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data((line(1) + line(2)).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            .indexAll(scope: .proseOnly)
        let ranked = try await database.search(query: "searchable", sort: .relevance)
        XCTAssertEqual(ranked.results.count, 2)
        let first = try XCTUnwrap(ranked.results.first)
        let second = try XCTUnwrap(ranked.results.last)
        let cursor = SearchCursor(rowID: second.id, rank: second.rank)
        let shiftedPage = SearchPage(results: [first, first, second], nextCursor: cursor)
        XCTAssertEqual(shiftedPage.uniqueResults(excluding: []).map(\.id), [first.id, second.id],
                       "reset pages must also drop duplicate IDs")
        let unique = shiftedPage.uniqueResults(excluding: [first.id])
        XCTAssertEqual(unique.map(\.id), [second.id])
        expectNoDifference(cursor, shiftedPage.nextCursor)
        let duplicateOnly = SearchPage(results: [first, first], nextCursor: cursor)
        XCTAssertTrue(duplicateOnly.uniqueResults(excluding: [first.id]).isEmpty)
        expectNoDifference(cursor, duplicateOnly.nextCursor,
                       "deduplication must retain the cursor needed to advance")
    }

    func testRollupFailureLeavesSearchAvailableAndDirtyForRetry() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let usage = #"{"type":"assistant","uuid":"one","sessionId":"session","cwd":"/tmp/project","timestamp":1700000000000,"message":{"id":"response","model":"claude-sonnet-5","content":"searchable cost","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data(usage.utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_rollup BEFORE DELETE ON usage_daily BEGIN SELECT RAISE(ABORT, 'rollup unavailable'); END")
        }
        let appended = #"{"type":"assistant","uuid":"two","sessionId":"session","cwd":"/tmp/project","timestamp":1700000001000,"message":{"id":"response-two","model":"claude-sonnet-5","content":"more searchable cost","usage":{"input_tokens":4,"output_tokens":1}}}"# + "\n"
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(appended.utf8))
        try handle.close()
        let recorder = ProgressRecorder()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly) { recorder.receive($0) }
        XCTAssertEqual(recorder.terminal?.phase, .complete)
        XCTAssertEqual(recorder.terminal?.rollupError, "Could not update token totals.")
        let search = try await database.search(query: "searchable")
        XCTAssertEqual(search.results.count, 2)
        let dirty = try await raw.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_dirty'")
        }
        XCTAssertEqual(dirty, "1")
        try await raw.write { try $0.execute(sql: "DROP TRIGGER fail_rollup") }
        try await database.rebuildUsageRollupsIfDirty()
        let repaired = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertEqual(repaired.first?.inputTokens, 14)
    }

    #if DEBUG
    func testCoordinatorRollupErrorsAreSafeAndPrivateDiagnosticsResetAfterSuccess() async throws {
        let root = try directory(), file = root.appendingPathComponent("safe-rollup.jsonl")
        let row = #"{"type":"assistant","uuid":"one","sessionId":"safe","cwd":"/tmp/safe","timestamp":1700000000000,"message":{"id":"response","model":"claude-sonnet-5","content":"safe costs","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data(row.utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        let error = DatabaseError(resultCode: .SQLITE_BUSY, message: "private-rollup-message",
            sql: "DELETE FROM private_rollup_sql WHERE secret=?", arguments: ["private-rollup-argument"],
            publicStatementArguments: true)
        for _ in 0..<2 {
            try await raw.write { try $0.execute(sql: "UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty'") }
            await database.failRollupRebuildOnceForTesting(error)
            let recorder = ProgressRecorder()
            await coordinator.indexAll(scope: .proseOnly) { recorder.receive($0) }
            XCTAssertEqual(recorder.terminal?.rollupError, "Could not update token totals.")
            XCTAssertEqual(recorder.terminal?.phase, .complete)
        }
        let repeated = await database.rollupFailureLogCountForTesting
        XCTAssertEqual(repeated, 1)
        try await database.rebuildUsageRollupsIfDirty()
        try await raw.write { try $0.execute(sql: "UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty'") }
        await database.failRollupRebuildOnceForTesting(error)
        await coordinator.indexAll(scope: .proseOnly)
        let afterSuccess = await database.rollupFailureLogCountForTesting
        XCTAssertEqual(afterSuccess, 2)
        let diagnostics = await database.rollupFailureDiagnosticsForTesting
        XCTAssertEqual(diagnostics.map(\.primary), [ResultCode.SQLITE_BUSY.rawValue, ResultCode.SQLITE_BUSY.rawValue])
        let replacement = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await database.failRollupRebuildOnceForTesting(error)
        await replacement.indexAll(scope: .proseOnly)
        let replacementLogs = await database.rollupFailureLogCountForTesting
        XCTAssertEqual(replacementLogs, 2, "same-database handoff retains the active diagnostic episode")
    }

    #endif

    #if DEBUG
    func testGeneralIndexDatabaseFailureHasSafeProgressText() async throws {
        let root = try directory()
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await database.failScopeReadOnceForTesting(DatabaseError(resultCode: .SQLITE_BUSY,
            message: "private-status-message", sql: "SELECT 'private-status-sql'",
            arguments: ["private-status-argument"], publicStatementArguments: true))
        let result = await coordinator.indexAllResult(scope: .proseOnly, rebuild: true)
        XCTAssertEqual(result.phase, .failed)
        XCTAssertEqual(result.error, "Could not update the index. Try again.")
        XCTAssertFalse(result.indexChanged)
        XCTAssertFalse(result.error?.contains("private-") == true)
    }
    #endif

    func testTimezoneMarkerForcesRollupRebuildWithoutDirtyFlag() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let usage = #"{"type":"assistant","uuid":"one","sessionId":"session","cwd":"/tmp/project","timestamp":1700000000000,"message":{"id":"response","model":"claude-sonnet-5","content":"answer","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data(usage.utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])]).indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "CREATE TABLE timezone_rollup_audit(value INTEGER)")
            try db.execute(sql: "CREATE TRIGGER timezone_rollup AFTER DELETE ON usage_daily BEGIN INSERT INTO timezone_rollup_audit VALUES (1); END")
        }
        try await database.rebuildUsageRollupsIfDirty(timeZoneID: "Test/ZoneA")
        try await database.rebuildUsageRollupsIfDirty(timeZoneID: "Test/ZoneA")
        try await database.rebuildUsageRollupsIfDirty(timeZoneID: "Test/ZoneB")
        let (deletes, zone, dirty) = try await raw.read { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM timezone_rollup_audit"),
             try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_timezone'"),
             try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_dirty'"))
        }
        XCTAssertEqual(deletes, 2)
        XCTAssertEqual(zone, "Test/ZoneB")
        XCTAssertEqual(dirty, "0")
    }

    func testConcurrentDirtyRollupRequestsRebuildExactlyOnce() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let usage = #"{"type":"assistant","uuid":"one","sessionId":"session","cwd":"/tmp/project","timestamp":1700000000000,"message":{"id":"response","model":"claude-sonnet-5","content":"answer","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data(usage.utf8).write(to: file)
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            .indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "CREATE TABLE concurrent_rollup_audit(value INTEGER)")
            try db.execute(sql: """
                CREATE TRIGGER concurrent_rollup AFTER DELETE ON usage_daily
                BEGIN INSERT INTO concurrent_rollup_audit VALUES (1); END
                """)
            try db.execute(
                sql: "UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty'"
            )
        }

        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await database.rebuildUsageRollupsIfDirty(
                        timeZoneID: "Test/Concurrent"
                    )
                }
            }
            var results: [Bool] = []
            for try await result in group { results.append(result) }
            return results
        }

        XCTAssertEqual(results.filter { $0 }.count, 1)
        let (deletes, dirty, zone) = try await raw.read { db in
            (
                try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM concurrent_rollup_audit"
                ),
                try String.fetchOne(
                    db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_dirty'"
                ),
                try String.fetchOne(
                    db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_timezone'"
                )
            )
        }
        XCTAssertEqual(deletes, 1)
        XCTAssertEqual(dirty, "0")
        XCTAssertEqual(zone, "Test/Concurrent")
    }

    func testIndexFormatResetIsReportedAndBatchCheckpointsAreBounded() async throws {
        let root = try directory()
        let databaseURL = root.appendingPathComponent("index.sqlite")
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: databaseURL)
        try await database.saveEventCheckpoints(["volume": 44])
        XCTAssertFalse(database.contentWasResetOnOpen)
        await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            .indexAll(scope: .proseOnly)
        let beforeReset = try await database.statistics()
        XCTAssertEqual(beforeReset.messageCount, 1)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: "UPDATE trace_meta SET value='1' WHERE key='index_format_version'")
        }
        let reopened = try IndexDatabase(url: databaseURL)
        XCTAssertTrue(reopened.contentWasResetOnOpen)
        let resetCheckpoint = try await reopened.eventCheckpoint(volumeID: "volume")
        XCTAssertNil(resetCheckpoint)
        let afterReset = try await reopened.statistics()
        XCTAssertEqual(afterReset.messageCount, 0)
        let rootsAfterReset = try await raw.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM source_root") ?? -1
        }
        XCTAssertEqual(rootsAfterReset, 0, "the stable-root migration must discard old identities")
        let reopenedAgain = try IndexDatabase(url: databaseURL)
        XCTAssertFalse(reopenedAgain.contentWasResetOnOpen)

        try Data((0..<600).map { line($0) }.joined().utf8).write(to: file)
        try await raw.write { db in
            try db.execute(sql: "CREATE TABLE checkpoint_audit(value INTEGER)")
            try db.execute(sql: """
                CREATE TRIGGER checkpoint_updates AFTER UPDATE OF scanned_bytes ON source_file
                BEGIN INSERT INTO checkpoint_audit(value) VALUES (new.scanned_bytes); END
                """)
        }
        await IndexCoordinator(database: reopened, sources: [ClaudeCodeSource(roots: [root])])
            .indexAll(scope: .proseOnly)
        let updates = try await raw.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM checkpoint_audit") ?? 0 }
        XCTAssertLessThanOrEqual(updates, 4, "600 lines should commit three batch checkpoints plus final fingerprint state")
    }

    func testClearIndexAndV9MigrationInvalidateEventCheckpoints() async throws {
        let root = try directory()
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        try await database.saveEventCheckpoints(["volume": 101])
        try await database.clearIndex()
        let clearedCheckpoint = try await database.eventCheckpoint(volumeID: "volume")
        XCTAssertNil(clearedCheckpoint)

        try await database.saveEventCheckpoints(["volume": 202])
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v9-reset-fsevents-checkpoints'"
            )
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v10-scoped-discovery-errors'"
            )
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v11-remove-redundant-scan-error-index'"
            )
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v12-relative-discovery-scopes'"
            )
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v13-agent-source-identity'"
            )
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v14-supported-agent-rollups'"
            )
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v15-supported-agent-view'"
            )
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v16-temporary-supported-agent-view'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v17-codex-name-provenance'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v20-nested-root-reconciliation'")
            try db.execute(sql: "DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index'")
            try db.execute(sql: "DROP VIEW IF EXISTS supported_agent")
            try db.execute(sql: "DROP TABLE source_scan_error")
            try db.execute(sql: "UPDATE trace_meta SET value='8' WHERE key='schema_version'")
        }
        let migrated = try IndexDatabase(url: url)
        let migratedCheckpoint = try await migrated.eventCheckpoint(volumeID: "volume")
        XCTAssertNil(migratedCheckpoint)
        let schema = try await raw.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'")
        }
        XCTAssertEqual(schema, String(IndexDatabase.schemaVersion))
    }

    func testV13MigratesShippedV12SourceIdentityAndResetsDerivedContent() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("rollout-shared.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: url)
        let source = ClaudeCodeSource(roots: [root])
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        try await database.saveEventCheckpoints(["volume": 303])
        let originalIDs = try await database.search(query: "searchable").results.map(\.id)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys=OFF")
            try db.inTransaction {
                // Recreate the source_file table exactly as shipped in v12. Its
                // migration remains recorded, so only v13 may repair its identity.
                try rollbackV20NestedReconciliation(in: db)
                try db.execute(sql: """
                    CREATE TABLE source_file_v12_shipped (
                        id INTEGER PRIMARY KEY,
                        root_id INTEGER NOT NULL REFERENCES source_root(id) ON DELETE CASCADE,
                        agent TEXT NOT NULL,
                        format TEXT NOT NULL,
                        path TEXT NOT NULL UNIQUE,
                        dev INTEGER NOT NULL,
                        inode INTEGER NOT NULL,
                        size INTEGER NOT NULL,
                        mtime_ns INTEGER NOT NULL,
                        scanned_bytes INTEGER NOT NULL DEFAULT 0,
                        head_hash BLOB NOT NULL,
                        head_length INTEGER NOT NULL,
                        adapter_version INTEGER NOT NULL DEFAULT 1,
                        last_error TEXT,
                        metadata_revision TEXT,
                        content_generation INTEGER NOT NULL DEFAULT 0,
                        content_session_id TEXT,
                        metadata_session_id TEXT,
                        is_placeholder INTEGER NOT NULL DEFAULT 0
                    );
                    INSERT INTO source_file_v12_shipped(
                        id, root_id, agent, format, path, dev, inode, size, mtime_ns,
                        scanned_bytes, head_hash, head_length, adapter_version, last_error,
                        metadata_revision, content_generation, content_session_id,
                        metadata_session_id, is_placeholder
                    )
                    SELECT
                        id, root_id, agent, format, path, dev, inode, size, mtime_ns,
                        scanned_bytes, head_hash, head_length, adapter_version, last_error,
                        metadata_revision, content_generation, content_session_id,
                        metadata_session_id, is_placeholder
                    FROM source_file;
                    DROP TABLE source_file;
                    ALTER TABLE source_file_v12_shipped RENAME TO source_file;
                    CREATE INDEX idx_source_inode ON source_file(dev, inode);
                    CREATE INDEX idx_source_error ON source_file(id) WHERE last_error IS NOT NULL;
                    DELETE FROM grdb_migrations
                    WHERE identifier='trace-v13-agent-source-identity';
                    DELETE FROM grdb_migrations
                    WHERE identifier='trace-v14-supported-agent-rollups';
                    DELETE FROM grdb_migrations
                    WHERE identifier='trace-v15-supported-agent-view';
                    DELETE FROM grdb_migrations
                    WHERE identifier='trace-v16-temporary-supported-agent-view';
                    DELETE FROM grdb_migrations
                    WHERE identifier='trace-v17-codex-name-provenance';
                    DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index';
                    DROP VIEW IF EXISTS supported_agent;
                    UPDATE trace_meta SET value='5' WHERE key='index_format_version';
                    UPDATE trace_meta SET value='12' WHERE key='schema_version';
                    """)
                return .commit
            }
            try db.execute(sql: "PRAGMA foreign_keys=ON")
        }
        let shippedSchema = try await raw.read { db in
            try String.fetchOne(
                db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='source_file'"
            ) ?? ""
        }
        XCTAssertTrue(shippedSchema.contains("path TEXT NOT NULL UNIQUE"))
        XCTAssertFalse(shippedSchema.contains("UNIQUE(agent, path)"))

        let migrated = try IndexDatabase(url: url)

        XCTAssertTrue(migrated.contentWasResetOnOpen)
        let migratedCheckpoint = try await migrated.eventCheckpoint(volumeID: "volume")
        let migratedIDs = try await migrated.search(query: "searchable").results.map(\.id)
        XCTAssertNil(migratedCheckpoint)
        XCTAssertNotEqual(migratedIDs, originalIDs)
        XCTAssertTrue(migratedIDs.isEmpty)
        let schema = try await raw.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'")
        }
        XCTAssertEqual(schema, String(IndexDatabase.schemaVersion))
        let migratedSchema = try await raw.read { db in
            let sourceFileSQL = try String.fetchOne(
                db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='source_file'"
            ) ?? ""
            let foreignKeyViolations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
            return (sourceFileSQL, foreignKeyViolations)
        }
        XCTAssertTrue(migratedSchema.0.contains("UNIQUE(agent, path)"))
        XCTAssertEqual(migratedSchema.1, 0)

        let shared = [
            #"{"type":"session_meta","timestamp":1700000000000,"payload":{"id":"shared","cwd":"/tmp/shared"}}"#,
            #"{"type":"response_item","timestamp":1700000000001,"payload":{"type":"message","id":"user","role":"user","content":[{"type":"input_text","text":"shared path"}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(shared.utf8).write(to: file)
        let coordinator = IndexCoordinator(database: migrated, sources: [
            ClaudeCodeSource(roots: [root]), CodexSource(root: root),
        ])
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let migratedClaude = try await migrated.sourceState(
            agent: .claudeCode, path: file.path
        )
        let migratedCodex = try await migrated.sourceState(
            agent: .codex, path: file.path
        )
        let migratedStatistics = try await migrated.statistics()
        XCTAssertEqual(terminal.phase, .complete)
        XCTAssertNotNil(migratedClaude)
        XCTAssertNotNil(migratedCodex)
        XCTAssertEqual(migratedStatistics.sourceFileCount, 2)
        let reopenedAgain = try IndexDatabase(url: url)
        XCTAssertFalse(reopenedAgain.contentWasResetOnOpen)
    }

    func testV14InvalidatesOnlyDerivedUsageRollups() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: url)
        await IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        ).indexAll(scope: .proseOnly)
        let originalStatistics = try await database.statistics()
        XCTAssertEqual(originalStatistics.messageCount, 1)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            let projectID = try XCTUnwrap(Int64.fetchOne(
                db, sql: "SELECT id FROM project LIMIT 1"
            ))
            try db.execute(sql: """
                INSERT INTO usage_daily(
                    day, project_id, model, is_sidechain, input_tokens,
                    output_tokens, cache_write_tokens, cache_read_tokens,
                    reasoning_tokens
                ) VALUES ('2026-09-22', ?, 'stale', 0, 1, 1, 0, 0, 0)
                """, arguments: [projectID])
            try rollbackV20NestedReconciliation(in: db)
            try db.execute(sql: """
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v14-supported-agent-rollups';
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v15-supported-agent-view';
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v16-temporary-supported-agent-view';
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v17-codex-name-provenance';
                    DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index';
                DROP VIEW IF EXISTS supported_agent;
                UPDATE trace_meta SET value='0' WHERE key='usage_rollups_dirty';
                UPDATE trace_meta SET value='13' WHERE key='schema_version';
                """)
        }

        let migrated = try IndexDatabase(url: url)
        let migratedStatistics = try await migrated.statistics()
        let state = try await migrated.sourceState(agent: .claudeCode, path: file.path)
        let migrationState = try await raw.read { db in
            let usageRows = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM usage_daily"
            ) ?? -1
            let dirty = try String.fetchOne(
                db, sql: "SELECT value FROM trace_meta WHERE key='usage_rollups_dirty'"
            )
            let schema = try String.fetchOne(
                db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'"
            )
            return (usageRows, dirty, schema)
        }

        XCTAssertFalse(migrated.contentWasResetOnOpen)
        XCTAssertEqual(migratedStatistics.messageCount, 1)
        XCTAssertNotNil(state)
        XCTAssertEqual(migrationState.0, 0)
        XCTAssertEqual(migrationState.1, "1")
        XCTAssertEqual(migrationState.2, String(IndexDatabase.schemaVersion))
    }

    func testV15AndV16ReplaceSupportedAgentViewWithoutResettingContent() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: url)
        await IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        ).indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        let originalIDs = try await raw.read { db in
            (
                try Int64.fetchOne(db, sql: "SELECT id FROM session"),
                try Int64.fetchOne(db, sql: "SELECT id FROM message")
            )
        }
        try await raw.write { db in
            try rollbackV20NestedReconciliation(in: db)
            try db.execute(sql: """
                DROP VIEW IF EXISTS supported_agent;
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v15-supported-agent-view';
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v16-temporary-supported-agent-view';
                DELETE FROM grdb_migrations
                WHERE identifier='trace-v17-codex-name-provenance';
                    DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index';
                UPDATE trace_meta SET value='14' WHERE key='schema_version';
                """)
        }

        let migrated = try IndexDatabase(url: url)
        let migratedState = try await raw.read { db in
            let storedView = try String.fetchOne(
                db, sql: "SELECT name FROM main.sqlite_master WHERE type='view' AND name='supported_agent'"
            )
            let schema = try String.fetchOne(
                db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'"
            )
            let ids = (
                try Int64.fetchOne(db, sql: "SELECT id FROM session"),
                try Int64.fetchOne(db, sql: "SELECT id FROM message")
            )
            return (storedView, schema, ids)
        }

        XCTAssertFalse(migrated.contentWasResetOnOpen)
        XCTAssertEqual(migratedState.0, "supported_agent")
        XCTAssertEqual(migratedState.1, String(IndexDatabase.schemaVersion))
        XCTAssertEqual(migratedState.2.0, originalIDs.0)
        XCTAssertEqual(migratedState.2.1, originalIDs.1)
        let legacyAgents = try await raw.read {
            try String.fetchAll($0, sql: "SELECT agent FROM main.supported_agent")
        }
        XCTAssertTrue(legacyAgents.contains(AgentKind.claudeCode.rawValue))
        let statistics = try await migrated.statistics()
        XCTAssertEqual(statistics.messageCount, 1)
    }

    func testV17RestoresStoredViewForAlreadyAppliedEarlyV16() async throws {
        let root = try directory()
        let url = root.appendingPathComponent("index.sqlite")
        _ = try IndexDatabase(url: url)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "DROP VIEW main.supported_agent")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v17-codex-name-provenance'")
            try rollbackV20NestedReconciliation(in: db)
            try db.execute(sql: "DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index'")
            try db.execute(sql: "UPDATE trace_meta SET value='16' WHERE key='schema_version'")
        }
        _ = try IndexDatabase(url: url)
        let recovered = try await raw.read { db in
            let agent = try String.fetchOne(db, sql: "SELECT agent FROM main.supported_agent LIMIT 1")
            let schema = try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'")
            return (agent, schema)
        }
        XCTAssertNotNil(recovered.0)
        XCTAssertEqual(recovered.1, String(IndexDatabase.schemaVersion))
    }

    func testV16ReplacesStaleV15AgentListOnExistingDatabase() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let initial = try IndexDatabase(url: url)
        await IndexCoordinator(
            database: initial, sources: [ClaudeCodeSource(roots: [root])]
        ).indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: url.path)
        let originalIDs = try await raw.write { db -> (Int64, Int64) in
            let sessionID = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM session"))
            let messageID = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM message"))
            try db.execute(sql: "UPDATE source_root SET agent='codex'")
            try db.execute(sql: "UPDATE source_file SET agent='codex'")
            try db.execute(sql: "UPDATE session SET agent='codex'")
            try db.execute(sql: "DROP VIEW supported_agent")
            try db.execute(sql: "CREATE VIEW supported_agent(agent) AS SELECT 'claude_code'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v16-temporary-supported-agent-view'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v17-codex-name-provenance'")
            try rollbackV20NestedReconciliation(in: db)
            try db.execute(sql: "DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index'")
            try db.execute(sql: "UPDATE trace_meta SET value='15' WHERE key='schema_version'")
            return (sessionID, messageID)
        }

        let reopened = try IndexDatabase(url: url)
        let statistics = try await reopened.statistics()
        let sessions = try await reopened.sessions()
        let search = try await reopened.search(query: "searchable")
        let persisted = try await raw.read { db in
            (
                try String.fetchOne(db, sql: "SELECT name FROM main.sqlite_master WHERE type='view' AND name='supported_agent'"),
                try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'"),
                try Int64.fetchOne(db, sql: "SELECT id FROM session"),
                try Int64.fetchOne(db, sql: "SELECT id FROM message")
            )
        }
        XCTAssertEqual(statistics.sessionCount, 1)
        XCTAssertEqual(sessions.first?.agent, .codex)
        XCTAssertEqual(search.results.count, 1)
        XCTAssertEqual(persisted.0, "supported_agent")
        XCTAssertEqual(persisted.1, String(IndexDatabase.schemaVersion))
        XCTAssertEqual(persisted.2, originalIDs.0)
        XCTAssertEqual(persisted.3, originalIDs.1)
    }

    func testV15ImmediateChecksAllowPreexistingOrphan() async throws {
        let root = try directory()
        let url = root.appendingPathComponent("index.sqlite")
        _ = try IndexDatabase(url: url)
        let raw = try DatabaseQueue(path: url.path)
        try await raw.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA foreign_keys=OFF")
            try db.inTransaction {
                try rollbackV20NestedReconciliation(in: db)
                try db.execute(sql: """
                    INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                    VALUES (987654321, 'orphan', 'external tool', 0);
                    DROP VIEW IF EXISTS supported_agent;
                    DELETE FROM grdb_migrations WHERE identifier='trace-v15-supported-agent-view';
                    DELETE FROM grdb_migrations WHERE identifier='trace-v16-temporary-supported-agent-view';
                    DELETE FROM grdb_migrations WHERE identifier='trace-v17-codex-name-provenance';
                    DROP TABLE source_move_alias; ALTER TABLE fsevents_checkpoint DROP COLUMN epoch; DELETE FROM grdb_migrations WHERE identifier='trace-v19-navigation-moves-and-checkpoint-epochs'; DELETE FROM grdb_migrations WHERE identifier='trace-v18-timestamps-and-usage-session-index';
                    UPDATE trace_meta SET value='14' WHERE key='schema_version';
                    """)
                return .commit
            }
            try db.execute(sql: "PRAGMA foreign_keys=ON")
        }

        let upgraded = try IndexDatabase(url: url)
        XCTAssertFalse(upgraded.contentWasResetOnOpen)
        let persisted = try await raw.read { db in
            (
                try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'"),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM source_scan_error WHERE root_id=987654321")
            )
        }
        XCTAssertEqual(persisted.0, String(IndexDatabase.schemaVersion))
        XCTAssertEqual(persisted.1, 1)
    }

    func testConfiguredRootSynchronizationPurgesRemovedRootImmediately() async throws {
        let parent = try directory()
        let retained = parent.appendingPathComponent("retained")
        let removed = parent.appendingPathComponent("removed")
        try FileManager.default.createDirectory(at: retained, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        let retainedUsage = #"{"type":"assistant","uuid":"retained-usage","sessionId":"session","cwd":"/tmp/Retained","timestamp":1700000000000,"message":{"id":"retained-response","model":"claude-sonnet-5","content":"retained usage","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        let removedUsage = #"{"type":"assistant","uuid":"removed-usage","sessionId":"session","cwd":"/tmp/Removed","timestamp":1700000000000,"message":{"id":"removed-response","model":"claude-sonnet-5","content":"removed usage","usage":{"input_tokens":20,"output_tokens":4}}}"# + "\n"
        try Data((line(1, project: "/tmp/Retained") + retainedUsage).utf8)
            .write(to: retained.appendingPathComponent("retained.jsonl"))
        try Data((line(2, project: "/tmp/Removed") + removedUsage).utf8)
            .write(to: removed.appendingPathComponent("removed.jsonl"))
        let url = parent.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let source = ClaudeCodeSource(roots: [retained, removed])
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let initialStatistics = try await database.statistics()
        let initialProjects = try await database.projects()
        let initialSessions = try await database.sessions()
        let initialUsage = try await database.usage(
            fromDay: nil, throughDay: nil, includeSidechains: true
        )
        XCTAssertEqual(initialStatistics.sourceFileCount, 2)
        XCTAssertEqual(initialProjects.count, 2)
        XCTAssertEqual(initialSessions.count, 2)
        XCTAssertEqual(initialUsage.reduce(0) { $0 + $1.inputTokens }, 30)

        let changed = try await database.synchronizeConfiguredRoots([
            SourceRoot(agent: .claudeCode, url: retained)
        ])

        XCTAssertTrue(changed)
        _ = try await database.rebuildUsageRollupsIfDirty()
        let synchronizedStatistics = try await database.statistics()
        let synchronizedProjects = try await database.projects()
        let synchronizedSessions = try await database.sessions()
        let synchronizedUsage = try await database.usage(
            fromDay: nil, throughDay: nil, includeSidechains: true
        )
        let removedSearch = try await database.search(query: "message 2")
        let retainedSearch = try await database.search(query: "message 1")
        XCTAssertEqual(synchronizedStatistics.sourceFileCount, 1)
        XCTAssertEqual(synchronizedProjects.map(\.displayName), ["Retained"])
        XCTAssertEqual(synchronizedSessions.count, 1)
        XCTAssertEqual(synchronizedUsage.reduce(0) { $0 + $1.inputTokens }, 10)
        XCTAssertTrue(removedSearch.results.isEmpty)
        XCTAssertFalse(retainedSearch.results.isEmpty)
        let reopened = try IndexDatabase(url: url)
        let changedAfterReopen = try await reopened.synchronizeConfiguredRoots([
            SourceRoot(agent: .claudeCode, url: retained)
        ])
        let removedSearchAfterReopen = try await reopened.search(query: "message 2")
        XCTAssertFalse(changedAfterReopen)
        XCTAssertTrue(removedSearchAfterReopen.results.isEmpty)

        try await reopened.saveEventCheckpoints(["volume": 404])
        let readdedRootNeedsScan = try await reopened.synchronizeConfiguredRoots([
            SourceRoot(agent: .claudeCode, url: retained),
            SourceRoot(agent: .claudeCode, url: removed),
        ])
        let checkpointAfterReadding = try await reopened.eventCheckpoint(volumeID: "volume")
        XCTAssertTrue(readdedRootNeedsScan)
        XCTAssertNil(checkpointAfterReadding)
    }

    func testCheckpointOnlyRequestSkipsCoordinatorAndFailedWorkRetriesBeforeLaterWatermark() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        let progress = RunRecorder()
        let completions = CompletionRecorder()
        let clock = TestClock()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { await progress.receive($0) },
            clock: clock,
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            }
        )

        await scheduler.request(activity: .fileChanges, watermarks: ["volume": 1])
        await scheduler.waitUntilIdle()
        let checkpointOnlyPhases = await progress.terminalPhases
        let checkpointOnlyCompletions = await completions.values
        XCTAssertTrue(checkpointOnlyPhases.isEmpty)
        XCTAssertEqual(checkpointOnlyCompletions.last?.watermarks["volume"], 1)

        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_incremental_root BEFORE UPDATE OF is_default ON source_root
                BEGIN SELECT RAISE(ABORT, 'forced incremental failure'); END
                """)
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()
        await scheduler.request(
            paths: [file.path], reconciliationPaths: [root.path],
            rebuild: true, scope: .everything, watermarks: ["volume": 2]
        )
        await scheduler.waitUntilIdle()
        let failedPhases = await progress.terminalPhases
        let failedCompletions = await completions.values
        XCTAssertEqual(failedPhases.last, .failed)
        XCTAssertEqual(failedCompletions.last?.watermarks["volume"], 1)

        let retryFinished = expectation(description: "Scheduled retry reaches a terminal phase")
        await progress.observeNextTerminal(retryFinished)
        await clock.advance(by: .seconds(5))
        await fulfillment(of: [retryFinished], timeout: 5)
        await scheduler.waitUntilIdle()
        let automaticallyRetriedPhases = await progress.terminalPhases
        XCTAssertEqual(Array(automaticallyRetriedPhases.suffix(2)), [.failed, .failed])

        await scheduler.request(activity: .fileChanges, watermarks: ["volume": 3])
        await scheduler.waitUntilIdle()
        let secondFailurePhases = await progress.terminalPhases
        let secondFailureCompletions = await completions.values
        expectNoDifference(automaticallyRetriedPhases, secondFailurePhases,
                       "watermark-only work must not reactivate a dormant failure")
        XCTAssertEqual(secondFailureCompletions.last?.watermarks["volume"], 1)

        await clock.advance(by: .seconds(5))
        let phasesAfterSecondFailure = await progress.terminalPhases
        expectNoDifference(secondFailurePhases, phasesAfterSecondFailure,
                       "a retained batch must not hot-loop after a second failure")

        try await raw.write { try $0.execute(sql: "DROP TRIGGER fail_incremental_root") }
        await scheduler.request(
            reconcile: true, activity: .safetyVerification,
            watermarks: ["volume": 4]
        )
        await scheduler.waitUntilIdle()
        let retriedPhases = await progress.terminalPhases
        let retriedCompletions = await completions.values
        XCTAssertEqual(Array(retriedPhases.suffix(2)), [.failed, .complete])
        XCTAssertEqual(retriedCompletions.suffix(2).compactMap { $0.watermarks["volume"] }, [1, 4])
        XCTAssertEqual(retriedCompletions.last?.activity, .rebuild)
        let storedScope = try await database.storedIndexScope()
        XCTAssertEqual(storedScope, .everything)
        let retriedSearch = try await database.search(query: "message 2")
        XCTAssertFalse(retriedSearch.results.isEmpty)

        await scheduler.request(activity: .fileChanges, watermarks: ["volume": 5])
        await scheduler.waitUntilIdle()
        let clearedCompletions = await completions.values
        XCTAssertEqual(clearedCompletions.last?.watermarks["volume"], 5)
        let phasesAfterClearedRetry = await progress.terminalPhases
        XCTAssertEqual(phasesAfterClearedRetry, retriedPhases,
                       "successful retry must clear retained operation work")
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testSchedulerCompletesCheckpointForPassWithDurablyRecordedFileFailures() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let invocation = ReadCounter()
        let source = ThrowAfterIncrementalEOFSource(
            base: ClaudeCodeSource(roots: [root]), invocation: invocation
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()
        let terminal = ProgressRecorder()
        let progress = RunRecorder()
        let completions = CompletionRecorder()
        let clock = TestClock()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { update in
                terminal.receive(update)
                await progress.receive(update)
            },
            clock: clock,
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            }
        )

        let healthyRoot = root.deletingLastPathComponent().appendingPathComponent("healthy-root")
        await scheduler.request(
            paths: [file.path], activity: .safetyVerification,
            watermarks: ["failed-volume": 8, "healthy-volume": 9],
            streamRoots: [
                "failed-volume": [root.path],
                "healthy-volume": [healthyRoot.path],
            ]
        )
        await scheduler.waitUntilIdle()

        XCTAssertEqual(terminal.terminal?.phase, .complete)
        XCTAssertEqual(terminal.terminal?.failedFiles, 1)
        XCTAssertEqual(terminal.terminal?.unresolvedFailedFiles, 1)
        let retryFinished = expectation(description: "Failed-file retry reaches a terminal phase")
        await progress.observeNextTerminal(retryFinished)
        await clock.advance(by: .seconds(5))
        await fulfillment(of: [retryFinished], timeout: 5)
        await scheduler.waitUntilIdle()
        var values = await completions.values
        XCTAssertFalse(values.contains { $0.watermarks["failed-volume"] != nil },
                       "the failed stream watermark must remain blocked")
        XCTAssertEqual(values.first(where: { $0.activity == .safetyVerification })?
            .watermarks["healthy-volume"], 9,
        "a completed safety pass must report completion and checkpoint an unaffected volume")
        await scheduler.request(activity: .fileChanges, watermarks: ["later-volume": 10])
        await scheduler.waitUntilIdle()
        values = await completions.values
        XCTAssertEqual(values.last?.watermarks["later-volume"], 10,
                       "an unrelated stream must checkpoint independently")
        let invocationsBeforeStop = invocation.value
        await scheduler.stop()
        await scheduler.request(paths: [file.path], watermarks: ["volume": 9])
        await scheduler.waitUntilIdle()
        XCTAssertEqual(invocation.value, invocationsBeforeStop,
                       "stop must discard retained work and reject later requests")
        let completionsAfterStop = await completions.values
        XCTAssertEqual(completionsAfterStop.count, values.count)
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testCompletedSafetyPassAdvancesTimestampWithoutCheckpointingBlockedWatermark() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ThrowAfterIncrementalEOFSource(
            base: ClaudeCodeSource(roots: [root]), invocation: ReadCounter()
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()
        let completions = CompletionRecorder()
        let progress = ProgressRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { progress.receive($0) },
            retryDelay: .seconds(30),
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            },
            didSatisfySafetyReconciliation: {
                try? await database.markSafetyReconciliationComplete()
            }
        )

        await scheduler.request(
            paths: [file.path], activity: .safetyVerification,
            watermarks: ["failed-volume": 12],
            streamRoots: ["failed-volume": [root.path]]
        )
        await scheduler.waitUntilIdle()

        let values = await completions.values
        XCTAssertEqual(values.count, 1)
        XCTAssertTrue(values.allSatisfy { $0.watermarks.isEmpty })
        XCTAssertEqual(progress.terminal?.phase, .complete)
        XCTAssertEqual(progress.terminal?.activity, .safetyVerification)
        let completedSafetyTimestamp = try await database.lastSafetyReconciliationMilliseconds()
        XCTAssertNotNil(completedSafetyTimestamp)
        await scheduler.stop()
    }

    func testSafetyQualificationMergesIndependentlyFromPresentedActivity() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()

        let latch = BatchLatch()
        let runs = RunRecorder()
        let safety = SafetyRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { progress in
                await runs.receive(progress)
                if progress.phase == .indexing && progress.currentFileBytes > 0 {
                    await latch.pauseOnce()
                }
            },
            didSatisfySafetyReconciliation: { await safety.receive() }
        )

        await scheduler.request(paths: [file.path], activity: .fileChanges)
        try await latch.waitForPause()
        await scheduler.request(reconcile: true, activity: .initialBuild)
        await scheduler.request(
            reconciliationPaths: [root.path], activity: .rootRecovery
        )
        await latch.release()
        await scheduler.waitUntilIdle()

        let mergedActivities = await runs.terminalActivities
        let mergedSafetyCount = await safety.count
        XCTAssertEqual(mergedActivities, [.fileChanges, .rootRecovery])
        XCTAssertEqual(mergedSafetyCount, 1,
                       "merged initial-build work must satisfy safety bookkeeping")

        await scheduler.request(
            reconciliationPaths: [root.path], activity: .rootRecovery
        )
        await scheduler.waitUntilIdle()
        let standaloneSafetyCount = await safety.count
        XCTAssertEqual(standaloneSafetyCount, 1,
                       "standalone root recovery must not satisfy safety bookkeeping")
        await scheduler.stop()
    }

    func testFailedSafetyPassDoesNotAdvanceTimestamp() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let databaseURL = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: databaseURL)
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_safety_pass BEFORE UPDATE OF is_default ON source_root
                BEGIN SELECT RAISE(ABORT, 'forced safety failure'); END
                """)
        }
        let progress = ProgressRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { progress.receive($0) },
            retryDelay: .seconds(30),
            didSatisfySafetyReconciliation: {
                try? await database.markSafetyReconciliationComplete()
            }
        )

        await scheduler.request(reconcile: true, activity: .safetyVerification)
        await scheduler.waitUntilIdle()

        XCTAssertEqual(progress.terminal?.phase, .failed)
        let failedSafetyTimestamp = try await database.lastSafetyReconciliationMilliseconds()
        XCTAssertNil(failedSafetyTimestamp,
                     "a fatal safety pass must not advance its timestamp")
        await scheduler.stop()
    }

    func testClonedDirectoryDiscoversSessionsAndDefersCheckpointThroughFailure() async throws {
        let root = try directory()
        let cloned = root.appendingPathComponent("cloned")
        try FileManager.default.createDirectory(at: cloned, withIntermediateDirectories: true)
        let file = cloned.appendingPathComponent("cloned.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([file.lastPathComponent])
        let coordinator = IndexCoordinator(database: database, sources: [MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures)])
        let completions = CompletionRecorder()
        let scheduler = IndexScheduler(coordinator: coordinator, scope: .proseOnly,
            progress: { _ in }, retryDelay: .milliseconds(200), didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            })
        var changes = SourceChanges()
        changes.include(path: cloned.path, flags: UInt32(kFSEventStreamEventFlagItemIsDir
            | kFSEventStreamEventFlagItemCloned), eventID: 42, streamIdentifier: "volume", streamRoots: [root.path])
        await scheduler.request(paths: changes.paths, reconciliationPaths: changes.reconciliationPaths,
            activity: .subtreeRecovery, watermarks: changes.watermarks, streamRoots: changes.streamRoots)
        await scheduler.waitUntilIdle()
        let failed = await completions.values
        XCTAssertFalse(failed.contains { $0.watermarks["volume"] != nil })
        failures.replace(with: [])
        // The retained failed operation owns its checkpoint until its retry
        // reconciles successfully; fresh work does not release that coverage.
        for _ in 0..<100 {
            if await completions.values.contains(where: { $0.watermarks["volume"] == 42 }) { break }
            try await Task.sleep(for: .milliseconds(25))
            await scheduler.waitUntilIdle()
        }
        let sessions = try await database.sessions()
        let recovered = await completions.values
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(recovered.last?.watermarks["volume"], 42)
        await scheduler.stop()
    }

    func testWatermarkOnlyRequestAddsItsStreamRootToRetainedRecovery() async throws {
        let root = try directory()
        let firstDirectory = root.appendingPathComponent("first")
        let secondDirectory = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(
            at: firstDirectory, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: secondDirectory, withIntermediateDirectories: true
        )
        let first = firstDirectory.appendingPathComponent("first.jsonl")
        let second = secondDirectory.appendingPathComponent("second.jsonl")
        try Data(line(1).utf8).write(to: first)
        try Data(line(2).utf8).write(to: second)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let failures = MutableFailureSelection([first.lastPathComponent])
        let source = MutableSelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failures: failures
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let completions = CompletionRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { _ in }, retryDelay: .seconds(30),
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            }
        )

        await scheduler.request(
            paths: [first.path], watermarks: ["volume": 1],
            streamRoots: ["volume": [firstDirectory.path]]
        )
        await scheduler.waitUntilIdle()
        await scheduler.request(
            activity: .fileChanges, watermarks: ["volume": 2],
            streamRoots: ["volume": [secondDirectory.path]]
        )
        await scheduler.waitUntilIdle()
        failures.replace(with: [second.lastPathComponent])
        await scheduler.request(rebuild: true, scope: .everything)
        await scheduler.waitUntilIdle()

        let values = await completions.values
        XCTAssertFalse(values.contains { $0.watermarks["volume"] != nil },
                       "watermark-only coverage must remain attached to retained recovery")
        await scheduler.stop()
    }

    func testStreamRootSymlinkIsCanonicalizedFreshForEachRequest() async throws {
        let root = try directory()
        let firstDirectory = root.appendingPathComponent("first")
        let secondDirectory = root.appendingPathComponent("second")
        let streamRoot = root.appendingPathComponent("current")
        try FileManager.default.createDirectory(
            at: firstDirectory, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: secondDirectory, withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: streamRoot, withDestinationURL: firstDirectory
        )
        let failed = secondDirectory.appendingPathComponent("failed.jsonl")
        try Data(line(1).utf8).write(to: failed)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        try await database.setIndexScope(.proseOnly)
        let source = SelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failedName: failed.lastPathComponent
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let completions = CompletionRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { _ in }, retryDelay: .seconds(30),
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            }
        )

        await scheduler.request(
            activity: .fileChanges, watermarks: ["volume": 1],
            streamRoots: ["volume": [streamRoot.path]]
        )
        await scheduler.waitUntilIdle()
        try FileManager.default.removeItem(at: streamRoot)
        try FileManager.default.createSymbolicLink(
            at: streamRoot, withDestinationURL: secondDirectory
        )
        await scheduler.request(
            paths: [failed.path], watermarks: ["volume": 2],
            streamRoots: ["volume": [streamRoot.path]]
        )
        await scheduler.waitUntilIdle()

        let values = await completions.values
        XCTAssertEqual(values.compactMap { $0.watermarks["volume"] }, [1],
                       "retargeted symlink coverage must block the failed stream watermark")
        await scheduler.stop()
    }

    func testRebuildPreservesRetryStreamRoots() async throws {
        try await assertRebuildPreservesRetainedStreamRoots(parkDormant: false)
    }

    func testRebuildPreservesDormantStreamRoots() async throws {
        try await assertRebuildPreservesRetainedStreamRoots(parkDormant: true)
    }

    private func assertRebuildPreservesRetainedStreamRoots(parkDormant: Bool) async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ThrowAfterIncrementalEOFSource(
            base: ClaudeCodeSource(roots: [root]), invocation: ReadCounter()
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(2).utf8))
        try handle.close()
        let completions = CompletionRecorder()
        let progress = RunRecorder()
        let clock = TestClock()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { await progress.receive($0) },
            clock: clock,
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            }
        )

        await scheduler.request(
            paths: [file.path], watermarks: ["volume": 1],
            streamRoots: ["volume": [root.path]]
        )
        await scheduler.waitUntilIdle()
        if parkDormant {
            let retryFinished = expectation(description: "Retry finishes before checking dormant coverage")
            await progress.observeNextTerminal(retryFinished)
            await clock.advance(by: .seconds(5))
            await fulfillment(of: [retryFinished], timeout: 5)
            await scheduler.waitUntilIdle()
        }

        let unrelatedRoot = root.deletingLastPathComponent().appendingPathComponent("healthy")
        await scheduler.request(
            rebuild: true, scope: .everything,
            watermarks: ["volume": 2],
            streamRoots: ["volume": [unrelatedRoot.path]]
        )
        await scheduler.waitUntilIdle()

        let values = await completions.values
        XCTAssertFalse(values.contains { $0.watermarks["volume"] != nil },
                       "rebuild must retain the failed root's coverage mapping")
        await scheduler.stop()
        try await clock.checkSuspension()
    }

    func testFailedFileRecoveryDoesNotBlockLaterHealthyFile() async throws {
        let root = try directory()
        let bad = root.appendingPathComponent("bad.jsonl")
        let healthy = root.appendingPathComponent("healthy.jsonl")
        try Data(line(1).utf8).write(to: bad)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = SelectiveReadFailureSource(
            base: ClaudeCodeSource(roots: [root]), failedName: bad.lastPathComponent
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let completions = CompletionRecorder()
        let scheduler = IndexScheduler(
            coordinator: coordinator, scope: .proseOnly,
            progress: { _ in }, retryDelay: .seconds(30),
            didComplete: { activity, watermarks in
                await completions.receive(activity: activity, watermarks: watermarks)
            }
        )

        await scheduler.request(paths: [bad.path], watermarks: ["volume": 1])
        await scheduler.waitUntilIdle()
        try Data(line(2).utf8).write(to: healthy)
        await scheduler.request(paths: [healthy.path], watermarks: ["volume": 2])
        await scheduler.waitUntilIdle()

        let search = try await database.search(query: "message 2")
        let values = await completions.values
        XCTAssertFalse(search.results.isEmpty)
        XCTAssertTrue(values.compactMap { $0.watermarks["volume"] }.isEmpty,
                      "the failed volume must remain blocked while healthy work continues")
        await scheduler.stop()
    }

    func testUnreadableScopedDiscoveryPreservesIndexedFilesAndRecordsRootError() async throws {
        let root = try directory()
        let subtree = root.appendingPathComponent("subtree")
        try FileManager.default.createDirectory(at: subtree, withIntermediateDirectories: true)
        let file = subtree.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let databaseURL = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let source = ScopedDiscoveryFailureSource(
            base: ClaudeCodeSource(roots: [root]), invocation: ReadCounter()
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        let initial = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertEqual(initial.phase, .complete)
        let initialStatistics = try await database.statistics()
        XCTAssertEqual(initialStatistics.sourceFileCount, 1)

        try FileManager.default.removeItem(at: file)
        let reconciliation = await coordinator.reconcile(
            paths: [subtree.path], scope: .proseOnly, activity: .subtreeRecovery
        )

        XCTAssertEqual(reconciliation.phase, .complete)
        XCTAssertEqual(reconciliation.failedFiles, 1)
        let retainedStatistics = try await database.statistics()
        XCTAssertEqual(retainedStatistics.sourceFileCount, 1)
        let retained = try await database.search(query: "searchable")
        XCTAssertEqual(retained.results.count, 1)
        let health = try await database.sourceHealth()
        XCTAssertTrue(health.first?.error?.contains("synthetic unreadable scope") == true)
        let raw = try DatabaseQueue(path: databaseURL.path)
        let persistedScope = try await raw.read { db in
            try String.fetchOne(db, sql: "SELECT relative_scope FROM source_scan_error")
        }
        XCTAssertEqual(persistedScope, "subtree")
    }

    func testReconciliationChoosesDeterministicDiscoveryError() async throws {
        let root = try directory()
        let alpha = root.appendingPathComponent("alpha")
        let beta = root.appendingPathComponent("beta")
        try FileManager.default.createDirectory(at: alpha, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        try await database.setIndexScope(.proseOnly)
        let coordinator = IndexCoordinator(
            database: database, sources: [MultiScopeFailureSource(root: root)]
        )

        for _ in 0..<10 {
            let result = await coordinator.reconcile(
                paths: [beta.path, alpha.path], scope: .proseOnly,
                activity: .subtreeRecovery
            )
            XCTAssertEqual(result.error, "alpha failed")
        }
    }

    func testFirstSortedFileErrorOverridesEarlierDiscoveryError() async throws {
        let root = try directory()
        let alpha = root.appendingPathComponent("alpha.jsonl")
        let zeta = root.appendingPathComponent("zeta.jsonl")
        try Data(line(1).utf8).write(to: alpha)
        try Data(line(2).utf8).write(to: zeta)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = DiscoveryAndFileFailureSource(
            base: ClaudeCodeSource(roots: [root])
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])

        let result = await coordinator.indexAllResult(scope: .proseOnly)

        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.failedFiles, 3)
        XCTAssertEqual(result.error, "Malformed session record: alpha.jsonl failed")
    }

    func testSuccessfulSiblingScanDoesNotClearAnotherSubtreeError() async throws {
        let root = try directory()
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let sourceRoot = SourceRoot(agent: .claudeCode, url: root)
        let rootID = try await database.register(root: sourceRoot)
        let firstFailure = DiscoveryFailure(
            agent: .claudeCode, root: root, path: first.path, message: "first failed"
        )
        let secondFailure = DiscoveryFailure(
            agent: .claudeCode, root: root, path: second.path, message: "second failed"
        )
        try await database.replaceDiscoveryErrors([
            try discoveryReplacement(
                rootID: rootID, root: sourceRoot,
                scannedPath: first.path, failures: [firstFailure]
            ),
            try discoveryReplacement(
                rootID: rootID, root: sourceRoot,
                scannedPath: second.path, failures: [secondFailure]
            ),
        ])

        try await database.replaceDiscoveryErrors([try discoveryReplacement(
            rootID: rootID, root: sourceRoot, scannedPath: first.path, failures: []
        )])

        let recovery = try await database.unresolvedRecoveryWork()
        let failureCounts = try await database.unresolvedSourceFailureCounts()
        XCTAssertEqual(recovery.reconciliationPaths, [second.path])
        XCTAssertEqual(failureCounts, .init(fileFailures: 0, discoveryFailures: 1))
    }

    func testDiscoveryErrorReplacementsCommitAsOneTransaction() async throws {
        let parent = try directory()
        let first = parent.appendingPathComponent("first")
        let second = parent.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let firstRoot = SourceRoot(agent: .claudeCode, url: first)
        let secondRoot = SourceRoot(agent: .codex, url: second)
        let firstID = try await database.register(root: firstRoot)
        let secondID = try await database.register(root: secondRoot)
        try await database.replaceDiscoveryErrors([
            try discoveryReplacement(
                rootID: firstID, root: firstRoot, scannedPath: first.path,
                failures: [.init(
                    agent: .claudeCode, root: first, path: first.path, message: "first"
                )]
            ),
            try discoveryReplacement(
                rootID: secondID, root: secondRoot, scannedPath: second.path,
                failures: [.init(
                    agent: .codex, root: second, path: second.path, message: "second"
                )]
            ),
        ])
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_second_scan_update BEFORE UPDATE ON source_root
                WHEN old.id = \(secondID)
                BEGIN SELECT RAISE(ABORT, 'forced replacement failure'); END
                """)
        }

        do {
            try await database.replaceDiscoveryErrors([
                try discoveryReplacement(
                    rootID: firstID, root: firstRoot,
                    scannedPath: first.path, failures: []
                ),
                try discoveryReplacement(
                    rootID: secondID, root: secondRoot,
                    scannedPath: second.path, failures: []
                ),
            ])
            XCTFail("expected the second replacement to abort the transaction")
        } catch { }

        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(recovery.reconciliationPaths, [first.path, second.path],
                       "the first replacement must roll back with the second")
    }

    func testV4MigrationAddsSourceGenerationWithoutResettingContent() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let databaseURL = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: databaseURL)
        await IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
            .indexAll(scope: .proseOnly)
        let indexedSessions = try await database.sessions()
        let originalID = try XCTUnwrap(indexedSessions.first?.id)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: "DROP INDEX idx_usage_project")
            try db.execute(sql: "DROP INDEX idx_source_error")
            try db.execute(sql: "ALTER TABLE source_file DROP COLUMN is_placeholder")
            try db.execute(sql: "ALTER TABLE source_file DROP COLUMN content_session_id")
            try db.execute(sql: "ALTER TABLE source_file DROP COLUMN metadata_session_id")
            try db.execute(sql: "ALTER TABLE session DROP COLUMN error_revision")
            try db.execute(sql: "ALTER TABLE source_file DROP COLUMN content_generation")
            try db.execute(sql: "ALTER TABLE usage_observation DROP COLUMN project_id")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v4-source-generation'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v5-usage-project'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v6-checkpoint-context'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v7-source-placeholders'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v8-fsevents-checkpoints'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v9-reset-fsevents-checkpoints'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v10-scoped-discovery-errors'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v11-remove-redundant-scan-error-index'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v12-relative-discovery-scopes'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v20-nested-root-reconciliation'")
            try db.execute(sql: "DROP TABLE source_scan_error")
            try db.execute(sql: "DROP TABLE fsevents_checkpoint")
            try db.execute(sql: "UPDATE trace_meta SET value='3' WHERE key='schema_version'")
        }

        let migrated = try IndexDatabase(url: databaseURL)
        XCTAssertFalse(migrated.contentWasResetOnOpen)
        let migratedSessions = try await migrated.sessions()
        let migratedSession = try XCTUnwrap(migratedSessions.first)
        XCTAssertEqual(migratedSession.id, originalID)
        XCTAssertEqual(migratedSession.sourceGeneration, 0)
        let schema = try await raw.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM trace_meta WHERE key='schema_version'")
        }
        XCTAssertEqual(schema, String(IndexDatabase.schemaVersion))
    }

    func testV7MigrationBackfillsPlaceholdersWithoutChangingIndexedIDs() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let failed = root.appendingPathComponent("failed.jsonl")
        let url = root.appendingPathComponent("index.sqlite")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: url)
        let source = ClaudeCodeSource(roots: [root])
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        let sourceID = try await database.sourceState(agent: .claudeCode, path: file.path)?.id
        let page = try await database.search(query: "searchable")
        let messageID = page.results.first?.id
        let rootID = try await database.register(root: source.roots[0])
        try await database.recordSourceError(
            file: .init(agent: .claudeCode, root: root, url: failed, format: .claudeJSONL),
            rootID: rootID, error: "synthetic legacy placeholder"
        )
        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "ALTER TABLE source_file DROP COLUMN is_placeholder")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v7-source-placeholders'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v8-fsevents-checkpoints'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v9-reset-fsevents-checkpoints'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v10-scoped-discovery-errors'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v11-remove-redundant-scan-error-index'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v12-relative-discovery-scopes'")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='trace-v20-nested-root-reconciliation'")
            try db.execute(sql: "DROP TABLE source_scan_error")
            try db.execute(sql: "DROP TABLE fsevents_checkpoint")
            try db.execute(sql: "UPDATE trace_meta SET value='6' WHERE key='schema_version'")
        }
        let migrated = try IndexDatabase(url: url)
        XCTAssertFalse(migrated.contentWasResetOnOpen)
        let indexed = try await migrated.sourceState(agent: .claudeCode, path: file.path)
        let placeholder = try await migrated.sourceState(agent: .claudeCode, path: failed.path)
        let reopenedPage = try await migrated.search(query: "searchable")
        XCTAssertEqual(indexed?.id, sourceID)
        XCTAssertFalse(try XCTUnwrap(indexed).isPlaceholder)
        XCTAssertTrue(try XCTUnwrap(placeholder).isPlaceholder)
        XCTAssertEqual(reopenedPage.results.first?.id, messageID)
        let migrationIntegrity = try await raw.read { db in
            let sourceFileSQL = try String.fetchOne(
                db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='source_file'"
            ) ?? ""
            let foreignKeyViolations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
            return (sourceFileSQL, foreignKeyViolations)
        }
        XCTAssertTrue(migrationIntegrity.0.contains("UNIQUE(agent, path)"))
        XCTAssertEqual(migrationIntegrity.1, 0)
    }

    func testIncrementalRollupsSkipUnchangedPassAndRunAfterChangedInput() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let usageLine = #"{"type":"assistant","uuid":"one","sessionId":"session","cwd":"/tmp/project","timestamp":1700000000000,"message":{"id":"response","model":"claude-sonnet-5","content":"answer","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data(usageLine.utf8).write(to: file)
        let databaseURL = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: "CREATE TABLE rollup_audit(value INTEGER)")
            try db.execute(sql: """
                CREATE TRIGGER rollup_deletes AFTER DELETE ON usage_daily
                BEGIN INSERT INTO rollup_audit(value) VALUES (1); END
                """)
        }

        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let unchangedDeletes = try await raw.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM rollup_audit") }
        XCTAssertEqual(unchangedDeletes, 0)

        let noOpHandle = try FileHandle(forWritingTo: file)
        try noOpHandle.seekToEnd()
        try noOpHandle.write(contentsOf: Data("{}\n".utf8))
        try noOpHandle.close()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let noOpDeletes = try await raw.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM rollup_audit") }
        XCTAssertEqual(noOpDeletes, 0, "checkpoint-only appends must not rebuild usage rollups")

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let additionalUsage = #"{"type":"assistant","uuid":"two","sessionId":"session","cwd":"/tmp/project","timestamp":1700000001000,"message":{"id":"response-two","model":"claude-sonnet-5","content":"another answer","usage":{"input_tokens":4,"output_tokens":1}}}"# + "\n"
        try handle.write(contentsOf: Data(additionalUsage.utf8))
        try handle.close()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let changedDeletes = try await raw.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM rollup_audit") }
        XCTAssertEqual(changedDeletes, 1)
    }

    func testNoOpPassAndReopenRepairRollupsAfterDestructiveChanges() async throws {
        let root = try directory()
        var files: [URL] = []
        for (key, tokens) in [("a", 10), ("b", 20), ("c", 30)] {
            let file = root.appendingPathComponent("\(key).jsonl")
            let row = #"{"type":"assistant","uuid":"\#(key)","sessionId":"session-\#(key)","cwd":"/tmp/project","timestamp":1700000000000,"message":{"id":"response-\#(key)","model":"claude-sonnet-5","content":"answer","usage":{"input_tokens":\#(tokens),"output_tokens":1}}}"# + "\n"
            try Data(row.utf8).write(to: file)
            files.append(file)
        }
        let url = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: url)
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [root])])
        await coordinator.indexAll(scope: .proseOnly)

        let stateB = try await database.sourceState(agent: .claudeCode, path: files[1].path)
        let removedB = try XCTUnwrap(stateB)
        try await database.deleteSource(id: removedB.id)
        let empty = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertTrue(empty.isEmpty)
        await coordinator.refresh(paths: [files[0].path], scope: .proseOnly)
        let repaired = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertEqual(repaired.first?.inputTokens, 40)

        let stateC = try await database.sourceState(agent: .claudeCode, path: files[2].path)
        let removedC = try XCTUnwrap(stateC)
        try await database.deleteSource(id: removedC.id)
        let reopened = try IndexDatabase(url: url)
        try await reopened.rebuildUsageRollupsIfDirty()
        let onOpen = try await reopened.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertEqual(onOpen.first?.inputTokens, 10)

        let raw = try DatabaseQueue(path: url.path)
        try await raw.write { db in
            try db.execute(sql: "DELETE FROM trace_meta WHERE key='usage_rollups_dirty'")
            try db.execute(sql: "DELETE FROM usage_daily")
        }
        let legacyMarker = try IndexDatabase(url: url)
        try await legacyMarker.rebuildUsageRollupsIfDirty()
        let legacyRepair = try await legacyMarker.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        XCTAssertEqual(legacyRepair.first?.inputTokens, 10)
    }

    func testCommittedBatchRebuildsRollupsEvenWhenThePassLaterFails() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("session.jsonl")
        let initial = #"{"type":"assistant","uuid":"initial","sessionId":"session","cwd":"/tmp/project","timestamp":1700000000000,"message":{"id":"initial-response","model":"claude-sonnet-5","content":"initial","usage":{"input_tokens":10,"output_tokens":2}}}"# + "\n"
        try Data(initial.utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let invocation = ReadCounter()
        let source = ThrowAfterIncrementalEOFSource(
            base: ClaudeCodeSource(roots: [root]), invocation: invocation
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)

        let appended = (0..<300).map { index in
            #"{"type":"assistant","uuid":"append-#(index)","sessionId":"session","cwd":"/tmp/project","timestamp":1700000001000,"message":{"id":"append-response-#(index)","model":"claude-sonnet-5","content":"append","usage":{"input_tokens":1,"output_tokens":0}}}"#
        }.joined(separator: "\n") + "\n"
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(appended.utf8))
        try handle.close()
        let progress = IndexErrorRecorder()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly) { progress.receive($0) }
        XCTAssertNotNil(progress.error, "the synthetic source should fail after its committed batch")

        let rollups = try await database.usage(fromDay: nil, throughDay: nil, includeSidechains: true)
        let usage = try XCTUnwrap(rollups.first { $0.model == "claude-sonnet-5" })
        XCTAssertEqual(usage.inputTokens, 260, "the initial observation plus the committed 250-line batch must be aggregated")
    }

    func testQuietSnapshotCancellationPreservesPreviousIndexContents() async throws {
        let root = try directory()
        let project = root.appendingPathComponent("project")
        let chats = project.appendingPathComponent("chats")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        let file = chats.appendingPathComponent("session-snapshot.json")
        try Data(#"{"sessionId":"snapshot","messages":[{"id":"old","type":"user","timestamp":1700000000000,"content":"preserved phrase"}]}"#.utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(database: database, sources: [GeminiSource(root: root)])
            .indexAll(scope: .proseOnly)
        let initialResults = try await database.search(query: "preserved")
        XCTAssertEqual(initialResults.results.count, 1)

        try Data(#"{"sessionId":"snapshot","messages":[{"id":"new","type":"user","timestamp":1700000001000,"content":"replacement phrase"}]}"#.utf8)
            .write(to: file, options: .atomic)
        let gate = QuietSnapshotGate()
        let source = QuietSnapshotSource(root: root, file: file, gate: gate)
        let run = Task {
            await IndexCoordinator(database: database, sources: [source])
                .refresh(paths: [file.path], scope: .proseOnly)
        }
        try await gate.waitUntilPaused()
        run.cancel()
        await run.value

        let preservedResults = try await database.search(query: "preserved")
        let replacementResults = try await database.search(query: "replacement")
        XCTAssertEqual(preservedResults.results.count, 1)
        XCTAssertTrue(replacementResults.results.isEmpty)
    }

    func testSnapshotMutationDuringScanRetriesBeforeReplacement() async throws {
        let root = try directory()
        let project = root.appendingPathComponent("project")
        let chats = project.appendingPathComponent("chats")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        let file = chats.appendingPathComponent("session-snapshot.json")
        try Data(#"{"sessionId":"snapshot","messages":[{"id":"old","type":"user","content":"old version"}]}"#.utf8)
            .write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let invocation = ReadCounter()
        let finalDocument = Data(#"{"sessionId":"snapshot","messages":[{"id":"final","type":"user","content":"final version"}]}"#.utf8)
        let source = MutatingSnapshotSource(
            base: GeminiSource(root: root), file: file, replacement: finalDocument, invocation: invocation
        )
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)

        try Data(#"{"sessionId":"snapshot","messages":[{"id":"middle","type":"user","content":"middle version"}]}"#.utf8)
            .write(to: file, options: .atomic)
        let progress = IndexErrorRecorder()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly) { progress.receive($0) }
        XCTAssertNil(progress.error)
        let middleResults = try await database.search(query: "middle")
        let finalResults = try await database.search(query: "final")
        XCTAssertTrue(middleResults.results.isEmpty)
        XCTAssertEqual(finalResults.results.count, 1)
    }

    func testLegacyFailureScanMergesFailedMessageAndAbortedEvent() async throws {
        let root = try directory()
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/Codex")
        let databaseURL = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let source = CodexSource(root: fixtures)
        let coordinator = IndexCoordinator(database: database, sources: [source, source])
        await coordinator.indexAll(scope: .everything)
        let sessions = try await database.sessions()
        let session = try XCTUnwrap(sessions.first { $0.hadError })
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: "UPDATE message SET section_flags=NULL WHERE session_id=?", arguments: [session.id])
            try db.execute(sql: "DELETE FROM session_failure WHERE session_id=?", arguments: [session.id])
        }
        let failures = try await coordinator.failures(for: session)
        XCTAssertTrue(failures.contains { $0.kind == "failed tool" })
        XCTAssertTrue(failures.contains { $0.kind == "aborted" })
    }

    func testEverySearchScopeAndMissingLegacyErrorSource() async throws {
        let root = try directory()
        let sources = root.appendingPathComponent("Claude")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/Claude")
        try FileManager.default.copyItem(at: fixture, to: sources)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [sources])])
        for scope in IndexScope.allCases {
            await coordinator.indexAll(scope: scope)
            let prose = try await database.search(query: "resume")
            let invocation = try await database.search(query: "Read")
            let output = try await database.search(query: "missing")
            let reasoning = try await database.search(query: "Private chain")
            XCTAssertFalse(prose.results.isEmpty)
            XCTAssertEqual(invocation.results.isEmpty, scope == .proseOnly)
            XCTAssertEqual(output.results.isEmpty, scope != .everything)
            XCTAssertTrue(reasoning.results.isEmpty)
        }
        let allSessions = try await database.sessions()
        let session = try XCTUnwrap(allSessions.first)
        let raw = try DatabaseQueue(path: root.appendingPathComponent("index.sqlite").path)
        try await raw.write { try $0.execute(sql: "DELETE FROM session_failure") }
        let legacy = try await coordinator.failures(for: session)
        XCTAssertTrue(legacy.contains { $0.detail.contains("file missing") })
        try FileManager.default.removeItem(at: sources)
        do {
            _ = try await coordinator.failures(for: session)
            XCTFail("A missing source must report an explicit read error")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testDiscoveryDistinguishesMissingAndUnreadableRoots() throws {
        let missing = (try TraceTestHooks.fixtureRoot(for: "TRACE_TEST_FIXTURE_ROOT"))
            .appendingPathComponent("TraceMissing-\(UUID().uuidString)")
        XCTAssertTrue(try ClaudeCodeSource(roots: [missing]).discover().isEmpty)

        let invalid = URL(fileURLWithPath: "/dev/null/session-root")
        XCTAssertThrowsError(try ClaudeCodeSource(roots: [invalid]).discover()) { error in
            guard let sourceError = error as? SessionSourceError,
                  case .unreadableDirectory(let path, _) = sourceError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(path, invalid.path)
        }
    }

    func testScopedDiscoveryDoesNotTouchUnrelatedUnreadableRoot() throws {
        let healthy = try directory()
        let file = healthy.appendingPathComponent("healthy.jsonl")
        try Data(line(1).utf8).write(to: file)
        let inaccessible = URL(fileURLWithPath: "/dev/null/unrelated-root")
        let source = ClaudeCodeSource(roots: [healthy, inaccessible])

        let result = try source.discoverResult(scopedTo: [healthy.path])

        XCTAssertEqual(result.files.map(\.url.path), [file.path])
        XCTAssertTrue(result.failures.isEmpty)
    }

    func testSourceRootIdentitySurvivesDanglingSymlinkTarget() throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("mounted/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let root = SourceRoot(agent: .claudeCode, url: alias, isDefault: false)
        let identity = root.id
        let scanPath = root.scanURL.path

        try FileManager.default.removeItem(at: target.deletingLastPathComponent())

        XCTAssertEqual(root.id, identity)
        XCTAssertEqual(root.url.path, alias.path)
        XCTAssertEqual(root.scanURL.path, scanPath)
        XCTAssertEqual(
            TraceFileIO.canonicalPath(scanPath).comparisonKey,
            TraceFileIO.canonicalPath(target.path).comparisonKey
        )
    }

    func testUnmountedSymlinkRootPreservesIndexedContentAndCheckpoint() async throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("mounted/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: target.appendingPathComponent("session.jsonl"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [alias])
        await IndexCoordinator(database: database, sources: [source]).indexAll(scope: .proseOnly)
        try await database.saveEventCheckpoints(["volume": 77])
        let beforeUnmount = try await database.statistics()
        XCTAssertEqual(beforeUnmount.sourceFileCount, 1)

        try FileManager.default.removeItem(at: target.deletingLastPathComponent())
        let changed = try await database.synchronizeConfiguredRoots([
            SourceRoot(agent: .claudeCode, url: alias)
        ])

        XCTAssertFalse(changed)
        let afterUnmount = try await database.statistics()
        let checkpoint = try await database.eventCheckpoint(volumeID: "volume")
        XCTAssertEqual(afterUnmount.sourceFileCount, 1)
        XCTAssertEqual(checkpoint, 77)
    }

    func testDeletedRootDoesNotReuseCachedURLResourceValues() throws {
        let root = try directory()
        _ = try root.resourceValues(forKeys: [.isDirectoryKey])
        try FileManager.default.removeItem(at: root)

        let result = try ClaudeCodeSource(roots: [root]).discoverResult(scopedTo: nil)

        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(result.failures.first?.kind, .missingRoot)
        XCTAssertEqual(
            result.failures.first.map { TraceFileIO.canonicalPath($0.path).comparisonKey },
            TraceFileIO.canonicalPath(root.path).comparisonKey
        )
    }

    func testDiscoveryFailureNormalizationMapsDanglingConfiguredSymlink() throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("unmounted/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let failurePath = alias.appendingPathComponent("missing/child").path
        let root = SourceRoot(agent: .claudeCode, url: alias, isDefault: false)
        let failure = DiscoveryFailure(
            agent: .claudeCode, root: alias, path: failurePath, message: "unavailable"
        )

        let normalized = try XCTUnwrap(normalizedDiscoveryFailures([failure], for: root).first)

        XCTAssertEqual(normalized.failure.path, failurePath)
        XCTAssertEqual(
            normalized.scanPath.path,
            target.appendingPathComponent("missing/child").standardized.path
        )
        XCTAssertEqual(normalized.relativeScope.path, "missing/child")
    }

    func testRootPreflightUsesFrozenCaseSensitivityAfterVolumeBecomesUnavailable() throws {
        let configured = URL(fileURLWithPath: "/Volumes/CaseSensitive/TraceRoot")
        let root = SourceRoot(
            agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: configured, frozenCaseSensitive: true
        )
        let reResolvedOnBootVolume = TraceFileIO.CanonicalPath(
            path: configured.path,
            comparisonKey: configured.path.lowercased(),
            isCaseSensitive: false
        )

        XCTAssertEqual(
            root.scope(forScanPath: reResolvedOnBootVolume)?.relativeScope.path, ""
        )
        let discovery = try FrozenRootDiscoverySource(root: root).discoverResult(
            scopedTo: [configured.path]
        )
        let failure = try XCTUnwrap(discovery.failures.first)
        XCTAssertEqual(discovery.failures.count, 1)
        XCTAssertEqual(failure.kind, .missingRoot)
        let normalized = try XCTUnwrap(normalizedDiscoveryFailures([failure], for: root).first)
        XCTAssertEqual(normalized.relativeScope, root.rootScope.relativeScope)
        XCTAssertEqual(normalized.scanPath, root.scanPath)
    }

    func testDiscoveryFailurePersistsStableScopeAndRecoversCanonically() async throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("mounted/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let failurePath = alias.appendingPathComponent("missing/child").path
        let canonicalFailurePath = TraceFileIO.canonicalPath(failurePath).path
        XCTAssertNotEqual(canonicalFailurePath, failurePath)
        let databaseURL = parent.appendingPathComponent("index.sqlite")

        do {
            let database = try IndexDatabase(url: databaseURL)
            let source = MultiScopeFailureSource(
                root: alias, isDefault: false,
                explicitFailures: [.init(
                    path: failurePath, message: "aliased discovery failure"
                )]
            )
            let terminal = await IndexCoordinator(database: database, sources: [source])
                .indexAllResult(scope: .proseOnly)
            let recovery = try await database.unresolvedRecoveryWork()
            let raw = try DatabaseQueue(path: databaseURL.path)
            let storedScope = try await raw.read { db in
                try String.fetchOne(db, sql: "SELECT relative_scope FROM source_scan_error")
            }

            XCTAssertEqual(terminal.phase, .complete)
            XCTAssertEqual(terminal.failedFiles, 1)
            XCTAssertEqual(terminal.error, "aliased discovery failure")
            XCTAssertEqual(terminal.failedReconciliationPaths, [canonicalFailurePath])
            XCTAssertEqual(storedScope, "missing/child")
            XCTAssertEqual(recovery.reconciliationPaths, [canonicalFailurePath])
        }

        let reopened = try IndexDatabase(url: databaseURL)
        let durableRecovery = try await reopened.unresolvedRecoveryWork()
        XCTAssertEqual(durableRecovery.reconciliationPaths, [canonicalFailurePath])
    }

    func testFullScanClearsDiscoveryFailureAfterRootSymlinkIsRepointed() async throws {
        let parent = try directory()
        let firstTarget = parent.appendingPathComponent("first/source")
        let secondTarget = parent.appendingPathComponent("second/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: firstTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: firstTarget)
        let failurePath = alias.appendingPathComponent("missing/child").path
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let failing = MultiScopeFailureSource(
            root: alias, isDefault: false,
            explicitFailures: [.init(path: failurePath, message: "first target failed")]
        )
        let failingTerminal = await IndexCoordinator(database: database, sources: [failing])
            .indexAllResult(scope: .proseOnly)
        let beforeRepoint = try await database.unresolvedSourceFailureCounts()
        XCTAssertEqual(failingTerminal.failedFiles, 1)
        XCTAssertEqual(failingTerminal.error, "first target failed")
        XCTAssertEqual(beforeRepoint.discoveryFailures, 1)

        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: secondTarget)
        let healthy = MultiScopeFailureSource(
            root: alias, isDefault: false, explicitFailures: []
        )
        let terminal = await IndexCoordinator(database: database, sources: [healthy])
            .indexAllResult(scope: .proseOnly)

        XCTAssertEqual(terminal.phase, .complete)
        XCTAssertEqual(terminal.failedFiles, 0)
        XCTAssertEqual(terminal.unresolvedDiscoveryFailures, 0)
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(recovery.isEmpty)
    }

    func testReconciliationClearsDiscoveryFailureAfterRootSymlinkIsRepointed() async throws {
        let parent = try directory()
        let firstTarget = parent.appendingPathComponent("first/source")
        let secondTarget = parent.appendingPathComponent("second/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: firstTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: firstTarget)
        let failurePath = alias.appendingPathComponent("missing/child").path
        let databaseURL = parent.appendingPathComponent("index.sqlite")

        do {
            let database = try IndexDatabase(url: databaseURL)
            let failing = MultiScopeFailureSource(
                root: alias, isDefault: false,
                explicitFailures: [.init(path: failurePath, message: "first target failed")]
            )
            _ = await IndexCoordinator(database: database, sources: [failing])
                .indexAllResult(scope: .proseOnly)
        }

        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: secondTarget)
        let reopened = try IndexDatabase(url: databaseURL)
        let recovery = try await reopened.unresolvedRecoveryWork()
        let currentFailurePath = secondTarget.appendingPathComponent("missing/child").path
        XCTAssertEqual(recovery.reconciliationPaths, [currentFailurePath])

        let healthy = MultiScopeFailureSource(
            root: alias, isDefault: false, explicitFailures: []
        )
        let terminal = await IndexCoordinator(database: reopened, sources: [healthy]).reconcile(
            paths: recovery.reconciliationPaths, scope: .proseOnly, activity: .subtreeRecovery
        )

        XCTAssertEqual(terminal.phase, .complete)
        XCTAssertTrue(terminal.failedReconciliationPaths.isEmpty)
        let remaining = try await reopened.unresolvedRecoveryWork()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testSubtreeRecoveryPreservesContentWhenWholeAliasedRootIsUnavailable() async throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("mounted/source")
        let subtree = target.appendingPathComponent("project")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: subtree, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: subtree.appendingPathComponent("session.jsonl"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [alias])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let sourceRoot = try XCTUnwrap(source.roots.first)
        let rootID = try await database.register(root: sourceRoot)
        let failure = DiscoveryFailure(
            agent: .claudeCode, root: alias, path: alias.appendingPathComponent("project").path,
            message: "project unavailable"
        )
        try await database.replaceDiscoveryErrors([try discoveryReplacement(
            rootID: rootID, root: sourceRoot,
            scannedPath: failure.path, failures: [failure]
        )])
        let beforeUnmount = try await database.statistics()
        XCTAssertEqual(beforeUnmount.sourceFileCount, 1)

        try FileManager.default.removeItem(at: target.deletingLastPathComponent())
        let recovery = try await database.unresolvedRecoveryWork()
        let terminal = await coordinator.reconcile(
            paths: recovery.reconciliationPaths, scope: .proseOnly,
            activity: .subtreeRecovery
        )

        let afterUnmount = try await database.statistics()
        let search = try await database.search(query: "searchable")
        let remaining = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(terminal.failedFiles, 1)
        XCTAssertEqual(terminal.unresolvedDiscoveryFailures, 1)
        XCTAssertEqual(afterUnmount.sourceFileCount, 1)
        XCTAssertEqual(search.results.count, 1)
        XCTAssertEqual(remaining.reconciliationPaths, [target.path])
    }

    func testUnavailableRootAcrossTwoSubtreesRecordsOneFailureAndRetainsContent() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("mounted-root")
        let first = root.appendingPathComponent("a/session.jsonl")
        let second = root.appendingPathComponent("b/session.jsonl")
        try FileManager.default.createDirectory(
            at: first.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: second.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(line(1).utf8).write(to: first)
        try Data(line(2).utf8).write(to: second)
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        let beforeUnmount = try await database.statistics()
        XCTAssertEqual(beforeUnmount.sourceFileCount, 2)

        try FileManager.default.removeItem(at: root)
        let terminal = await coordinator.reconcile(
            paths: [
                root.appendingPathComponent("a").path,
                root.appendingPathComponent("b").path,
            ],
            scope: .proseOnly, activity: .subtreeRecovery
        )
        let counts = try await database.unresolvedSourceFailureCounts()
        let afterUnmount = try await database.statistics()
        let search = try await database.search(query: "searchable")

        XCTAssertEqual(terminal.failedFiles, 1)
        XCTAssertEqual(counts.discoveryFailures, 1)
        XCTAssertEqual(afterUnmount.sourceFileCount, 2)
        XCTAssertEqual(search.results.count, 2)
    }

    func testUnmatchedReconciliationPathCannotDeleteStoredContent() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("configured")
        let file = root.appendingPathComponent("session.jsonl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)

        _ = await coordinator.reconcile(
            paths: [parent.appendingPathComponent("unrelated").path],
            scope: .proseOnly, activity: .subtreeRecovery
        )
        let retained = try await database.sourceState(agent: .claudeCode, path: file.path)
        let search = try await database.search(query: "searchable")

        XCTAssertNotNil(retained)
        XCTAssertEqual(search.results.count, 1)
    }

    func testMissingDescendantUnderAvailableRootClearsErrorAndStaleContent() async throws {
        let root = try directory()
        let subtree = root.appendingPathComponent("project")
        let file = subtree.appendingPathComponent("session.jsonl")
        try FileManager.default.createDirectory(at: subtree, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = ClaudeCodeSource(roots: [root])
        let coordinator = IndexCoordinator(database: database, sources: [source])
        await coordinator.indexAll(scope: .proseOnly)
        let sourceRoot = try XCTUnwrap(source.roots.first)
        let rootID = try await database.register(root: sourceRoot)
        let failure = DiscoveryFailure(
            agent: .claudeCode, root: root, path: subtree.path, message: "project unavailable"
        )
        try await database.replaceDiscoveryErrors([try discoveryReplacement(
            rootID: rootID, root: sourceRoot,
            scannedPath: subtree.path, failures: [failure]
        )])

        try FileManager.default.removeItem(at: subtree)
        let recovery = try await database.unresolvedRecoveryWork()
        let terminal = await coordinator.reconcile(
            paths: recovery.reconciliationPaths, scope: .proseOnly,
            activity: .subtreeRecovery
        )
        let staleState = try await database.sourceState(agent: .claudeCode, path: file.path)
        let remaining = try await database.unresolvedRecoveryWork()

        XCTAssertEqual(terminal.failedFiles, 0)
        XCTAssertNil(staleState)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testConfiguredAliasRepointedInsideFrozenTargetStillUsesFrozenScope() throws {
        let parent = try directory()
        let target = parent.appendingPathComponent("target")
        let nested = target.appendingPathComponent("nested")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let root = SourceRoot(agent: .claudeCode, url: alias, isDefault: false)

        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nested)
        let failure = DiscoveryFailure(
            agent: .claudeCode, root: alias,
            path: alias.appendingPathComponent("missing/child").path,
            message: "unavailable"
        )
        let normalized = try XCTUnwrap(normalizedDiscoveryFailures([failure], for: root).first)

        XCTAssertEqual(
            normalized.scanPath.path,
            target.appendingPathComponent("missing/child").path
        )
        XCTAssertEqual(normalized.relativeScope.path, "missing/child")
    }

    func testOutOfRootDiscoveryFailureIsIgnored() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("root")
        let outside = parent.appendingPathComponent("outside/failure")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let source = MultiScopeFailureSource(
            root: root, isDefault: false,
            explicitFailures: [.init(path: outside.path, message: "outside")]
        )

        let terminal = await IndexCoordinator(database: database, sources: [source])
            .indexAllResult(scope: .proseOnly)
        let counts = try await database.unresolvedSourceFailureCounts()

        XCTAssertEqual(terminal.failedFiles, 0)
        XCTAssertNil(terminal.error)
        XCTAssertEqual(counts.discoveryFailures, 0)
    }

    func testAnchoredUnmappableDiscoveryFailurePreservesIndexedSubtree() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("root")
        let affected = root.appendingPathComponent("affected")
        let healthy = root.appendingPathComponent("healthy")
        try FileManager.default.createDirectory(at: affected, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: healthy, withIntermediateDirectories: true)
        let protectedFile = affected.appendingPathComponent("protected.jsonl")
        let removedFile = healthy.appendingPathComponent("removed.jsonl")
        try Data(line(1).utf8).write(to: protectedFile)
        try Data(line(2).utf8).write(to: removedFile)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        ).indexAll(scope: .proseOnly)
        let movedPath = parent.appendingPathComponent("moved-parent/affected").path
        let source = MultiScopeFailureSource(
            root: root, isDefault: false,
            explicitFailures: [.init(
                path: movedPath, message: "permission denied",
                requestedScopePath: affected.path
            )]
        )

        let result = await IndexCoordinator(database: database, sources: [source])
            .indexAllResult(scope: .proseOnly)
        let protectedState = try await database.sourceState(
            agent: .claudeCode, path: protectedFile.path
        )
        let removedState = try await database.sourceState(
            agent: .claudeCode, path: removedFile.path
        )
        let recovery = try await database.unresolvedRecoveryWork()

        XCTAssertEqual(result.failedFiles, 1)
        XCTAssertNotNil(protectedState)
        XCTAssertNil(removedState)
        XCTAssertEqual(recovery.reconciliationPaths, [affected.path])
    }

    func testRelativeFailureRecoversCurrentRootAfterSymlinkRepoint() async throws {
        let parent = try directory()
        let firstTarget = parent.appendingPathComponent("first/source")
        let secondTarget = parent.appendingPathComponent("second/source")
        let alias = parent.appendingPathComponent("configured-root")
        try FileManager.default.createDirectory(at: firstTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: firstTarget)
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let originalRoot = SourceRoot(agent: .claudeCode, url: alias, isDefault: false)
        let rootID = try await database.register(root: originalRoot)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                VALUES (?, ?, 'legacy failure', 0)
                """, arguments: [rootID, "missing/child"])
        }

        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: secondTarget)
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(
            recovery.reconciliationPaths,
            [secondTarget.appendingPathComponent("missing/child").path]
        )

        let healthy = MultiScopeFailureSource(
            root: alias, isDefault: false, explicitFailures: []
        )
        _ = await IndexCoordinator(database: database, sources: [healthy]).reconcile(
            paths: recovery.reconciliationPaths, scope: .proseOnly, activity: .subtreeRecovery
        )
        let remaining = try await database.unresolvedRecoveryWork()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testEscapingRelativeRecoveryScopeFallsBackToOriginalRoot() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("configured")
        let outside = parent.appendingPathComponent("other-root")
        let descendant = root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: descendant, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let databaseURL = parent.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let rootID = try await database.register(
            root: .init(agent: .claudeCode, url: root, isDefault: false)
        )
        _ = try await database.register(
            root: .init(agent: .claudeCode, url: outside, isDefault: false)
        )
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                VALUES (?, 'linked/missing', 'legacy failure', 0)
                """, arguments: [rootID])
        }
        try FileManager.default.removeItem(at: descendant)
        try FileManager.default.createSymbolicLink(at: descendant, withDestinationURL: outside)

        let recovery = try await database.unresolvedRecoveryWork()

        XCTAssertEqual(recovery.reconciliationPaths, [root.path])
        XCTAssertFalse(recovery.reconciliationPaths.contains(outside.path))
    }

    func testCanonicalDuplicateFailuresCountAndPersistOnce() async throws {
        let root = try directory()
        let target = root.appendingPathComponent("target")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let aliasFailure = alias.appendingPathComponent("missing/child").path
        let targetFailure = target.appendingPathComponent("missing/child").path
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let source = MultiScopeFailureSource(
            root: root, isDefault: false,
            explicitFailures: [
                .init(path: aliasFailure, message: "zeta failure"),
                .init(path: targetFailure, message: "alpha failure"),
            ]
        )

        let terminal = await IndexCoordinator(database: database, sources: [source])
            .indexAllResult(scope: .proseOnly)
        let counts = try await database.unresolvedSourceFailureCounts()
        let recovery = try await database.unresolvedRecoveryWork()
        let health = try await database.sourceHealth()

        XCTAssertEqual(terminal.failedFiles, 1)
        XCTAssertEqual(terminal.error, "alpha failure")
        XCTAssertEqual(terminal.failedReconciliationPaths, [targetFailure])
        XCTAssertEqual(counts.discoveryFailures, 1)
        XCTAssertEqual(recovery.reconciliationPaths, [targetFailure])
        XCTAssertEqual(health.first?.error, terminal.error)
    }

    func testFailureDedupPreservesDiacriticsAndCanonicalUnicodeEquivalence() throws {
        let rootURL = try directory()
        let root = SourceRoot(agent: .claudeCode, url: rootURL, isDefault: false)
        let plain = DiscoveryFailure(
            agent: .claudeCode, root: rootURL,
            path: rootURL.appendingPathComponent("cafe/child").path,
            message: "plain"
        )
        let accented = DiscoveryFailure(
            agent: .claudeCode, root: rootURL,
            path: rootURL.appendingPathComponent("café/child").path,
            message: "accented"
        )
        let decomposed = DiscoveryFailure(
            agent: .claudeCode, root: rootURL,
            path: rootURL.appendingPathComponent("café/child").path,
            message: "decomposed"
        )

        XCTAssertEqual(normalizedDiscoveryFailures([plain, accented], for: root).count, 2)
        XCTAssertEqual(normalizedDiscoveryFailures([accented, decomposed], for: root).count, 1)
    }

    func testAgentsSharingConfiguredPathKeepIndependentRootsAndFailures() async throws {
        let rootURL = try directory()
        let databaseURL = rootURL.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let claude = SourceRoot(agent: .claudeCode, url: rootURL, isDefault: false)
        let codex = SourceRoot(agent: .codex, url: rootURL, isDefault: false)
        let claudeID = try await database.register(root: claude)
        let codexID = try await database.register(root: codex)
        XCTAssertNotEqual(claudeID, codexID)
        try await database.replaceDiscoveryErrors([
            try discoveryReplacement(
                rootID: claudeID, root: claude, scannedPath: rootURL.path,
                failures: [.init(
                    agent: .claudeCode, root: rootURL, path: rootURL.path,
                    message: "claude failure"
                )]
            ),
            try discoveryReplacement(
                rootID: codexID, root: codex, scannedPath: rootURL.path,
                failures: [.init(
                    agent: .codex, root: rootURL, path: rootURL.path,
                    message: "codex failure"
                )]
            ),
        ])
        let raw = try DatabaseQueue(path: databaseURL.path)
        let unknownRows = try await raw.write { db -> (
            sessionID: Int64, messageID: Int64
        ) in
            try db.execute(sql: """
                INSERT INTO source_root(agent, path, is_default, enabled)
                VALUES ('future_agent', ?, 0, 1)
                """, arguments: [rootURL.path])
            let unknownID = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                VALUES (?, '', 'future failure', 0)
                """, arguments: [unknownID])
            try db.execute(sql: """
                INSERT INTO source_file(
                    root_id, agent, format, path, dev, inode, size, mtime_ns,
                    scanned_bytes, head_hash, head_length, last_error, is_placeholder
                ) VALUES (?, 'future_agent', 'future_format', ?, 0, 0, 0, 0,
                    0, x'', 0, 'future file failure', 1)
                """, arguments: [unknownID, rootURL.appendingPathComponent("future.data").path])
            let sourceID = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO project(canonical_key, root_path, display_name)
                VALUES ('future-project', '/tmp/future', 'Future Project')
                """)
            let projectID = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO session(
                    project_id, source_file_id, agent, external_id,
                    started_at, last_activity_at, message_count
                ) VALUES (?, ?, 'future_agent', 'future-session', 1, 1, 1)
                """, arguments: [projectID, sourceID])
            let sessionID = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO message(
                    source_file_id, session_id, source_key, seq, role, ts,
                    loc_kind, char_count, prefix
                ) VALUES (?, ?, 'future-message', 0, 'user', 1,
                    'byte_range', 12, 'futuremarker')
                """, arguments: [sourceID, sessionID])
            let messageID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO message_fts(rowid, body) VALUES (?, 'futuremarker')",
                arguments: [messageID]
            )
            try db.execute(sql: """
                INSERT INTO usage_observation(
                    source_file_id, session_id, project_id, source_key, agent,
                    dedupe_key, ts, model, input_tokens, output_tokens, is_sidechain
                ) VALUES (?, ?, ?, 'future-usage', 'future_agent',
                    'future-dedupe', 1, 'future-model', 99, 7, 0)
                """, arguments: [sourceID, sessionID, projectID])
            try db.execute(
                sql: "UPDATE trace_meta SET value='1' WHERE key='usage_rollups_dirty'"
            )
            return (sessionID, messageID)
        }
        let beforeSync = try await database.unresolvedSourceFailureCounts()
        XCTAssertEqual(beforeSync.discoveryFailures, 2)
        XCTAssertEqual(beforeSync.fileFailures, 0)
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(recovery.reconciliationPaths, [rootURL.path])
        XCTAssertTrue(recovery.filePaths.isEmpty)

        let changed = try await database.synchronizeConfiguredRoots([claude])
        _ = try await database.rebuildUsageRollupsIfDirty()
        let visibleStatistics = try await database.statistics()
        let visibleProjects = try await database.projects()
        let visibleSessions = try await database.sessions()
        let visibleMessages = try await database.messages(sessionID: unknownRows.sessionID)
        let visibleMessage = try await database.message(id: unknownRows.messageID)
        let visibleSearch = try await database.search(query: "futuremarker", limit: 1)
        let visibleUsage = try await database.usage(
            fromDay: nil, throughDay: nil, includeSidechains: true
        )
        let health = try await database.sourceHealth()
        let counts = try await database.unresolvedSourceFailureCounts()
        let storedView = try await raw.read {
            try String.fetchOne(
                $0, sql: "SELECT name FROM main.sqlite_master WHERE type='view' AND name='supported_agent'"
            )
        }
        let unknownCounts = try await raw.read { db in
            let roots = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM source_root WHERE agent='future_agent'"
            ) ?? -1
            let files = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM source_file WHERE agent='future_agent'"
            ) ?? -1
            let failures = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM source_scan_error e
                JOIN source_root r ON r.id=e.root_id
                WHERE r.agent='future_agent'
                """) ?? -1
            return (roots, files, failures)
        }

        XCTAssertTrue(changed)
        XCTAssertEqual(visibleStatistics.sourceFileCount, 0)
        XCTAssertEqual(visibleStatistics.projectCount, 0)
        XCTAssertEqual(visibleStatistics.sessionCount, 0)
        XCTAssertEqual(visibleStatistics.messageCount, 0)
        XCTAssertTrue(visibleProjects.isEmpty)
        XCTAssertTrue(visibleSessions.isEmpty)
        XCTAssertTrue(visibleMessages.isEmpty)
        XCTAssertNil(visibleMessage)
        XCTAssertTrue(visibleSearch.results.isEmpty)
        XCTAssertNil(visibleSearch.nextCursor)
        XCTAssertTrue(visibleUsage.isEmpty)
        XCTAssertEqual(health.map(\.agent), [.claudeCode])
        XCTAssertEqual(health.first?.error, "claude failure")
        XCTAssertEqual(counts.discoveryFailures, 1)
        XCTAssertEqual(counts.fileFailures, 0)
        XCTAssertEqual(storedView, "supported_agent")
        XCTAssertEqual(unknownCounts.0, 1)
        XCTAssertEqual(unknownCounts.1, 1)
        XCTAssertEqual(unknownCounts.2, 1)

        let reopened = try IndexDatabase(url: databaseURL)
        _ = try await reopened.unresolvedRecoveryWork()
        let reopenedUnknownCounts = try await raw.read { db in
            let roots = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM source_root WHERE agent='future_agent'"
            ) ?? -1
            let files = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM source_file WHERE agent='future_agent'"
            ) ?? -1
            let failures = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM source_scan_error e
                JOIN source_root r ON r.id=e.root_id
                WHERE r.agent='future_agent'
                """) ?? -1
            let sessions = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM session WHERE agent='future_agent'"
            ) ?? -1
            let messages = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM message m
                JOIN session s ON s.id=m.session_id
                WHERE s.agent='future_agent'
                """) ?? -1
            let searchRows = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'futuremarker'"
            ) ?? -1
            let usage = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM usage_observation WHERE agent='future_agent'"
            ) ?? -1
            return (roots, files, failures, sessions, messages, searchRows, usage)
        }
        XCTAssertEqual(reopenedUnknownCounts.0, 1)
        XCTAssertEqual(reopenedUnknownCounts.1, 1)
        XCTAssertEqual(reopenedUnknownCounts.2, 1)
        XCTAssertEqual(reopenedUnknownCounts.3, 1)
        XCTAssertEqual(reopenedUnknownCounts.4, 1)
        XCTAssertEqual(reopenedUnknownCounts.5, 1)
        XCTAssertEqual(reopenedUnknownCounts.6, 1)
    }

    func testMalformedKnownRecoveryScopeSchedulesRootAndIsReadOnlyUntilReplacement() async throws {
        let rootURL = try directory()
        let databaseURL = rootURL.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let root = SourceRoot(agent: .claudeCode, url: rootURL, isDefault: false)
        let rootID = try await database.register(root: root)
        let raw = try DatabaseQueue(path: databaseURL.path)
        try await raw.write { db in
            try db.execute(sql: """
                INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                VALUES (?, '../escape', 'malformed', 0), (?, 'valid', 'valid', 0)
                """, arguments: [rootID, rootID])
        }

        let recovery = try await database.unresolvedRecoveryWork()
        let remainingScopes = try await raw.read { db in
            try String.fetchAll(
                db, sql: "SELECT relative_scope FROM source_scan_error ORDER BY relative_scope"
            )
        }

        XCTAssertEqual(
            recovery.reconciliationPaths,
            [rootURL.path, rootURL.appendingPathComponent("valid").path]
        )
        XCTAssertEqual(remainingScopes, ["../escape", "valid"])

        let secondRead = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(secondRead.reconciliationPaths, recovery.reconciliationPaths)
        let scopesAfterSecondRead = try await raw.read { db in
            try String.fetchAll(
                db, sql: "SELECT relative_scope FROM source_scan_error ORDER BY relative_scope"
            )
        }
        XCTAssertEqual(scopesAfterSecondRead, remainingScopes)

        try await raw.write { db in
            try db.execute(sql: """
                INSERT INTO source_scan_error(root_id, relative_scope, error, updated_at_ms)
                VALUES (?, '/absolute', 'malformed replacement row', 0)
                """, arguments: [rootID])
        }
        try await database.replaceDiscoveryErrors([.init(
            rootID: rootID, scannedScopes: [root.rootScope.relativeScope], failures: []
        )])
        let healedCounts = try await database.unresolvedSourceFailureCounts()
        XCTAssertEqual(healedCounts.discoveryFailures, 0)
    }

    func testSharedPhysicalFileKeepsIndependentAgentOwnership() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("rollout-shared.jsonl")
        let initial = [
            #"{"type":"session_meta","timestamp":1700000000000,"payload":{"id":"shared-codex","cwd":"/tmp/shared"}}"#,
            #"{"type":"response_item","timestamp":1700000000001,"payload":{"type":"message","id":"codex-user","role":"user","content":[{"type":"input_text","text":"Codex owns this rollout"}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(initial.utf8).write(to: file)
        let databaseURL = root.appendingPathComponent("index.sqlite")
        let database = try IndexDatabase(url: databaseURL)
        let coordinator = IndexCoordinator(database: database, sources: [
            ClaudeCodeSource(roots: [root]), CodexSource(root: root),
        ])

        await coordinator.indexAll(scope: .proseOnly)
        let initialClaude = try await database.sourceState(agent: .claudeCode, path: file.path)
        let initialCodex = try await database.sourceState(agent: .codex, path: file.path)
        let claude = try XCTUnwrap(initialClaude)
        let codex = try XCTUnwrap(initialCodex)
        XCTAssertNotEqual(claude.id, codex.id)
        XCTAssertEqual(claude.format, .claudeJSONL)
        XCTAssertEqual(codex.format, .codexJSONL)
        let statistics = try await database.statistics()
        XCTAssertEqual(statistics.sourceFileCount, 2)
        let codexSessions = try await database.sessions().filter {
            $0.agent == .codex && $0.sourcePath == file.path
        }
        XCTAssertEqual(codexSessions.count, 1)
        XCTAssertEqual(codexSessions.first?.title, "Codex owns this rollout")

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(
            #"{"type":"response_item","timestamp":1700000000002,"payload":{"type":"message","id":"codex-assistant","role":"assistant","content":[{"type":"output_text","text":"Both owners refreshed"}]}}"#.utf8
        ) + Data([10]))
        try handle.close()
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let updatedClaude = try await database.sourceState(agent: .claudeCode, path: file.path)
        let updatedCodex = try await database.sourceState(agent: .codex, path: file.path)
        let refreshedClaude = try XCTUnwrap(updatedClaude)
        let refreshedCodex = try XCTUnwrap(updatedCodex)
        XCTAssertEqual(refreshedClaude.id, claude.id)
        XCTAssertEqual(refreshedCodex.id, codex.id)
        XCTAssertGreaterThan(refreshedClaude.scannedBytes, claude.scannedBytes)
        XCTAssertGreaterThan(refreshedCodex.scannedBytes, codex.scannedBytes)

        try FileManager.default.removeItem(at: file)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)
        let removedClaude = try await database.sourceState(agent: .claudeCode, path: file.path)
        let removedCodex = try await database.sourceState(agent: .codex, path: file.path)
        XCTAssertNil(removedClaude)
        XCTAssertNil(removedCodex)
    }

    func testOverlappingSameAgentRootsAssignFileToDeepestRoot() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("outer")
        let nested = outer.appendingPathComponent("nested")
        let file = nested.appendingPathComponent("session.jsonl")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        await IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [outer])]
        ).indexAll(scope: .proseOnly)
        let originalState = try await database.sourceState(agent: .claudeCode, path: file.path)
        let original = try XCTUnwrap(originalState)

        let overlapping = ClaudeCodeSource(roots: [outer, nested])
        _ = try await database.synchronizeConfiguredRoots(overlapping.roots)
        let nestedRoot = try XCTUnwrap(overlapping.roots.first { $0.url == nested })
        let nestedRootID = try await database.register(root: nestedRoot)
        await IndexCoordinator(database: database, sources: [overlapping])
            .indexAll(scope: .proseOnly)
        let reassignedState = try await database.sourceState(
            agent: .claudeCode, path: file.path
        )
        let reassigned = try XCTUnwrap(reassignedState)

        XCTAssertEqual(reassigned.id, original.id)
        XCTAssertEqual(reassigned.rootID, nestedRootID)
    }

    func testPreparedDiscoveryErrorsPersistNormalizedAliasFailures() async throws {
        let root = try directory()
        let target = root.appendingPathComponent("target")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let sourceRoot = SourceRoot(agent: .claudeCode, url: root, isDefault: false)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: sourceRoot)
        let aliasFailure = alias.appendingPathComponent("missing/child").path
        let targetFailure = target.appendingPathComponent("missing/child").path

        try await database.replaceDiscoveryErrors([try discoveryReplacement(
            rootID: rootID, root: sourceRoot, scannedPath: root.path,
            failures: [
                .init(
                    agent: .claudeCode, root: root, path: aliasFailure,
                    message: "missing-root failure", kind: .missingRoot
                ),
                .init(
                    agent: .claudeCode, root: root, path: targetFailure,
                    message: "unreadable failure"
                ),
            ]
        )])

        let counts = try await database.unresolvedSourceFailureCounts()
        let health = try await database.sourceHealth()
        XCTAssertEqual(counts.discoveryFailures, 1)
        XCTAssertEqual(health.first?.error, "unreadable failure")
    }

    func testReplaceDiscoveryErrorsUsesVolumeCaseSensitivityForMissingPaths() async throws {
        let root = try directory()
        let sourceRoot = SourceRoot(agent: .claudeCode, url: root, isDefault: false)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let rootID = try await database.register(root: sourceRoot)
        let upper = root.appendingPathComponent("Missing/child").path
        let lower = root.appendingPathComponent("missing/child").path

        try await database.replaceDiscoveryErrors([try discoveryReplacement(
            rootID: rootID, root: sourceRoot, scannedPath: root.path,
            failures: [
                .init(agent: .claudeCode, root: root, path: upper, message: "upper"),
                .init(agent: .claudeCode, root: root, path: lower, message: "lower"),
            ]
        )])

        let expected = sourceRoot.scanPath.isCaseSensitive ? 2 : 1
        let counts = try await database.unresolvedSourceFailureCounts()
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(counts.discoveryFailures, expected)
        XCTAssertEqual(recovery.reconciliationPaths.count, expected)
    }

    func testNeverSeenMissingDefaultRootStaysQuietAndUnscanned() async throws {
        let parent = try directory()
        let missing = parent.appendingPathComponent("optional-default")
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let terminal = await IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [missing])]
        ).indexAllResult(scope: .proseOnly)

        let health = try await database.sourceHealth()
        let recovery = try await database.unresolvedRecoveryWork()
        XCTAssertEqual(terminal.phase, .complete)
        XCTAssertEqual(terminal.failedFiles, 0)
        XCTAssertNil(health.first?.lastScanMilliseconds)
        XCTAssertNil(health.first?.error)
        XCTAssertEqual(recovery.reconciliationPaths, [])
    }

    func testPreviouslyScannedMissingDefaultRootPreservesContent() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("default-root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: root.appendingPathComponent("session.jsonl"))
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        try FileManager.default.removeItem(at: root)

        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let statistics = try await database.statistics()
        let search = try await database.search(query: "searchable")

        XCTAssertEqual(terminal.failedFiles, 1)
        XCTAssertEqual(statistics.sourceFileCount, 1)
        XCTAssertEqual(search.results.count, 1)
    }

    func testRootReplacedBySymlinkFailsClosedAndRetainsIndexedContent() async throws {
        let parent = try directory()
        let root = parent.appendingPathComponent("source")
        let redirected = parent.appendingPathComponent("redirected")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)

        try FileManager.default.removeItem(at: root)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: redirected)
        let terminal = await coordinator.indexAllResult(scope: .proseOnly)
        let retainedState = try await database.sourceState(
            agent: .claudeCode, path: file.path
        )
        let retainedResults = try await database.search(query: "searchable")
        let failureCounts = try await database.unresolvedSourceFailureCounts()

        XCTAssertEqual(terminal.phase, .complete)
        XCTAssertEqual(terminal.failedFiles, 1)
        XCTAssertNotNil(terminal.error)
        XCTAssertNotNil(retainedState)
        XCTAssertEqual(retainedResults.results.count, 1)
        XCTAssertEqual(failureCounts.discoveryFailures, 1)
    }

    func testIncrementalDeletionRecognizesUppercaseJSONLExtension() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("Session.JSONL")
        try Data(line(1).utf8).write(to: file)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        let indexed = try await database.sourceState(agent: .claudeCode, path: file.path)
        XCTAssertNotNil(indexed)

        try FileManager.default.removeItem(at: file)
        await coordinator.refresh(paths: [file.path], scope: .proseOnly)

        let deleted = try await database.sourceState(agent: .claudeCode, path: file.path)
        let results = try await database.search(query: "searchable")
        XCTAssertNil(deleted)
        XCTAssertTrue(results.results.isEmpty)
    }

    func testPostDiscoveryContextMismatchFailsRequestedSubtreeWithoutFiles() throws {
        let configured = URL(fileURLWithPath: "/tmp/trace-configured")
        let capturedPath = TraceFileIO.CanonicalPath(
            path: "/tmp/trace-captured", comparisonKey: "/tmp/trace-captured",
            isCaseSensitive: true
        )
        let currentPath = TraceFileIO.CanonicalPath(
            path: "/tmp/trace-current", comparisonKey: "/tmp/trace-current",
            isCaseSensitive: true
        )
        let root = SourceRoot(
            agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: capturedPath.path),
            frozenCaseSensitive: true
        )
        let captured = SourceRootPathContext(
            scanPath: capturedPath, configuredComponents: configured.pathComponents
        )
        let current = SourceRootPathContext(
            scanPath: currentPath, configuredComponents: configured.pathComponents
        )
        let subtreePath = TraceFileIO.canonicalPath(
            URL(fileURLWithPath: capturedPath.path).appendingPathComponent("subtree").path
        )
        let subtree = try XCTUnwrap(root.scope(forScanPath: subtreePath, in: captured))
        let discovered = DiscoveredSourceFile(
            agent: .claudeCode, root: configured,
            url: URL(fileURLWithPath: subtreePath.path).appendingPathComponent("session.jsonl"),
            format: .claudeJSONL
        )

        let verified = verifiedDiscoveryResult(
            .init(files: [discovered]), agent: .claudeCode, root: root,
            capturedContext: captured, currentContext: current, scopes: [subtree]
        )

        XCTAssertTrue(verified.files.isEmpty)
        XCTAssertEqual(verified.failures.count, 1)
        XCTAssertEqual(verified.failures.first?.scanPath.path, subtree.scanPath.path)
        XCTAssertEqual(verified.failures.first?.relativeScope, subtree.relativeScope)
    }

    func testPartialCoordinatorRefreshPreservesOtherConfiguredRoots() async throws {
        let parent = try directory()
        let firstRoot = parent.appendingPathComponent("first")
        let secondRoot = parent.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        let firstFile = firstRoot.appendingPathComponent("first.jsonl")
        let secondFile = secondRoot.appendingPathComponent("second.jsonl")
        try Data(line(1, project: "/tmp/First").utf8).write(to: firstFile)
        try Data(line(2, project: "/tmp/Second").utf8).write(to: secondFile)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let allSources = [ClaudeCodeSource(roots: [firstRoot, secondRoot])]
        _ = try await database.synchronizeConfiguredRoots(allSources.flatMap(\.roots))
        await IndexCoordinator(database: database, sources: allSources)
            .indexAll(scope: .proseOnly)

        await IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [firstRoot])]
        ).indexAll(scope: .proseOnly)

        let statistics = try await database.statistics()
        let secondState = try await database.sourceState(
            agent: .claudeCode, path: secondFile.path
        )
        let secondSearch = try await database.search(query: "message 2")
        XCTAssertEqual(statistics.sourceFileCount, 2)
        XCTAssertNotNil(secondState)
        XCTAssertEqual(secondSearch.results.count, 1)
    }

    func testCapturedCaseSensitiveRootContextDoesNotBroadenDeletion() throws {
        let configured = URL(fileURLWithPath: "/Volumes/External/TraceRoot")
        let root = SourceRoot(
            agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: configured, frozenCaseSensitive: false
        )
        let livePath = TraceFileIO.CanonicalPath(
            path: configured.path,
            comparisonKey: configured.path,
            isCaseSensitive: true
        )
        let captured = SourceRootPathContext(
            scanPath: livePath,
            configuredComponents: configured.standardized.pathComponents
        )
        let storedUpper = try XCTUnwrap(root.relativeScope(
            forStoredPath: configured.appendingPathComponent("A/session.jsonl").path,
            in: captured
        ))
        let scannedLower = RootRelativeScope(components: ["a"], caseSensitive: true)

        XCTAssertFalse(scannedLower.contains(storedUpper))
        XCTAssertEqual(storedUpper.path, "A/session.jsonl")
    }

    func testSymlinkedOverlappingRootsUseStablePhysicalDepthForEveryPass() async throws {
        let parent = try directory()
        let physicalOuter = parent.appendingPathComponent("physical")
        let physicalNested = physicalOuter.appendingPathComponent("nested")
        let deepAliasParent = parent.appendingPathComponent("configured/deep/path")
        let deepOuterAlias = deepAliasParent.appendingPathComponent("outer")
        let shallowNestedAlias = parent.appendingPathComponent("nested-alias")
        try FileManager.default.createDirectory(
            at: physicalNested, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: deepAliasParent, withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: deepOuterAlias, withDestinationURL: physicalOuter
        )
        try FileManager.default.createSymbolicLink(
            at: shallowNestedAlias, withDestinationURL: physicalNested
        )
        let file = physicalNested.appendingPathComponent("session.jsonl")
        try Data(line(1).utf8).write(to: file)
        let source = ClaudeCodeSource(roots: [deepOuterAlias, shallowNestedAlias])
        let physicalNestedPath = TraceFileIO.canonicalPath(physicalNested.path)
        let nestedRoot = try XCTUnwrap(source.roots.first {
            $0.scanPath.comparisonKey == physicalNestedPath.comparisonKey
        })
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [source])

        let first = await coordinator.indexAllResult(scope: .proseOnly)
        let nestedRootID = try await database.register(root: nestedRoot)
        let firstState = try await database.sourceState(agent: .claudeCode, path: file.path)
        XCTAssertEqual(firstState?.rootID, nestedRootID)
        XCTAssertTrue(first.indexChanged)

        let incremental = await coordinator.refreshResult(
            paths: [file.path], scope: .proseOnly
        )
        XCTAssertFalse(incremental.indexChanged)
        let incrementalState = try await database.sourceState(
            agent: .claudeCode, path: file.path
        )
        XCTAssertEqual(incrementalState?.rootID, nestedRootID)

        let full = await coordinator.indexAllResult(scope: .proseOnly)
        XCTAssertFalse(full.indexChanged)
        let fullState = try await database.sourceState(agent: .claudeCode, path: file.path)
        XCTAssertEqual(fullState?.rootID, nestedRootID)
    }

    func testRoutineDirectoryCreationPreservesStructuralEventWithoutRecovery() {
        var changes = SourceChanges()
        changes.include(path: "/root/sessions/2026/10/06",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated))
        XCTAssertFalse(changes.hasIndexWork)
        XCTAssertTrue(changes.reconciliationPaths.isEmpty)
        XCTAssertEqual(changes.structuralPaths, ["/root/sessions/2026/10/06"])
        changes.include(path: "/root/sessions/2026/10/06",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed))
        XCTAssertTrue(changes.requiresReconciliation)
    }

    func testWatcherFlagsDistinguishFileChangesFromRecovery() {
        var changes = SourceChanges()
        XCTAssertFalse(changes.hasIndexWork)
        changes.include(
            path: "/unrelated/directory",
            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified),
            eventID: 1
        )
        XCTAssertFalse(changes.hasIndexWork, "a watermark alone must not request an indexing pass")
        changes.include(path: "/root/rollout.jsonl", flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified))
        changes.include(path: "/root", flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified))
        XCTAssertEqual(changes.paths, ["/root/rollout.jsonl"])
        XCTAssertTrue(changes.hasIndexWork)
        XCTAssertFalse(changes.requiresReconciliation)
        changes.include(path: "/root", flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        XCTAssertTrue(changes.requiresReconciliation)
        XCTAssertEqual(changes.reconciliationPaths, ["/root"])

        let privateVar = TraceFileIO.canonicalPath("/private/var/folders")
        let varPath = TraceFileIO.canonicalPath("/var/folders")
        XCTAssertEqual(privateVar.comparisonKey, varPath.comparisonKey)
        XCTAssertEqual(
            TraceFileIO.canonicalPath("/TMP/trace/session.jsonl").comparisonKey,
            TraceFileIO.canonicalPath("/tmp/TRACE/session.jsonl").comparisonKey
        )
        XCTAssertTrue(varPath.intersects(TraceFileIO.canonicalPath("/var/folders/trace")))
        XCTAssertFalse(varPath.intersects(TraceFileIO.canonicalPath("/var/db")))
        XCTAssertTrue(TraceFileIO.canonicalPath("/").contains(varPath))

        XCTAssertTrue(TraceFileIO.isCodexMetadataSidecar(URL(fileURLWithPath: "/tmp/session_index.jsonl")))
        XCTAssertTrue(TraceFileIO.isCodexMetadataSidecar(URL(fileURLWithPath: "/tmp/state_5.sqlite")))
        XCTAssertFalse(TraceFileIO.isCodexMetadataSidecar(URL(fileURLWithPath: "/tmp/state_5.sqlite-wal")))
        XCTAssertFalse(TraceFileIO.isCodexMetadataSidecar(URL(fileURLWithPath: "/tmp/state_latest.sqlite")))
        XCTAssertTrue(TraceFileIO.isCodexMetadataChangePath(URL(fileURLWithPath: "/tmp/state_5.sqlite-wal")))
        XCTAssertFalse(TraceFileIO.isCodexMetadataChangePath(URL(fileURLWithPath: "/tmp/state_latest.sqlite-wal")))
    }

    func testRootRecoveryActivityOutranksStartupAndSubtreeWork() {
        XCTAssertEqual(
            IndexActivity.moreSignificant(.initialBuild, .rootRecovery),
            .rootRecovery
        )
        XCTAssertEqual(
            IndexActivity.moreSignificant(.rootRecovery, .subtreeRecovery),
            .rootRecovery
        )
        XCTAssertEqual(
            IndexActivity.moreSignificant(.rootRecovery, .rebuild),
            .rebuild
        )
    }

    func testShortIncrementalTerminalPublishesOnlyChangedMetadataWarning() {
        var previous = IndexProgress(phase: .complete)
        previous.metadataWarning = "Codex title lookup: temporary failure"
        var clean = IndexProgress(phase: .complete)
        clean.incremental = true
        XCTAssertTrue(IndexProgress.shouldPublishIncrementalTerminal(
            clean, after: previous, wasVisible: false
        ))
        var unchanged = clean
        unchanged.metadataWarning = previous.metadataWarning
        XCTAssertFalse(IndexProgress.shouldPublishIncrementalTerminal(
            unchanged, after: previous, wasVisible: false
        ))
        XCTAssertFalse(IndexProgress.shouldPublishIncrementalTerminal(
            clean, after: IndexProgress(phase: .complete), wasVisible: false
        ))
    }

    func testShortCleanIncrementalTerminalClearsDisplayedRollupError() {
        var previous = IndexProgress(phase: .complete)
        previous.rollupError = "Token totals unavailable"
        var clean = IndexProgress(phase: .complete)
        clean.incremental = true
        XCTAssertTrue(IndexProgress.shouldPublishIncrementalTerminal(
            clean, after: previous, wasVisible: false
        ))
        XCTAssertFalse(IndexProgress.shouldPublishIncrementalTerminal(
            clean, after: IndexProgress(phase: .complete), wasVisible: false
        ))
    }

    func testCanonicalPathResolvesNestedMissingPathThroughSymlinkedAncestor() throws {
        let root = try directory()
        let real = root.appendingPathComponent("real")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        TraceFileIO.resetVolumeCaseSensitivityCacheForTesting()
        defer { TraceFileIO.resetVolumeCaseSensitivityCacheForTesting() }

        let direct = TraceFileIO.canonicalPath(
            real.appendingPathComponent("missing/child/session.jsonl").path
        )
        let canonical = TraceFileIO.canonicalPath(
            alias.appendingPathComponent("missing/child/session.jsonl").path
        )
        XCTAssertEqual(
            canonical.path,
            real.resolvingSymlinksInPath()
                .appendingPathComponent("missing/child/session.jsonl").path
        )
        XCTAssertEqual(canonical.comparisonKey, direct.comparisonKey)
        XCTAssertEqual(canonical.isCaseSensitive, direct.isCaseSensitive)
        XCTAssertEqual(TraceFileIO.volumeCaseSensitivityProbeCountForTesting, 1)
    }

    func testCanonicalComparisonKeyCanBeForcedForEitherVolumeBehavior() {
        let path = "/tmp/Trace/Résumé.JSONL"
        XCTAssertEqual(TraceFileIO.comparisonKey(path, caseSensitive: true), path)
        XCTAssertEqual(
            TraceFileIO.comparisonKey(path, caseSensitive: false),
            "/tmp/trace/résumé.jsonl"
        )
    }

    func testCaseRuleContainmentComparesKeysFromDifferentVolumes() {
        // The frozen root was keyed while its case-sensitive volume was mounted. The
        // target was keyed later from the case-insensitive boot volume.
        let sensitiveRoot = TraceFileIO.CanonicalPath(
            path: "/Volumes/CS/Claude", comparisonKey: "/Volumes/CS/Claude", isCaseSensitive: true)
        let foldedTarget = TraceFileIO.CanonicalPath(path: "/Volumes/CS/Claude/p/session.jsonl",
            comparisonKey: "/volumes/cs/claude/p/session.jsonl", isCaseSensitive: false)
        XCTAssertFalse(sensitiveRoot.contains(foldedTarget))
        XCTAssertTrue(sensitiveRoot.contains(foldedTarget, caseSensitive: true))
        let otherCase = TraceFileIO.CanonicalPath(path: "/Volumes/CS/claude/p/session.jsonl",
            comparisonKey: "/volumes/cs/claude/p/session.jsonl", isCaseSensitive: false)
        XCTAssertFalse(sensitiveRoot.contains(otherCase, caseSensitive: true))
        XCTAssertTrue(sensitiveRoot.contains(otherCase, caseSensitive: false))

        let foldedRoot = TraceFileIO.CanonicalPath(path: "/Volumes", comparisonKey: "/volumes", isCaseSensitive: false)
        let sensitiveTarget = TraceFileIO.CanonicalPath(
            path: "/Volumes/CS/x", comparisonKey: "/Volumes/CS/x", isCaseSensitive: true)
        XCTAssertTrue(foldedRoot.contains(sensitiveTarget, caseSensitive: false))
        XCTAssertFalse(sensitiveTarget.contains(foldedRoot, caseSensitive: true))

        // Link text and configured paths can spell the same name in NFC or NFD.
        let composedRoot = TraceFileIO.CanonicalPath(
            path: "/Users/me/Caf\u{E9}", comparisonKey: "/users/me/caf\u{E9}", isCaseSensitive: false)
        let decomposedTarget = TraceFileIO.CanonicalPath(path: "/Users/me/Cafe\u{301}/s.jsonl",
            comparisonKey: "/Users/me/Cafe\u{301}/s.jsonl", isCaseSensitive: true)
        XCTAssertTrue(composedRoot.contains(decomposedTarget, caseSensitive: false))
        XCTAssertTrue(composedRoot.contains(decomposedTarget, caseSensitive: true))
    }

    func testHasCurrentScanPathThroughMissingAncestor() throws {
        let parent = try directory()
        let volume = parent.appendingPathComponent("volume")
        let real = volume.appendingPathComponent("real/projects")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: volume.appendingPathComponent("alias"),
            withDestinationURL: volume.appendingPathComponent("real"))
        let aliased = SourceRoot(agent: .claudeCode, url: volume.appendingPathComponent("alias/projects"), isDefault: false)
        XCTAssertEqual(aliased.scanPath.comparisonKey, TraceFileIO.canonicalPath(real.path).comparisonKey)
        XCTAssertTrue(aliased.hasCurrentScanPath(aliased.scanPath))
        try FileManager.default.removeItem(at: volume)
        XCTAssertTrue(aliased.hasCurrentScanPath(aliased.scanPath), "An ejected volume hides its alias without repointing it")
        let outside = SourceRoot(agent: .claudeCode, url: parent.appendingPathComponent("outside"), isDefault: false)
        XCTAssertFalse(aliased.hasCurrentScanPath(outside.scanPath))

        let link = parent.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: parent.appendingPathComponent("original"))
        let linked = SourceRoot(agent: .claudeCode, url: link, isDefault: false)
        XCTAssertTrue(linked.hasCurrentScanPath(linked.scanPath))
        let existing = parent.appendingPathComponent("existing")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        for destination in [parent.appendingPathComponent("elsewhere/missing"), existing] {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
            XCTAssertFalse(linked.hasCurrentScanPath(linked.scanPath), "Repointed to \(destination.lastPathComponent)")
        }

        let observed = TraceFileIO.canonicalPath(parent.appendingPathComponent("CaseSensitive/Root").path)
        let frozenURL = URL(fileURLWithPath: observed.path)
        let root = SourceRoot(agent: .claudeCode, url: frozenURL, isDefault: false,
            frozenScanURL: frozenURL, frozenCaseSensitive: !observed.isCaseSensitive)
        XCTAssertNotEqual(root.scanPath.comparisonKey, observed.comparisonKey)
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath), "The frozen case rule determines path identity")
    }

    func testHasCurrentScanPathRejectsRetargetWithinMissingAncestor() throws {
        let parent = try directory()
        let volume = parent.appendingPathComponent("Offline", isDirectory: true)
        let oldRoot = volume.appendingPathComponent("old-root")
        let newRoot = volume.appendingPathComponent("new-root")
        let manager = FileManager.default
        try manager.createDirectory(at: oldRoot, withIntermediateDirectories: true)

        let directLink = parent.appendingPathComponent("direct-root")
        try manager.createSymbolicLink(at: directLink, withDestinationURL: oldRoot)
        let direct = SourceRoot(agent: .claudeCode, url: directLink, isDefault: false)

        let hiddenLink = volume.appendingPathComponent("alias")
        let outerLink = parent.appendingPathComponent("outer-root")
        try manager.createSymbolicLink(at: hiddenLink, withDestinationURL: oldRoot)
        try manager.createSymbolicLink(at: outerLink, withDestinationURL: hiddenLink)
        let chained = SourceRoot(agent: .claudeCode, url: outerLink, isDefault: false)
        XCTAssertEqual(direct.scanPath, chained.scanPath)

        try manager.removeItem(at: volume)
        XCTAssertTrue(direct.hasCurrentScanPath(direct.scanPath), "The readable link still names the same absent path")
        XCTAssertTrue(chained.hasCurrentScanPath(chained.scanPath), "The unchanged readable link leads to a hidden alias")

        try manager.removeItem(at: directLink)
        try manager.createSymbolicLink(at: directLink, withDestinationURL: newRoot)
        XCTAssertFalse(direct.hasCurrentScanPath(direct.scanPath), "A readable sibling retarget invalidates the frozen path")

        try manager.removeItem(at: outerLink)
        try manager.createSymbolicLink(at: outerLink, withDestinationURL: volume.appendingPathComponent("other-alias"))
        XCTAssertFalse(chained.hasCurrentScanPath(chained.scanPath), "A changed readable hop invalidates the hidden alias")
    }

    func testHasCurrentScanPathUsesCaseRuleOfContainingDirectory() throws {
        let manager = FileManager.default
        let mountVolume = UUID()
        let mountParentVolume = UUID()
        for mountParentSensitive in [true, false] {
            let parent = try directory()
            let volume = parent.appendingPathComponent("Offline")
            let real = volume.appendingPathComponent("real")
            let alias = volume.appendingPathComponent("alias")
            let outer = parent.appendingPathComponent("outer")
            let direct = parent.appendingPathComponent("direct")
            try manager.createDirectory(at: real, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: alias, withDestinationURL: real)
            try manager.createSymbolicLink(at: outer, withDestinationURL: alias)
            try manager.createSymbolicLink(at: direct, withDestinationURL: real)
            let canonical = TraceFileIO.canonicalPath(real.path)
            let mountSensitive = !mountParentSensitive
            // Offline stands in for a separate volume, with its own case rule and UUID.
            let probeOverrides = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { directory in
                directory.pathComponents.contains("Offline") ? mountSensitive : mountParentSensitive
            }, volumeUUID: { directory in
                directory.pathComponents.contains("Offline") ? mountVolume : mountParentVolume
            })
            func freeze(_ url: URL) -> SourceRoot {
                SourceRoot(agent: .claudeCode, url: url, isDefault: false,
                    frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: mountSensitive,
                    hasSymlinkedComponent: true, probeOverrides: probeOverrides)
            }
            let chainedRoot = freeze(outer)
            let directRoot = freeze(direct)
            try manager.removeItem(at: volume)
            XCTAssertTrue(chainedRoot.hasCurrentScanPath(chainedRoot.scanPath, probeOverrides: probeOverrides))
            XCTAssertTrue(directRoot.hasCurrentScanPath(directRoot.scanPath, probeOverrides: probeOverrides))

            try manager.removeItem(at: outer)
            try manager.createSymbolicLink(at: outer, withDestinationURL: parent.appendingPathComponent("OFFLINE/alias"))
            XCTAssertEqual(chainedRoot.hasCurrentScanPath(chainedRoot.scanPath, probeOverrides: probeOverrides),
                !mountParentSensitive,
                "The containing directory owns the mountpoint spelling")

            try manager.removeItem(at: direct)
            try manager.createSymbolicLink(at: direct, withDestinationURL: parent.appendingPathComponent("OFFLINE/real"))
            XCTAssertEqual(directRoot.hasCurrentScanPath(directRoot.scanPath, probeOverrides: probeOverrides),
                !mountParentSensitive,
                "A case-only final path match still has to identify the same mountpoint")

            try manager.removeItem(at: outer)
            try manager.createSymbolicLink(at: outer, withDestinationURL: volume.appendingPathComponent("ALIAS"))
            XCTAssertEqual(chainedRoot.hasCurrentScanPath(chainedRoot.scanPath, probeOverrides: probeOverrides),
                !mountSensitive,
                "The mounted filesystem owns the spelling of names inside it")
        }
    }

    private static func throughDataVolume(_ url: URL) throws -> URL {
        // Foundation may return /tmp or /var even when given their /private spelling.
        guard let physicalParent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(physicalParent) }
        let resolvedParent = String(cString: physicalParent)
        let dataPrefix = "/System/Volumes/Data"
        let parent = resolvedParent.hasPrefix(dataPrefix + "/") ? resolvedParent : dataPrefix + resolvedParent
        return URL(fileURLWithPath: parent).appendingPathComponent(url.lastPathComponent)
    }

    func testHasCurrentScanPathRecognizesHiddenFirmlinkAndTopLevelAlias() throws {
        let manager = FileManager.default
        let namespace = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("TraceHiddenLinks-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: namespace) }

        for alternate in ["Data", "tmp"] {
            let volume = namespace.appendingPathComponent(alternate)
            let first = volume.appendingPathComponent("first")
            let second = volume.appendingPathComponent("second")
            let real = volume.appendingPathComponent("real")
            try manager.createDirectory(at: real, withIntermediateDirectories: true)
            let alternateSecond = alternate == "Data" ? try Self.throughDataVolume(second)
                : URL(fileURLWithPath: String(second.path.dropFirst("/private".count)))
            try manager.createSymbolicLink(at: first, withDestinationURL: alternateSecond)
            try manager.createSymbolicLink(at: second, withDestinationURL: real)

            var original = stat()
            var other = stat()
            XCTAssertEqual(lstat(second.path, &original), 0)
            XCTAssertEqual(lstat(alternateSecond.path, &other), 0)
            XCTAssertEqual(original.st_dev, other.st_dev)
            XCTAssertEqual(original.st_ino, other.st_ino)
            let root = SourceRoot(agent: .claudeCode, url: first, isDefault: false)
            XCTAssertEqual(root.scanPath.comparisonKey, TraceFileIO.canonicalPath(real.path).comparisonKey)

            try manager.removeItem(at: volume)
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath), "Both hops disappeared with their shared directory")
        }
    }

    func testFrozenSourceRootUsesOverrideForCaptureAndHiddenTopLevelAlias() throws {
        let manager = FileManager.default
        let namespace = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("TraceHiddenOverride-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: namespace) }
        let offline = namespace.appendingPathComponent("offline")
        let alias = offline.appendingPathComponent("alias")
        let real = offline.appendingPathComponent("real")
        let configured = namespace.appendingPathComponent("source")
        let alternateReal = URL(fileURLWithPath: String(real.path.dropFirst("/private".count)))
        try manager.createDirectory(at: real, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: alternateReal)
        try manager.createSymbolicLink(at: configured, withDestinationURL: alias)

        let canonical = TraceFileIO.canonicalPath(real.path)
        var capturedHiddenLink = false
        let capture = SourceRoot.ScanPathProbeOverrides(linkDestination: { path in
            if path == alias.path { capturedHiddenLink = true }
            return try? manager.destinationOfSymbolicLink(atPath: path)
        })
        let root = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: canonical.isCaseSensitive,
            hasSymlinkedComponent: true, probeOverrides: capture)
        XCTAssertTrue(capturedHiddenLink)

        try manager.removeItem(at: offline)
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath))
        let changedAlias = SourceRoot.ScanPathProbeOverrides(linkDestination: { path in
            if path == "/tmp" { return namespace.appendingPathComponent("missing").path }
            return try? manager.destinationOfSymbolicLink(atPath: path)
        })
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: changedAlias))
    }

    func testHasCurrentScanPathRequiresLaterHopsHiddenByMissingAncestor() throws {
        let parent = try directory()
        let volume = parent.appendingPathComponent("Offline", isDirectory: true)
        let real = volume.appendingPathComponent("real")
        let manager = FileManager.default
        try manager.createDirectory(at: real, withIntermediateDirectories: true)
        // The hidden alias leaves the volume through a readable link, then returns to it.
        let readableHop = parent.appendingPathComponent("readable-hop")
        try manager.createSymbolicLink(at: readableHop, withDestinationURL: real)
        try manager.createSymbolicLink(at: volume.appendingPathComponent("alias"), withDestinationURL: readableHop)
        let outerLink = parent.appendingPathComponent("outer-root")
        try manager.createSymbolicLink(at: outerLink, withDestinationURL: volume.appendingPathComponent("alias"))
        let root = SourceRoot(agent: .claudeCode, url: outerLink, isDefault: false)
        XCTAssertEqual(root.scanPath.comparisonKey, TraceFileIO.canonicalPath(real.path).comparisonKey)

        try manager.removeItem(at: volume)
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath),
            "A readable hop after the hidden alias is not explained by the missing ancestor")

        try manager.removeItem(at: readableHop)
        try manager.createSymbolicLink(at: readableHop, withDestinationURL: parent.appendingPathComponent("elsewhere"))
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath), "The readable hop was retargeted while the volume was absent")
    }

    func testHasCurrentScanPathTreatsNonDirectoryAncestorAsReplacement() throws {
        let parent = try directory()
        let mount = parent.appendingPathComponent("mnt")
        let volume = mount.appendingPathComponent("vol")
        let real = volume.appendingPathComponent("real")
        let manager = FileManager.default
        try manager.createDirectory(at: real, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: volume.appendingPathComponent("alias"), withDestinationURL: real)
        let link = parent.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: volume.appendingPathComponent("alias"))
        let aliased = SourceRoot(agent: .claudeCode, url: link, isDefault: false)
        let direct = SourceRoot(agent: .claudeCode, url: real, isDefault: false)
        XCTAssertEqual(aliased.scanPath.comparisonKey, direct.scanPath.comparisonKey)

        try manager.removeItem(at: mount)
        try Data().write(to: mount)
        XCTAssertTrue(direct.hasCurrentScanPath(direct.scanPath), "The configured path still names the frozen path")
        XCTAssertFalse(aliased.hasCurrentScanPath(aliased.scanPath),
            "A file replaced the folder holding the alias, so the alias is gone rather than hidden")
    }

    func testHasCurrentScanPathRejectsLostEquivalentSpellingHopBelowFile() throws {
        let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
        let work = parent.appendingPathComponent("Work")
        let alias = work.appendingPathComponent("\u{212A}not/hop")
        let target = work.appendingPathComponent("Knot/hop")
        let source = parent.appendingPathComponent("source")
        let manager = FileManager.default
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: source.path, withDestinationPath: alias.path)
        // Model the separate alias entry even on volumes that join the two spellings.
        var capturedInnerHop = false
        let capture = SourceRoot.ScanPathProbeOverrides(linkDestination: { path in
            if path.utf8.elementsEqual(alias.path.utf8)
                || path.utf8.elementsEqual(("/private" + alias.path).utf8) {
                capturedInnerHop = true
                return target.path
            }
            return try? manager.destinationOfSymbolicLink(atPath: path)
        })
        let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: target, frozenCaseSensitive: true, hasSymlinkedComponent: true, probeOverrides: capture)
        XCTAssertTrue(capturedInnerHop, "The frozen chain recorded the modeled inner link")
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: capture))

        try manager.removeItem(at: work)
        try Data().write(to: work)
        XCTAssertEqual(NestedDirectoryStatus.observe(root.scanPath.path), .ancestorNotDirectory)
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath),
            "Equivalent spellings below the file cannot replace the lost inner link")
    }

    func testFrozenSourceRootKeepsHiddenAliasFallback() throws {
        let parent = try directory()
        let volume = parent.appendingPathComponent("volume")
        let real = volume.appendingPathComponent("real/projects")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: volume.appendingPathComponent("alias"),
            withDestinationURL: volume.appendingPathComponent("real"))
        let observed = TraceFileIO.canonicalPath(real.path)
        let root = SourceRoot(agent: .claudeCode, url: volume.appendingPathComponent("alias/projects"), isDefault: false,
            frozenScanURL: URL(fileURLWithPath: observed.path), frozenCaseSensitive: observed.isCaseSensitive,
            hasSymlinkedComponent: true)

        try FileManager.default.removeItem(at: volume)
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath), "A frozen test root records its link chain like a configured one")
    }

    func testFrozenSourceRootRecordsLinksForAlternateScanSpelling() throws {
        let manager = FileManager.default
        let namespace = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("TraceFrozenSpelling-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: namespace) }
        func fixture(_ name: String) throws -> (volume: URL, configured: URL, observed: TraceFileIO.CanonicalPath) {
            let volume = namespace.appendingPathComponent(name).appendingPathComponent("volume")
            let real = volume.appendingPathComponent("real/projects")
            try manager.createDirectory(at: real, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: volume.appendingPathComponent("alias"),
                withDestinationURL: volume.appendingPathComponent("real"))
            return (volume, volume.appendingPathComponent("alias/projects"), TraceFileIO.canonicalPath(real.path))
        }

        var spellings: [(name: String, spell: (String) -> String)] = [("private", { path in
            path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : "/private" + path
        })]
        try manager.createDirectory(at: namespace, withIntermediateDirectories: true)
        if !TraceFileIO.canonicalPath(namespace.path).isCaseSensitive {
            spellings.append(("case", { path in
                URL(fileURLWithPath: path).deletingLastPathComponent()
                    .appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent.uppercased()).path
            }))
        }
        for (name, spell) in spellings {
            let (volume, configured, observed) = try fixture(name)
            let spelled = spell(observed.path)
            XCTAssertNotEqual(spelled, observed.path)
            let root = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: spelled), frozenCaseSensitive: observed.isCaseSensitive,
                hasSymlinkedComponent: true)
            try manager.removeItem(at: volume)
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath), "The \(name) spelling \(spelled) still records the chain")
        }
    }

    func testHasCurrentScanPathTakesCaseRuleFromLinkedVolume() throws {
        let manager = FileManager.default
        let parent = try directory()
        // Offline stands in for a case-sensitive volume, reached through a folder link.
        let volume = parent.appendingPathComponent("Offline")
        let real = volume.appendingPathComponent("real")
        try manager.createDirectory(at: real, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: volume.appendingPathComponent("alias"), withDestinationURL: real)
        let volumeLink = parent.appendingPathComponent("ext-link")
        try manager.createSymbolicLink(at: volumeLink, withDestinationURL: volume)
        let configured = parent.appendingPathComponent("cfg")
        try manager.createSymbolicLink(at: configured, withDestinationURL: volumeLink.appendingPathComponent("alias"))

        var asked: [URL] = []
        let canonical = TraceFileIO.canonicalPath(real.path)
        let root = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: true,
            hasSymlinkedComponent: true, probeOverrides: .init(caseSensitivity: { directory in
                asked.append(directory)
                return directory.pathComponents.contains("Offline")
            }))
        XCTAssertFalse(asked.isEmpty)
        for directory in asked {
            var info = stat()
            XCTAssertEqual(lstat(directory.path, &info), 0)
            XCTAssertNotEqual(info.st_mode & S_IFMT, S_IFLNK, "\(directory.path) was asked before its link was followed")
        }

        try manager.removeItem(at: volume)
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath), "The unchanged links lead to a hidden alias")
        try manager.removeItem(at: configured)
        try manager.createSymbolicLink(at: configured, withDestinationURL: volumeLink.appendingPathComponent("ALIAS"))
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath), "The linked volume's case rule owns the alias name")
    }

    func testHasCurrentScanPathAcceptsRecreatedFolderHoldingReadableLink() throws {
        let manager = FileManager.default
        let parent = try directory()
        let work = parent.appendingPathComponent("Work")
        let ext = parent.appendingPathComponent("Ext")
        let owner = ext.appendingPathComponent("real/owner")
        try manager.createDirectory(at: owner, withIntermediateDirectories: true)
        try manager.createDirectory(at: work, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: ext.appendingPathComponent("alias"),
            withDestinationURL: ext.appendingPathComponent("real"))
        let link = work.appendingPathComponent("link")
        let target = ext.appendingPathComponent("alias/owner")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        let root = SourceRoot(agent: .claudeCode, url: link, isDefault: false)
        XCTAssertEqual(root.scanPath.comparisonKey, TraceFileIO.canonicalPath(owner.path).comparisonKey)

        // Build the replacement before removing Work, so it cannot reuse Work's inode.
        func replaceWork(linkingTo destination: URL) throws {
            let replacement = parent.appendingPathComponent("Work-replacement")
            try manager.createDirectory(at: replacement, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: replacement.appendingPathComponent("link"), withDestinationURL: destination)
            try manager.removeItem(at: work)
            try manager.moveItem(at: replacement, to: work)
        }
        try manager.removeItem(at: ext)
        try replaceWork(linkingTo: target)
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath),
            "A re-created folder holding the same link still leads to the hidden alias")
        try replaceWork(linkingTo: ext.appendingPathComponent("other-alias/owner"))
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath), "A re-created folder with a retargeted link does not")
    }

    func testHasCurrentScanPathRejectsCaseOnlyRetargetOnCaseSensitiveReplacement() throws {
        let manager = FileManager.default
        let parent = try directory()
        let volume = parent.appendingPathComponent("Work")
        let original = volume.appendingPathComponent("Team/Logs")
        let replacement = volume.appendingPathComponent("team/Logs")
        let configured = parent.appendingPathComponent("source")
        try manager.createDirectory(at: original, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: configured, withDestinationURL: original)
        let canonical = TraceFileIO.canonicalPath(original.path)
        let insensitive = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false })
        let root = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
            hasSymlinkedComponent: true, probeOverrides: insensitive)

        try manager.removeItem(at: volume)
        try manager.createDirectory(at: replacement.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.removeItem(at: configured)
        try manager.createSymbolicLink(at: configured, withDestinationURL: replacement)
        XCTAssertFalse(manager.fileExists(atPath: original.path))
        XCTAssertFalse(manager.fileExists(atPath: replacement.path))

        let sensitiveVolume = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { directory in
            directory.lastPathComponent == "Work"
        })
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: sensitiveVolume))
        let insensitiveLookup = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false }, entry: { url in
            guard url.lastPathComponent == "Team" || url.lastPathComponent == "team" else { return nil }
            return .found(device: 1, inode: 1)
        })
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: insensitiveLookup),
            "Both volumes must agree before folding the name of a component with a live parent")
    }

    func testHasCurrentScanPathUsesLiveVolumeRuleBelowMissingFolder() throws {
        let manager = FileManager.default
        let parent = try directory()
        let volume = parent.appendingPathComponent("Work")
        let team = volume.appendingPathComponent("Team")
        let logs = team.appendingPathComponent("Logs")
        let direct = parent.appendingPathComponent("direct")
        let outer = parent.appendingPathComponent("outer")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: team.appendingPathComponent("alias"), withDestinationURL: logs)
        try manager.createSymbolicLink(at: direct, withDestinationURL: logs)
        try manager.createSymbolicLink(at: outer, withDestinationURL: team.appendingPathComponent("alias"))
        let canonical = TraceFileIO.canonicalPath(logs.path)
        let insensitive = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false })
        func freeze(_ url: URL) -> SourceRoot {
            SourceRoot(agent: .claudeCode, url: url, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
                hasSymlinkedComponent: true, probeOverrides: insensitive)
        }
        let directRoot = freeze(direct)
        let chainedRoot = freeze(outer)

        // Work, standing in for a live volume, loses Team. Both links then change case below the missing folder.
        try manager.removeItem(at: team)
        try manager.removeItem(at: direct)
        try manager.createSymbolicLink(at: direct, withDestinationURL: team.appendingPathComponent("LOGS"))
        try manager.removeItem(at: outer)
        try manager.createSymbolicLink(at: outer, withDestinationURL: team.appendingPathComponent("ALIAS"))

        let sensitiveVolume = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { directory in
            directory.lastPathComponent == "Work"
        })
        for (name, root) in [("direct", directRoot), ("chained", chainedRoot)] {
            XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: sensitiveVolume),
                "\(name): the live volume that would hold the missing folder owns the spelling below it")
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: insensitive), name)
        }
    }

    func testHasCurrentScanPathUsesLiveVolumeRuleBelowBlockingFile() throws {
        let manager = FileManager.default
        let parent = try directory()
        let team = parent.appendingPathComponent("Work/Team")
        let saved = team.appendingPathComponent("Logs")
        let source = parent.appendingPathComponent("source")
        try manager.createDirectory(at: saved, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: source, withDestinationURL: saved)
        let insensitive = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false })
        let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: TraceFileIO.canonicalPath(saved.path).path),
            frozenCaseSensitive: false, hasSymlinkedComponent: true, probeOverrides: insensitive)
        try manager.removeItem(at: team)
        try Data().write(to: team)
        try manager.removeItem(at: source)
        try manager.createSymbolicLink(at: source, withDestinationURL: team.appendingPathComponent("LOGS"))

        let sensitive = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { $0.lastPathComponent == "Work" })
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: insensitive))
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: sensitive))
    }

    func testHasCurrentScanPathUsesReportedDirectoryNamesForDifferentInodes() throws {
        let manager = FileManager.default
        let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
        let work = parent.appendingPathComponent("Work")
        let saved = work.appendingPathComponent("Straße/Logs")
        let live = work.appendingPathComponent("STRASSE/Logs")
        let source = parent.appendingPathComponent("source")
        try manager.createDirectory(at: saved, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: source, withDestinationURL: saved)
        let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false })
        let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: saved, frozenCaseSensitive: false, hasSymlinkedComponent: true, probeOverrides: capture)
        try manager.moveItem(at: saved.deletingLastPathComponent(), to: parent.appendingPathComponent("old"))
        try manager.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: false)
        try manager.removeItem(at: source)
        try manager.createSymbolicLink(at: source, withDestinationURL: live)

        for (reportedSavedName, expected) in [(nil, false), ("Straße", false), ("STRASSE", true)] {
            var probedNames: [String: Int] = [:]
            var parentLinkReads = 0
            let probe = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false }, linkDestination: { path in
                if URL(fileURLWithPath: path).lastPathComponent == work.lastPathComponent { parentLinkReads += 1 }
                return try? manager.destinationOfSymbolicLink(atPath: path)
            }, entry: { url in
                switch url.lastPathComponent {
                case "Straße": .found(device: 1, inode: 1)
                case "STRASSE": .found(device: 1, inode: 2)
                default: nil
                }
            }, directoryEntryName: { url in
                let name = url.lastPathComponent
                probedNames[name, default: 0] += 1
                return name == "Straße" ? reportedSavedName : name
            })
            XCTAssertEqual(root.hasCurrentScanPath(root.scanPath, probeOverrides: probe), expected)
            XCTAssertEqual(probedNames["Straße"], 1)
            XCTAssertEqual(probedNames["STRASSE"], reportedSavedName == nil ? nil : 1)
            XCTAssertEqual(parentLinkReads, 1, "The known parent needs no second link walk")
        }
    }

    func testRetryPathContainmentRequiresExactMissingSuffixUnderVerifiedAlias() throws {
        let manager = FileManager.default
        let parent = try directory()
        let directory = parent.appendingPathComponent("directory")
        let alias = parent.appendingPathComponent("alias")
        let other = parent.appendingPathComponent("other")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        try manager.createDirectory(at: other, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: alias, withDestinationURL: directory)
        var probe = SourceRoot.RetryPathProbe()
        let root = probe.location(of: directory.appendingPathComponent("Straße").path)
        let absentAlias = probe.location(of: alias.appendingPathComponent("Straße").path)
        XCTAssertEqual(root.key, absentAlias.key)
        XCTAssertTrue(root.contains(probe.location(of: alias.appendingPathComponent("Straße/file").path)))
        XCTAssertFalse(root.contains(probe.location(of: alias.appendingPathComponent("STRASSE/file").path)))
        XCTAssertFalse(root.contains(probe.location(of: other.appendingPathComponent("Straße/file").path)))
        XCTAssertFalse(root.contains(probe.location(of: directory.appendingPathComponent("Straße-more/file").path)))
        XCTAssertTrue(root.mayStrictlyContain(probe.location(of: alias.appendingPathComponent("STRASSE/Child").path)))
        XCTAssertFalse(root.mayStrictlyContain(probe.location(of: alias.appendingPathComponent("STRASSE").path)))
        XCTAssertFalse(root.mayStrictlyContain(probe.location(of: other.appendingPathComponent("STRASSE/Child").path)))
        // Paths are split through URL, which decomposes both normalization forms alike.
        let composed = probe.location(of: directory.path + "/Caf\u{E9}")
        XCTAssertTrue(composed.contains(probe.location(of: directory.path + "/Caf\u{E9}/file")))
        XCTAssertTrue(composed.contains(probe.location(of: directory.path + "/Cafe\u{301}/file")))
    }

    func testRetryAbsenceDoesNotTransferBetweenFoldedTargetPaths() async throws {
        let manager = FileManager.default
        for names in [["Straße"], ["STRASSE"], ["Straße", "STRASSE"], ["STRASSE", "Straße"]] {
            let parent = try directory()
            let descendant = parent.appendingPathComponent("source")
            let configured = parent.appendingPathComponent("Straße/Logs")
            try manager.createDirectory(at: descendant, withIntermediateDirectories: false)
            for (index, name) in names.enumerated() {
                let target = parent.appendingPathComponent(name).appendingPathComponent("Logs/session.jsonl")
                try manager.createSymbolicLink(at: descendant.appendingPathComponent("\(index).jsonl"),
                    withDestinationURL: target)
            }
            let sourceRoot = SourceRoot(agent: .claudeCode, url: descendant, isDefault: false)
            let frozen = URL(fileURLWithPath: TraceFileIO.canonicalPath(configured.path).path)
            let source = ClaudeCodeSource(sourceRoots: [sourceRoot,
                SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
                    frozenScanURL: frozen, frozenCaseSensitive: false)])
            let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
            let coordinator = IndexCoordinator(database: database, sources: [source])
            let result = await coordinator.executeScheduled(paths: [], reconciliationPaths: [],
                canonicalPaths: [], canonicalReconciliation: [], fullScan: true, rebuild: false,
                preservingCommittedScope: false, scope: .proseOnly, activity: .initialBuild,
                satisfiesSafetyReconciliation: false, onRebuildReset: {}, onIndexReset: { _ in }, progress: { _ in })
            let failure = try XCTUnwrap(result.retryFailuresByRoot[sourceRoot.scanPath])
            XCTAssertEqual(failure.reconciliationPaths.count, names.count, "\(names)")
            XCTAssertEqual(failure.hasNonAbsenceDiscoveryFailure, names.contains("STRASSE"), "\(names)")
        }
    }

    /// Appends a root with a broken link to `target` and reports whether the link keeps backoff.
    private func retryLinkKeepsBackoff(
        parent: URL, target: URL, after sources: [any SessionSource], scopedTo: [URL] = []
    ) async throws -> Bool {
        let descendant = parent.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: descendant, withIntermediateDirectories: false)
        let link = descendant.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let linkRoot = SourceRoot(agent: .claudeCode, url: descendant, isDefault: false)
        let database = try IndexDatabase(url: parent.appendingPathComponent("index.sqlite"))
        let paths = scopedTo.isEmpty ? [] : Set((scopedTo + [link]).map(\.path))
        if !paths.isEmpty { try await database.setIndexScope(.proseOnly) }
        let coordinator = IndexCoordinator(database: database,
            sources: sources + [ClaudeCodeSource(sourceRoots: [linkRoot])])
        let result = await coordinator.executeScheduled(paths: paths, reconciliationPaths: [],
            canonicalPaths: Set(paths.map(TraceFileIO.canonicalPath)), canonicalReconciliation: [],
            fullScan: paths.isEmpty, rebuild: false,
            preservingCommittedScope: false, scope: .proseOnly, activity: .initialBuild,
            satisfiesSafetyReconciliation: false, onRebuildReset: {}, onIndexReset: { _ in }, progress: { _ in })
        let failure = try XCTUnwrap(result.retryFailuresByRoot[linkRoot.scanPath])
        XCTAssertEqual(failure.reconciliationPaths.count, 1)
        return failure.hasNonAbsenceDiscoveryFailure
    }

    func testRetryAbsenceDisputesObservedRootUnderItsSavedSpelling() async throws {
        let manager = FileManager.default
        let parent = try directory()
        guard try parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false else { throw XCTSkip("Requires a case-insensitive volume") }
        let work = parent.appendingPathComponent("Work")
        let saved = work.appendingPathComponent("Team/Logs")
        try manager.createDirectory(at: saved, withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: saved.appendingPathComponent("present.jsonl"))
        let owner = SourceRoot(agent: .claudeCode, url: saved, isDefault: false)
        // The pass starts from the on-disk spelling, so rename the folder after the root is saved.
        let renamed = work.appendingPathComponent("team")
        guard rename(work.appendingPathComponent("Team").path, renamed.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let passStart = owner.mappingContext.scanPath.path
        XCTAssertFalse(passStart.utf8.elementsEqual(owner.scanPath.path.utf8), passStart)

        // Discovery sees the owner present. It disappears before the link failure is classified.
        let source = ProvenanceRaceSource(sourceRoot: owner)
        source.fault.withLock {
            $0 = .aroundDiscovery(before: {}, after: { result in
                XCTAssertEqual(result.files.count, 1)
                try FileManager.default.removeItem(at: renamed)
            })
        }
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: saved.appendingPathComponent("missing.jsonl"), after: [source])
        XCTAssertTrue(keepsBackoff)
        XCTAssertTrue(NestedDirectoryStatus.observe(renamed.path).isAbsent)
    }

    func testRetryAbsenceDisputesCaseVariantOfObservedRoot() async throws {
        let parent = try directory()
        guard try parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false else { throw XCTSkip("Requires a case-insensitive volume") }
        let work = parent.appendingPathComponent("Work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let upper = work.appendingPathComponent("Team/Logs")
        let lower = work.appendingPathComponent("team/Logs")
        let session = Data(line(1).utf8)
        // Separate sources keep both spellings configured. The first is absent throughout its
        // discovery. The folder then appears only while the second is discovered.
        let absent = ClaudeCodeSource(sourceRoots: [.init(agent: .claudeCode, url: upper, isDefault: false)])
        let observed = ProvenanceRaceSource(sourceRoot: .init(agent: .claudeCode, url: lower, isDefault: false))
        let removed = OSAllocatedUnfairLock(initialState: false)
        observed.fault.withLock {
            $0 = .aroundDiscovery(before: {
                try FileManager.default.createDirectory(at: lower, withIntermediateDirectories: true)
                try session.write(to: lower.appendingPathComponent("present.jsonl"))
            }, after: { result in
                XCTAssertEqual(result.files.count, 1)
                try FileManager.default.removeItem(at: lower.deletingLastPathComponent())
                removed.withLock { $0 = true }
            })
        }
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: upper.appendingPathComponent("missing.jsonl"), after: [absent, observed])
        XCTAssertTrue(keepsBackoff)
        XCTAssertTrue(removed.withLock { $0 })
        XCTAssertTrue(NestedDirectoryStatus.observe(lower.path).isAbsent)
    }

    func testRetryAbsenceDisputesRootSeenPresentWithoutFiles() async throws {
        enum Presence: CaseIterable { case absent, beforeDiscovery, duringDiscovery }
        for presence in Presence.allCases {
            let parent = try directory()
            let logs = parent.appendingPathComponent("Ext/Logs")
            try FileManager.default.createDirectory(at: logs.deletingLastPathComponent(), withIntermediateDirectories: false)
            if presence == .beforeDiscovery {
                try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
            }
            let owner = ProvenanceRaceSource(sourceRoot: .init(agent: .claudeCode, url: logs, isDefault: false))
            let removed = OSAllocatedUnfairLock(initialState: false)
            if presence != .absent {
                owner.fault.withLock {
                    $0 = .aroundDiscovery(before: {
                        if presence == .duringDiscovery {
                            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
                        }
                    }, after: { result in
                        XCTAssertTrue(result.files.isEmpty)
                        XCTAssertTrue(result.failures.isEmpty)
                        try FileManager.default.removeItem(at: logs)
                        removed.withLock { $0 = true }
                    })
                }
            }
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: logs.appendingPathComponent("missing.jsonl"), after: [owner])
            XCTAssertEqual(keepsBackoff, presence != .absent, "\(presence)")
            XCTAssertEqual(removed.withLock { $0 }, presence != .absent)
            XCTAssertTrue(NestedDirectoryStatus.observe(logs.path).isAbsent)
        }
    }

    func testScopedRetryAbsenceDisputesSearchOnlyRoot() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires an unprivileged user") }
        let parent = try directory()
        let logs = parent.appendingPathComponent("Logs")
        let target = logs.appendingPathComponent("missing.jsonl")
        let owner = ProvenanceRaceSource(sourceRoot: .init(agent: .claudeCode, url: logs, isDefault: false))
        let removed = OSAllocatedUnfairLock(initialState: false)
        // Fixture cleanup cannot list a search-only folder if discovery stops before `rmdir`.
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: logs.path) }
        owner.fault.withLock {
            $0 = .aroundDiscovery(before: {
                let manager = FileManager.default
                try manager.createDirectory(at: logs, withIntermediateDirectories: false)
                try manager.setAttributes([.posixPermissions: 0o111], ofItemAtPath: logs.path)
            }, after: { result in
                XCTAssertTrue(result.files.isEmpty)
                XCTAssertTrue(result.failures.isEmpty)
                XCTAssertEqual(NestedDirectoryStatus.observe(logs.path), .unreadable)
                guard rmdir(logs.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                removed.withLock { $0 = true }
            })
        }
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent, target: target, after: [owner], scopedTo: [target])
        XCTAssertTrue(removed.withLock { $0 })
        XCTAssertTrue(NestedDirectoryStatus.observe(logs.path).isAbsent)
        XCTAssertTrue(keepsBackoff)
    }

    func testRetryAbsenceDisputesAncestorOfObservedChild() async throws {
        // A legacy adapter returns files without the shared adapter's preflight evidence.
        for legacyAdapter in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("Outer")
            let child = outer.appendingPathComponent("Child")
            let ancestor = ClaudeCodeSource(sourceRoots: [.init(agent: .claudeCode, url: outer, isDefault: false)])
            let owner = ProvenanceRaceSource(sourceRoot: .init(agent: .claudeCode, url: child, isDefault: false))
            let session = Data(line(1).utf8)
            let removed = OSAllocatedUnfairLock(initialState: false)
            let create: @Sendable () throws -> Void = {
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
                try session.write(to: child.appendingPathComponent("present.jsonl"))
            }
            let remove: @Sendable (Int) throws -> Void = { fileCount in
                XCTAssertEqual(fileCount, 1)
                try FileManager.default.removeItem(at: outer)
                removed.withLock { $0 = true }
            }
            owner.fault.withLock {
                $0 = legacyAdapter
                    ? .legacyDiscovery(before: create, after: { try remove($0.count) })
                    : .aroundDiscovery(before: create, after: { try remove($0.files.count) })
            }
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: child.appendingPathComponent("missing.jsonl"), after: [ancestor, owner])
            XCTAssertTrue(removed.withLock { $0 }, "hook ran, legacy adapter: \(legacyAdapter)")
            XCTAssertTrue(NestedDirectoryStatus.observe(outer.path).isAbsent)
            XCTAssertTrue(keepsBackoff, "legacy adapter: \(legacyAdapter)")
        }
    }

    func testLegacyListingAtRootPathDoesNotDisputeDirectoryAbsence() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child.jsonl")
        let target = child.appendingPathComponent("missing.jsonl")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
        let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
        let childRoot = SourceRoot(agent: .claudeCode, url: child, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let session = Data(line(1).utf8)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot, childRoot]), listing: {
            let invocation = calls.withLock { count in
                count += 1
                return count
            }
            // Only the child scan sees this entry, through the legacy widened request.
            guard invocation == 2 else { return [] }
            try session.write(to: child)
            let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, url: child, format: .claudeJSONL)
            try FileManager.default.removeItem(at: child)
            return [file]
        })
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent, target: target, after: [source], scopedTo: [target])
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent)
        XCTAssertTrue(NestedDirectoryStatus.observe(outer.path).isDirectory)
        XCTAssertFalse(keepsBackoff)
    }

    func testLegacyAncestorListingDisputesNestedRootAbsence() async throws {
        for childAgent in [AgentKind.claudeCode, .gemini] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("Outer")
            let child = outer.appendingPathComponent("Child")
            let target = child.appendingPathComponent("missing.jsonl")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
            let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
            let listed = OSAllocatedUnfairLock(initialState: false)
            let session = Data(line(1).utf8)
            let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                let url = child.appendingPathComponent("present.jsonl")
                try session.write(to: url)
                let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, url: url, format: .claudeJSONL)
                try FileManager.default.removeItem(at: child)
                listed.withLock { $0 = true }
                return [file]
            })
            let childSource: any SessionSource = childAgent == .claudeCode
                ? ClaudeCodeSource(sourceRoots: [.init(agent: childAgent, url: child, isDefault: false)])
                : GeminiSource(root: child)
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: target, after: [source, childSource], scopedTo: [child])
            XCTAssertTrue(listed.withLock { $0 }, "\(childAgent)")
            XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent)
            XCTAssertTrue(NestedDirectoryStatus.observe(outer.path).isDirectory)
            XCTAssertTrue(keepsBackoff, "\(childAgent)")
        }
    }

    func testPreflightedAncestorListingDisputesUntrackedNestedRootAbsence() async throws {
        // The shared adapter preflights its root, so only its listing can show a nested root that
        // its tracking did not cover: another agent's root, or any root when a wrapper drops tracking.
        for childAgent in [AgentKind.claudeCode, .gemini] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("Outer")
            let child = outer.appendingPathComponent("Child")
            let target = child.appendingPathComponent("missing.jsonl")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
            let session = Data(line(1).utf8)
            let listed = OSAllocatedUnfairLock(initialState: false)
            let source = ProvenanceRaceSource(root: outer, tracksNestedRoots: childAgent != .claudeCode)
            let outerID = try XCTUnwrap(source.roots.first).id
            source.fault.withLock {
                $0 = .aroundDiscovery(before: {
                    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                    try session.write(to: child.appendingPathComponent("present.jsonl"))
                }, after: { result in
                    XCTAssertNotNil(result.preflightDirectoryPaths[outerID], "preflight, \(childAgent)")
                    XCTAssertTrue(result.nestedRootVisits.isEmpty, "untracked, \(childAgent)")
                    XCTAssertEqual(result.files.count, 1, "listed, \(childAgent)")
                    try FileManager.default.removeItem(at: child)
                    listed.withLock { $0 = true }
                })
            }
            let childSource: any SessionSource = childAgent == .claudeCode
                ? ClaudeCodeSource(sourceRoots: [.init(agent: childAgent, url: child, isDefault: false)])
                : GeminiSource(root: child)
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent, target: target, after: [source, childSource])
            XCTAssertTrue(listed.withLock { $0 }, "hook ran, \(childAgent)")
            XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent, "child absent, \(childAgent)")
            XCTAssertTrue(keepsBackoff, "keeps backoff, \(childAgent)")
        }
    }

    func testAncestorListingCreditsNestedRootThroughHealthyFileLink() async throws {
        // A healthy link resolves to its target, so only where it was listed places it in the child.
        for legacyAdapter in [true, false] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("Outer")
            let child = outer.appendingPathComponent("Child")
            let target = child.appendingPathComponent("missing.jsonl")
            let archived = parent.appendingPathComponent("archive/a.jsonl")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: archived.deletingLastPathComponent(), withIntermediateDirectories: false)
            try Data(line(1).utf8).write(to: archived)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let createLink: @Sendable () throws -> URL = {
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                let link = child.appendingPathComponent("a.jsonl")
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archived)
                return link
            }
            let removeChild: @Sendable ([DiscoveredSourceFile]) throws -> Void = { files in
                XCTAssertEqual(files.map(\.canonicalPath), [TraceFileIO.canonicalPath(archived.path)],
                    "resolved link, legacy adapter: \(legacyAdapter)")
                try FileManager.default.removeItem(at: child)
            }
            let source: any SessionSource
            if legacyAdapter {
                let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
                source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
                    guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
                    let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, url: try createLink(), format: .claudeJSONL)
                    try removeChild([file])
                    return [file]
                })
            } else {
                let scanner = ProvenanceRaceSource(root: outer)
                scanner.fault.withLock {
                    $0 = .aroundDiscovery(before: { _ = try createLink() }, after: { result in
                        calls.withLock { $0 += 1 }
                        try removeChild(result.files)
                    })
                }
                source = scanner
            }
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: target, after: [source, GeminiSource(root: child)])
            XCTAssertEqual(calls.withLock { $0 }, 1, "listed once, legacy adapter: \(legacyAdapter)")
            XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent, "child absent, legacy adapter: \(legacyAdapter)")
            XCTAssertTrue(keepsBackoff, "keeps backoff, legacy adapter: \(legacyAdapter)")
        }
    }

    func testRetargetedConfiguredSpellingDoesNotCreditOldNestedRoot() async throws {
        // The outer root is configured through a link. A listing made after the link moves
        // describes the new tree, so it says nothing about the child of the captured one.
        let parent = try directory()
        let captured = parent.appendingPathComponent("A")
        let replacement = parent.appendingPathComponent("B")
        let link = parent.appendingPathComponent("L")
        let child = captured.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: captured, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: replacement.appendingPathComponent("Child"), withIntermediateDirectories: true)
        try Data(line(1).utf8).write(to: replacement.appendingPathComponent("Child/a.jsonl"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: captured)
        let outerRoot = SourceRoot(agent: .claudeCode, url: link, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: replacement)
            let url = link.appendingPathComponent("Child/a.jsonl")
            return [DiscoveredSourceFile(agent: .claudeCode, root: link, url: url, format: .claudeJSONL)]
        })
        let childSource = ClaudeCodeSource(sourceRoots: [.init(agent: .claudeCode, url: child, isDefault: false)])
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, childSource])
        XCTAssertEqual(calls.withLock { $0 }, 1, "listed once")
        XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent, "captured child absent")
        XCTAssertFalse(keepsBackoff, "a retargeted listing must not dispute the captured child")
    }

    func testStaleLegacyEntryDoesNotDisputeMissingNestedRoot() async throws {
        // An entry built after its folder was gone resolves to the typed path, which proves nothing.
        let parent = try directory()
        let outer = parent.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
        let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent, "child absent when listed")
            let url = child.appendingPathComponent("old.jsonl")
            return [DiscoveredSourceFile(agent: .claudeCode, root: outer, url: url, format: .claudeJSONL)]
        })
        let childSource = ClaudeCodeSource(sourceRoots: [.init(agent: .claudeCode, url: child, isDefault: false)])
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, childSource])
        XCTAssertEqual(calls.withLock { $0 }, 1, "listed once")
        XCTAssertFalse(keepsBackoff, "a stale entry must not dispute the missing child")
    }

    func testLegacyListingKeepsCapturedParentAcrossConfiguredAliasChanges() async throws {
        for listedInCapturedTree in [false, true] {
            let manager = FileManager.default
            let parent = try directory()
            let captured = parent.appendingPathComponent("A")
            let replacement = parent.appendingPathComponent("B")
            let child = captured.appendingPathComponent("Child")
            let replacementChild = replacement.appendingPathComponent("Child")
            let archived = parent.appendingPathComponent("archive.jsonl")
            let alias = parent.appendingPathComponent("Alias")
            try manager.createDirectory(at: captured, withIntermediateDirectories: false)
            try manager.createDirectory(at: replacementChild, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: alias, withDestinationURL: captured)
            try Data(line(1).utf8).write(to: archived)
            let outerRoot = SourceRoot(agent: .claudeCode, url: alias, isDefault: false)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
                guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
                let manager = FileManager.default
                if listedInCapturedTree {
                    try manager.createDirectory(at: child, withIntermediateDirectories: false)
                } else {
                    try manager.removeItem(at: alias)
                    try manager.createSymbolicLink(at: alias, withDestinationURL: replacement)
                }
                let listedParent = listedInCapturedTree ? child : replacementChild
                try manager.createSymbolicLink(at: listedParent.appendingPathComponent("entry.jsonl"), withDestinationURL: archived)
                let file = DiscoveredSourceFile(agent: .claudeCode, root: alias,
                    url: alias.appendingPathComponent("Child/entry.jsonl"), format: .claudeJSONL)
                XCTAssertEqual(file.canonicalPath, TraceFileIO.canonicalPath(archived.path))
                try manager.removeItem(at: alias)
                try manager.createSymbolicLink(at: alias, withDestinationURL: listedInCapturedTree ? replacement : captured)
                if listedInCapturedTree { try manager.removeItem(at: child) }
                return [file]
            })
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)])
            XCTAssertEqual(calls.withLock { $0 }, 1)
            XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent)
            XCTAssertEqual(keepsBackoff, listedInCapturedTree, "listed in captured tree: \(listedInCapturedTree)")
        }
    }

    func testLegacyListingWithLeadingCombiningMarkDisputesNestedRootAbsence() async throws {
        for scoped in [false, true] {
            let parent = try directory()
            let outer = parent.appendingPathComponent("Outer")
            let child = outer.appendingPathComponent("Child")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
            let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
            let session = Data(line(1).utf8)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
                guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                let url = child.appendingPathComponent("\u{0301}entry.jsonl")
                try session.write(to: url)
                let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, url: url, format: .claudeJSONL)
                try FileManager.default.removeItem(at: child)
                return [file]
            })
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)],
                scopedTo: scoped ? [child] : [])
            XCTAssertEqual(calls.withLock { $0 }, 1)
            XCTAssertTrue(keepsBackoff, "scoped: \(scoped)")
        }
    }

    func testPreflightedListingWithOnlyRejectedLinkDisputesNestedRootAbsence() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child")
        let archived = parent.appendingPathComponent("missing-archive.jsonl")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
        let source = ProvenanceRaceSource(root: outer)
        let outerID = try XCTUnwrap(source.roots.first).id
        let listed = OSAllocatedUnfairLock(initialState: false)
        source.fault.withLock {
            $0 = .aroundDiscovery(before: {
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                try FileManager.default.createSymbolicLink(at: child.appendingPathComponent("entry.jsonl"), withDestinationURL: archived)
            }, after: { result in
                XCTAssertNotNil(result.preflightDirectoryPaths[outerID])
                XCTAssertTrue(result.nestedRootVisits.isEmpty)
                XCTAssertTrue(result.files.isEmpty)
                XCTAssertEqual(result.rejectedFileLinks.count, 1)
                try FileManager.default.removeItem(at: child)
                listed.withLock { $0 = true }
            })
        }
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)])
        XCTAssertTrue(listed.withLock { $0 })
        XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent)
        XCTAssertTrue(keepsBackoff)
    }

    func testStaleLegacyEntryUnderNonDirectoryDoesNotDisputeNestedRootAbsence() async throws {
        let parent = try directory()
        let outer = parent.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
        let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            try Data().write(to: child)
            XCTAssertEqual(NestedDirectoryStatus.observe(child.path), .notDirectory)
            let file = DiscoveredSourceFile(agent: .claudeCode, root: outer,
                url: child.appendingPathComponent("old.jsonl"), format: .claudeJSONL)
            try FileManager.default.removeItem(at: child)
            return [file]
        })
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)])
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertFalse(keepsBackoff)
    }

    func testDiscoveredSourceFileCapturesOnlyExistingListingParents() throws {
        let parent = try directory()
        let observedParent = TraceFileIO.canonicalPath(parent.path).path
        let present = parent.appendingPathComponent("present.jsonl")
        try Data(line(1).utf8).write(to: present)
        let broken = parent.appendingPathComponent("broken.jsonl")
        try FileManager.default.createSymbolicLink(at: broken, withDestinationURL: parent.appendingPathComponent("gone.jsonl"))
        func entry(_ url: URL) -> DiscoveredSourceFile {
            .init(agent: .claudeCode, root: parent, url: url, format: .claudeJSONL)
        }
        XCTAssertEqual(entry(present).listedParentPath, observedParent, "present file")
        XCTAssertEqual(entry(broken).listedParentPath, observedParent, "broken link in a present folder")
        XCTAssertEqual(entry(parent.appendingPathComponent("deleted.jsonl")).listedParentPath, observedParent, "missing leaf")
        XCTAssertNil(entry(parent.appendingPathComponent("Gone/old.jsonl")).listedParentPath, "missing folder")
        XCTAssertNil(entry(present.appendingPathComponent("old.jsonl")).listedParentPath, "non-directory parent")
        XCTAssertEqual(MemoryLayout<DiscoveredSourceFile>.stride, 120)

        // Entries listed in their canonical path's folder reuse that path and allocate nothing.
        let sibling = parent.appendingPathComponent("sibling.jsonl")
        try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: present)
        let other = parent.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let elsewhere = other.appendingPathComponent("elsewhere.jsonl")
        try FileManager.default.createSymbolicLink(at: elsewhere, withDestinationURL: present)
        XCTAssertEqual(entry(sibling).listedParentPath, observedParent, "link to a sibling")
        for (url, label) in [(present, "present file storage"), (broken, "broken link storage"),
                             (parent.appendingPathComponent("deleted.jsonl"), "missing leaf storage"), (sibling, "sibling link storage")] {
            XCTAssertFalse(entry(url).allocatesDiscoveryStorageForTesting, label)
        }
        let observedOther = TraceFileIO.canonicalPath(other.path).path
        var linked = entry(elsewhere)
        XCTAssertEqual(linked.canonicalPath, TraceFileIO.canonicalPath(present.path), "link resolves to its target")
        XCTAssertEqual(linked.listedParentPath, observedOther, "link to another folder keeps its own folder")
        XCTAssertTrue(linked.allocatesDiscoveryStorageForTesting, "link to another folder storage")
        let failure = DiscoveryFailure(agent: .claudeCode, root: parent, path: elsewhere.path, message: "unavailable")
        linked.discoveryFailure = failure
        XCTAssertEqual(linked.discoveryFailure, failure, "failure stored with a parent")
        XCTAssertEqual(linked.listedParentPath, observedOther, "parent kept when a failure is set")
        linked.discoveryFailure = nil
        XCTAssertNil(linked.discoveryFailure, "failure cleared with a parent")
        XCTAssertEqual(linked.listedParentPath, observedOther, "parent kept when a failure is cleared")
        var regular = entry(present)
        regular.discoveryFailure = failure
        XCTAssertEqual(regular.discoveryFailure, failure, "failure stored without a parent")
        XCTAssertEqual(regular.listedParentPath, observedParent, "canonical parent kept when a failure is set")
        regular.discoveryFailure = nil
        XCTAssertFalse(regular.allocatesDiscoveryStorageForTesting, "storage released when the failure is cleared")
    }

    func testScanPathSpellingStripsPrivateAliasesWithoutLookup() {
        let gone = "/private/var/folders/trace-\(UUID().uuidString)/Gone"
        XCTAssertEqual(TraceFileIO.scanPathSpelling(gone), String(gone.dropFirst("/private".count)), "missing folder under /var")
        XCTAssertEqual(TraceFileIO.scanPathSpelling("/private/tmp"), "/tmp", "alias itself")
        XCTAssertEqual(TraceFileIO.scanPathSpelling("/private/etc/hosts"), "/etc/hosts", "etc")
        XCTAssertEqual(TraceFileIO.scanPathSpelling("/private/var/\u{0301}x"), "/var/\u{0301}x", "leading combining mark")
        for unchanged in ["/private/other/x", "/private/varx/y", "/privateer/x", "/private", "/private/",
                          "/var/x", "/Volumes/private/var/x"] {
            XCTAssertEqual(TraceFileIO.scanPathSpelling(unchanged), unchanged, "unchanged: \(unchanged)")
        }
    }

    func testListedParentInPrivateSpellingDisputesNestedRootAbsence() async throws {
        // realpath spells temporary folders through /private. A parent whose folder vanishes
        // before a later lookup could shorten that spelling must still match the nested root.
        let parent = try directory()
        guard let resolvedParent = realpath(parent.path, nil) else { throw POSIXError(.ENOENT) }
        let privateSpelling = String(cString: resolvedParent).hasPrefix("/private/")
        free(resolvedParent)
        guard privateSpelling else { throw XCTSkip("Requires a temporary folder under /private") }
        let outer = parent.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: false)
        let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
        let session = Data(line(1).utf8)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let url = child.appendingPathComponent("entry.jsonl")
            try session.write(to: url)
            guard let resolved = realpath(child.path, nil) else { throw POSIXError(.ENOENT) }
            let listedParent = String(cString: resolved)
            free(resolved)
            let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, canonicalPath: TraceFileIO.canonicalPath(url.path),
                format: .claudeJSONL, discoveryPath: url.path, listedParentPath: listedParent)
            try FileManager.default.removeItem(at: child)
            return [file]
        })
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)])
        XCTAssertEqual(calls.withLock { $0 }, 1, "listed once")
        XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent, "child absent")
        XCTAssertTrue(keepsBackoff, "a /private listing spelling must dispute the nested root's absence")
    }

    func testLegacyListingThroughInRootDirectoryLinkRecordsScannedRoot() async throws {
        // A legacy adapter with no preflight lists its root through a folder link inside it. The
        // listed parent resolves to the link's target, outside the root. The root's own failed
        // verification disputes its absence, but only a recorded directory shows that an
        // enclosing root, here another agent's, existed too.
        for (listsEntry, usesPrivateSpelling) in [(false, false), (true, false), (true, true)] {
            let manager = FileManager.default
            let parent = try directory()
            let enclosing = parent.appendingPathComponent("Ext/Outer")
            let root: URL
            if usesPrivateSpelling {
                guard let resolved = realpath(parent.path, nil) else { throw POSIXError(.ENOENT) }
                let privatePath = String(cString: resolved)
                free(resolved)
                guard privatePath.hasPrefix("/private/") else {
                    throw XCTSkip("Requires a temporary folder under /private")
                }
                root = URL(fileURLWithPath: privatePath).appendingPathComponent("Ext/Outer/Root")
            } else {
                root = enclosing.appendingPathComponent("Root")
            }
            let external = parent.appendingPathComponent("External")
            try manager.createDirectory(at: enclosing.deletingLastPathComponent(), withIntermediateDirectories: false)
            try manager.createDirectory(at: external, withIntermediateDirectories: false)
            try Data(line(1).utf8).write(to: external.appendingPathComponent("a.jsonl"))
            let scannedRoot = SourceRoot(agent: .claudeCode, url: root, isDefault: false)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [scannedRoot]), listing: {
                guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
                let manager = FileManager.default
                try manager.createDirectory(at: root, withIntermediateDirectories: true)
                try manager.createSymbolicLink(at: root.appendingPathComponent("proj"), withDestinationURL: external)
                var file = DiscoveredSourceFile(agent: .claudeCode, root: root,
                    url: root.appendingPathComponent("proj/a.jsonl"), format: .claudeJSONL)
                XCTAssertEqual(file.listedParentPath, TraceFileIO.canonicalPath(external.path).path,
                    "parent is the link target, lists entry: \(listsEntry)")
                let physicalRoot = TraceFileIO.canonicalPath(root.path).path
                XCTAssertEqual(file.observedRootPath, physicalRoot)
                file.discoveryFailure = .init(agent: .claudeCode, root: root, path: file.discoveryPath, message: "unavailable")
                XCTAssertEqual(file.observedRootPath, physicalRoot)
                file.discoveryFailure = nil
                XCTAssertEqual(file.observedRootPath, physicalRoot)
                try manager.removeItem(at: enclosing)
                return listsEntry ? [file] : []
            })
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: enclosing.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: enclosing)])
            XCTAssertEqual(calls.withLock { $0 }, 1, "listed once, lists entry: \(listsEntry)")
            XCTAssertTrue(NestedDirectoryStatus.observe(enclosing.path).isAbsent, "enclosing root absent, lists entry: \(listsEntry)")
            XCTAssertEqual(keepsBackoff, listsEntry,
                "only a listing through the in-root folder link disputes the enclosing root, lists entry: \(listsEntry)")
        }
    }

    func testRepointedRootAliasDoesNotRecordCapturedRootLexically() async throws {
        // The root is configured through a link, so its entries' configured spelling can name
        // another tree while the link points elsewhere. That listing must not record the captured
        // root, or the enclosing root would look present.
        let manager = FileManager.default
        let parent = try directory()
        let enclosing = parent.appendingPathComponent("Ext/Outer")
        let captured = enclosing.appendingPathComponent("A")
        let replacement = parent.appendingPathComponent("B")
        let alias = parent.appendingPathComponent("L")
        let external = parent.appendingPathComponent("External")
        let earlier = parent.appendingPathComponent("Earlier")
        try manager.createDirectory(at: captured, withIntermediateDirectories: true)
        for folder in [replacement, external, earlier] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try Data(line(1).utf8).write(to: external.appendingPathComponent("a.jsonl"))
        try manager.createSymbolicLink(at: replacement.appendingPathComponent("proj"), withDestinationURL: external)
        try manager.createSymbolicLink(at: alias, withDestinationURL: captured)
        // The pass captures A as the alias root's scan path. An earlier source removes the
        // enclosing root before the alias root's discovery.
        let remover = ProvenanceRaceSource(root: earlier)
        remover.fault.withLock {
            $0 = .aroundDiscovery(before: {}, after: { _ in try FileManager.default.removeItem(at: enclosing) })
        }
        let aliasRoot = SourceRoot(agent: .claudeCode, url: alias, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [aliasRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            let manager = FileManager.default
            try manager.removeItem(at: alias)
            try manager.createSymbolicLink(at: alias, withDestinationURL: replacement)
            let file = DiscoveredSourceFile(agent: .claudeCode, root: alias,
                url: alias.appendingPathComponent("proj/a.jsonl"), format: .claudeJSONL)
            try manager.removeItem(at: alias)
            try manager.createSymbolicLink(at: alias, withDestinationURL: captured)
            return [file]
        })
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: enclosing.appendingPathComponent("missing.jsonl"),
            after: [remover, source, GeminiSource(root: enclosing)])
        XCTAssertEqual(calls.withLock { $0 }, 1, "listed once")
        XCTAssertTrue(NestedDirectoryStatus.observe(enclosing.path).isAbsent, "enclosing root absent")
        XCTAssertFalse(keepsBackoff, "a listing through the repointed alias must not dispute the enclosing root")
    }

    func testTransientAncestorLinkDoesNotCreditAbsentEnclosingRoot() async throws {
        let manager = FileManager.default
        let parent = try directory()
        let bridge = parent.appendingPathComponent("Bridge")
        let enclosing = bridge.appendingPathComponent("Outer")
        let scanner = enclosing.appendingPathComponent("Root")
        let replacement = parent.appendingPathComponent("Replacement")
        let replacementRoot = replacement.appendingPathComponent("Outer/Root")
        let external = parent.appendingPathComponent("External")
        try manager.createDirectory(at: replacementRoot, withIntermediateDirectories: true)
        try manager.createDirectory(at: external, withIntermediateDirectories: false)
        try Data(line(1).utf8).write(to: external.appendingPathComponent("a.jsonl"))
        try manager.createSymbolicLink(at: replacementRoot.appendingPathComponent("proj"), withDestinationURL: external)

        let scannedRoot = SourceRoot(agent: .claudeCode, url: scanner, isDefault: false)
        let enclosingSource = GeminiSource(root: enclosing)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [scannedRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            try FileManager.default.createSymbolicLink(at: bridge, withDestinationURL: replacement)
            let file = DiscoveredSourceFile(agent: .claudeCode, root: scanner,
                url: scanner.appendingPathComponent("proj/a.jsonl"), format: .claudeJSONL)
            XCTAssertEqual(file.listedParentPath, TraceFileIO.canonicalPath(external.path).path)
            try FileManager.default.removeItem(at: bridge)
            return [file]
        })
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: enclosing.appendingPathComponent("missing.jsonl"), after: [source, enclosingSource])
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertTrue(NestedDirectoryStatus.observe(enclosing.path).isAbsent)
        XCTAssertFalse(keepsBackoff, "A transient ancestor symlink does not show the captured directory existed")
    }


    func testDataVolumeListingDisputesNestedRootAbsence() async throws {
        let manager = FileManager.default
        let parent = try directory()
        guard let resolved = realpath(parent.path, nil) else { throw POSIXError(.ENOENT) }
        let rawParent = String(cString: resolved)
        free(resolved)
        let dataParent = "/System/Volumes/Data" + rawParent
        guard rawParent.hasPrefix("/private/"), manager.fileExists(atPath: dataParent) else {
            throw XCTSkip("requires a fixture reachable through the Data volume spelling")
        }
        let outer = parent.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child")
        let external = parent.appendingPathComponent("External")
        try manager.createDirectory(at: outer, withIntermediateDirectories: false)
        try manager.createDirectory(at: external, withIntermediateDirectories: false)
        let transcript = external.appendingPathComponent("a.jsonl")
        try Data(line(1).utf8).write(to: transcript)
        let outerRoot = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [outerRoot]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: child.appendingPathComponent("link.jsonl"), withDestinationURL: transcript)
            let listedURL = URL(fileURLWithPath: dataParent + "/Outer/Child/link.jsonl")
            let file = DiscoveredSourceFile(agent: .claudeCode, root: outer, url: listedURL, format: .claudeJSONL)
            XCTAssertNotNil(file.listedParentPath)
            XCTAssertEqual(file.canonicalPath, TraceFileIO.canonicalPath(transcript.path))
            try FileManager.default.removeItem(at: child)
            return [file]
        })
        let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)])
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent)
        XCTAssertTrue(keepsBackoff, "The Data volume spelling names the same child directory")
    }

    func testMissingLeafDoesNotCreditParentAliasThatDisappearsDuringResolution() throws {
        let manager = FileManager.default
        let root = try directory()
        let outside = root.appendingPathComponent("Outside")
        let alias = root.appendingPathComponent("Child")
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: alias, withDestinationURL: outside)
        let missing = alias.appendingPathComponent("missing.jsonl")

        var removedAlias = false
        let file = DiscoveredSourceFile(agent: .claudeCode, root: root, url: missing, format: .claudeJSONL,
            beforeResolvingAncestorForTesting: {
                do {
                    try manager.removeItem(at: alias)
                    removedAlias = true
                } catch {
                    XCTFail("Could not remove the parent alias: " + error.localizedDescription)
                }
            })

        XCTAssertTrue(removedAlias)
        XCTAssertEqual(file.canonicalPath.path, TraceFileIO.canonicalPath(missing.path).path)
        XCTAssertNil(file.listedParentPath)
        XCTAssertNil(file.observedRootPath)
    }

    func testBuiltInRegularEntryKeepsListingParentWhenLeafBecomesLink() throws {
        let manager = FileManager.default
        let workspace = try directory()
        let root = workspace.appendingPathComponent("Root")
        let outside = workspace.appendingPathComponent("Outside")
        for folder in [root, outside] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let listed = root.appendingPathComponent("entry.jsonl")
        let target = outside.appendingPathComponent("target.jsonl")
        try Data(line(1).utf8).write(to: listed)
        try Data(line(1).utf8).write(to: target)
        var parentObservation = TraceFileIO.ListingParentObservation()

        let file = DiscoveredSourceFile(agent: .claudeCode, root: root, url: listed, format: .claudeJSONL,
            capturedRegularNonLink: true, parentObservation: &parentObservation, beforeResolvingAncestorForTesting: {
                do {
                    try manager.removeItem(at: listed)
                    try manager.createSymbolicLink(at: listed, withDestinationURL: target)
                } catch {
                    XCTFail("Could not replace the listed file: " + error.localizedDescription)
                }
            })

        XCTAssertEqual(file.canonicalPath, TraceFileIO.canonicalPath(target.path))
        XCTAssertEqual(file.listedParentPath, TraceFileIO.canonicalPath(root.path).path)
        XCTAssertTrue(file.capturedRegularNonLink)
    }

    func testBuiltInListingParentCacheReobservesRetargetedAlias() throws {
        let manager = FileManager.default
        let workspace = try directory()
        let first = workspace.appendingPathComponent("First")
        let second = workspace.appendingPathComponent("Second")
        for folder in [first, second] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(line(1).utf8).write(to: folder.appendingPathComponent("entry.jsonl"))
        }
        let alias = workspace.appendingPathComponent("Alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: first)
        let listed = alias.appendingPathComponent("entry.jsonl")
        var parentObservation = TraceFileIO.ListingParentObservation()
        let firstEntry = DiscoveredSourceFile(agent: .claudeCode, root: workspace, url: listed, format: .claudeJSONL,
            capturedRegularNonLink: true, parentObservation: &parentObservation)

        try manager.removeItem(at: alias)
        try manager.createSymbolicLink(at: alias, withDestinationURL: second)
        let secondEntry = DiscoveredSourceFile(agent: .claudeCode, root: workspace, url: listed, format: .claudeJSONL,
            capturedRegularNonLink: true, parentObservation: &parentObservation)

        XCTAssertEqual(firstEntry.listedParentPath, TraceFileIO.canonicalPath(first.path).path)
        XCTAssertEqual(secondEntry.listedParentPath, TraceFileIO.canonicalPath(second.path).path)
        XCTAssertFalse(secondEntry.allocatesDiscoveryStorageForTesting)
    }

    func testListedParentStillMatchesAfterAncestorCacheFills() async throws {
        let manager = FileManager.default
        let workspace = try directory()
        let outer = workspace.appendingPathComponent("Outer")
        let child = outer.appendingPathComponent("Child")
        try manager.createDirectory(at: outer, withIntermediateDirectories: false)
        let root = SourceRoot(agent: .claudeCode, url: outer, isDefault: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let source = WholeDiscoveryFallbackSource(base: .init(sourceRoots: [root]), listing: {
            guard calls.withLock({ count in count += 1; return count }) == 1 else { return [] }
            var files: [DiscoveredSourceFile] = []
            for index in 0..<300 {
                let folder = outer.appendingPathComponent("Folder-\(index)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                files.append(.init(agent: .claudeCode, root: outer,
                    url: folder.appendingPathComponent("missing.jsonl"), format: .claudeJSONL))
            }
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            files.append(.init(agent: .claudeCode, root: outer,
                url: child.appendingPathComponent("listed.jsonl"), format: .claudeJSONL))
            try FileManager.default.removeItem(at: child)
            return files
        })

        let keepsBackoff = try await retryLinkKeepsBackoff(parent: workspace,
            target: child.appendingPathComponent("missing.jsonl"), after: [source, GeminiSource(root: child)])
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertTrue(NestedDirectoryStatus.observe(child.path).isAbsent)
        XCTAssertTrue(keepsBackoff, "matching continues after the ancestor cache fills")
    }

    func testDiscoveryScopeMatcherUsesFilesystemComponentBoundaries() {
        func path(_ value: String, caseSensitive: Bool = true) -> TraceFileIO.CanonicalPath {
            .init(path: value, comparisonKey: TraceFileIO.comparisonKey(value, caseSensitive: caseSensitive),
                isCaseSensitive: caseSensitive)
        }
        let root = path("/Outer/Café")
        let sensitive = DiscoveryScopeMatcher([root])
        XCTAssertTrue(sensitive.contains(root), "same directory")
        XCTAssertTrue(sensitive.contains(path("/Outer/Cafe\u{0301}/\u{0301}child/entry.jsonl")), "canonical equivalence and leading mark")
        XCTAssertFalse(sensitive.contains(path("/Outer/café/entry.jsonl")), "case-sensitive root")
        XCTAssertFalse(sensitive.contains(path("/Outer/Café-more/entry.jsonl")), "sibling prefix")
        let insensitive = DiscoveryScopeMatcher([path(root.path, caseSensitive: false)])
        XCTAssertTrue(insensitive.contains(path("/OUTER/CAFE\u{0301}/\u{0301}entry.jsonl")), "case-insensitive root")
        XCTAssertTrue(DiscoveryScopeMatcher([path("/")]).contains(path("/\u{0301}entry.jsonl")), "filesystem root")
    }

    func testRejectedLinkMaterializationPreservesCapturedListingParent() throws {
        let parent = try directory()
        let child = parent.appendingPathComponent("Child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: child.appendingPathComponent("entry.jsonl"),
            withDestinationURL: parent.appendingPathComponent("missing-archive.jsonl"))
        let source = ClaudeCodeSource(sourceRoots: [.init(agent: .claudeCode, url: parent, isDefault: false)])
        let result = try source.discoverResult(scopedTo: nil)
        let rejected = try XCTUnwrap(result.rejectedFileLinks.first)
        let capturedParent = TraceFileIO.canonicalPath(child.path).path
        XCTAssertTrue(result.files.isEmpty)
        try FileManager.default.removeItem(at: child)
        let file = rejected.materialize()
        XCTAssertEqual(file.listedParentPath, capturedParent)
        XCTAssertNotNil(file.discoveryFailure)
    }

    func testRetryAbsenceDisputesAncestorOfCaseVariantChild() async throws {
        enum Spelling: CaseIterable { case configured, savedBeforeRename }
        for spelling in Spelling.allCases {
            let manager = FileManager.default
            let parent = try directory()
            guard try parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames == false else { throw XCTSkip("Requires a case-insensitive volume") }
            let work = parent.appendingPathComponent("Work")
            try manager.createDirectory(at: work, withIntermediateDirectories: false)
            let folder = work.appendingPathComponent("team")
            let ancestorRoot: SourceRoot
            let childRoot: SourceRoot
            switch spelling {
            case .configured:
                // Both roots are absent when configured, so each keeps the spelling it was given.
                ancestorRoot = .init(agent: .claudeCode, url: work.appendingPathComponent("Team"), isDefault: false)
                childRoot = .init(agent: .claudeCode, url: folder.appendingPathComponent("Child"), isDefault: false)
            case .savedBeforeRename:
                // The child saves the on-disk spelling. The ancestor is added after a rename,
                // so the child's frozen path and the ancestor's path differ in case.
                let saved = work.appendingPathComponent("Team")
                try manager.createDirectory(at: saved.appendingPathComponent("Child"), withIntermediateDirectories: true)
                childRoot = .init(agent: .claudeCode, url: saved.appendingPathComponent("Child"), isDefault: false)
                guard rename(saved.path, folder.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                ancestorRoot = .init(agent: .claudeCode, url: folder, isDefault: false)
                try manager.removeItem(at: folder)
            }
            XCTAssertFalse(childRoot.scanPath.path.hasPrefix(ancestorRoot.scanPath.path + "/"), "\(spelling)")
            XCTAssertTrue(NestedDirectoryStatus.observe(folder.path).isAbsent)

            // The ancestor is absent throughout its discovery. The child appears only while it
            // is discovered, and the ancestor's folder is gone before the link is classified.
            let ancestor = ClaudeCodeSource(sourceRoots: [ancestorRoot])
            let owner = ProvenanceRaceSource(sourceRoot: childRoot)
            let child = folder.appendingPathComponent("Child")
            let session = Data(line(1).utf8)
            let removed = OSAllocatedUnfairLock(initialState: false)
            owner.fault.withLock {
                $0 = .aroundDiscovery(before: {
                    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
                    try session.write(to: child.appendingPathComponent("present.jsonl"))
                }, after: { result in
                    XCTAssertEqual(result.files.count, 1)
                    try FileManager.default.removeItem(at: folder)
                    removed.withLock { $0 = true }
                })
            }
            // Only the ancestor's spelling contains the target byte for byte.
            let keepsBackoff = try await retryLinkKeepsBackoff(parent: parent,
                target: ancestorRoot.url.appendingPathComponent("Child/missing.jsonl"), after: [ancestor, owner])
            XCTAssertTrue(removed.withLock { $0 }, "hook ran, \(spelling)")
            XCTAssertTrue(NestedDirectoryStatus.observe(folder.path).isAbsent)
            XCTAssertTrue(keepsBackoff, "\(spelling)")
        }
    }

    func testReportedDirectoryEntryNamesNeedOnlySearchPermission() throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires an unprivileged user") }
        let manager = FileManager.default
        let parent = try directory()
        let caseInsensitive = try parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        let work = parent.appendingPathComponent("Work")
        try manager.createDirectory(at: work.appendingPathComponent("Team"), withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o111], ofItemAtPath: work.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: work.path) }
        let readable = open(work.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let failure = errno
        if readable >= 0 { close(readable) }
        XCTAssertLessThan(readable, 0, "The fixture folder must not be readable")
        XCTAssertEqual(failure, EACCES)

        // A different-case lookup reports the on-disk name only where the volume folds case.
        let names = SourceRoot.withReportedDirectoryEntryNames(inDirectory: work.path) { observe in
            [observe("Team")] + (caseInsensitive ? [observe("TEAM")] : [])
        }
        XCTAssertEqual(names, caseInsensitive ? ["Team", "Team"] : ["Team"])
    }

    func testHasCurrentScanPathKeepsSavedRuleInsideAbsentVolume() throws {
        let manager = FileManager.default
        let containingVolume = UUID()
        let separateVolume = UUID()
        for workIsSeparateVolume in [true, false] {
            let parent = try directory()
            let volume = parent.appendingPathComponent("Work")
            let logs = volume.appendingPathComponent("Team/Logs")
            let direct = parent.appendingPathComponent("direct")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: direct, withDestinationURL: logs)
            let canonical = TraceFileIO.canonicalPath(logs.path)
            let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false }, volumeUUID: { directory in
                workIsSeparateVolume && directory.pathComponents.contains("Work") ? separateVolume : containingVolume
            })
            let root = SourceRoot(agent: .claudeCode, url: direct, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
                hasSymlinkedComponent: true, probeOverrides: capture)

            try manager.removeItem(at: volume)
            try manager.removeItem(at: direct)
            try manager.createSymbolicLink(at: direct, withDestinationURL: volume.appendingPathComponent("Team/LOGS"))
            let sensitive = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true })
            XCTAssertEqual(root.hasCurrentScanPath(root.scanPath, probeOverrides: sensitive), workIsSeparateVolume,
                workIsSeparateVolume
                    ? "An absent volume keeps the case rule saved for names inside it"
                    : "Folders missing from the containing volume take its live case rule")
        }
    }

    func testHasCurrentScanPathUsesResolvedVolumeBelowDanglingPortal() throws {
        let manager = FileManager.default
        let containingVolume = UUID()
        let mountedVolume = UUID()
        for liveWorkIsSensitive in [false, true] {
            let parent = try directory()
            let work = parent.appendingPathComponent("Work")
            let team = work.appendingPathComponent("Team")
            let logs = team.appendingPathComponent("Logs")
            let portal = parent.appendingPathComponent("portal")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: team.appendingPathComponent("alias"), withDestinationURL: logs)
            try manager.createSymbolicLink(at: portal, withDestinationURL: team)
            try manager.createSymbolicLink(at: source, withDestinationURL: portal.appendingPathComponent("alias"))

            let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false }, volumeUUID: { directory in
                !liveWorkIsSensitive || directory.pathComponents.contains("Work") ? mountedVolume : containingVolume
            })
            let canonical = TraceFileIO.canonicalPath(logs.path)
            let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
                hasSymlinkedComponent: true, probeOverrides: capture)
            try manager.removeItem(at: team)
            try manager.removeItem(at: source)
            try manager.createSymbolicLink(at: source, withDestinationURL: portal.appendingPathComponent("ALIAS"))

            let live = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { directory in
                directory.pathComponents.contains("Work") == liveWorkIsSensitive
            }, volumeUUID: { directory in
                directory.pathComponents.contains("Work") ? mountedVolume : containingVolume
            })
            XCTAssertEqual(root.hasCurrentScanPath(root.scanPath, probeOverrides: live), !liveWorkIsSensitive)
        }
    }

    func testHasCurrentScanPathDistinguishesBackingDirectoryFromReplacementMount() throws {
        let manager = FileManager.default
        let containingVolume = UUID()
        let mountedVolume = UUID()
        let replacementVolume = UUID()
        let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { directory in
            !directory.pathComponents.contains("Work")
        }, volumeUUID: { directory in
            directory.pathComponents.contains("Work") ? mountedVolume : containingVolume
        })
        // lstat on a case-insensitive test host finds either spelling. Match names by bytes,
        // as the case-sensitive backing filesystem would, and report the entry's own identity.
        let exactNames: (URL) -> SourceRoot.ScanPathEntry? = { entry in
            guard let names = try? manager.contentsOfDirectory(atPath: entry.deletingLastPathComponent().path) else {
                return .unavailable
            }
            guard names.contains(where: { $0.utf8.elementsEqual(entry.lastPathComponent.utf8) }) else { return .missing }
            var info = stat()
            return lstat(entry.path, &info) == 0 ? .found(device: info.st_dev, inode: info.st_ino) : .unavailable
        }
        let backing = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true }, volumeUUID: { _ in containingVolume },
            entry: exactNames)
        let replacement = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true }, volumeUUID: { directory in
            directory.pathComponents.contains("Work") ? replacementVolume : containingVolume
        })
        let movedMount = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true }, volumeUUID: { _ in mountedVolume })

        // Work stands in for an insensitive volume mounted on a sensitive one. The case-only
        // change is directly below the mount point or one folder deeper.
        for retarget in ["Team/LOGS", "TEAM/Logs"] {
            let parent = try directory()
            let work = parent.appendingPathComponent("Work")
            let logs = work.appendingPathComponent("Team/Logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: source, withDestinationURL: logs)
            let canonical = TraceFileIO.canonicalPath(logs.path)
            let linked = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
                hasSymlinkedComponent: true, probeOverrides: capture)
            // A root without links compares its configured spelling as text.
            let unlinked = SourceRoot(agent: .claudeCode, url: work.appendingPathComponent(retarget), isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
                probeOverrides: capture)
            try manager.removeItem(at: work.appendingPathComponent("Team"))
            try manager.removeItem(at: source)
            try manager.createSymbolicLink(at: source, withDestinationURL: work.appendingPathComponent(retarget))

            for (name, root) in [("linked", linked), ("unlinked", unlinked)] {
                let label = "\(name) root at \(retarget)"
                XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing), label)
                XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: replacement), label)
                XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: movedMount), label)
            }

            if retarget == "TEAM/Logs" {
                var unreadableBacking = backing
                unreadableBacking.entry = { _ in .unavailable }
                XCTAssertFalse(linked.hasCurrentScanPath(linked.scanPath, probeOverrides: unreadableBacking),
                    "An unreadable backing folder cannot prove both spellings absent")
                XCTAssertFalse(unlinked.hasCurrentScanPath(unlinked.scanPath, probeOverrides: unreadableBacking),
                    "An unreadable backing folder cannot prove both spellings absent")

                let currentTeam = work.appendingPathComponent("TEAM")
                try manager.createDirectory(at: currentTeam, withIntermediateDirectories: false)
                XCTAssertFalse(manager.fileExists(atPath: logs.path))
                XCTAssertFalse(manager.fileExists(atPath: work.appendingPathComponent(retarget).path))
                XCTAssertFalse(linked.hasCurrentScanPath(linked.scanPath, probeOverrides: backing),
                    "The link was retargeted to a live backing directory")
                XCTAssertFalse(unlinked.hasCurrentScanPath(unlinked.scanPath, probeOverrides: backing),
                    "The configured spelling reaches a live backing directory")

                try manager.removeItem(at: currentTeam)
                let savedTeam = work.appendingPathComponent("Team")
                try manager.createSymbolicLink(at: savedTeam, withDestinationURL: work.appendingPathComponent("missing"))
                var danglingBacking = backing
                danglingBacking.linkDestination = { path in
                    // A case-insensitive test host can read the dangling Team link through TEAM.
                    guard URL(fileURLWithPath: path).lastPathComponent != "TEAM" else { return nil }
                    return try? manager.destinationOfSymbolicLink(atPath: path)
                }
                XCTAssertFalse(linked.hasCurrentScanPath(linked.scanPath, probeOverrides: danglingBacking),
                    "The saved spelling names a dangling link on the backing filesystem")
                XCTAssertFalse(unlinked.hasCurrentScanPath(unlinked.scanPath, probeOverrides: danglingBacking),
                    "The saved spelling names a dangling link on the backing filesystem")
                danglingBacking.entry = nil
                for (name, root) in [("linked", linked), ("unlinked", unlinked)] {
                    XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: danglingBacking),
                        "The filesystem lookup finds a dangling link at the saved spelling (\(name))")
                }
                // The case-insensitive test host also finds the Team link through TEAM. Hide
                // that spelling so only the saved spelling's filesystem lookup finds the link.
                danglingBacking.entry = { $0.lastPathComponent == "TEAM" ? .missing : nil }
                for (name, root) in [("linked", linked), ("unlinked", unlinked)] {
                    XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: danglingBacking),
                        "Only the saved spelling's lookup finds the dangling link (\(name))")
                }
            }
        }
    }

    func testHasCurrentScanPathDistinguishesUnicodeBackingEntries() throws {
        // Knot differs from the saved Kelvin-sign spelling by case. ASCII Knot is canonically
        // equivalent to it, so String equality cannot skip the backing-entry proof.
        for retarget in ["knot/hop", "Knot/hop"] {
            let manager = FileManager.default
            let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
            let work = parent.appendingPathComponent("Work")
            let kelvinName = "\u{212A}not"
            let hiddenFolder = work.appendingPathComponent(kelvinName)
            let hiddenLink = hiddenFolder.appendingPathComponent("hop")
            let logs = work.appendingPathComponent("Knot/Logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            try manager.createDirectory(at: hiddenFolder, withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: hiddenLink.path)
            try manager.createSymbolicLink(atPath: hiddenLink.path, withDestinationPath: logs.path)

            // Include the fixture links in the hop chain and use one spelling of the temporary directory.
            let readFixtureLink: (String) -> String? = { path in
                guard path == source.path || path.utf8.elementsEqual(hiddenLink.path.utf8) else { return nil }
                return try? manager.destinationOfSymbolicLink(atPath: path)
            }
            let containingVolume = UUID()
            let mountedVolume = UUID()
            let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { !$0.pathComponents.contains("Work") },
                volumeUUID: { $0.pathComponents.contains("Work") ? mountedVolume : containingVolume },
                linkDestination: readFixtureLink)
            let canonical = TraceFileIO.canonicalPath(logs.path)
            let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
                hasSymlinkedComponent: true, probeOverrides: capture)
            for child in try manager.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
                try manager.removeItem(at: child)
            }
            try manager.removeItem(at: source)
            try manager.createSymbolicLink(atPath: source.path,
                withDestinationPath: work.appendingPathComponent(retarget).path)

            // Simulate a backing filesystem that distinguishes the Kelvin sign from ASCII K.
            var backing = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true },
                volumeUUID: { _ in containingVolume }, linkDestination: readFixtureLink,
                entry: { _ in .missing })
            // Deliberate: absence cannot tell equivalent spellings apart, so they count as one
            // name even on this filesystem. See `ScanPathProbe.matchesEquivalentName`.
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing), retarget)
            backing.entry = { url in
                url.lastPathComponent.utf8.elementsEqual(kelvinName.utf8) ? .found(device: 1, inode: 1) : .missing
            }
            XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing),
                "The hidden hop's spelling names a live backing entry: \(retarget)")
        }
    }

    func testHasCurrentScanPathChecksEquivalentEntryIdentity() throws {
        let scenarios = [
            (folder: "Work", savedSensitive: false, liveSensitive: true, ejected: true),
            (folder: "Work/Shared", savedSensitive: false, liveSensitive: true, ejected: true),
            (folder: "Work", savedSensitive: true, liveSensitive: true, ejected: true),
            (folder: "Work", savedSensitive: false, liveSensitive: false, ejected: true),
            (folder: "Work/Shared", savedSensitive: true, liveSensitive: false, ejected: false),
        ]
        let first = SourceRoot.ScanPathEntry.found(device: 1, inode: 1)
        let second = SourceRoot.ScanPathEntry.found(device: 1, inode: 2)
        let entries: [(SourceRoot.ScanPathEntry, SourceRoot.ScanPathEntry, Bool)] = [
            (.missing, .missing, true),
            (first, first, true),
            (first, second, false),
            (first, .found(device: 2, inode: 1), false),
            (.missing, first, false),
            (first, .missing, false),
            (.unavailable, .missing, false),
        ]
        let savedName = "\u{212A}not"
        let liveName = "Knot"
        let manager = FileManager.default
        for scenario in scenarios {
            let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
            let folder = parent.appendingPathComponent(scenario.folder)
            let saved = folder.appendingPathComponent(savedName + "/Logs")
            let live = folder.appendingPathComponent(liveName + "/Logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: saved, withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: saved.path)
            let containingVolume = UUID()
            let mountedVolume = UUID()
            let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in scenario.savedSensitive },
                volumeUUID: { $0.pathComponents.contains("Work") ? mountedVolume : containingVolume })
            let frozen = URL(fileURLWithPath: TraceFileIO.canonicalPath(saved.path).path)
            let linked = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: frozen, frozenCaseSensitive: scenario.savedSensitive,
                hasSymlinkedComponent: true, probeOverrides: capture)
            let unlinked = SourceRoot(agent: .claudeCode, url: live, isDefault: false,
                frozenScanURL: frozen, frozenCaseSensitive: scenario.savedSensitive, probeOverrides: capture)

            // Keep the old inode allocated when replacing the directory under the new spelling.
            try manager.moveItem(at: saved.deletingLastPathComponent(), to: parent.appendingPathComponent("old"))
            try manager.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.removeItem(at: source)
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: live.path)
            let current = TraceFileIO.canonicalPath(live.path).path
            XCTAssertEqual(current, frozen.path)
            XCTAssertFalse(current.utf8.elementsEqual(frozen.path.utf8))
            XCTAssertTrue(NestedDirectoryStatus.observe(frozen.path).isAbsent)

            for (savedEntry, liveEntry, expected) in entries {
                var lookedUp: Set<[UInt8]> = []
                let probe = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in scenario.liveSensitive },
                    volumeUUID: { !scenario.ejected && $0.pathComponents.contains("Work") ? mountedVolume : containingVolume },
                    entry: { url in
                        let name = url.lastPathComponent.utf8
                        if name.elementsEqual(savedName.utf8) {
                            lookedUp.insert(Array(name))
                            return savedEntry
                        }
                        if name.elementsEqual(liveName.utf8) {
                            lookedUp.insert(Array(name))
                            return liveEntry
                        }
                        return nil
                    })
                for (name, root) in [("linked", linked), ("unlinked", unlinked)] {
                    lookedUp.removeAll()
                    XCTAssertEqual(root.hasCurrentScanPath(root.scanPath, probeOverrides: probe), expected,
                        "\(name), \(scenario), \(savedEntry) / \(liveEntry)")
                    XCTAssertEqual(lookedUp, [Array(savedName.utf8), Array(liveName.utf8)],
                        "\(name), \(scenario)")
                }
            }
        }
    }

    func testHasCurrentScanPathAcceptsEquivalentNamesForOneBackingEntry() throws {
        let manager = FileManager.default
        let containingVolume = UUID()
        let mountedVolume = UUID()
        let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { !$0.pathComponents.contains("Work") },
            volumeUUID: { $0.pathComponents.contains("Work") ? mountedVolume : containingVolume })

        let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
        let work = parent.appendingPathComponent("Work")
        let saved = work.appendingPathComponent("\u{212A}not/Logs")
        let live = work.appendingPathComponent("Knot/Logs")
        let source = parent.appendingPathComponent("source")
        try manager.createDirectory(at: saved, withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: source.path, withDestinationPath: saved.path)
        let frozen = URL(fileURLWithPath: TraceFileIO.canonicalPath(saved.path).path)
        let linked = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: frozen, frozenCaseSensitive: false, hasSymlinkedComponent: true, probeOverrides: capture)
        let unlinked = SourceRoot(agent: .claudeCode, url: live, isDefault: false,
            frozenScanURL: frozen, frozenCaseSensitive: false, probeOverrides: capture)

        try manager.removeItem(at: saved.deletingLastPathComponent())
        try manager.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.removeItem(at: source)
        try manager.createSymbolicLink(atPath: source.path, withDestinationPath: live.path)

        var savedEntry = stat(), liveEntry = stat()
        try XCTSkipUnless(lstat(saved.deletingLastPathComponent().path, &savedEntry) == 0,
            "The fixture volume must resolve canonically equivalent names")
        XCTAssertEqual(lstat(live.deletingLastPathComponent().path, &liveEntry), 0)
        XCTAssertEqual(savedEntry.st_dev, liveEntry.st_dev)
        XCTAssertEqual(savedEntry.st_ino, liveEntry.st_ino)
        XCTAssertTrue(NestedDirectoryStatus.observe(frozen.path).isAbsent)
        XCTAssertFalse(TraceFileIO.canonicalPath(live.path).path.utf8.elementsEqual(frozen.path.utf8))
        let backing = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true },
            volumeUUID: { _ in containingVolume })
        for (name, root) in [("linked", linked), ("unlinked", unlinked)] {
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing),
                "The \(name) root still names the same missing Logs directory")
        }
    }

    func testHasCurrentScanPathAcceptsEquivalentSpellingBelowAbsentParent() throws {
        // Neither spelling can have an entry below a missing folder or a file, so the roots
        // still name their unchanged path. An unreadable folder proves nothing.
        enum Absence: CaseIterable { case workRemoved, workReplacedByFile, outerReplacedByFile, outerUnreadable }
        let manager = FileManager.default
        for absence in Absence.allCases {
            let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
            let outer = parent.appendingPathComponent("Outer")
            let work = outer.appendingPathComponent("Work")
            // The folder is stored with the Kelvin sign. Every root names it with ASCII K.
            let stored = work.appendingPathComponent("\u{212A}not/Logs")
            let configured = work.appendingPathComponent("Knot/Logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: stored, withIntermediateDirectories: true)
            try XCTSkipUnless(manager.fileExists(atPath: configured.path),
                "The fixture volume must resolve canonically equivalent names")
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: configured.path)

            let frozen = URL(fileURLWithPath: TraceFileIO.canonicalPath(configured.path).path)
            XCTAssertFalse(frozen.path.utf8.elementsEqual(configured.path.utf8),
                "The frozen path takes the stored spelling")
            let saved = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
                frozenScanURL: frozen, frozenCaseSensitive: false)
            // Nothing is saved for a case-sensitive root without links.
            let unsaved = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
                frozenScanURL: frozen, frozenCaseSensitive: true)
            let linked = SourceRoot(agent: .claudeCode, url: source, isDefault: false)
            XCTAssertTrue(linked.scanPath.path.utf8.elementsEqual(frozen.path.utf8))
            let roots = [("saved", saved), ("unsaved", unsaved), ("linked", linked)]

            switch absence {
            case .workRemoved:
                try manager.removeItem(at: work)
            case .workReplacedByFile:
                try manager.removeItem(at: work)
                try Data().write(to: work)
            case .outerReplacedByFile:
                try manager.removeItem(at: outer)
                try Data().write(to: outer)
            case .outerUnreadable:
                XCTAssertEqual(chmod(outer.path, 0), 0)
                addTeardownBlock { chmod(outer.path, 0o755) }
                var info = stat()
                // Permissions do not stop a privileged test runner.
                guard stat(work.path, &info) != 0 else {
                    chmod(outer.path, 0o755)
                    continue
                }
                for (name, root) in roots {
                    XCTAssertFalse(root.hasCurrentScanPath(root.scanPath),
                        "An unreadable folder cannot prove the \(name) root's spellings absent")
                }
                chmod(outer.path, 0o755)
                continue
            }

            XCTAssertTrue(NestedDirectoryStatus.observe(frozen.path).isAbsent, "\(absence)")
            XCTAssertFalse(TraceFileIO.canonicalPath(configured.path).path.utf8.elementsEqual(frozen.path.utf8),
                "The current path keeps the configured spelling once the stored one is out of reach")
            for (name, root) in roots {
                XCTAssertTrue(root.hasCurrentScanPath(root.scanPath),
                    "The \(name) root names its unchanged path: \(absence)")
            }
        }
    }

    func testHasCurrentScanPathAcceptsCaseVariantBelowFile() throws {
        // A case-only spelling below a file names the same missing path as the stored one,
        // as a canonically equivalent spelling does.
        enum Blocker: CaseIterable { case workReplacedByFile, outerReplacedByFile }
        let manager = FileManager.default
        for blocker in Blocker.allCases {
            let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
            let outer = parent.appendingPathComponent("Outer")
            let work = outer.appendingPathComponent("Work")
            let stored = work.appendingPathComponent("Logs")
            let configured = work.appendingPathComponent("logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: stored, withIntermediateDirectories: true)
            try XCTSkipUnless(manager.fileExists(atPath: configured.path),
                "The fixture volume must resolve case variants")
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: configured.path)

            // Freeze the stored spelling whichever spelling canonicalPath returns.
            let saved = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
                frozenScanURL: stored, frozenCaseSensitive: false)
            let linked = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: stored, frozenCaseSensitive: false, hasSymlinkedComponent: true)
            let roots = [("saved", saved), ("linked", linked)]
            for (name, root) in roots {
                XCTAssertTrue(root.hasCurrentScanPath(root.scanPath), "The \(name) root before \(blocker)")
            }

            switch blocker {
            case .workReplacedByFile:
                try manager.removeItem(at: work)
                try Data().write(to: work)
            case .outerReplacedByFile:
                try manager.removeItem(at: outer)
                try Data().write(to: outer)
            }

            XCTAssertTrue(NestedDirectoryStatus.observe(stored.path).isAbsent, "\(blocker)")
            XCTAssertFalse(TraceFileIO.canonicalPath(configured.path).path.utf8.elementsEqual(stored.path.utf8),
                "The current path keeps the configured spelling below the file")
            for (name, root) in roots {
                XCTAssertTrue(root.hasCurrentScanPath(root.scanPath),
                    "The \(name) root names its unchanged path: \(blocker)")
            }
        }
    }

    func testHasCurrentScanPathRequiresSharedBlockerBelowDistinctParentSpellings() throws {
        // The lower saved name differs from the live one by Unicode equivalence or not at all.
        // Either way the folded parent names must reach one entry before one file explains both.
        let manager = FileManager.default
        for lower in ["\u{212A}not", "Knot"] {
            let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
            let savedParent = parent.appendingPathComponent("Straße")
            let liveParent = parent.appendingPathComponent("STRASSE")
            let saved = savedParent.appendingPathComponent(lower + "/Logs")
            let live = liveParent.appendingPathComponent("Knot/Logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: saved, withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: saved.path)
            var probe = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in false })
            let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: saved, frozenCaseSensitive: false, hasSymlinkedComponent: true, probeOverrides: probe)
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: probe), lower)

            try manager.removeItem(at: savedParent)
            try Data().write(to: liveParent)
            if !manager.fileExists(atPath: savedParent.path) {
                try manager.linkItem(at: liveParent, to: savedParent)
            }
            try manager.removeItem(at: source)
            try manager.createSymbolicLink(atPath: source.path, withDestinationPath: live.path)
            XCTAssertEqual(NestedDirectoryStatus.observe(root.scanPath.path), .ancestorNotDirectory, lower)
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: probe),
                "Both spellings reach the same blocking file (\(lower))")

            var blocker = stat()
            XCTAssertEqual(lstat(liveParent.path, &blocker), 0)
            let device = blocker.st_dev
            let distinctInode: ino_t = blocker.st_ino == 1 ? 2 : 1
            probe.entry = { entry in
                // Model a filesystem that keeps the folded names separate even when APFS joins them.
                // The probe can look the name up below /private/var, so compare the last component.
                guard entry.lastPathComponent.utf8.elementsEqual(savedParent.lastPathComponent.utf8) else { return nil }
                return .found(device: device, inode: distinctInode)
            }
            XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: probe),
                "A separate saved parent entry cannot share the live file's spelling (\(lower))")
        }
    }

    func testHasCurrentScanPathAcceptsEquivalentSpellingOnSameVolume() throws {
        let manager = FileManager.default
        // No mount changes, and the volume's case rule is sensitive. Canonically equivalent
        // spellings still name one folder, as on a normalization-insensitive volume.
        let sensitive = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true })
        let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
        let saved = parent.appendingPathComponent("\u{212A}not/Logs")
        let live = parent.appendingPathComponent("Knot/Logs")
        let source = parent.appendingPathComponent("source")
        try manager.createDirectory(at: saved, withIntermediateDirectories: true)
        try XCTSkipUnless(manager.fileExists(atPath: live.path),
            "The fixture volume must resolve canonically equivalent names")
        try manager.createSymbolicLink(atPath: source.path, withDestinationPath: saved.path)
        let frozen = URL(fileURLWithPath: TraceFileIO.canonicalPath(saved.path).path)
        let linked = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: frozen, frozenCaseSensitive: true, hasSymlinkedComponent: true, probeOverrides: sensitive)
        // Nothing is saved for a case-sensitive root without links.
        let unlinked = SourceRoot(agent: .claudeCode, url: live, isDefault: false,
            frozenScanURL: frozen, frozenCaseSensitive: true, probeOverrides: sensitive)

        // Re-create the folder under the ASCII spelling so the resolved path changes bytes.
        try manager.removeItem(at: parent.appendingPathComponent("\u{212A}not"))
        try manager.createDirectory(at: live, withIntermediateDirectories: true)
        try manager.removeItem(at: source)
        try manager.createSymbolicLink(atPath: source.path, withDestinationPath: live.path)
        XCTAssertFalse(TraceFileIO.canonicalPath(live.path).path.utf8.elementsEqual(frozen.path.utf8))

        for (name, root) in [("linked", linked), ("unlinked", unlinked)] {
            XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: sensitive),
                "The \(name) root names the same folder in an equivalent spelling")
        }
    }

    func testHasCurrentScanPathFollowsLinksWithEquivalentSpellings() throws {
        let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
        let target = parent.appendingPathComponent("Target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let kelvin = parent.appendingPathComponent("\u{212A}").path
        let ascii = parent.appendingPathComponent("K").path
        // The test host cannot hold both links. A normalization-sensitive filesystem can.
        let chain = SourceRoot.ScanPathProbeOverrides(linkDestination: { path in
            if path.utf8.elementsEqual(kelvin.utf8) { return ascii }
            if path.utf8.elementsEqual(ascii.utf8) { return target.path }
            return nil
        })
        let root = SourceRoot(agent: .claudeCode, url: URL(fileURLWithPath: kelvin), isDefault: false,
            frozenScanURL: target, frozenCaseSensitive: false, hasSymlinkedComponent: true, probeOverrides: chain)
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: chain),
            "Two links whose names String equates are not a cycle")

        let loop = SourceRoot.ScanPathProbeOverrides(linkDestination: { path in
            path.utf8.elementsEqual(kelvin.utf8) ? kelvin : nil
        })
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: loop),
            "A link that names itself is still a cycle")
    }

    func testHasCurrentScanPathProbesEachSpellingOfBackingFolder() throws {
        let manager = FileManager.default
        let containingVolume = UUID()
        let mountedVolume = UUID()
        let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { !$0.pathComponents.contains("Key") },
            volumeUUID: { $0.pathComponents.contains("Key") ? mountedVolume : containingVolume })
        let parent = URL(fileURLWithPath: TraceFileIO.canonicalPath(try directory().path).path)
        let mountPoint = parent.appendingPathComponent("Key")
        let kelvinMountPoint = parent.appendingPathComponent("\u{212A}ey")
        let logs = mountPoint.appendingPathComponent("Team/Logs")
        let source = parent.appendingPathComponent("source")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try XCTSkipUnless(manager.fileExists(atPath: kelvinMountPoint.path),
            "The fixture volume must resolve the alternate spelling of the mount point")
        try manager.createSymbolicLink(at: source, withDestinationURL: logs)
        // The frozen path spells the mount point with the Kelvin sign; the live path uses its
        // ASCII spelling on disk. Both have a case-only change directly below it.
        let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: kelvinMountPoint.appendingPathComponent("TEAM/Logs"), frozenCaseSensitive: false,
            hasSymlinkedComponent: true, probeOverrides: capture)
        try manager.removeItem(at: mountPoint.appendingPathComponent("Team"))
        try manager.removeItem(at: source)
        try manager.createSymbolicLink(at: source, withDestinationURL: mountPoint.appendingPathComponent("TEAM/Logs"))

        // Lookups arrive in the resolved folder, below /private/var rather than /var.
        var folders: Set<[UInt8]> = []
        let backing = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true },
            volumeUUID: { _ in containingVolume }, entry: { url in
                guard url.lastPathComponent == "Team" || url.lastPathComponent == "TEAM" else { return nil }
                folders.insert(Array(url.deletingLastPathComponent().lastPathComponent.utf8))
                return .missing
            })
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing))
        XCTAssertEqual(folders, [Array(kelvinMountPoint.lastPathComponent.utf8), Array(mountPoint.lastPathComponent.utf8)],
            "Each spelling of the mount point is resolved and looked up on its own")
    }

    func testExactPathKeepsCanonicallyEquivalentSpellingsApart() {
        let kelvin = SourceRoot.ExactPath("/Volumes/Work/\u{212A}not")
        let ascii = SourceRoot.ExactPath("/Volumes/Work/Knot")
        XCTAssertEqual(kelvin.path, ascii.path, "String equality joins the two spellings")
        XCTAssertNotEqual(kelvin, ascii)
        XCTAssertEqual(Set([kelvin, ascii, SourceRoot.ExactPath("/Volumes/Work/\u{212A}not")]).count, 2)
    }

    func testHasCurrentScanPathCachesBackingEntriesOnlyDuringComparison() throws {
        let manager = FileManager.default
        let parent = try directory()
        let work = parent.appendingPathComponent("Work")
        let logs = work.appendingPathComponent("Team/Logs")
        let source = parent.appendingPathComponent("source")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: source, withDestinationURL: logs)
        let containingVolume = UUID()
        let mountedVolume = UUID()
        let capture = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { !$0.pathComponents.contains("Work") },
            volumeUUID: { $0.pathComponents.contains("Work") ? mountedVolume : containingVolume })
        let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
            frozenScanURL: work.appendingPathComponent("TEAM/LOGS"), frozenCaseSensitive: false,
            hasSymlinkedComponent: true, probeOverrides: capture)
        try manager.removeItem(at: work.appendingPathComponent("Team"))
        try manager.removeItem(at: source)
        try manager.createSymbolicLink(at: source, withDestinationURL: work.appendingPathComponent("TEAM/Logs"))

        var lookups: [String: Int] = [:]
        var liveEntry = false
        let backing = SourceRoot.ScanPathProbeOverrides(caseSensitivity: { _ in true },
            volumeUUID: { _ in containingVolume }, entry: { url in
                let name = url.lastPathComponent
                lookups[name, default: 0] += 1
                return liveEntry && name == "TEAM" ? .found(device: 1, inode: 1) : .missing
            })
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing))
        XCTAssertEqual(lookups, ["Team": 1, "TEAM": 1])

        lookups.removeAll()
        liveEntry = true
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: backing))
        XCTAssertEqual(lookups, ["Team": 1, "TEAM": 1])
    }

    func testHasCurrentScanPathChecksLiveCaseAfterUnlinkedRootGainsSymlink() throws {
        let manager = FileManager.default
        let parent = try directory()
        let work = parent.appendingPathComponent("Work")
        let team = work.appendingPathComponent("Team")
        let logs = team.appendingPathComponent("Logs")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        let canonical = TraceFileIO.canonicalPath(logs.path)
        let root = SourceRoot(agent: .claudeCode, url: logs, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: false,
            probeOverrides: .init(caseSensitivity: { _ in false }))
        XCTAssertFalse(root.hasSymlinkedComponent)

        try manager.removeItem(at: team)
        let changed = work.appendingPathComponent("team")
        try manager.createSymbolicLink(at: team, withDestinationURL: changed)
        // On an insensitive test host readlink would find Team again through team.
        // Model the replacement volume distinguishing the two names.
        let readLink: (String) -> String? = { path in
            guard URL(fileURLWithPath: path).lastPathComponent != "team" else { return nil }
            return try? manager.destinationOfSymbolicLink(atPath: path)
        }
        let sensitive = SourceRoot.ScanPathProbeOverrides(
            caseSensitivity: { $0.lastPathComponent == "Work" }, linkDestination: readLink)
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: sensitive))
        let insensitive = SourceRoot.ScanPathProbeOverrides(
            caseSensitivity: { _ in false }, linkDestination: readLink, entry: { url in
                guard url.lastPathComponent == "Team" || url.lastPathComponent == "team" else { return nil }
                return .found(device: 1, inode: 1)
            })
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: insensitive))
    }

    func testHasCurrentScanPathRejectsReusedInodeAtAnotherSpelling() throws {
        let manager = FileManager.default
        // UUID-less mounts can collide. FAT, exFAT and NTFS volumes report a UUID but reuse file IDs.
        for volume in [nil, UUID()] as [UUID?] {
            let parent = try directory()
            let old = parent.appendingPathComponent("Old")
            let replacement = parent.appendingPathComponent("Replacement")
            let logs = old.appendingPathComponent("Team/Logs")
            let source = parent.appendingPathComponent("source")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: source, withDestinationURL: logs)
            let reused = SourceRoot.ScanPathProbeOverrides(volumeUUID: { _ in volume }, directoryInode: { directory in
                ["Old", "Replacement"].contains(directory.lastPathComponent) ? 42 : nil
            })
            let canonical = TraceFileIO.canonicalPath(logs.path)
            let root = SourceRoot(agent: .claudeCode, url: source, isDefault: false,
                frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: canonical.isCaseSensitive,
                hasSymlinkedComponent: true, probeOverrides: reused)

            try manager.removeItem(at: old)
            try manager.createDirectory(at: replacement, withIntermediateDirectories: true)
            try manager.removeItem(at: source)
            try manager.createSymbolicLink(at: source, withDestinationURL: replacement.appendingPathComponent("Team/Logs"))
            XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: reused),
                volume == nil ? "Volume without a UUID" : "Volume with a UUID")
        }
    }

    func testHasCurrentScanPathRequiresSameVolumeForFirmlinkAlias() throws {
        let manager = FileManager.default
        let parent = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("TraceVolumeIdentity-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: parent) }
        let volume = parent.appendingPathComponent("Work")
        let child = volume.appendingPathComponent("child")
        let real = child.appendingPathComponent("real")
        let alias = child.appendingPathComponent("alias")
        let configured = parent.appendingPathComponent("source")
        try manager.createDirectory(at: real, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: real)
        try manager.createSymbolicLink(at: configured, withDestinationURL: alias)
        let alternateChild = try Self.throughDataVolume(child)
        var original = stat()
        var alternate = stat()
        XCTAssertEqual(stat(volume.path, &original), 0)
        XCTAssertEqual(stat(alternateChild.deletingLastPathComponent().path, &alternate), 0)
        XCTAssertEqual(original.st_ino, alternate.st_ino)

        let originalVolume = UUID()
        let replacementVolume = UUID()
        let canonical = TraceFileIO.canonicalPath(real.path)
        let root = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: canonical.isCaseSensitive,
            hasSymlinkedComponent: true, probeOverrides: .init(volumeUUID: { _ in originalVolume }))
        // Network shares and some other volumes report no UUID.
        let unidentified = SourceRoot(agent: .claudeCode, url: configured, isDefault: false,
            frozenScanURL: URL(fileURLWithPath: canonical.path), frozenCaseSensitive: canonical.isCaseSensitive,
            hasSymlinkedComponent: true, probeOverrides: .init(volumeUUID: { _ in nil }))

        // Keep the mount point and its inode fixed while varying the observed volume UUID.
        try manager.removeItem(at: child)
        try manager.removeItem(at: configured)
        try manager.createSymbolicLink(at: configured, withDestinationURL: alternateChild.appendingPathComponent("alias"))
        XCTAssertTrue(root.hasCurrentScanPath(root.scanPath, probeOverrides: .init(volumeUUID: { _ in originalVolume })))
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: .init(volumeUUID: { _ in replacementVolume })))
        XCTAssertFalse(root.hasCurrentScanPath(root.scanPath, probeOverrides: .init(volumeUUID: { _ in nil })))
        XCTAssertTrue(unidentified.hasCurrentScanPath(unidentified.scanPath, probeOverrides: .init(volumeUUID: { _ in nil })),
            "Both spellings still reach the same directory on the live UUID-less mount")
        XCTAssertFalse(unidentified.hasCurrentScanPath(unidentified.scanPath,
            probeOverrides: .init(volumeUUID: { _ in originalVolume })))
    }

    func testCanonicalPathProbesCaseSensitivityOncePerVolume() throws {
        let root = try directory()
        TraceFileIO.resetVolumeCaseSensitivityCacheForTesting()
        defer { TraceFileIO.resetVolumeCaseSensitivityCacheForTesting() }

        _ = TraceFileIO.canonicalPath(root.appendingPathComponent("first/missing.jsonl").path)
        _ = TraceFileIO.canonicalPath(root.appendingPathComponent("second/missing.jsonl").path)
        XCTAssertEqual(TraceFileIO.volumeCaseSensitivityProbeCountForTesting, 1)
    }

    func testCaseSensitivityCacheUsesVolumeUUIDAndSkipsUnknownVolumes() {
        TraceFileIO.resetVolumeCaseSensitivityCacheForTesting()
        defer { TraceFileIO.resetVolumeCaseSensitivityCacheForTesting() }
        var firstVolumeProbes = 0
        var secondVolumeProbes = 0
        var unknownVolumeProbes = 0

        XCTAssertTrue(TraceFileIO.cachedVolumeCaseSensitivity(volumeID: "volume-a") {
            firstVolumeProbes += 1
            return true
        })
        XCTAssertTrue(TraceFileIO.cachedVolumeCaseSensitivity(volumeID: "volume-a") {
            firstVolumeProbes += 1
            return false
        })
        XCTAssertFalse(TraceFileIO.cachedVolumeCaseSensitivity(volumeID: "volume-b") {
            secondVolumeProbes += 1
            return false
        })
        XCTAssertTrue(TraceFileIO.cachedVolumeCaseSensitivity(volumeID: nil) {
            unknownVolumeProbes += 1
            return true
        })
        XCTAssertFalse(TraceFileIO.cachedVolumeCaseSensitivity(volumeID: nil) {
            unknownVolumeProbes += 1
            return false
        })

        XCTAssertEqual(firstVolumeProbes, 1)
        XCTAssertEqual(secondVolumeProbes, 1)
        XCTAssertEqual(unknownVolumeProbes, 2)
        XCTAssertEqual(TraceFileIO.volumeCaseSensitivityProbeCountForTesting, 2)
    }

    func testReportedVolumeCaseSensitivityAvoidsPathConfigurationProbe() {
        var pathConfigurationProbes = 0
        let detected = TraceFileIO.probeVolumeCaseSensitivity(resourceValue: false) {
            pathConfigurationProbes += 1
            return 1
        }

        XCTAssertFalse(detected)
        XCTAssertEqual(pathConfigurationProbes, 0)
    }

    func testVolumeCaseSensitivityFallsBackConservativelyWhenMetadataIsMissing() {
        var pathConfigurationProbes = 0
        let detected = TraceFileIO.probeVolumeCaseSensitivity(resourceValue: nil) {
            pathConfigurationProbes += 1
            return -1
        }

        XCTAssertTrue(detected)
        XCTAssertEqual(pathConfigurationProbes, 1)
    }

    func testFailureDetailsAndProjectSearchAcrossProviders() async throws {
        let root = try directory()
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(database: database, sources: [ClaudeCodeSource(roots: [fixtures.appendingPathComponent("Claude")]), CodexSource(root: fixtures.appendingPathComponent("Codex")), GeminiSource(root: fixtures.appendingPathComponent("Gemini"))])
        await coordinator.indexAll(scope: .everything)
        let sessions = try await database.sessions()
        for session in sessions where session.hadError {
            let failures = try await coordinator.failures(for: session)
            XCTAssertFalse(failures.isEmpty)
            XCTAssertTrue(failures.allSatisfy { !$0.detail.isEmpty })
        }
        for project in try await database.projects() {
            let page = try await database.search(
                query: "the",
                filters: .init(projectCanonicalKey: project.canonicalKey)
            )
            XCTAssertTrue(page.results.allSatisfy { $0.projectID == project.id })
        }
        let missing = try await database.search(
            query: "the",
            filters: .init(projectCanonicalKey: "missing-project")
        )
        XCTAssertTrue(missing.results.isEmpty)
    }

    func testCanonicalProjectFilterSurvivesNumericIDReuse() async throws {
        let root = try directory()
        let wanted = root.appendingPathComponent("wanted.jsonl")
        try Data(line(1, project: "/tmp/WantedProject").utf8).write(to: wanted)
        let database = try IndexDatabase(url: root.appendingPathComponent("index.sqlite"))
        let coordinator = IndexCoordinator(
            database: database, sources: [ClaudeCodeSource(roots: [root])]
        )
        await coordinator.indexAll(scope: .proseOnly)
        let originalProjects = try await database.projects()
        let original = try XCTUnwrap(
            originalProjects.first { $0.displayName == "WantedProject" }
        )

        let decoy = root.appendingPathComponent("000-decoy.jsonl")
        try Data(line(2, project: "/tmp/DecoyProject").utf8).write(to: decoy)
        await coordinator.indexAll(scope: .proseOnly, rebuild: true)
        let rebuiltProjects = try await database.projects()
        let rebuilt = try XCTUnwrap(
            rebuiltProjects.first { $0.canonicalKey == original.canonicalKey }
        )
        let replacement = try XCTUnwrap(
            rebuiltProjects.first { $0.displayName == "DecoyProject" }
        )
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertNotEqual(rebuilt.id, original.id)

        for sort in [SearchSort.recency, .relevance] {
            let page = try await database.search(
                query: "searchable",
                filters: .init(projectCanonicalKey: original.canonicalKey),
                sort: sort
            )
            XCTAssertFalse(page.results.isEmpty)
            XCTAssertTrue(page.results.allSatisfy { $0.projectName == "WantedProject" })
            XCTAssertTrue(page.results.allSatisfy {
                $0.projectCanonicalKey == original.canonicalKey
            })
        }

        let missing = try await database.search(
            query: "searchable",
            filters: .init(projectCanonicalKey: "missing-project")
        )
        XCTAssertTrue(missing.results.isEmpty)
    }
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    func nextInvocation() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}

private struct CountingSource: SessionSource {
    let base: ClaudeCodeSource
    let counter: ReadCounter
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { return try base.discover(scopedTo: paths) }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult { return try base.discoverResult(scopedTo: paths) }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        counter.increment()
        return base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        counter.increment()
        return base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }

    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        counter.increment()
        return base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct ThrowAfterIncrementalEOFSource: SessionSource {
    let base: ClaudeCodeSource
    let invocation: ReadCounter
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }

    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { return try base.discover(scopedTo: paths) }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult { return try base.discoverResult(scopedTo: paths) }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialSessionID: nil)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        let source = base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
        guard invocation.nextInvocation() > 1 else { return source }
        let state: SyntheticIncrementalFailureState
        do {
            state = try SyntheticIncrementalFailureState(file: file, offset: offset, boundary: boundary)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return AsyncThrowingStream(unfolding: { try state.next() })
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        let source = base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
        guard invocation.nextInvocation() > 1 else { return source }
        let state: SyntheticIncrementalFailureState
        do {
            state = try SyntheticIncrementalFailureState(file: file, offset: offset, boundary: boundary)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return AsyncThrowingStream(unfolding: { try state.next() })
    }

    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct SelectiveReadFailureSource: SessionSource {
    let base: ClaudeCodeSource
    let failedName: String
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }

    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { return try base.discover(scopedTo: paths) }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult { return try base.discoverResult(scopedTo: paths) }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialSessionID: nil)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        guard file.url.lastPathComponent == failedName else {
            return base.records(
                in: file, from: offset, through: boundary,
                initialSessionID: initialSessionID
            )
        }
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: SessionSourceError.malformedRecord(
                "synthetic permanent failure"
            ))
        }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        guard file.url.lastPathComponent == failedName else {
            return base.records(
                in: file, from: offset, through: boundary,
                initialContext: initialContext
            )
        }
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: SessionSourceError.malformedRecord(
                "synthetic permanent failure"
            ))
        }
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private final class MutableFailureSelection: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String>

    init(_ names: Set<String>) {
        self.names = names
    }

    func replace(with names: Set<String>) {
        lock.withLock { self.names = names }
    }

    func contains(_ name: String) -> Bool {
        lock.withLock { names.contains(name) }
    }
}

private struct MutableSelectiveReadFailureSource<Base: SessionSource>: SessionSource {
    let base: Base
    let failures: MutableFailureSelection
    var readError: @Sendable () -> any Error = { SessionSourceError.malformedRecord("synthetic selected failure") }
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }

    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { return try base.discover(scopedTo: paths) }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult { return try base.discoverResult(scopedTo: paths) }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialSessionID: nil)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        guard failures.contains(file.url.lastPathComponent) else {
            return base.records(
                in: file, from: offset, through: boundary,
                initialSessionID: initialSessionID
            )
        }
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: readError())
        }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        guard failures.contains(file.url.lastPathComponent) else {
            return base.records(
                in: file, from: offset, through: boundary,
                initialContext: initialContext
            )
        }
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: readError())
        }
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct DiscoveryAndFileFailureSource: SessionSource {
    let base: ClaudeCodeSource
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }

    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }

    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let files = try paths.map { try base.discover(scopedTo: $0) } ?? base.discover()
        return .init(
            files: files,
            failures: [.init(
                agent: agent, root: roots[0].url, path: roots[0].scanURL.path,
                message: "discovery failed"
            )]
        )
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialSessionID: nil)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: SessionSourceError.malformedRecord(
                "\(file.url.lastPathComponent) failed"
            ))
        }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: SessionSourceError.malformedRecord(
                "\(file.url.lastPathComponent) failed"
            ))
        }
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct FrozenRootDiscoverySource: SessionSource {
    let root: SourceRoot
    var agent: AgentKind { root.agent }
    var roots: [SourceRoot] { [root] }

    func discover() throws -> [DiscoveredSourceFile] {
        try discoverFiles(extensions: ["jsonl"]) { _ in .claudeJSONL }
    }

    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        try discoverFilesResult(
            extensions: ["jsonl"], scopedTo: paths
        ) { _ in .claudeJSONL }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        throw SessionSourceError.unsupportedLocator
    }
}

private struct ScopedDiscoveryFailureSource: SessionSource {
    let base: ClaudeCodeSource
    let invocation: ReadCounter
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }

    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }

    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] {
        guard invocation.nextInvocation() > 1 else {
            return try base.discover(scopedTo: paths)
        }
        throw SessionSourceError.unreadableDirectory(
            paths.sorted().first ?? "unknown", "synthetic unreadable scope"
        )
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(
            in: file, from: offset, through: boundary, initialSessionID: initialSessionID
        )
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(
            in: file, from: offset, through: boundary, initialContext: initialContext
        )
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private func discoveryReplacement(
    rootID: Int64, root: SourceRoot, scannedPath: String,
    failures: [DiscoveryFailure]
) throws -> DiscoveryErrorReplacement {
    let scope = try XCTUnwrap(root.scope(forRawPath: scannedPath))
    return DiscoveryErrorReplacement(
        rootID: rootID,
        scannedScopes: [scope.relativeScope],
        failures: normalizedDiscoveryFailures(failures, for: root)
    )
}

private struct SyntheticDiscoveryFailure: Sendable {
    let path: String
    let message: String
    var kind: DiscoveryFailure.Kind = .unreadable
    var requestedScopePath: String? = nil
}

private struct MultiScopeFailureSource: SessionSource {
    let agent = AgentKind.claudeCode
    let roots: [SourceRoot]
    let explicitFailures: [SyntheticDiscoveryFailure]?

    init(
        root: URL, isDefault: Bool = true,
        explicitFailures: [SyntheticDiscoveryFailure]? = nil
    ) {
        roots = [.init(agent: .claudeCode, url: root, isDefault: isDefault)]
        self.explicitFailures = explicitFailures
    }

    func discover() throws -> [DiscoveredSourceFile] { [] }

    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let failures = explicitFailures ?? (paths ?? [roots[0].scanURL.path]).map { path in
            SyntheticDiscoveryFailure(
                path: path,
                message: "\(URL(fileURLWithPath: path).lastPathComponent) failed"
            )
        }
        return .init(failures: failures.map { failure in
            return .init(
                agent: agent, root: roots[0].url, path: failure.path,
                message: failure.message, kind: failure.kind,
                requestedScopePath: failure.requestedScopePath
            )
        })
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func hydrate(
        fileURL: URL, format: SourceFormat, locator: RecordLocator
    ) throws -> HydratedMessage {
        throw SessionSourceError.unsupportedLocator
    }
}

private final class SyntheticIncrementalFailureState: @unchecked Sendable {
    private let cursor: JSONLineCursor
    private var pending: ArraySlice<ParsedRecord> = []
    private var reachedEOF = false

    init(file: DiscoveredSourceFile, offset: Int64, boundary: Int64?) throws {
        cursor = try JSONLineCursor(url: file.url, from: offset, through: boundary)
    }

    func next() throws -> ParsedRecord? {
        try Task.checkCancellation()
        if let record = pending.popFirst() { return record }
        if let line = try cursor.next() {
            let key = String(line.offset)
            let usage = UsageObservation(
                dedupeKey: "response-\(key)", model: "claude-sonnet-5",
                inputTokens: 1, outputTokens: 0
            )
            pending = [
                .message(.init(
                    sourceKey: key, externalID: key, sessionExternalID: "session",
                    cwd: "/tmp/project", timestampMilliseconds: 1_700_000_001_000 + line.offset,
                    role: .assistant, sections: .init(prose: "append"),
                    locator: .byteRange(offset: line.offset, length: Int64(line.data.count)),
                    model: "claude-sonnet-5", usage: usage
                )),
                .checkpoint(line.endOffset),
            ]
            return pending.popFirst()
        }
        guard !reachedEOF else { return nil }
        reachedEOF = true
        throw SessionSourceError.malformedRecord("synthetic failure after committed records")
    }
}

private struct MutatingSnapshotSource: SessionSource {
    let base: GeminiSource
    let file: URL
    let replacement: Data
    let invocation: ReadCounter
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }

    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { return try base.discover(scopedTo: paths) }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult { return try base.discoverResult(scopedTo: paths) }

    func records(
        in discovered: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: discovered, from: offset, through: boundary, initialSessionID: nil)
    }

    func records(
        in discovered: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        let number = invocation.nextInvocation()
        guard number == 2 else {
            return base.records(in: discovered, from: offset, through: boundary, initialSessionID: initialSessionID)
        }
        let state = MutateThenFailState(file: file, replacement: replacement)
        return AsyncThrowingStream(unfolding: { try state.next() })
    }

    func records(
        in discovered: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        let number = invocation.nextInvocation()
        guard number == 2 else {
            return base.records(in: discovered, from: offset, through: boundary, initialContext: initialContext)
        }
        let state = MutateThenFailState(file: file, replacement: replacement)
        return AsyncThrowingStream(unfolding: { try state.next() })
    }

    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private final class MutateThenFailState: @unchecked Sendable {
    private let file: URL
    private let replacement: Data
    private var finished = false

    init(file: URL, replacement: Data) {
        self.file = file
        self.replacement = replacement
    }

    func next() throws -> ParsedRecord? {
        guard !finished else { return nil }
        finished = true
        try replacement.write(to: file, options: .atomic)
        throw SessionSourceError.malformedRecord("synthetic mutation during snapshot scan")
    }
}

private struct QuietSnapshotSource: SessionSource {
    let agent = AgentKind.gemini
    let roots: [SourceRoot]
    let file: URL
    let gate: QuietSnapshotGate

    init(root: URL, file: URL, gate: QuietSnapshotGate) {
        roots = [.init(agent: .gemini, url: root)]
        self.file = file
        self.gate = gate
    }

    func discover() throws -> [DiscoveredSourceFile] {
        [.init(agent: .gemini, root: roots[0].url, url: file, format: .geminiJSON)]
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        let state = QuietSnapshotState(gate: gate)
        return AsyncThrowingStream(unfolding: { await state.next() })
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialSessionID: String?
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func records(
        in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?,
        initialContext: SourceReadContext
    ) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary)
    }

    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        throw SessionSourceError.unsupportedLocator
    }
}

private actor QuietSnapshotState {
    let gate: QuietSnapshotGate
    private var emitted = false

    init(gate: QuietSnapshotGate) { self.gate = gate }

    func next() async -> ParsedRecord? {
        if !emitted {
            emitted = true
            return .message(.init(
                sourceKey: "new", externalID: "new", sessionExternalID: "snapshot",
                cwd: "/tmp/project", timestampMilliseconds: 1_700_000_001_000,
                role: .user, sections: .init(prose: "replacement phrase"),
                locator: .byteRange(offset: 0, length: 1)
            ))
        }
        await gate.pauseQuietlyUntilCancelled()
        return nil
    }
}

private actor QuietSnapshotGate {
    private var paused = false

    func pauseQuietlyUntilCancelled() async {
        paused = true
        do { try await Task.sleep(for: .seconds(30)) }
        catch { }
    }

    func waitUntilPaused() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !paused {
            guard ContinuousClock.now < deadline else { throw BatchLatchError.timedOut }
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor BatchLatch {
    private var paused = false
    private var released = false
    private var pauseWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var resume: CheckedContinuation<Void, Never>?
    func pauseOnce() async {
        guard !paused else { return }
        paused = true
        pauseWaiters.values.forEach { $0.resume() }
        pauseWaiters = [:]
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks = [:]
        if !released { await withCheckedContinuation { resume = $0 } }
    }
    func waitForPause() async throws {
        if paused { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if paused {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    pauseWaiters[id] = continuation
                    timeoutTasks[id] = Task {
                        do { try await Task.sleep(for: .seconds(2)) }
                        catch { return }
                        self.timeout(id: id)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }
    func release() { released = true; resume?.resume(); resume = nil }

    private func timeout(id: UUID) {
        guard let continuation = pauseWaiters.removeValue(forKey: id) else { return }
        timeoutTasks[id] = nil
        continuation.resume(throwing: BatchLatchError.timedOut)
    }

    private func cancelWaiter(id: UUID) {
        guard let continuation = pauseWaiters.removeValue(forKey: id) else { return }
        timeoutTasks.removeValue(forKey: id)?.cancel()
        continuation.resume(throwing: CancellationError())
    }
}

private enum BatchLatchError: Error { case timedOut }

private final class IndexErrorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    func receive(_ progress: IndexProgress) {
        lock.withLock {
            if let error = progress.error { stored = error }
        }
    }

    var error: String? { lock.withLock { stored } }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTerminal: IndexProgress?
    private var firstUpdate: IndexProgress?
    func receive(_ update: IndexProgress) {
        lock.withLock {
            if firstUpdate == nil { firstUpdate = update }
            if [.complete, .cancelled, .failed].contains(update.phase) { lastTerminal = update }
        }
    }
    var initial: IndexProgress? { lock.withLock { firstUpdate } }
    var terminal: IndexProgress? { lock.withLock { lastTerminal } }
}

private actor RunRecorder {
    var terminalPhases: [IndexProgress.Phase] = []
    var terminalActivities: [IndexActivity] = []
    private var nextTerminal: XCTestExpectation?
    func observeNextTerminal(_ expectation: XCTestExpectation) { nextTerminal = expectation }
    func receive(_ progress: IndexProgress) {
        if [.complete, .cancelled, .failed].contains(progress.phase) {
            terminalPhases.append(progress.phase)
            terminalActivities.append(progress.activity)
            nextTerminal?.fulfill()
            nextTerminal = nil
        }
    }
}

private actor CompletionRecorder {
    struct Entry: Sendable {
        let activity: IndexActivity
        let watermarks: [String: UInt64]
    }

    private(set) var values: [Entry] = []

    func receive(activity: IndexActivity, watermarks: [String: UInt64]) {
        values.append(.init(activity: activity, watermarks: watermarks))
    }
}

private actor SafetyRecorder {
    private(set) var count = 0
    func receive() { count += 1 }
}

private struct DiscoveryCountingSource: SessionSource {
    let base: ClaudeCodeSource
    let counter: ReadCounter
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { counter.increment(); return try base.discover() }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { counter.increment(); return try base.discover(scopedTo: paths) }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult { counter.increment(); return try base.discoverResult(scopedTo: paths) }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private actor CheckpointFailureGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        guard !released else { return }
        entered = true
        await withCheckedContinuation { waiter = $0 }
    }
    func open() { released = true; waiter?.resume(); waiter = nil }
}

private struct DeclaredFormatSource: SessionSource {
    let base: ClaudeCodeSource
    let file: URL
    let fails: Bool
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    func discover() throws -> [DiscoveredSourceFile] {
        [.init(agent: agent, root: roots[0].url, url: file, format: .claudeJSONL)]
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialContext: .init(fallbackTimestampMilliseconds: 0))
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        records(in: file, from: offset, through: boundary, initialContext: .init(sessionID: initialSessionID, fallbackTimestampMilliseconds: 0))
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        if fails { return AsyncThrowingStream { $0.finish(throwing: SessionSourceError.malformedRecord("declared source failure")) } }
        return base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

// Forward durable context while injecting only a discovery-time volume policy.
// The production coordinator and database still perform the complete read/reconcile.
private struct CapturedCasePolicySource: SessionSource {
    let base: ClaudeCodeSource
    let caseSensitive: Bool
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { try discoverResult(scopedTo: nil).files }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let result = try base.discoverResult(scopedTo: paths)
        return .init(files: result.files.map { file in
            .init(agent: file.agent, root: file.root,
                canonicalPath: .init(path: file.canonicalPath.path,
                    comparisonKey: TraceFileIO.comparisonKey(file.canonicalPath.path, caseSensitive: caseSensitive),
                    isCaseSensitive: caseSensitive), format: file.format)
        }, failures: result.failures)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct DirectoryOnlyDiscoverySource: SessionSource {
    let base: ClaudeCodeSource
    var configuredRoot: URL? = nil
    var returnedRoot: URL? = nil
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { configuredRoot.map { [.init(agent: agent, url: $0, isDefault: false)] } ?? base.roots }
    func discover() throws -> [DiscoveredSourceFile] {
        try base.discover().map { file in
            .init(agent: file.agent, root: returnedRoot ?? configuredRoot ?? file.root,
                canonicalPath: file.canonicalPath, format: file.format)
        }
    }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] {
        let directories = paths.filter { (try? FileManager.default.attributesOfItem(atPath: $0)[.type] as? FileAttributeType) == .typeDirectory }
        return directories.isEmpty ? [] : try discover()
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

// Deliberately exercise the public default scoped-discovery implementation.
private struct WholeDiscoveryFallbackSource: SessionSource {
    let base: ClaudeCodeSource
    var replacement: [DiscoveredSourceFile]? = nil
    var rebuildPublicValues = false
    var listing: (@Sendable () throws -> [DiscoveredSourceFile])? = nil
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    func discover() throws -> [DiscoveredSourceFile] {
        let files = try listing?() ?? replacement ?? base.discover()
        return rebuildPublicValues ? files.map { .init(agent: $0.agent, root: $0.root, url: $0.url, format: $0.format) } : files
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct SubtreeDiscoveryFailureSource: SessionSource {
    let base: ClaudeCodeSource
    let failurePath: URL
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { try discoverResult(scopedTo: nil).files }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let result = try base.discoverResult(scopedTo: paths)
        return .init(files: result.files.filter {
            $0.discoveryPath != failurePath.path && !$0.discoveryPath.hasPrefix(failurePath.path + "/")
        }, failures: result.failures + [.init(agent: agent, root: roots[0].url, path: failurePath.path, message: "Injected unreadable subtree")])
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private struct CapturedDiscoverySource: SessionSource {
    let base: ClaudeCodeSource
    let files: [DiscoveredSourceFile]
    init(base: ClaudeCodeSource, file: DiscoveredSourceFile) { self.base = base; files = [file] }
    init(base: ClaudeCodeSource, files: [DiscoveredSourceFile]) { self.base = base; self.files = files }
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { files }
    func discoverResult(scopedTo _: Set<String>?) throws -> DiscoveryResult { .init(files: files) }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> { base.records(in: file, from: offset, through: boundary) }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> { base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID) }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> { base.records(in: file, from: offset, through: boundary, initialContext: initialContext) }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage { try base.hydrate(fileURL: fileURL, format: format, locator: locator) }
}

private final class AdmissionRaceSource: SessionSource {
    private let source: OSAllocatedUnfairLock<ClaudeCodeSource>
    var base: ClaudeCodeSource { source.withLock { $0 } }
    private let mutation = OSAllocatedUnfairLock<(@Sendable () throws -> Void)?>(initialState: nil)
    init(base: ClaudeCodeSource) { source = .init(initialState: base) }
    func refreshRoots(_ roots: [URL]) { source.withLock { $0 = ClaudeCodeSource(roots: roots) } }
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func arm(_ action: @escaping @Sendable () throws -> Void) { mutation.withLock { $0 = action } }
    func discover() throws -> [DiscoveredSourceFile] { try discoverResult(scopedTo: nil).files }
    func discover(scopedTo paths: Set<String>) throws -> [DiscoveredSourceFile] { try discoverResult(scopedTo: paths).files }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let result = try base.discoverResult(scopedTo: paths)
        let action = mutation.withLock { value in let action = value; value = nil; return action }
        try action?()
        return result
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}

private final class OrdinaryDiscoveryFailureSource: SessionSource {
    let base: ClaudeCodeSource
    private let failure = OSAllocatedUnfairLock<(URL, Bool)?>(initialState: nil)
    init(root: URL) { base = ClaudeCodeSource(roots: [root]) }
    func fail(_ path: URL, publicFailure: Bool) { failure.withLock { $0 = (path, publicFailure) } }
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { base.roots }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        let result = try base.discoverResult(scopedTo: paths)
        guard let (path, publicFailure) = failure.withLock({ $0 }) else { return result }
        if publicFailure {
            return .init(files: result.files.filter { $0.url.path != path.path },
                failures: result.failures + [.init(agent: agent, root: roots[0].url, path: path.path, message: "ordinary discovery fault")])
        }
        try FileManager.default.removeItem(at: path)
        return result
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}


private struct NestedRetryFixture {
    let roots: [URL]
    let owners: [URL]
    let ownerPaths: [String]
    let markerPaths: [String]
    let clock: TestClock<Duration>
    let database: IndexDatabase
    let coordinator: IndexCoordinator
    let scheduler: IndexScheduler
    let ledger: IndexCheckpointLedger
    let probes: NestedProbeGate
    let scans: OSAllocatedUnfairLock<[String: Set<UUID>]>
    let checkpoints: OSAllocatedUnfairLock<[String: [UInt64]]>
    let faultingSource: ProvenanceRaceSource?

    func deferOwners(_ indices: [Int], checkpoints: [Int] = []) async {
        let reservations = checkpoints.map { index in
            let stream = roots[index].lastPathComponent
            return ledger.reserve(watermarks: [stream: 42], streamRoots: [stream: [roots[index].path]],
                hasIndexWork: true, reconciliationPaths: [owners[index].path])
        }
        await scheduler.request(reconciliationPaths: Set(indices.map { owners[$0].path }), checkpointReservations: reservations)
        await scheduler.waitUntilIdle()
    }

    func sendEvent(for index: Int) async {
        await scheduler.request(paths: [owners[index].appendingPathComponent("session.jsonl").path])
        await scheduler.waitUntilIdle()
    }

    func evaluateDueWork() async {
        await scheduler.request()
        await scheduler.waitUntilIdle()
    }

    func restoreOwner(_ index: Int) throws {
        try FileManager.default.createDirectory(at: owners[index], withIntermediateDirectories: true)
    }

    func wholeScans(_ index: Int) -> Int { scans.withLock { $0[markerPaths[index]]?.count ?? 0 } }
    func published(_ index: Int) -> [UInt64] { checkpoints.withLock { $0[roots[index].lastPathComponent] ?? [] } }
}

private final class NestedProbeGate: Sendable {
    private enum ConfigurationError: Error { case unavailableOwnerIsNotHeld(String) }

    private struct ProbeObservations {
        var paths: [String] = []
        var held: Set<String> = []
        var timedOut: Set<String> = []
    }

    private let heldPaths: Set<String>
    private let holding = OSAllocatedUnfairLock(initialState: true)
    private let release = DispatchSemaphore(value: 0)
    private let observations = OSAllocatedUnfairLock(initialState: ProbeObservations())
    let handled = OSAllocatedUnfairLock(initialState: 0)

    init(heldPaths: Set<String>) { self.heldPaths = heldPaths }

    var paths: [String] { observations.withLock { $0.paths } }
    var heldProbePaths: Set<String> { observations.withLock { $0.held } }
    var timedOutPaths: Set<String> { observations.withLock { $0.timedOut } }

    func install(on scheduler: IndexScheduler, reportUnavailableOnFirstProbeOf firstUnavailableOwner: String? = nil,
                 holdFirstUnavailable: Bool = false) async throws {
        if holdFirstUnavailable {
            let owner = try XCTUnwrap(firstUnavailableOwner, "A held negative result requires an owner")
            guard heldPaths.contains(owner), holding.withLock({ $0 }), !paths.contains(owner) else {
                throw ConfigurationError.unavailableOwnerIsNotHeld(owner)
            }
        }
        await scheduler.setNestedDirectoryProbeForTesting { path in
            let reportUnavailable = self.observations.withLock { observations in
                defer { observations.paths.append(path) }
                return path == firstUnavailableOwner && !observations.paths.contains(path)
            }
            if reportUnavailable && !holdFirstUnavailable { return false }
            if self.heldPaths.contains(path), self.holding.withLock({ $0 }) {
                self.observations.withLock { _ = $0.held.insert(path) }
                // The held negative result spans an indexing pass as well as the event handoff.
                let timeout: DispatchTimeInterval = .seconds(reportUnavailable ? 120 : 20)
                if self.release.wait(timeout: .now() + timeout) == .timedOut {
                    self.observations.withLock { _ = $0.timedOut.insert(path) }
                }
            }
            return !reportUnavailable && NestedDirectoryStatus.observe(path).isDirectory
        }
        await scheduler.setNestedProbeHandledForTesting { self.handled.withLock { $0 += 1 } }
    }

    func releaseAll() {
        let wasHolding = holding.withLock { holding in
            defer { holding = false }
            return holding
        }
        if wasHolding {
            for _ in heldPaths { release.signal() }
        }
    }
}

private final class ProvenanceRaceSource: SessionSource, NestedRootTrackingSource {
    enum Fault: Sendable {
        case none, replaceWithLink(URL, URL), externalFailure(URL, URL), providedFailure(DiscoveryFailure)
        case additionalFailure(DiscoveryFailure), declared([DiscoveredSourceFile]), result(DiscoveryResult)
        case mutation(@Sendable () throws -> Void)
        case throwing(POSIXErrorCode)
        case observingNestedDirectories(@Sendable (String) -> NestedDirectoryStatus,
                                        after: (@Sendable () throws -> Void)? = nil)
        case aroundDiscovery(before: @Sendable () throws -> Void, after: @Sendable (DiscoveryResult) throws -> Void)
        /// Returns only the legacy file list, as an adapter that relies on the default
        /// `discoverResult` does, so the coordinator receives no preflight evidence.
        case legacyDiscovery(before: @Sendable () throws -> Void, after: @Sendable ([DiscoveredSourceFile]) throws -> Void)
    }
    let base: ClaudeCodeSource
    let tracksNestedRoots: Bool
    let fault = OSAllocatedUnfairLock<Fault>(initialState: .none)
    let additionalRoots = OSAllocatedUnfairLock<[SourceRoot]>(initialState: [])
    let includesBaseRoot = OSAllocatedUnfairLock(initialState: true)
    init(root: URL, nestedRoots: [URL] = [], tracksNestedRoots: Bool = true) {
        base = ClaudeCodeSource(roots: [root] + nestedRoots)
        self.tracksNestedRoots = tracksNestedRoots
    }
    init(sourceRoot: SourceRoot) {
        base = ClaudeCodeSource(sourceRoots: [sourceRoot])
        tracksNestedRoots = true
    }
    var agent: AgentKind { base.agent }
    var roots: [SourceRoot] { (includesBaseRoot.withLock { $0 } ? base.roots : []) + additionalRoots.withLock { $0 } }
    var supportsFileScopedDiscovery: Bool { base.supportsFileScopedDiscovery }
    func discover() throws -> [DiscoveredSourceFile] { try base.discover() }
    func discoverResult(scopedTo paths: Set<String>?) throws -> DiscoveryResult {
        try discoverResult(scopedTo: paths, tracking: nil)
    }
    func discoverResult(scopedTo paths: Set<String>?, tracking: NestedRootTracking?) throws -> DiscoveryResult {
        let tracking = tracksNestedRoots ? tracking : nil
        let activeFault = fault.withLock { $0 }
        if case let .observingNestedDirectories(observe, after) = activeFault {
            let result = try base.discoverFilesResult(extensions: ["jsonl"], scopedTo: paths,
                tracking: tracking, observeNestedDirectory: observe) { sourceFormat(for: $0, agent: self.agent) }
            try after?()
            return result
        }
        if case let .aroundDiscovery(before, after) = activeFault {
            fault.withLock { $0 = .none }
            try before()
            let result = try base.discoverResult(scopedTo: paths, tracking: tracking)
            try after(result)
            return result
        }
        if case let .legacyDiscovery(before, after) = activeFault {
            fault.withLock { $0 = .none }
            try before()
            let files = try base.discover()
            try after(files)
            return .init(files: files)
        }
        let result = try base.discoverResult(scopedTo: paths, tracking: tracking)
        switch fault.withLock({ $0 }) {
        case .none, .aroundDiscovery, .legacyDiscovery, .observingNestedDirectories: return result
        case let .throwing(code): throw POSIXError(code)
        case let .replaceWithLink(path, target):
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
            return result
        case let .externalFailure(path, scope):
            return .init(files: result.files.filter { $0.canonicalPath != TraceFileIO.canonicalPath(path.path) },
                failures: [.init(agent: agent, root: roots[0].url, path: path.path,
                message: "External source discovery fault", requestedScopePath: scope.path)])
        case let .providedFailure(failure):
            return .init(files: result.files, failures: [failure])
        case let .additionalFailure(failure):
            // Keep real discovery failures, such as a missing root, beside the provided one.
            return .init(files: result.files, failures: result.failures + [failure])
        case let .declared(files):
            return .init(files: files)
        case let .result(replacement):
            return replacement
        case let .mutation(change):
            fault.withLock { $0 = .none }
            try change()
            return result
        }
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialSessionID: initialSessionID)
    }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> {
        base.records(in: file, from: offset, through: boundary, initialContext: initialContext)
    }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage {
        try base.hydrate(fileURL: fileURL, format: format, locator: locator)
    }
}
