// Compile both pinned exports with identical TRACE_CHECKPOINT_BENCHMARK instrumentation.
import Darwin
import Foundation
import os
import TraceCore

private func footprint() -> UInt64 {
    var value = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &value) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(result == KERN_SUCCESS)
    return value.phys_footprint
}
private func processCPU() -> Double {
    var value = rusage(); precondition(getrusage(RUSAGE_SELF, &value) == 0)
    return Double(value.ru_utime.tv_sec + value.ru_stime.tv_sec) + Double(value.ru_utime.tv_usec + value.ru_stime.tv_usec) / 1e6
}
private func threadCPU() -> Double {
    var value = timespec(); precondition(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) == 0)
    return Double(value.tv_sec) + Double(value.tv_nsec) / 1e9
}
private func seconds(_ value: Duration) -> Double { Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18 }
private func record(_ index: Int) -> Data {
    Data("{\"type\":\"user\",\"uuid\":\"u-\(index)\",\"sessionId\":\"session\",\"timestamp\":\"2026-09-14T10:00:00Z\",\"message\":{\"content\":\"message \(index)\"}}\n".utf8)
}
// Captured discovery only: no records are consumed by this workload.
private struct CapturedLegacySource: SessionSource {
    let agent = AgentKind.claudeCode
    let roots: [SourceRoot]
    let files: [DiscoveredSourceFile]
    func discover() throws -> [DiscoveredSourceFile] { files }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?) -> AsyncThrowingStream<ParsedRecord, Error> { .init { $0.finish() } }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialSessionID: String?) -> AsyncThrowingStream<ParsedRecord, Error> { records(in: file, from: offset, through: boundary) }
    func records(in file: DiscoveredSourceFile, from offset: Int64, through boundary: Int64?, initialContext: SourceReadContext) -> AsyncThrowingStream<ParsedRecord, Error> { records(in: file, from: offset, through: boundary) }
    func hydrate(fileURL: URL, format: SourceFormat, locator: RecordLocator) throws -> HydratedMessage { throw NSError(domain: "UnusedRead", code: 1) }
}
@main struct LinkQualificationWorkload {
    static func main() async { exit(await run()) }
    static func run() async -> Int32 {
        do {
            let args = CommandLine.arguments
            guard args.count == 4, let count = Int(args[1]), [1000,10000].contains(count),
                  ["membership", "membership-prune", "rich", "ordinary", "admission-change", "legacy-1", "legacy-8"].contains(args[3]) else {
                throw NSError(domain: "LinkQualification.arguments", code: 1)
            }
            let mode = args[3], before = footprint(), manager = FileManager.default
            let directory = try BenchmarkFixtureRoot.resolve(for: "TRACE_BENCHMARK_TMPDIR").appendingPathComponent("TraceLinkQualification-" + UUID().uuidString)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? manager.removeItem(at: directory) }
            let root = directory.appendingPathComponent("root")
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let selected = root.appendingPathComponent("selected.jsonl"), external = directory.appendingPathComponent("external.jsonl")
            let source = ClaudeCodeSource(roots: [root])
            var coordinator: IndexCoordinator?, database: IndexDatabase?, legacy: CapturedLegacySource?
            var verification: TraceFileIO.LinkVerificationBenchmark?
            var selectedPath: Set<String> = []
            if mode.hasPrefix("membership") {
                try record(0).write(to: selected); try record(100).write(to: external)
                for index in 0..<count { try manager.createSymbolicLink(at: root.appendingPathComponent("link-\(index).jsonl"), withDestinationURL: external) }
                try manager.createSymbolicLink(at: root.appendingPathComponent("bad.jsonl"), withDestinationURL: directory.appendingPathComponent("missing"))
                database = try IndexDatabase(url: directory.appendingPathComponent("index.sqlite"))
                coordinator = IndexCoordinator(database: database!, sources: [source])
                let initial = await coordinator!.indexAllResult(scope: .proseOnly)
                guard initial.failedFiles == 1, try await database!.statistics().sessionCount == 2 else { throw NSError(domain: "LinkQualification.setup", code: 1) }
                selectedPath = [selected.path]
                if mode == "membership-prune" {
                    for index in 0..<(count/2) { try manager.removeItem(at: root.appendingPathComponent("link-\(index).jsonl")) }
                }
            } else if mode == "ordinary" || mode == "admission-change" {
                for index in 0..<count {
                    let target = root.appendingPathComponent("file-\(index).jsonl")
                    try record(index).write(to: target)
                    if mode == "admission-change" {
                        try manager.createSymbolicLink(at: root.appendingPathComponent("alias-\(index).jsonl"), withDestinationURL: target)
                    }
                }
                verification = try .init(root: root)
                if mode == "admission-change" {
                    // Independent regular memberships remain readable in both
                    // revisions; cold alias-only correctness is tested separately.
                    for index in 0..<count { try manager.removeItem(at: root.appendingPathComponent("alias-\(index).jsonl")) }
                }
            } else if mode == "rich" {
                for index in 0..<count {
                    let file = root.appendingPathComponent("file-\(index).jsonl")
                    if index % 10 == 0 { try record(index).write(to: file) }
                    else { try manager.createSymbolicLink(at: file, withDestinationURL: directory.appendingPathComponent("missing-\(index)")) }
                }
            } else {
                let rootCount = mode == "legacy-8" ? 8 : 1
                let roots = try (0..<rootCount).map { index -> SourceRoot in
                    let value = directory.appendingPathComponent("r-\(index)")
                    try manager.createDirectory(at: value, withIntermediateDirectories: true)
                    return SourceRoot(agent: .claudeCode, url: value)
                }
                var files = (0..<count).map { index in
                    DiscoveredSourceFile(agent: .claudeCode, root: roots[index % rootCount].url,
                        url: roots[index % rootCount].url.appendingPathComponent("file-\(index).jsonl"), format: .claudeJSONL)
                }
                selectedPath = [files[0].url.path]
                legacy = .init(roots: roots, files: files)
                files.removeAll()
            }
            let setup = footprint(), peak = OSAllocatedUnfairLock(initialState: max(before,setup))
            let sampler = Task.detached {
                while !Task.isCancelled {
                    let value = footprint(); peak.withLock { $0 = max($0, value) }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            defer { sampler.cancel() }
            let iterations = mode == "membership-prune" ? 1 : 5
            let canonicalBefore = TraceFileIO.linkQualificationBenchmarkCanonicalCalls
            let typesBefore = TraceFileIO.linkQualificationBenchmarkTypeChecks
            let absorptionBefore = await coordinator?.linkQualificationBenchmarkState().absorptionThreadCPU ?? 0
            var elapsed = 0.0, process = 0.0, executionCPU = 0.0, correct = true, latencies: [Double] = []
            for index in 0..<iterations {
                if mode == "membership" {
                    let handle = try FileHandle(forWritingTo: selected)
                    try handle.seekToEnd(); try handle.write(contentsOf: record(index + 1)); try handle.close()
                }
                let startCPU = processCPU(), startThread = threadCPU(), start = ContinuousClock.now
                let observed: (Int,Int)
                if mode == "membership" {
                    // Empty reconciliation scopes preserve the ordinary
                    // changed-path execution through the public API.
                    let result = await coordinator!.reconcile(paths: [], changedPaths: selectedPath, scope: .proseOnly, activity: .fileChanges)
                    observed = (result.indexedFiles, result.failedFiles)
                } else if mode == "membership-prune" {
                    let result = await coordinator!.indexAllResult(scope: .proseOnly)
                    observed = (result.failedFiles, result.phase == .complete ? 0 : 1)
                } else if mode == "ordinary" || mode == "admission-change" {
                    let result = verification!.run(); observed = (result.accepted, result.failures)
                } else if mode == "rich" {
                    let result = try source.discoverResult(scopedTo: [root.path])
                    observed = (result.files.count, result.failures.count)
                } else { observed = (try legacy!.discover(scopedTo: selectedPath).count, 0) }
                let duration = seconds(start.duration(to: .now)), cpu = processCPU() - startCPU
                if !mode.hasPrefix("membership") { executionCPU += threadCPU() - startThread }
                elapsed += duration; process += cpu; latencies.append(duration)
                // All validation is outside the measured intervals.
                let expected: (Int, Int)
                switch mode {
                case "ordinary": expected = (count, 0)
                case "admission-change": expected = (count, count)
                case "rich": expected = (count / 10, count - count / 10)
                default: expected = (1, 0)
                }
                correct = correct && observed == expected
            }
            let state = await coordinator?.linkQualificationBenchmarkState()
            if let state {
                executionCPU = state.absorptionThreadCPU - absorptionBefore
                correct = correct && state.locations == (mode == "membership-prune" ? count/2 + 1 : count + 1)
                let statistics = try await database!.statistics()
                correct = correct && statistics.sessionCount == 2
                correct = correct && statistics.messageCount == (mode == "membership" ? iterations + 2 : 2)
            }
            let calls = TraceFileIO.linkQualificationBenchmarkCanonicalCalls - canonicalBefore
            let typeChecks = TraceFileIO.linkQualificationBenchmarkTypeChecks - typesBefore
            legacy = nil; verification = nil; selectedPath.removeAll(); latencies.sort()
            sampler.cancel(); _ = try? await sampler.value
            try await Task.sleep(for: .seconds(2))
            let retained = footprint()
            let result: [String: Any] = ["revision": args[2], "mode": mode, "count": count, "iterations": iterations,
                "elapsedSeconds": elapsed, "processCPUSeconds": process, "executionThreadCPUSeconds": executionCPU,
                "executionCPUDefinition": mode.hasPrefix("membership") ? "Synchronous discovery-absorption thread CPU only; excludes actor suspension and remaining indexing work" : (mode == "ordinary" || mode == "admission-change") ? "Same-thread CPU around synchronous captured-result verification only; discovery is setup" : "Same-thread CPU around synchronous scoped discovery only",
                "processCPUDefinition": "Workload process CPU over execution intervals; includes sampler; excludes setup, producers, correctness checks, and retained wait",
                "maximumExecutionLatencySeconds": latencies.last ?? 0, "canonicalizationCalls": calls,
                "verificationTypeChecks": typeChecks,
                "verificationTypeCheckDefinition": "Verification attribute queries, not syscalls; counter overhead included",
                "canonicalizationDefinition": "canonicalPath calls, not syscalls; synchronized counter overhead included",
                "retainedMembershipLocations": state?.locations ?? 0, "prePayloadFootprintBytes": before,
                "postSetupFootprintBytes": setup, "sampledPeakFootprintBytes": peak.withLock { $0 },
                "retainedFootprintBytes": retained, "retainedGrowthBytes": Int64(retained)-Int64(before), "correct": correct]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
            return correct ? 0 : 2
        } catch {
            FileHandle.standardError.write(Data(("Link qualification workload failed: \(error)\n").utf8))
            print(String(decoding: (try? JSONSerialization.data(withJSONObject: ["correct":false,"error":String(describing:error)],options:[.sortedKeys])) ?? Data(),as:UTF8.self))
            return 1
        }
    }
}
