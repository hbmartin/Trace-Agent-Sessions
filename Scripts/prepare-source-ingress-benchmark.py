#!/usr/bin/env python3
"""Extract the exact revision's mailbox for an isolated optimized workload."""
import argparse
import re
from pathlib import Path


def swift_body(source, marker):
    if source.count(marker) != 1:
        raise ValueError('Missing unique normalization boundary')
    opening = source.index('{', source.index(marker))
    depth, closing = 1, opening + 1
    while depth:
        if closing == len(source):
            raise ValueError('Unclosed normalization boundary')
        depth += (source[closing] == '{') - (source[closing] == '}')
        closing += 1
    return source[opening + 1:closing - 1]


def extract(source, preparation_contract):
    if preparation_contract not in {'consumed-topology', 'preserved-topology'}:
        raise ValueError('Unsupported preparation contract')
    marker = 'final class SourceIngressMailbox: Sendable {'
    routed = 'typealias Prepared = SourceRoutingPlan' in source
    end_marker = ('\n@MainActor\nfinal class IndexingService' if routed
                  else '\n@MainActor\nenum ModelPublicationBatch')
    if source.count(marker) != 1 or source.count(end_marker) != 1:
        raise ValueError('Missing unique source-ingress boundaries')
    start = source.index(marker)
    end = source.index(end_marker, start)
    mailbox = source[start:end]
    prepared = routed or 'struct Prepared: Sendable' in mailbox
    common = r'''
@MainActor private enum IngressMeasurement {
    static let ledger = IndexCheckpointLedger()
    static let roots: [AgentKind: [TraceFileIO.CanonicalPath]] = [.claudeCode: [TraceFileIO.canonicalPath("/tmp/mailbox")]]
    static var preparationSeconds = 0.0, turns = 0, maxInputs = 0, enrollmentCalls = 0
    static func record(_ start: ContinuousClock.Instant, changes: SourceChanges) {
        let duration = start.duration(to: .now).components
        preparationSeconds += Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        turns += 1; maxInputs = max(maxInputs, changes.paths.count + changes.reconciliationPaths.count + changes.lexicalPaths.count + changes.structuralPaths.count)
        enrollmentCalls += changes.checkpointReservations.count
    }
}
@MainActor func benchmarkIngressMetrics() -> [String: Any] {
    ["mainActorPreparationElapsedSeconds": IngressMeasurement.preparationSeconds,
     "mainActorDeliveryTurns": IngressMeasurement.turns, "mainActorDeliveryMaxInputs": IngressMeasurement.maxInputs,
     "reservationDeliveryReferences": IngressMeasurement.enrollmentCalls,
     "ledgerState": IngressMeasurement.ledger.checkpointBenchmarkCounts,
     "prefixIndexEntryKind": IngressMeasurement.ledger.checkpointBenchmarkPrefixIndexEntryKind]
}
'''
    # Expected outputs describe the app preparation contract, not collector observations.
    preparation = swift_body(source, '    static func normalizeTranscript(' if prepared else '    private func normalizeTranscriptChanges(')
    keeps_auxiliary = preparation_contract == 'preserved-topology'
    common += '\n@MainActor func benchmarkIngressExpectedAuxiliaryCount(_ count: Int) -> Int { ' + ('count' if keeps_auxiliary else '0') + ' }\n'
    core = '@_spi(TraceApp) import TraceCore' if routed else 'import TraceCore'
    header = 'import Foundation\nimport os\n' + core + '\n\n' + mailbox + '\n' + common
    if prepared:
        wrapper = r'''
@MainActor func makeBenchmarkMailbox(_ receive: @escaping @MainActor @Sendable (SourceChanges) async -> Void, retired: @escaping @MainActor @Sendable () -> Void) -> SourceIngressMailbox {
    let roots = IngressMeasurement.roots
    _ = IngressMeasurement.ledger
    return SourceIngressMailbox(prepare: {
        SourceIngressMailbox.normalizeTranscript($0, rootsByAgent: roots, unavailableStreams: [])
    }, receivePrepared: { delivery in
        let start = ContinuousClock.now
        let changes = delivery.enrolled(in: IngressMeasurement.ledger)
        IngressMeasurement.record(start, changes: changes)
        await receive(changes); return TRANSFER
    }, retire: { _ in retired() })
}
'''.replace('TRANSFER', '.ordinaryTransferred' if 'enum Transfer:' in mailbox else 'true')
    else:
        body = preparation
        normalize = '\n@MainActor private func normalizeBenchmarkChanges(_ changes: SourceChanges) -> (changes: SourceChanges, recoveryEligible: Bool) {\n    let watcherRootsByAgent = IngressMeasurement.roots\n' + body + '\n}\n'
        parameters = 'raw, _, _' if 'struct ReplayPosition:' in mailbox else 'raw, _'
        wrapper = normalize + r'''
@MainActor func makeBenchmarkMailbox(_ receive: @escaping @MainActor @Sendable (SourceChanges) async -> Void, retired: @escaping @MainActor @Sendable () -> Void) -> SourceIngressMailbox {
    _ = IngressMeasurement.roots
    _ = IngressMeasurement.ledger
    return SourceIngressMailbox { PARAMETERS in
        let start = ContinuousClock.now
        var changes = normalizeBenchmarkChanges(raw).changes
        changes.checkpointReservations = [IngressMeasurement.ledger.reserve(watermarks: changes.watermarks,
            streamRoots: changes.streamRoots, hasIndexWork: changes.hasIndexWork,
            wrappedStreams: changes.wrappedStreams, paths: changes.paths,
            reconciliationPaths: changes.reconciliationPaths, streamEpochs: changes.streamEpochs)]
        IngressMeasurement.record(start, changes: changes)
        await receive(changes)
    }
}
'''.replace('PARAMETERS', parameters)
    if 'func navigation(in ledger: IndexNavigationWorkLedger)' in mailbox:
        header = header.replace('static let ledger = IndexCheckpointLedger()',
            'static let ledger = IndexCheckpointLedger()\n    static let navigation = IndexNavigationWorkLedger()')
        header = header.replace('"prefixIndexEntryKind": IngressMeasurement.ledger.checkpointBenchmarkPrefixIndexEntryKind]',
            '"prefixIndexEntryKind": IngressMeasurement.ledger.checkpointBenchmarkPrefixIndexEntryKind, "navigationState": IngressMeasurement.navigation.benchmarkCounts]')
        wrapper = wrapper.replace('let changes = delivery.enrolled(in: IngressMeasurement.ledger)',
            'var changes = delivery.enrolled(in: IngressMeasurement.ledger)\n        changes.navigationWork = delivery.boundary.navigation(in: IngressMeasurement.navigation)')
    normalization = ('SourceIngressMailbox.normalizeTranscript(input, rootsByAgent: IngressMeasurement.roots, unavailableStreams: []).changes'
                     if prepared else 'normalizeBenchmarkChanges(input).changes')
    observed = normalization
    if prepared:
        observed += ', SourceIngressMailbox.normalizeMetadata(input).changes'
    preflight = r'''
@MainActor func benchmarkValidatePreparationContract() throws {
    var input = SourceChanges()
    let path = "/tmp/mailbox/preflight.jsonl"
    input.paths = [path]; input.lexicalPaths = [path]; input.structuralPaths = [path]
    let expected = benchmarkIngressExpectedAuxiliaryCount(1)
    let observations = [OBSERVED]
    for (index, output) in observations.enumerated() {
        guard output.paths.count == 1, output.lexicalPaths.count == expected,
              output.structuralPaths.count == expected else {
            throw NSError(domain: "MailboxBenchmark.preparationContractMismatch", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Preparation contract CONTRACT mismatch in normalization \(index): expected one indexing path and \(expected) auxiliary paths per role; observed \(output.paths.count), \(output.lexicalPaths.count), \(output.structuralPaths.count)"])
        }
    }
}
'''.replace('OBSERVED', observed).replace('CONTRACT', preparation_contract)
    metadata = ""
    if prepared:
        signatures = re.findall(r"static\s+func\s+normalizeMetadata\s*\((.*?)\)\s*->\s*Prepared\s*\{", mailbox, re.S)
        compact = [re.sub(r"\s+", "", value) for value in signatures]
        current = "_changes:SourceChanges,navigationRoots:[TraceFileIO.CanonicalPath]=[]"
        legacy = "_changes:SourceChanges"
        if len(compact) != 1 or compact[0] not in (current, legacy):
            raise ValueError("Unsupported or ambiguous normalizeMetadata signature")
        arguments = ", navigationRoots: roots" if compact[0] == current else ""
        metadata = "\nfunc benchmarkMetadataPrepared(_ input: SourceChanges, roots: [TraceFileIO.CanonicalPath]) -> SourceIngressMailbox.Prepared {\n    SourceIngressMailbox.normalizeMetadata(input" + arguments + ")\n}\n"

    return header + wrapper + preflight + (metadata if prepared else "")



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--preparation-contract', choices=['consumed-topology', 'preserved-topology'], required=True)
    args = parser.parse_args()
    app = args.root / 'Sources/TraceApp'
    candidates = [path.read_text() for path in (app / 'IndexingService.swift', app / 'TraceModel.swift')
                  if path.is_file()]
    layouts = [source for source in candidates if 'final class SourceIngressMailbox: Sendable {' in source]
    if len(layouts) != 1:
        raise ValueError('Missing unique source-ingress layout')
    source = layouts[0]
    args.output.write_text(extract(source, args.preparation_contract))


if __name__ == '__main__':
    main()
