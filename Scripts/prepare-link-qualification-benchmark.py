#!/usr/bin/env python3
"""Synchronize flag-gated link measurements in an isolated source export."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
from benchmark_workload_bundle import planned_bundle, install_bundle

MARKER = '// LINK QUALIFICATION MEASUREMENT v1'
MEMBER_ANCHOR = '    private var discoveredLinks: [String: DiscoveredLinks] = [:]'
ABSORB_ANCHOR = '                allFiles += result.files'
CANONICAL_ANCHOR = '    public static func canonicalPath(_ rawPath: String) -> CanonicalPath {\n'

def exactly(source, needle):
    if source.count(needle) != 1:
        raise ValueError('Missing or duplicate measurement anchor: ' + needle)


def coordinator_probe(layout):
    count = 'value.targets.count' if layout == 'pr110' else 'value.count'
    return '''
    #if TRACE_CHECKPOINT_BENCHMARK
    // LINK QUALIFICATION MEASUREMENT v1
    private var linkMeasurementThreadCPU: Double = 0
    private func linkMeasurementCPU() -> Double {
        var value = timespec()
        precondition(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) == 0)
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1e9
    }
    public func linkQualificationBenchmarkState() -> (locations: Int, absorptionThreadCPU: Double) {
        (discoveredLinks.values.reduce(0) { total, value in total + ''' + count + ''' }, linkMeasurementThreadCPU)
    }
    #endif
'''

ABSORB_PROBE = '''                #if TRACE_CHECKPOINT_BENCHMARK
                let linkMeasurementStart = linkMeasurementCPU()
                defer { linkMeasurementThreadCPU += linkMeasurementCPU() - linkMeasurementStart }
                #endif
'''
CANONICAL_PROBE = '''    #if TRACE_CHECKPOINT_BENCHMARK
    // LINK QUALIFICATION MEASUREMENT v1
    private static let linkMeasurementCanonicalCalls = OSAllocatedUnfairLock(initialState: 0)
    public static var linkQualificationBenchmarkCanonicalCalls: Int { linkMeasurementCanonicalCalls.withLock { $0 } }
    private static let linkMeasurementTypeChecks = OSAllocatedUnfairLock(initialState: 0)
    public static var linkQualificationBenchmarkTypeChecks: Int { linkMeasurementTypeChecks.withLock { $0 } }
    static func linkQualificationBenchmarkRecordTypeCheck() { linkMeasurementTypeChecks.withLock { $0 += 1 } }
    public struct LinkVerificationBenchmark: Sendable {
        let root: SourceRoot
        let context: SourceRootPathContext
        let result: DiscoveryResult
        public init(root url: URL) throws {
            let source = ClaudeCodeSource(roots: [url])
            root = source.roots[0]; context = root.mappingContext
            result = try source.discoverResult(scopedTo: nil)
        }
        public func run() -> (accepted: Int, failures: Int) {
            let value = verifiedDiscoveryResult(result, agent: root.agent, root: root,
                capturedContext: context, currentContext: root.mappingContext,
                configuredRoots: [root], scopes: [root.rootScope(in: context)])
            return (value.files.count, value.failures.count)
        }
    }
    #endif
'''
CANONICAL_CALL = '''        #if TRACE_CHECKPOINT_BENCHMARK
        linkMeasurementCanonicalCalls.withLock { $0 += 1 }
        #endif
'''


SOURCE_PROBE = """// LINK QUALIFICATION TYPE CHECKS v1
private func linkQualificationRegularAttributes(atPath path: String) throws -> [FileAttributeKey: Any] {
    #if TRACE_CHECKPOINT_BENCHMARK
    TraceFileIO.linkQualificationBenchmarkRecordTypeCheck()
    #endif
    return try FileManager.default.attributesOfItem(atPath: path)
}

