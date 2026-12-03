#!/usr/bin/env python3
"""Synchronize flag-gated link measurements in an isolated source export."""
import argparse
import hashlib
import json
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
from benchmark_workload_bundle import planned_bundle, bundle_manifest, commit_preparation, PreparedWrite, PreparationError

MARKER = '// LINK QUALIFICATION MEASUREMENT v3'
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
    // LINK QUALIFICATION MEASUREMENT v3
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
    // LINK QUALIFICATION MEASUREMENT v3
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


SOURCE_PROBE = """// LINK QUALIFICATION TYPE CHECKS v2
private func linkQualificationRegularAttributes(atPath path: String) throws -> [FileAttributeKey: Any] {
    #if TRACE_CHECKPOINT_BENCHMARK
    TraceFileIO.linkQualificationBenchmarkRecordTypeCheck()
    #endif
    return try FileManager.default.attributesOfItem(atPath: path)
}

"""


TYPED_SOURCE_PROBE = """// LINK QUALIFICATION TYPE CHECKS v3
private func linkQualificationAdmissionStatus(at path: String) -> DiscoveryAdmissionStatus {
    #if TRACE_CHECKPOINT_BENCHMARK
    TraceFileIO.linkQualificationBenchmarkRecordTypeCheck()
    #endif
    return discoveryAdmissionStatus(at: path)
}

"""


def transform(source, *, kind, layout):
    if layout not in ('pr110', 'component-index', 'live-admission'):
        raise ValueError('Unsupported explicit layout: ' + layout)
    if kind == 'session-source':
        validate_admission_contract(source, layout)
        expected_calls = 1 if layout == 'pr110' else 2
        start = source.index('func verifiedDiscoveryResult(')
        end = source.index('func sourceFormat(', start)
        section = source[start:end]
        typed = 'enum DiscoveryAdmissionStatus:' in source
        probe = TYPED_SOURCE_PROBE if typed else SOURCE_PROBE
        call = 'discoveryAdmissionStatus(at: file.url.path)' if typed else 'FileManager.default.attributesOfItem(atPath: file.url.path)'
        replacement = 'linkQualificationAdmissionStatus(at: file.url.path)' if typed else 'linkQualificationRegularAttributes(atPath: file.url.path)'
        if probe in source:
            exactly(source, probe)
            if section.count(replacement) != expected_calls or call in section:
                raise ValueError('Conflicting verification type-check instrumentation')
            return source
        if 'LINK QUALIFICATION TYPE CHECKS' in source or section.count(call) != expected_calls:
            raise ValueError('Missing or duplicate verification type-check anchors')
        return source[:start] + probe + section.replace(call, replacement) + source[end:]
    if kind == 'coordinator':
        expected = coordinator_probe(layout)
        if MARKER in source:
            exactly(source, expected); exactly(source, ABSORB_PROBE)
            return source
        if 'LINK QUALIFICATION MEASUREMENT' in source:
            raise ValueError('Conflicting instrumentation; use a fresh export')
        exactly(source, MEMBER_ANCHOR); exactly(source, ABSORB_ANCHOR); exactly(source, 'import Foundation\n')
        layout_anchor = 'private struct DiscoveredLinks' if layout == 'pr110' else 'private final class DiscoveredLinks'
        exactly(source, layout_anchor)
        return source.replace('import Foundation\n', '#if TRACE_CHECKPOINT_BENCHMARK\nimport Darwin\n#endif\nimport Foundation\n', 1).replace(MEMBER_ANCHOR, MEMBER_ANCHOR + expected, 1).replace(ABSORB_ANCHOR, ABSORB_PROBE + ABSORB_ANCHOR, 1)
    if kind != 'fileio':
        raise ValueError('Unsupported instrumentation kind: ' + kind)
    if MARKER in source:
        exactly(source, CANONICAL_PROBE); exactly(source, CANONICAL_CALL)
        return source
    if 'LINK QUALIFICATION MEASUREMENT' in source:
        raise ValueError('Conflicting instrumentation; use a fresh export')
    exactly(source, CANONICAL_ANCHOR)
    return source.replace(CANONICAL_ANCHOR, CANONICAL_PROBE + CANONICAL_ANCHOR + CANONICAL_CALL, 1)


