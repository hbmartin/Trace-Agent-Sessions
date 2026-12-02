"""Fault boundaries for preparation settlement, rollback and error ownership."""
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'Scripts'))
import benchmark_workload_bundle as b
spec = importlib.util.spec_from_file_location('settlement_workload', ROOT / 'Scripts/benchmark-preparation.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
PENDING = '.trace-benchmark-preparation.pending.json'
GUARD = '.trace-benchmark-preparation.settling.json'


class PreparationSettlementTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        root = Path(area.name).resolve()
        source = root/'source'
        source.write_bytes(b'original')
        return root, source

    def assert_blocked(self, root):
        self.assertTrue((root/PENDING).exists() or (root/GUARD).exists())
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            b.verify_preparation(root, name='test')

    def test_journal_inspection_failure_remains_blocked_with_or_without_restore(self):
        for inspection in ['stat', 'read']:
            for restore_failure in [False, True]:
                with self.subTest(inspection=inspection, restore_failure=restore_failure):
                    root, source = self.fixture()
                    real_stat, real_read, real_rename = b.os.stat, b._read_at, b._rename_at
                    def stat(name, *args, **kwargs):
                        if name == 'settled-journal.json' and inspection == 'stat':
                            raise OSError('journal inspection denied')
                        return real_stat(name, *args, **kwargs)
                    def read(fd, name):
                        if name == 'settled-journal.json' and inspection == 'read':
                            raise OSError('journal inspection denied')
                        return real_read(fd, name)
                    def rename(sfd, name, dfd, destination, flags):
                        if name == 'settled-journal.json' and destination == PENDING and restore_failure:
                            raise OSError('journal restore denied')
                        return real_rename(sfd, name, dfd, destination, flags)
                    with patch.object(b.os, 'stat', stat), patch.object(b, '_read_at', read), \
                         patch.object(b, '_rename_at', rename), self.assertRaises(b.PreparationError) as caught:
                        b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
                    self.assertIn('journal inspection denied', str(caught.exception))
                    if restore_failure:
                        self.assertIn('journal restore denied', str(caught.exception))
                    self.assertEqual(source.read_bytes(), b'prepared')
                    self.assertEqual((root/PENDING).exists(), not restore_failure)
                    self.assert_blocked(root)

    def test_hard_termination_after_journal_claim_cannot_enable_verification(self):
        root, source = self.fixture()
        program = '''import os,signal,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import benchmark_workload_bundle as b
root=Path(sys.argv[2]);real=b._rename_at
def rename(sfd,name,dfd,destination,flags):
 result=real(sfd,name,dfd,destination,flags)
 if destination=='settled-journal.json':os.kill(os.getpid(),signal.SIGKILL)
 return result
b._rename_at=rename
b.commit_preparation(root,[(root/'source',b'prepared')],[],{},name='test')
'''
        result = subprocess.run([sys.executable, '-c', program, str(ROOT/'Scripts'), str(root)],
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr)
        self.assertEqual(source.read_bytes(), b'prepared')
        self.assert_blocked(root)
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            b.commit_preparation(root, [], [], {}, name='other')

    def test_persistent_event_failure_does_not_prevent_guarded_rollback(self):
        for new_output in [False, True]:
            with self.subTest(new_output=new_output):
                root, source = self.fixture()
                if new_output:
                    source.unlink()
                real = b._append_event
                failed = []
                def append(fd, payload):
                    if payload.get('completed') == 'install' and payload.get('path') == 'source':
                        failed.append(True)
                    if failed:
                        raise OSError('persistent event log failure')
                    return real(fd, payload)
                with patch.object(b, '_append_event', append), self.assertRaises(b.PreparationError) as caught:
                    b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
                self.assertIn('persistent event log failure', str(caught.exception))
                self.assertTrue(caught.exception.errors)
                if new_output:
                    self.assertFalse(source.exists())
                else:
                    self.assertEqual(source.read_bytes(), b'original')
                self.assert_blocked(root)

    def test_unconfirmed_capture_restores_without_overwriting_competitor(self):
        for inspection in ['symlink', 'read-error']:
            for occupied in [False, True]:
                with self.subTest(inspection=inspection, occupied=occupied):
                    root, _ = self.fixture()
                    fresh = root/'fresh'
                    target = root/'editor-target'
                    target.write_bytes(b'editor')
                    real_rename, real_read = b._rename_at, b._read_at
                    def rename(sfd, name, dfd, destination, flags):
                        if destination == 'later':
                            raise ValueError('trigger rollback')
                        capturing = name == 'fresh' and destination.endswith('.rollback')
                        if capturing:
                            fresh.unlink()
                            if inspection == 'symlink':
                                fresh.symlink_to(target)
                            else:
                                fresh.write_bytes(b'editor replacement')
                        result = real_rename(sfd, name, dfd, destination, flags)
                        if capturing and occupied:
                            fresh.write_bytes(b'competing live entry')
                        return result
                    def read(fd, name):
                        if name.endswith('.rollback') and inspection == 'read-error':
                            raise OSError('captured inspection denied')
                        return real_read(fd, name)
                    with patch.object(b, '_rename_at', rename), patch.object(b, '_read_at', read), \
                         self.assertRaises(b.PreparationError):
                        b.commit_preparation(root, [(fresh, b'new'), (root/'later', b'later')], [], {}, name='test')
                    if occupied:
                        self.assertEqual(fresh.read_bytes(), b'competing live entry')
                        self.assertTrue(list((root/'.trace-benchmark-history').glob('*/0.rollback')))
                    elif inspection == 'symlink':
                        self.assertTrue(fresh.is_symlink())
                        self.assertEqual(fresh.readlink(), target)
                    else:
                        self.assertEqual(fresh.read_bytes(), b'editor replacement')
                    self.assert_blocked(root)

    def test_teardown_uses_local_error_not_callers_handled_exception(self):
        for outer in [KeyboardInterrupt('ambient'), ValueError('ambient')]:
            for layer in ['directories', 'event']:
                with self.subTest(outer=type(outer).__name__, layer=layer):
                    root, source = self.fixture()
                    real_open, real_close = b.os.open, b.os.close
                    event_fds = []
                    def opening(name, *args, **kwargs):
                        fd = real_open(name, *args, **kwargs)
                        if name == 'events.jsonl':
                            event_fds.append(fd)
                        return fd
                    def closing(fd):
                        real_close(fd)
                        if layer == 'directories' or fd in event_fds:
                            raise OSError('local close failure')
                    try:
                        raise outer
                    except BaseException:
                        with patch.object(b.os, 'open', opening), patch.object(b.os, 'close', closing), \
                             self.assertRaises(b.PreparationError) as caught:
                            if layer == 'directories':
                                with b._locked_directories(root):
                                    pass
                            else:
                                b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
                        self.assertIsInstance(caught.exception.original, OSError)
                        self.assertEqual(caught.exception.exit_code, 2)
                        self.assertIsNone(caught.exception.interruption)

    def test_both_teardown_layers_preserve_root_cause_and_flat_diagnostics(self):
        root, source = self.fixture()
        real_open, real_close = b.os.open, b.os.close
        failing, active = [], []
        def opening(name, *args, **kwargs):
            fd = real_open(name, *args, **kwargs)
            if name == 'events.jsonl' or Path(name) == root and not failing:
                failing.append(fd)
            return fd
        def closing(fd):
            real_close(fd)
            if active and fd in failing:
                raise OSError('descriptor close '+str(fd))
        def install(_):
            active.append(True)
            raise ValueError('body failure')
        with patch.object(b.os, 'open', opening), patch.object(b.os, 'close', closing), \
             patch.object(b._Preparation, 'install', install), self.assertRaises(b.PreparationError) as caught:
            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertIsInstance(caught.exception.original, ValueError)
        self.assertEqual(str(caught.exception.original), 'body failure')
        self.assertEqual(len(caught.exception.errors), 2)
        self.assertTrue(all('descriptor close' in error for error in caught.exception.errors))

    def test_missing_lock_creation_preserves_format3_outputs_and_receipt(self):
        root, source = self.fixture()
        expected = b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        receipt = root/'.trace-test-preparation.json'
        before = {p:(p.read_bytes(), p.stat().st_mtime_ns, p.stat().st_ino) for p in [receipt, source]}
        lock = root/'.trace-benchmark-preparation.lock'
        lock.unlink()
        self.assertEqual(b.verify_preparation(root, name='test'), expected)
        self.assertTrue(lock.is_file())
        self.assertEqual(before, {p:(p.read_bytes(), p.stat().st_mtime_ns, p.stat().st_ino) for p in before})
        lock.unlink()
        lock.symlink_to(source)
        with self.assertRaises(OSError):
            b.verify_preparation(root, name='test')
        self.assertEqual(source.read_bytes(), b'prepared')

    def test_foreign_settlement_guard_is_not_overwritten(self):
        root, source = self.fixture()
        real_settle = b._Preparation.settle
        def settle(owner, outcome):
            (root/GUARD).write_bytes(b'foreign guard')
            return real_settle(owner, outcome)
        with patch.object(b._Preparation, 'settle', settle), self.assertRaises(b.PreparationError):
            b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual((root/GUARD).read_bytes(), b'foreign guard')
        self.assert_blocked(root)

    def test_success_and_healthy_rollback_leave_no_settlement_guard(self):
        root, source = self.fixture()
        b.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertFalse((root/GUARD).exists())
        self.assertTrue(b.verify_preparation(root, name='test'))
        root, source = self.fixture()
        real = b._rename_at
        def rename(sfd, name, dfd, destination, flags):
            if destination == 'later':
                raise ValueError('rollback')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(b, '_rename_at', rename), self.assertRaisesRegex(ValueError, 'rollback'):
            b.commit_preparation(root, [(source, b'prepared'), (root/'later', b'later')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertFalse((root/GUARD).exists())
        self.assertFalse((root/PENDING).exists())

    def test_failure_exit_requests_cannot_report_success(self):
        for code, expected in [(17, 17), (0, 2), (None, 2), ('message', 2), (256, 2), (-256, 2)]:
            with self.subTest(code=code):
                self.assertEqual(m.preparation_exit_code(SystemExit(code)), expected)
                error = b.PreparationError(SystemExit(code), ['cleanup'], Path('pending'))
                self.assertEqual(m.preparation_exit_code(error), expected or 2)


if __name__ == '__main__':
    unittest.main()