"""


def transform(source, *, kind, layout):
    if layout not in ('pr110', 'component-index'):
        raise ValueError('Unsupported explicit layout: ' + layout)
    if kind == 'session-source':
        expected_calls = 1 if layout == 'pr110' else 2
        start = source.index('func verifiedDiscoveryResult(')
        end = source.index('func sourceFormat(', start)
        section = source[start:end]
        call = 'FileManager.default.attributesOfItem(atPath: file.url.path)'
        replacement = 'linkQualificationRegularAttributes(atPath: file.url.path)'
        if SOURCE_PROBE in source:
            exactly(source, SOURCE_PROBE)
            if section.count(replacement) != expected_calls or call in section:
                raise ValueError('Conflicting verification type-check instrumentation')
            return source
        if 'LINK QUALIFICATION TYPE CHECKS' in source or section.count(call) != expected_calls:
            raise ValueError('Missing or duplicate verification type-check anchors')
        return source[:start] + SOURCE_PROBE + section.replace(call, replacement) + source[end:]
    if kind == 'coordinator':
        expected = coordinator_probe(layout)
        if MARKER in source:
            exactly(source, expected); exactly(source, ABSORB_PROBE)
            return source
        exactly(source, MEMBER_ANCHOR); exactly(source, ABSORB_ANCHOR); exactly(source, 'import Foundation\n')
        layout_anchor = 'private struct DiscoveredLinks' if layout == 'pr110' else 'private final class DiscoveredLinks'
        exactly(source, layout_anchor)
        return source.replace('import Foundation\n', '#if TRACE_CHECKPOINT_BENCHMARK\nimport Darwin\n#endif\nimport Foundation\n', 1).replace(MEMBER_ANCHOR, MEMBER_ANCHOR + expected, 1).replace(ABSORB_ANCHOR, ABSORB_PROBE + ABSORB_ANCHOR, 1)
    if kind != 'fileio':
        raise ValueError('Unsupported instrumentation kind: ' + kind)
    if MARKER in source:
        exactly(source, CANONICAL_PROBE); exactly(source, CANONICAL_CALL)
        return source
    exactly(source, CANONICAL_ANCHOR)
    return source.replace(CANONICAL_ANCHOR, CANONICAL_PROBE + CANONICAL_ANCHOR + CANONICAL_CALL, 1)


def atomic_write(path, value):
    if path.read_text() == value:
        return
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as output:
            temporary = Path(output.name); output.write(value)
        os.chmod(temporary, path.stat().st_mode & 0o777)
        temporary.replace(path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def prepare(root, *, layout):
    if (root / '.git').exists():
        raise ValueError('Use an exported source tree, not a Git checkout')
    bundle = planned_bundle(root)
    files = [('Sources/TraceCore/Indexing/IndexCoordinator.swift', 'coordinator'),
             ('Sources/TraceCore/Support/FileIO.swift', 'fileio'),
             ('Sources/TraceCore/SessionSource.swift', 'session-source')]
    outputs = []
    for name, kind in files:
        path = root / name; original = path.read_text()
        outputs.append((path, original, transform(original, kind=kind, layout=layout)))
    # Validate the entire transformation before writing either file.
    records = {}
    for path, original, result in outputs:
        atomic_write(path, result)
        records[str(path.relative_to(root))] = {'inputSHA256': hashlib.sha256(original.encode()).hexdigest(),
                                               'instrumentedSHA256': hashlib.sha256(result.encode()).hexdigest()}
    return {'layout': layout, 'instrumentation': MARKER, 'files': records, 'workloadBundle': install_bundle(bundle),
            'definitions': {'locations': 'retained lexical link locations, including unavailable leaves',
                'absorptionThreadCPU': 'same-thread CPU inside synchronous discovery absorption only',
                'canonicalCalls': 'canonicalPath invocations, not syscalls; synchronized counter overhead is included',
                'verificationTypeChecks': 'verification attribute-query calls, not syscalls; synchronous counter overhead included'}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-root', type=Path, required=True)
    parser.add_argument('--layout', choices=['pr110','component-index'], required=True)
    args = parser.parse_args()
    try:
        print(json.dumps(prepare(args.source_root, layout=args.layout), indent=2))
        return 0
    except (ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    raise SystemExit(main())
