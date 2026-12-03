"""Real layout inputs and fault boundaries for truthful preparation evidence."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
from textwrap import dedent
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'Scripts'))
import benchmark_workload_bundle as b


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, ROOT/'Scripts'/filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


link = load('provenance_link', 'prepare-link-qualification-benchmark.py')
reconciliation = load('provenance_reconciliation', 'prepare-reconciliation-benchmark.py')
workload = load('provenance_workload', 'benchmark-preparation.py')
ui = load('provenance_ui', 'run-selected-ui-verification.py')


class PreparationProvenanceTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        return Path(area.name).resolve()

    def export(self):
        root = self.fixture()
        for name in ['Sources/TraceCore/SessionSource.swift', 'Sources/TraceCore/Support/FileIO.swift',
                     'Sources/TraceCore/Indexing/IndexCoordinator.swift', 'Sources/TraceCore/Database/IndexDatabase.swift']:
            path = root/name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes((ROOT/name).read_bytes())
        return root

    def test_real_historical_layouts_are_supported_without_cross_acceptance(self):
        directory = ROOT/'Tests/Scripts/fixtures/qualification-layouts'
        for record in json.loads((directory/'provenance.json').read_bytes()):
            with self.subTest(fixture=record['fixture']):
                data = (directory/record['fixture']).read_bytes()
                self.assertEqual(hashlib.sha256(data).hexdigest(), record['sha256'])
                source = data.decode()
                transformed = link.transform(source, kind='session-source', layout=record['layout'])
                self.assertEqual(link.transform(transformed, kind='session-source', layout=record['layout']), transformed)
                for other in {'pr110', 'component-index', 'live-admission'} - {record['layout']}:
                    with self.assertRaises(ValueError):
                        link.transform(source, kind='session-source', layout=other)

    def test_hybrid_admission_and_duplicate_contracts_are_rejected(self):
        source = (ROOT/'Sources/TraceCore/SessionSource.swift').read_text()
        mixed = source.replace('let regular = currentType == .typeRegular',
                               'let regular = file.capturedRegularNonLink || currentType == .typeRegular')
        with self.assertRaisesRegex(ValueError, 'Admission contract'):
            link.transform(mixed, kind='session-source', layout='live-admission')
        component = (ROOT/'Tests/Scripts/fixtures/qualification-layouts/pr111.swift').read_text()
        component = component.replace('guard regular else {', 'guard regular else {\n guard regular else {')
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            link.transform(component, kind='session-source', layout='component-index')

    def test_missing_original_manifest_never_relabels_instrumented_inputs(self):
        for module, layout, name in [(link, 'live-admission', 'link-qualification'),
                                     (reconciliation, 'connection-matcher', 'reconciliation')]:
            with self.subTest(name=name):
                root = self.export()
                module.prepare(root, layout=layout)
                receipt = root/('.trace-'+name+'-preparation.json')
                receipt.unlink()
                before = {p:p.read_bytes() for p in root.rglob('*.swift')}
                with self.assertRaisesRegex(ValueError, 'original.*manifest|original.*receipt'):
                    module.prepare(root, layout=layout)
                self.assertFalse(receipt.exists())
                self.assertEqual(before, {p:p.read_bytes() for p in root.rglob('*.swift')})

    def test_cli_reports_settlement_for_signals_and_faults_during_restoration(self):
        program = dedent("""
            import runpy
            import signal
            import sys
            from unittest.mock import patch

            script, root, layout, mode = sys.argv[1:]
            mask = signal.pthread_sigmask
            set_handler = signal.signal
            managed = {signal.SIGINT, signal.SIGTERM}
            signum = signal.SIGINT
            if mode in ('exit-zero', 'exit-nonzero'):
                signum = signal.SIGTERM
                def caller(_signum, _frame):
                    raise SystemExit(0 if mode == 'exit-zero' else 37)
                set_handler(signum, caller)
            previous = signal.getsignal(signum)
            transitions = 0
            failed = False

            def inject_signal(how, values):
                global transitions
                result = mask(how, values)
                if how == signal.SIG_BLOCK and set(values) == managed:
                    transitions += 1
                    if transitions == 2 and mode != 'fault':
                        signal.raise_signal(signum)
                        assert signum in signal.sigpending()
                return result

            def inject_fault(target, handler):
                global failed
                if mode == 'fault' and target == signum and handler is previous and not failed:
                    failed = True
                    raise OSError('injected restoration fault')
                return set_handler(target, handler)

            sys.argv = [script, '--source-root', root, '--layout', layout]
            with patch.object(signal, 'pthread_sigmask', inject_signal), patch.object(signal, 'signal', inject_fault):
                runpy.run_path(script, run_name='__main__')
        """)
        for name, layout in [('link-qualification', 'live-admission'), ('reconciliation', 'connection-matcher')]:
            script = ROOT/'Scripts'/f'prepare-{name}-benchmark.py'
            for mode, status in [('sigint', 130), ('exit-zero', 2), ('exit-nonzero', 37), ('fault', 2)]:
                with self.subTest(name=name, mode=mode):
                    root = self.export()
                    result = subprocess.run([sys.executable, '-c', program, str(script), str(root), layout, mode],
                                            capture_output=True, text=True, timeout=15)
                    self.assertEqual(result.returncode, status, result.stderr)
                    self.assertEqual(result.stdout, '')
                    self.assertIn('Preparation committed', result.stderr)
                    self.assertIn(str(root/b._LOCK_NAME), result.stderr)
                    if mode == 'fault':
                        self.assertIn('signal handler restoration failure', result.stderr)
                        self.assertIn('injected restoration fault', result.stderr)
                    else:
                        self.assertIn('interrupted during signal handler restoration', result.stderr)
                    self.assertEqual(b.verify_preparation(root, name=name)['layout'], layout)

    def test_manifest_requirement_is_enforced_under_the_preparation_lock(self):
        root = self.fixture()
        source = root/'source'
        source.write_bytes(b'instrumented')
        with self.assertRaisesRegex(ValueError, 'original.*manifest|original.*receipt'):
            b.commit_preparation(root, [(source, b'instrumented')], [], {}, name='test', requires_manifest=True)
        self.assertFalse((root/'.trace-benchmark-history').exists())

    def reported_modes(self):
        real = b._persist_at
        def persist(directory, name, data, mode):
            real(directory, name, data, mode)
            os.chmod(name, 0o777, dir_fd=directory)
        return patch.object(b, '_persist_at', persist)

    def test_new_output_records_actual_modes_and_reuses_manifest(self):
        root = self.fixture()
        fresh = root/'fresh'
        with self.reported_modes():
            first = b.commit_preparation(root, [(fresh, b'new')], [], {}, name='test')
        self.assertEqual(first['preparedModes']['fresh'], 0o777)
        self.assertEqual(b.verify_preparation(root, name='test'), first)
        receipt = (root/'.trace-test-preparation.json').read_bytes()
        second = b.commit_preparation(root, [(fresh, b'new')], [], {}, name='test')
        self.assertEqual(second, first)
        self.assertEqual((root/'.trace-test-preparation.json').read_bytes(), receipt)

    def test_new_output_rollback_uses_captured_actual_mode(self):
        root = self.fixture()
        fresh = root/'fresh'
        real = b._rename_at
        def rename(sfd, name, dfd, destination, flags):
            if destination == 'later':
                raise OSError('later install failed')
            return real(sfd, name, dfd, destination, flags)
        with self.reported_modes(), patch.object(b, '_rename_at', rename), self.assertRaisesRegex(OSError, 'later install failed'):
            b.commit_preparation(root, [(fresh, b'new'), (root/'later', b'later')], [], {}, name='test')
        self.assertFalse(fresh.exists())
        self.assertFalse((root/b._PENDING_NAME).exists())
        self.assertFalse((root/b._GUARD_NAME).exists())

    def test_existing_mode_mismatch_is_rejected_before_publication(self):
        root = self.fixture()
        source = root/'source'
        source.write_bytes(b'old')
        source.chmod(0o640)
        with self.reported_modes(), self.assertRaisesRegex(ValueError, 'preserve.*permission|preserve.*mode'):
            b.commit_preparation(root, [(source, b'new')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'old')
        self.assertEqual(stat.S_IMODE(source.stat().st_mode), 0o640)
        self.assertFalse((root/b._PENDING_NAME).exists())

    def test_refused_journal_settlement_never_logs_completion(self):
        root = self.fixture()
        with patch.object(b._Preparation, 'claim_and_verify_journal', side_effect=ValueError('refused journal')), self.assertRaises(b.PreparationError):
            b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')
        events = [json.loads(line) for p in root.glob('.trace-benchmark-history/*/events.jsonl') for line in p.read_text().splitlines()]
        self.assertFalse(any('settled' in event for event in events))
        self.assertTrue((root/b._GUARD_NAME).exists())

    def test_completion_event_follows_durable_guard_retirement(self):
        root = self.fixture()
        real = b._append_event
        observed = []
        def event(fd, payload):
            if 'settled' in payload:
                self.assertFalse((root/b._PENDING_NAME).exists())
                self.assertFalse((root/b._GUARD_NAME).exists())
                observed.append(payload['settled'])
            return real(fd, payload)
        with patch.object(b, '_append_event', event):
            b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')
        self.assertEqual(observed, ['committed'])

    def test_post_commit_evidence_failure_reports_completed_settlement(self):
        root = self.fixture()
        real = b._append_event
        def event(fd, payload):
            if 'settled' in payload:
                raise OSError('completion evidence failed')
            return real(fd, payload)
        with patch.object(b, '_append_event', event), self.assertRaises(b.PreparationError) as caught:
            b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertNotIn('recovery journal', str(caught.exception))
        self.assertEqual((root/'source').read_bytes(), b'new')
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_postpublication_directory_sync_error_preserves_logical_proof(self):
        root = self.fixture()
        real_rename, real_sync = b._rename_at, b.os.fsync
        claimed = []
        def rename(sfd, name, dfd, destination, flags):
            result = real_rename(sfd, name, dfd, destination, flags)
            if destination == b._COMPLETION_SEAL_NAME:
                claimed.append(True)
            return result
        def sync(fd):
            if claimed:
                claimed.clear()
                raise OSError('published seal directory sync failed')
            return real_sync(fd)
        with patch.object(b, '_rename_at', rename), patch.object(b.os, 'fsync', sync), self.assertRaises(b.PreparationError) as caught:
            b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertEqual(caught.exception.publication_state, 'published')
        self.assertNotEqual(caught.exception.exit_code, 0)
        self.assertEqual(json.loads((root/b._LOCK_NAME).read_bytes())['state'], 'settled')
        self.assertEqual((root/'source').read_bytes(), b'new')
        self.assertTrue(b.verify_preparation(root, name='test'))
        events = [json.loads(line) for p in root.glob('.trace-benchmark-history/*/events.jsonl') for line in p.read_text().splitlines()]
        self.assertFalse(any('settled' in event for event in events))

    def test_post_commit_descriptor_failure_preserves_completed_state(self):
        for layer in ['event', 'directory']:
            with self.subTest(layer=layer):
                root = self.fixture()
                real_open, real_close = b.os.open, b.os.close
                selected = []
                def opening(name, *args, **kwargs):
                    fd = real_open(name, *args, **kwargs)
                    flags = args[0] if args else kwargs.get('flags', 0)
                    if layer == 'event' and name == 'events.jsonl' or layer == 'directory' and Path(name) == root and flags & os.O_NOFOLLOW:
                        selected.append(fd)
                    return fd
                def close(fd):
                    real_close(fd)
                    if fd in selected:
                        selected.remove(fd)
                        raise OSError('post-commit close failed')
                with patch.object(b.os, 'open', opening), patch.object(b.os, 'close', close), self.assertRaises(b.PreparationError) as caught:
                    b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')
                self.assertEqual(caught.exception.settlement_outcome, 'committed')
                self.assertEqual(caught.exception.exit_code, 2)
                self.assertNotIn('recovery journal', str(caught.exception))
                self.assertTrue(b.verify_preparation(root, name='test'))

    def test_structured_failures_are_never_success_even_with_zero_exit_request(self):
        for code in [0, None]:
            with self.subTest(code=code):
                error = b.PreparationError(SystemExit(code), ['recovery failed'], Path('pending'))
                self.assertEqual(error.exit_code, 2)
                self.assertEqual(workload.preparation_exit_code(error), 2)
                self.assertEqual(workload.preparation_exit_code(SystemExit(code)), 2)
        self.assertEqual(b.PreparationError(b.PreparationInterrupted(signal.SIGTERM), ['recovery'], Path('pending')).exit_code, 143)

    def test_historical_failure_without_exit_code_has_nonzero_compatible_status(self):
        name = 'historical_preparation_contract'
        module = types.ModuleType(name)
        self.addCleanup(sys.modules.pop, name, None)
        sys.modules[name] = module
        exec('class PreparationError(Exception):\n def __init__(self):\n  self.interruption = None\n', module.__dict__)
        self.assertEqual(workload.preparation_exit_code(module.PreparationError()), 2)
        error = module.PreparationError()
        error.interruption = b.PreparationInterrupted(signal.SIGTERM)
        self.assertEqual(workload.preparation_exit_code(error), 143)
        error.interruption = None
        error.original = b.PreparationInterrupted(signal.SIGTERM)
        self.assertEqual(workload.preparation_exit_code(error), 143)

    def test_rename_function_binding_is_not_repeated_inside_transactions(self):
        root = self.fixture()
        with patch.object(b.ctypes, 'CDLL', side_effect=AssertionError('binding repeated')):
            b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')

    def test_private_lock_failure_explains_same_user_contract(self):
        root = self.fixture()
        real = b.os.open
        def opening(name, *args, **kwargs):
            if name == b._LOCK_NAME:
                raise PermissionError(13, 'denied')
            return real(name, *args, **kwargs)
        with patch.object(b.os, 'open', opening), self.assertRaisesRegex(PermissionError, 'owner|same user'):
            b.verify_preparation(root, name='test')

    def test_interrupted_receipt_distinguishes_uncaptured_and_incomplete_checks(self):
        class Runner:
            def __init__(self):
                self.receipt = {'status':'interrupted'}
            def save(self):
                pass
        for captured in [False, True]:
            with self.subTest(captured=captured):
                runner = Runner()
                code = ui.finalize_verification(runner, ROOT, ROOT/'build', {} if captured else None,
                    {'manifests':{}} if captured else None, [signal.SIGTERM], 143)
                self.assertEqual(code, 143)
                expected = ui.INCOMPLETE_AFTER_INTERRUPTION if captured else 'not-started'
                self.assertEqual(runner.receipt['finalInputVerification'], expected)
                self.assertEqual(runner.receipt['finalArtifactVerification'], expected)


if __name__ == '__main__':
    unittest.main()
