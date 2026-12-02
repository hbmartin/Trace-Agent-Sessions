"""Deterministic regression tests for preparation ownership and publication phases."""
import argparse
import contextlib
import gc
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'Scripts'))
import benchmark_workload_bundle as b
spec = importlib.util.spec_from_file_location('lifecycle_workload', ROOT / 'Scripts/benchmark-preparation.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class PreparationLifecycleTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        root = Path(area.name).resolve()
        source = root / 'source'
        source.write_bytes(b'original')
        return root, source

    def test_replacement_directory_survives_rollback_retention(self):
        root, _ = self.fixture()
        directories = b._Directories(root)
        self.addCleanup(directories.close)
        directories.open(Path('created'), create=True)
        (root/'created').rename(root/'moved')
        (root/'created').mkdir()
        replacement = (root/'created').stat().st_ino
        retained = b._retain_created_directories(directories, Path('.trace-benchmark-history/unused'))
        self.assertEqual((root/'created').stat().st_ino, replacement)
        self.assertTrue((root/'moved').is_dir())
        self.assertIn('created', retained)

    def test_teardown_signal_replaces_success_and_preserves_earlier_error(self):
        for failed in [False, True]:
            with self.subTest(failed=failed):
                root, source = self.fixture()
                original_exit = b._Signals.__exit__
                handlers = {number: signal.getsignal(number) for number in [signal.SIGINT, signal.SIGTERM]}
                def exiting(owner, *args):
                    os.kill(os.getpid(), signal.SIGTERM)
                    return original_exit(owner, *args)
                with patch.object(b._Signals, '__exit__', exiting):
                    if failed:
                        with patch.object(b, '_commit_preparation', side_effect=OSError('earlier failure')), self.assertRaises(b.PreparationError) as caught:
                            b.commit_preparation(root, [], [], {}, name='test')
                        self.assertEqual(caught.exception.exit_code, 143)
                        self.assertIn('earlier failure', str(caught.exception))
                    else:
                        with self.assertRaises(b.PreparationError) as caught:
                            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
                        self.assertEqual(caught.exception.exit_code, 143)
                        self.assertEqual(caught.exception.settlement_outcome, 'committed')
                        self.assertEqual(source.read_bytes(), b'prepared')
                self.assertEqual(handlers, {number: signal.getsignal(number) for number in handlers})

    def test_lock_open_failure_closes_root_descriptor(self):
        root, _ = self.fixture()
        original_open = b.os.open
        opened = []
        def opening(path, *args, **kwargs):
            if path == '.trace-benchmark-preparation.lock':
                raise PermissionError('lock open denied')
            fd = original_open(path, *args, **kwargs)
            if Path(path) == root:
                opened.append(fd)
            return fd
        with patch.object(b.os, 'open', opening), self.assertRaises(PermissionError):
            b.commit_preparation(root, [], [], {}, name='test')
        self.assertEqual(len(opened), 1)
        for descriptor in opened:
            with self.assertRaises(OSError):
                os.fstat(descriptor)

    def test_reuse_rechecks_deleted_or_replaced_receipt(self):
        for replace in [False, True]:
            with self.subTest(replace=replace):
                root, source = self.fixture()
                b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
                receipt = root/'.trace-test-preparation.json'
                original_event = b._append_event
                previous = receipt.read_bytes()
                def event(fd, payload):
                    if payload.get('operation') == 'install' and '.trace-test-attempts/' in payload.get('path', ''):
                        if replace:
                            replacement = receipt.with_name(receipt.name + '.replacement')
                            replacement.write_bytes(previous)
                            os.replace(replacement, receipt)
                        else:
                            receipt.unlink()
                    return original_event(fd, payload)
                with patch.object(b, '_append_event', event), self.assertRaisesRegex(ValueError, 'output changed'):
                    b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
                self.assertEqual(source.read_bytes(), b'prepared')
                self.assertEqual(receipt.exists(), replace)

    def test_private_journal_write_failure_does_not_publish_pending(self):
        root, source = self.fixture()
        original_persist = b._persist_at
        def persist(directory, name, data, mode):
            if name == 'pending-journal.json':
                original_persist(directory, name, b'{partial', mode)
                raise OSError('partial journal write')
            return original_persist(directory, name, data, mode)
        with patch.object(b, '_persist_at', persist), self.assertRaisesRegex(OSError, 'partial journal'):
            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertFalse((root/'.trace-benchmark-preparation.pending.json').exists())
        b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'prepared')

    def test_event_log_open_failure_does_not_publish_or_attempt_install(self):
        root, source = self.fixture()
        original_open = b.os.open
        def opening(path, *args, **kwargs):
            if path == 'events.jsonl':
                raise PermissionError('event log unavailable')
            return original_open(path, *args, **kwargs)
        with patch.object(b.os, 'open', opening), self.assertRaisesRegex(PermissionError, 'event log'):
            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertFalse((root/'.trace-benchmark-preparation.pending.json').exists())

    def test_interrupt_after_publication_syscall_recognizes_owned_journal(self):
        root, source = self.fixture()
        original_rename = b._rename_at
        def renaming(sfd, name, dfd, destination, flags):
            result = original_rename(sfd, name, dfd, destination, flags)
            if name == 'pending-journal.json':
                raise KeyboardInterrupt()
            return result
        with patch.object(b, '_rename_at', renaming), self.assertRaises(b.PreparationError) as caught:
            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
        self.assertEqual(caught.exception.exit_code, 130)
        self.assertEqual(source.read_bytes(), b'original')
        self.assertFalse((root/'.trace-benchmark-preparation.pending.json').exists())
        self.assertTrue(list((root/'.trace-benchmark-history').glob('*/settled-journal.json')))

    def test_new_file_rollback_restores_identical_editor_inode(self):
        root, _ = self.fixture()
        fresh, later = root/'fresh', root/'later'
        original_rename = b._rename_at
        editor_identity = []
        def renaming(sfd, name, dfd, destination, flags):
            if destination == later.name:
                editor = root/'editor'
                editor.write_bytes(b'prepared')
                editor.replace(fresh)
                editor_identity.append(fresh.stat().st_ino)
                raise OSError('later install fails')
            return original_rename(sfd, name, dfd, destination, flags)
        with patch.object(b, '_rename_at', renaming), self.assertRaises(b.PreparationError):
            b.commit_preparation(root, [(fresh, b'prepared'), (later, b'later')], [], {}, name='test')
        self.assertEqual(fresh.stat().st_ino, editor_identity[0])
        self.assertEqual(fresh.read_bytes(), b'prepared')
        self.assertTrue((root/'.trace-benchmark-preparation.pending.json').exists())

    def test_verification_excludes_preparer_and_is_read_only(self):
        root, source = self.fixture()
        manifest = b.commit_preparation(root, [(source, b'prepared')], [], {}, name='first')
        receipt = root/'.trace-first-preparation.json'
        stat_before, bytes_before = receipt.stat(), receipt.read_bytes()
        original_read = b._read_at
        attempted = []
        def reading(directory, name):
            value = original_read(directory, name)
            if name == source.name and not attempted:
                attempted.append(True)
                with self.assertRaises(BlockingIOError):
                    b.commit_preparation(root, [(source, b'changed')], [], {}, name='second')
            return value
        with patch.object(b, '_read_at', reading):
            self.assertEqual(b.verify_preparation(root, name='first'), manifest)
        self.assertTrue(attempted)
        self.assertEqual(source.read_bytes(), b'prepared')
        self.assertEqual(receipt.read_bytes(), bytes_before)
        self.assertEqual((receipt.stat().st_ino, receipt.stat().st_mtime_ns), (stat_before.st_ino, stat_before.st_mtime_ns))
        b.commit_preparation(root, [(source, b'changed')], [], {}, name='second')
        with self.assertRaisesRegex(ValueError, 'output changed'):
            b.verify_preparation(root, name='first')

    def test_busy_preparer_rejects_verification_without_mutating(self):
        root, source = self.fixture()
        b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        with b._locked_directories(root), self.assertRaises(BlockingIOError):
            b.verify_preparation(root, name='test')
        self.assertEqual(source.read_bytes(), b'prepared')
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_workload_releases_payloads_in_all_modes(self):
        for mode in ['commit', 'rollback', 'noop']:
            with self.subTest(mode=mode):
                observed = []
                retained_phase = []
                def footprint():
                    if retained_phase:
                        observed.append(sum(isinstance(value, b.PreparedWrite) for value in gc.get_objects()))
                    return 1000000
                args = argparse.Namespace(module=ROOT/'Scripts/benchmark_workload_bundle.py', revision='test', count=3, mode=mode)
                with patch.object(m, 'load_module', return_value=b), patch.object(m, 'footprint', footprint), \
                     patch.object(m.time, 'sleep', side_effect=lambda _: retained_phase.append(True)):
                    result = m.workload(args)
                self.assertEqual(observed[-1], 0)
                self.assertTrue(result['payloadCollectionsReleased'])
                self.assertTrue(result['correct'])

    def test_workload_maps_signal_and_wrapper_status_without_losing_error(self):
        root, _ = self.fixture()
        errors = [(b.PreparationInterrupted(signal.SIGTERM), 143),
                  (b.PreparationError(OSError('earlier failure'), ['cleanup'], root/'pending', b.PreparationInterrupted(signal.SIGTERM)), 143),
                  (KeyboardInterrupt(), 130), (OSError('ordinary'), 2)]
        for error, expected in errors:
            with self.subTest(error=type(error).__name__), patch.object(sys, 'argv', ['benchmark', '--module', 'unused', '--revision', 'test', '--count', '1000', '--mode', 'commit']), \
                 patch.object(m, 'workload', side_effect=error), contextlib.redirect_stdout(io.StringIO()) as output, contextlib.redirect_stderr(io.StringIO()):
                status = m.main()
            self.assertEqual(status, expected)
            payload = json.loads(output.getvalue())
            self.assertFalse(payload['correct'])
            self.assertIn(type(error).__name__, payload['error'])

    def test_failed_close_does_not_skip_other_descriptors_or_replace_body_error(self):
        root, _ = self.fixture()
        (root/'child').mkdir()
        real_close = b.os.close
        handles = []
        def close(descriptor):
            real_close(descriptor)
            if descriptor == handles[-1]:
                raise OSError('injected close result')
        with patch.object(b.os, 'close', close), self.assertRaises(b.PreparationError) as caught:
            with b._locked_directories(root) as directories:
                handles.append(directories.open('.'))
                handles.append(directories.open('child'))
                raise ValueError('original operation')
        self.assertIsInstance(caught.exception.original, ValueError)
        self.assertIn('original operation', str(caught.exception))
        for descriptor in handles:
            with self.assertRaises(OSError):
                os.fstat(descriptor)

    def test_publication_refusal_preserves_foreign_pending_marker(self):
        root, source = self.fixture()
        original = b._rename_at
        pending = root/'.trace-benchmark-preparation.pending.json'
        def renaming(sfd, name, dfd, destination, flags):
            if name == 'pending-journal.json':
                pending.write_bytes(b'foreign marker')
            return original(sfd, name, dfd, destination, flags)
        with patch.object(b, '_rename_at', renaming), self.assertRaises(b.PreparationError) as caught:
            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertIsInstance(caught.exception.original, FileExistsError)
        self.assertIsNone(caught.exception.settlement_outcome)
        self.assertEqual(caught.exception.publication_state, 'blocked')
        self.assertEqual(pending.read_bytes(), b'foreign marker')
        self.assertEqual(source.read_bytes(), b'original')

    def test_event_close_failure_preserves_original_operation_error(self):
        root, source = self.fixture()
        original_open, original_close, original_rename = b.os.open, b.os.close, b._rename_at
        event_descriptors = []
        def opening(name, *args, **kwargs):
            descriptor = original_open(name, *args, **kwargs)
            if name == 'events.jsonl':
                event_descriptors.append(descriptor)
            return descriptor
        def closing(descriptor):
            original_close(descriptor)
            if descriptor in event_descriptors:
                raise OSError('event close result')
        def renaming(sfd, name, dfd, destination, flags):
            if destination == 'later':
                raise ValueError('original operation error')
            return original_rename(sfd, name, dfd, destination, flags)
        with patch.object(b.os, 'open', opening), patch.object(b.os, 'close', closing), \
             patch.object(b, '_rename_at', renaming), self.assertRaises(b.PreparationError) as caught:
            b.commit_preparation(root, [(source, b'prepared'), (root/'later', b'later')], [], {}, name='test')
        self.assertIsInstance(caught.exception.original, ValueError)
        self.assertIn('original operation error', str(caught.exception))
        self.assertIn('event close result', str(caught.exception))
        self.assertEqual(source.read_bytes(), b'original')


if __name__ == '__main__':
    unittest.main()