def validate_admission_contract(source, layout):
    start = source.index('func verifiedDiscoveryResult(')
    section = source[start:source.index('func sourceFormat(', start)]
    live = 'let currentIdentity = TraceFileIO.canonicalPath(file.discoveryPath)' in section
    component = 'guard regular else {' in section and 'guard identityAccepted && linkAccepted else {' in section
    captured_bypass = 'file.capturedRegularNonLink ||' in section
    if live and not component and not captured_bypass:
        actual = 'live-admission'
    elif component and not live:
        actual = 'component-index'
    elif not live and not component and not captured_bypass:
        actual = 'pr110'
    else:
        actual = None
    if actual != layout:
        raise ValueError('Admission contract does not match layout ' + layout + '; observed ' + str(actual))
    if live:
        exactly(section, 'guard regular && identityMatches else {')
    if component:
        exactly(section, 'guard regular else {')
        exactly(section, 'guard identityAccepted && linkAccepted else {')
    return actual


def prepare(root, *, layout, report_settled_interruption=False):
    root = root.resolve(strict=True)
    if (root / '.git').exists():
        raise ValueError('Use an exported source tree, not a Git checkout')
    bundle = [PreparedWrite.capture(path, data) for path, data in planned_bundle(root)]
    files = [('Sources/TraceCore/Indexing/IndexCoordinator.swift', 'coordinator'),
             ('Sources/TraceCore/Support/FileIO.swift', 'fileio'),
             ('Sources/TraceCore/SessionSource.swift', 'session-source')]
    outputs = []
    requires_manifest = False
    records = {}
    for name, kind in files:
        value = PreparedWrite.capture(root / name)
        if value.expected is None:
            raise ValueError('Missing preparation source: ' + name)
        original = value.expected.decode('utf-8')
        requires_manifest |= 'LINK QUALIFICATION MEASUREMENT' in original or 'LINK QUALIFICATION TYPE CHECKS' in original
        result = transform(original, kind=kind, layout=layout).encode('utf-8')
        outputs.append(value.replacing(result))
        records[name] = {'inputSHA256': hashlib.sha256(value.expected).hexdigest(),
                         'instrumentedSHA256': hashlib.sha256(result).hexdigest()}
    receipt = {'layout': layout, 'preparationContract': layout,
            'instrumentation': MARKER, 'files': records, 'workloadBundle': bundle_manifest(bundle),
            'definitions': {'locations': 'retained lexical link locations, including unavailable leaves',
                'absorptionThreadCPU': 'same-thread CPU inside synchronous discovery absorption only',
                'canonicalCalls': 'canonicalPath invocations, not syscalls; synchronized counter overhead is included',
                'verificationTypeChecks': 'leaf admission type reads, not syscalls; excludes parent checks in every layout; synchronous counter overhead included'}}
    return commit_preparation(root, outputs, bundle, receipt, name='link-qualification',
                              requires_manifest=requires_manifest, report_settled_interruption=report_settled_interruption)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-root', type=Path, required=True)
    parser.add_argument('--layout', choices=['pr110','component-index','live-admission'], required=True)
    args = parser.parse_args()
    try:
        receipt = prepare(args.source_root, layout=args.layout, report_settled_interruption=True)
        print(json.dumps(receipt, indent=2))
        return 0
    except PreparationError as error:
        parser.exit(error.exit_code, str(error) + '\n')
    except KeyboardInterrupt as error:
        parser.exit(128 + getattr(error, 'signum', 2), (str(error) or 'Preparation interrupted by SIGINT') + '\n')
    except SystemExit as error:
        failure = PreparationError(error, [], None)
        parser.exit(failure.exit_code, str(failure) + '\n')
    except (ValueError, OSError) as error:
        parser.exit(2, str(error) + '\n')


if __name__ == '__main__':
    raise SystemExit(main())
