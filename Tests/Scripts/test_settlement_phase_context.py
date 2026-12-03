"""One invocation owns phase/outcome reporting through failure and teardown."""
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


class SettlementPhaseContextTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory(); self.addCleanup(area.cleanup)
        root = Path(area.name).resolve(); self.commit(root)
        return root

    def commit(self, root):
        return b.commit_preparation(root, [(root/'source', b'prepared')], [], {}, name='test')

    def caught(self, root):
        with self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertNotEqual(caught.exception.exit_code, 0)
        return caught.exception

    def test_late_signal_after_preflight_failure_retains_phase_and_no_blank_recovery(self):
        for signum in [signal.SIGINT, signal.SIGTERM]:
            with self.subTest(signum=signum):
                root = self.fixture(); leaving = b._Signals.__exit__
                def exit_collect(owner, *args):
                    owner.collect(signum, None)
                    return leaving(owner, *args)
                with patch.object(b._Preparation, 'preflight', side_effect=ValueError('original preflight fault')), \
                        patch.object(b._Signals, '__exit__', exit_collect):
                    error = self.caught(root)
                self.assertEqual(error.publication_state, 'not-started')
                self.assertEqual(error.failed_phase, 'preflight')
                self.assertEqual(error.exit_code, 128 + signum)
                self.assertIn('original preflight fault', str(error))
                self.assertNotIn('recovery failed', str(error))
                self.assertTrue(b.verify_preparation(root, name='test'))

    def test_initial_verification_failure_before_preparation_has_context(self):
        root = self.fixture(); leaving = b._Signals.__exit__
        def exit_collect(owner, *args):
            owner.collect(signal.SIGTERM, None)
            return leaving(owner, *args)
        with patch.object(b, '_open_lock', side_effect=PermissionError(errno.EACCES, 'original lock fault')), \
                patch.object(b._Signals, '__exit__', exit_collect):
            error = self.caught(root)
        self.assertEqual(error.publication_state, 'not-started')
        self.assertEqual(error.failed_phase, 'initial verification')
        self.assertEqual(error.exit_code, 143)
        self.assertIn('original lock fault', str(error))
        self.assertNotIn('recovery failed', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_staging_before_activation_is_reported_accurately(self):
        root = self.fixture(); history = []
        def fail(owner):
            history.append(root/owner.history)
            owner.signals.collect(signal.SIGINT, None)
            raise OSError('before activation')
        with patch.object(b._Preparation, 'publish', fail):
            error = self.caught(root)
        self.assertTrue(list(history[0].glob('*.candidate')))
        self.assertTrue((history[0]/'events.jsonl').is_file())
        self.assertEqual(error.publication_state, 'not-started')
        self.assertEqual(error.failed_phase, 'activation')
        self.assertIn('Activation did not start', str(error))
        self.assertNotIn('Preparation did not start', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_reconciled_rename_keeps_operation_and_unattempted_directory_sync(self):
        for moved in [False, True]:
            with self.subTest(moved=moved):
                root = self.fixture(); rename = b._rename_at
                def fail(source, name, target, destination, flags):
                    if destination == b._COMPLETION_SEAL_NAME:
                        if moved:
                            rename(source, name, target, destination, flags)
                        else:
                            data, _, _ = b._read_at(source, name)
                            b._persist_at(target, destination, data, 0o600)
                        raise OSError(errno.EIO, 'original seal rename fault')
                    return rename(source, name, target, destination, flags)
                with patch.object(b, '_rename_at', fail):
                    error = self.caught(root)
                self.assertEqual(error.publication_state, 'published')
                self.assertEqual(error.failed_phase, 'completion seal publication')
                self.assertEqual(error.sync_phase, 'publication directories')
                self.assertEqual(error.sync_status, 'not-started')
                self.assertEqual(error.sync_steps['completion seal staging'], 'completed')
                self.assertEqual(error.sync_steps['publication directories'], 'not-started')
                self.assertIn('original seal rename fault', str(error))
                self.assertNotIn('post-publication evidence failed during completion seal publication', str(error))
                self.assertTrue(b.verify_preparation(root, name='test'))

    def test_audit_failure_has_its_own_phase_and_independent_snapshot(self):
        root = self.fixture(); run = b._Preparation.run; append = b._append_event; contexts = []
        def running(owner, *args):
            contexts.append(owner._context)
            return run(owner, *args)
        def logging(fd, value):
            if value.get('settled') == 'committed': raise OSError('original audit fault')
            return append(fd, value)
        with patch.object(b._Preparation, 'run', running), patch.object(b, '_append_event', logging):
            error = self.caught(root)
        self.assertEqual(error.failed_phase, 'post-publication audit')
        self.assertEqual(error.publication_state, 'published')
        self.assertEqual(error.sync_phase, 'publication directories')
        self.assertEqual(error.sync_status, 'completed')
        saved = dict(error.sync_steps)
        contexts[0].phase = 'later cleanup'
        contexts[0].sync_steps['publication directories'] = 'failed'
        self.assertEqual(error.failed_phase, 'post-publication audit')
        self.assertEqual(error.sync_steps, saved)
        self.assertIn('original audit fault', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_directory_sync_failure_is_separate_from_seal_staging_sync(self):
        root = self.fixture(); rename = b._rename_at; syncing = b.os.fsync; published = []
        def renamed(source, name, target, destination, flags):
            result = rename(source, name, target, destination, flags)
            if destination == b._COMPLETION_SEAL_NAME: published.append(target)
            return result
        def sync(fd):
            if published and fd == published[-1]: raise OSError(errno.EIO, 'original directory sync fault')
            return syncing(fd)
        with patch.object(b, '_rename_at', renamed), patch.object(b.os, 'fsync', sync):
            error = self.caught(root)
        self.assertEqual(error.publication_state, 'published')
        self.assertEqual(error.failed_phase, 'publication directory synchronization')
        self.assertEqual(error.sync_status, 'failed')
        self.assertEqual(error.sync_steps['completion seal staging'], 'completed')
        self.assertEqual(error.sync_steps['publication directories'], 'failed')
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_descriptor_error_preserves_original_failure_phase(self):
        root = self.fixture(); close = b._Directories.close
        def closing(owner): return [*close(owner), OSError('directory close fault')]
        with patch.object(b._Preparation, 'preflight', side_effect=ValueError('original preflight fault')), \
                patch.object(b._Directories, 'close', closing):
            error = self.caught(root)
        self.assertEqual(error.failed_phase, 'preflight')
        self.assertEqual(error.publication_state, 'not-started')
        self.assertIn('original preflight fault', str(error))
        self.assertIn('directory close fault', str(error))
        self.assertNotIn('recovery failed', str(error))
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_signal_restoration_error_retains_body_error_or_completed_outcome(self):
        for body_failed in [False, True]:
            with self.subTest(body_failed=body_failed):
                root = self.fixture(); leaving = b._Signals.__exit__
                def exit_fail(owner, *args):
                    leaving(owner, *args)
                    raise OSError('original restoration fault')
                def preflight(owner):
                    if body_failed: raise ValueError('original body fault')
                with patch.object(b._Signals, '__exit__', exit_fail), patch.object(b._Preparation, 'preflight', preflight):
                    error = self.caught(root)
                if body_failed:
                    self.assertIsInstance(error.original, ValueError)
                    self.assertEqual(error.failed_phase, 'preflight')
                    self.assertIn('original body fault', str(error))
                else:
                    self.assertIsInstance(error.original, OSError)
                    self.assertEqual(error.failed_phase, 'signal handler restoration')
                    self.assertEqual(error.settlement_outcome, 'committed')
                    self.assertEqual(error.publication_state, 'published')
                self.assertIn('original restoration fault', str(error))
                self.assertTrue(b.verify_preparation(root, name='test'))

    def test_three_owners_share_one_invocation_context(self):
        root = self.fixture(); run = b._Preparation.run; contexts = []
        def running(owner, *args):
            self.assertIs(owner._context, owner.signals._context)
            self.assertIs(owner._context, owner.directories._context)
            contexts.append(owner._context)
            return run(owner, *args)
        with patch.object(b._Preparation, 'run', running): self.commit(root)
        self.assertEqual(len(contexts), 1)
        self.assertEqual(contexts[0].publication_state, 'published')
        self.assertEqual(contexts[0].sync_steps['publication directories'], 'completed')


if __name__ == '__main__': unittest.main()
