"""Publication diagnostics must agree with the independently verified boundary."""
import errno
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'Scripts'))
import benchmark_workload_bundle as b


class SettlementReportingTests(unittest.TestCase):
    def fixture(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name).resolve()
        self.commit(root)
        return root

    def commit(self, root):
        return b.commit_preparation(root, [(root/'source', b'prepared')], [], {}, name='test')

    def caught(self, operation):
        with self.assertRaises(b.PreparationError) as caught:
            operation()
        self.assertNotEqual(caught.exception.exit_code, 0)
        return caught.exception

    def test_preflight_failure_and_first_signal_do_not_claim_activation(self):
        for signum in [None, signal.SIGINT, signal.SIGTERM]:
            with self.subTest(signum=signum):
                root = self.fixture()
                previous = (root/b._LOCK_NAME).read_bytes()
                def preflight(owner):
                    self.assertFalse(owner.activation_attempted)
                    if signum is not None:
                        owner.signals.collect(signum, None)
                    raise ValueError('original preflight failure')
                with patch.object(b._Preparation, 'preflight', preflight):
                    if signum is None:
                        with self.assertRaisesRegex(ValueError, 'original preflight failure'):
                            self.commit(root)
                    else:
                        error = self.caught(lambda: self.commit(root))
                        self.assertEqual(error.publication_state, 'not-started')
                        self.assertEqual(error.exit_code, 128 + signum)
                        self.assertIn('original preflight failure', str(error))
                        self.assertNotIn('repair or replace', str(error))
                        self.assertNotIn('recovery failed', str(error))
                self.assertEqual((root/b._LOCK_NAME).read_bytes(), previous)
                self.assertTrue(b.verify_preparation(root, name='test'))

    def test_identical_seal_on_another_inode_qualifies_after_failed_rename(self):
        root = self.fixture()
        rename = b._rename_at
        def fail(source, name, target, destination, flags):
            if destination == b._COMPLETION_SEAL_NAME:
                data, _, identity = b._read_at(source, name)
                b._persist_at(target, destination, data, 0o600)
                self.assertNotEqual(b._read_at(target, destination)[2], identity)
                raise OSError(errno.EIO, 'original seal rename failure')
            return rename(source, name, target, destination, flags)
        with patch.object(b, '_rename_at', fail):
            error = self.caught(lambda: self.commit(root))
        self.assertEqual(error.publication_state, 'published')
        self.assertEqual(error.settlement_outcome, 'committed')
        self.assertIn('original seal rename failure', str(error))
        self.assertNotIn('repair or replace', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_clean_failed_rename_keeps_original_without_missing_seal_inspection_error(self):
        root = self.fixture()
        rename = b._rename_at
        def fail(source, name, target, destination, flags):
            if destination == b._COMPLETION_SEAL_NAME:
                raise OSError(errno.EIO, 'original seal rename failure')
            return rename(source, name, target, destination, flags)
        with patch.object(b, '_rename_at', fail):
            error = self.caught(lambda: self.commit(root))
        self.assertEqual(error.publication_state, 'blocked')
        self.assertIn('original seal rename failure', str(error))
        self.assertNotIn('completion seal proof is missing', str(error))
        with self.assertRaisesRegex(ValueError, 'completion seal proof is missing'):
            b.verify_preparation(root, name='test')

    def test_invalid_seal_after_failed_rename_remains_blocked(self):
        for mode in ['corrupt', 'symlink', 'fifo', 'context']:
            with self.subTest(mode=mode):
                root = self.fixture()
                rename = b._rename_at
                def fail(source, name, target, destination, flags):
                    if destination == b._COMPLETION_SEAL_NAME:
                        data, _, _ = b._read_at(source, name)
                        if mode == 'symlink':
                            os.symlink(name, destination, dir_fd=target)
                        elif mode == 'fifo':
                            os.mkfifo(destination, dir_fd=target)
                        else:
                            b._persist_at(target, destination, b'wrong' if mode == 'corrupt' else data, 0o600)
                        if mode == 'context':
                            value = json.loads((root/b._LOCK_NAME).read_bytes())
                            value['state'] = 'active'
                            (root/b._LOCK_NAME).write_text(json.dumps(value))
                        raise OSError(errno.EIO, 'original seal rename failure')
                    return rename(source, name, target, destination, flags)
                with patch.object(b, '_rename_at', fail):
                    error = self.caught(lambda: self.commit(root))
                self.assertEqual(error.publication_state, 'blocked')
                self.assertIn('original seal rename failure', str(error))
                with self.assertRaises((ValueError, OSError)):
                    b.verify_preparation(root, name='test')

    def test_byte_identical_foreign_guard_before_claim_is_rejected(self):
        root = self.fixture()
        rename = b._rename_at
        replaced = []
        def swap(source, name, target, destination, flags):
            if name == b._GUARD_NAME:
                data = (root/name).read_bytes()
                previous = (root/name).stat()
                replacement = root/'foreign-guard'
                replacement.write_bytes(data)
                os.replace(replacement, root/name)
                self.assertNotEqual((root/name).stat().st_ino, previous.st_ino)
                replaced.append(data)
            return rename(source, name, target, destination, flags)
        with patch.object(b, '_rename_at', swap):
            error = self.caught(lambda: self.commit(root))
        self.assertEqual(len(replaced), 1)
        self.assertEqual(error.publication_state, 'blocked')
        self.assertIn('guard ownership changed', str(error))
        self.assertEqual((root/b._GUARD_NAME).read_bytes(), replaced[0])
        value = json.loads((root/b._LOCK_NAME).read_bytes())
        self.assertFalse((root/value['history']/b._COMPLETION_SEAL_NAME).exists())
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            b.verify_preparation(root, name='test')

    def test_completed_unwind_sync_is_recorded_before_visibility_failure(self):
        root = self.fixture()
        write = b._write_coordination
        def active(fd, value):
            write(fd, value)
            if value['state'] == 'active':
                raise OSError('original activation failure')
        with patch.object(b, '_write_coordination', active), \
                patch.object(b._Preparation, 'prior_coordination_visible', side_effect=ValueError('visibility failure')):
            error = self.caught(lambda: self.commit(root))
        self.assertEqual(error.sync_status, 'completed')
        self.assertIn('original activation failure', str(error))
        self.assertIn('visibility failure', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_published_outcome_uses_post_publication_evidence_label(self):
        root = self.fixture()
        append = b._append_event
        def fail(fd, value):
            if value.get('settled') == 'committed':
                raise OSError('original audit failure')
            return append(fd, value)
        with patch.object(b, '_append_event', fail):
            error = self.caught(lambda: self.commit(root))
        self.assertEqual(error.publication_state, 'published')
        self.assertEqual(error.failed_phase, 'post-publication audit')
        self.assertIn('post-publication audit failure', str(error))
        self.assertNotIn('Logical publication evidence failed', str(error))
        self.assertIn('original audit failure', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))


if __name__ == '__main__':
    unittest.main()
