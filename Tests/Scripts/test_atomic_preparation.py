"""Outcome tests at the real atomic mutation boundary, including uncooperative editors."""
import errno
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'Scripts'))
import benchmark_workload_bundle as bundle


class AtomicPreparationTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        root = Path(area.name).resolve()
        source = root / 'source'
        source.write_bytes(b'original')
        return root, source

    def retained(self, root, contents):
        return [path for path in (root / '.trace-benchmark-history').rglob('*')
                if path.is_file() and path.read_bytes() == contents]

    def test_exchange_preserves_edit_in_compare_mutation_gap(self):
        root, source = self.fixture()
        real = bundle._rename_at
        fired = False
        def exchange(sfd, name, dfd, destination, flags):
            nonlocal fired
            if destination == source.name and not fired:
                fired = True
                source.write_bytes(b'editor before exchange')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(bundle.PreparationError):
            bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'editor before exchange')
        self.assertTrue(self.retained(root, b'original'))
        self.assertTrue(self.retained(root, b'prepared'))
        self.assertTrue((root / '.trace-benchmark-preparation.pending.json').exists())
        self.assertFalse((root / '.trace-test-preparation.json').exists())

    def test_open_writer_keeps_displaced_inode_after_success(self):
        root, source = self.fixture()
        with source.open('r+b') as writer:
            bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
            writer.seek(0); writer.write(b'late edit'); writer.truncate(); writer.flush()
        self.assertEqual(source.read_bytes(), b'prepared')
        self.assertTrue(self.retained(root, b'late edit'))
        self.assertFalse((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_new_destination_uses_exclusive_rename(self):
        root, source = self.fixture()
        fresh = root / 'fresh'
        real = bundle._rename_at
        def exchange(sfd, name, dfd, destination, flags):
            if destination == fresh.name:
                fresh.write_bytes(b'editor created')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(FileExistsError):
            bundle.commit_preparation(root, [(fresh, b'prepared')], [], {}, name='test')
        self.assertEqual(fresh.read_bytes(), b'editor created')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertTrue(self.retained(root, b'prepared'))

    def test_rollback_exchange_retains_edit_after_validation(self):
        root, source = self.fixture()
        second = root / 'second'
        real = bundle._rename_at
        source_calls = 0
        def exchange(sfd, name, dfd, destination, flags):
            nonlocal source_calls
            if destination == source.name:
                source_calls += 1
                if source_calls == 2:
                    source.write_bytes(b'editor during rollback')
            if destination == second.name:
                raise OSError('force rollback')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(bundle.PreparationError):
            bundle.commit_preparation(root, [(source, b'prepared'), (second, b'second')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertTrue(self.retained(root, b'editor during rollback'))
        self.assertTrue((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_rollback_new_file_claims_edit_instead_of_unlinking(self):
        root, _ = self.fixture()
        fresh, second = root / 'fresh', root / 'second'
        real = bundle._rename_at
        def exchange(sfd, name, dfd, destination, flags):
            if destination == second.name:
                raise OSError('force rollback')
            if name == fresh.name and destination.endswith('.rollback'):
                fresh.write_bytes(b'editor during removal')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(bundle.PreparationError):
            bundle.commit_preparation(root, [(fresh, b'prepared'), (second, b'second')], [], {}, name='test')
        self.assertEqual(fresh.read_bytes(), b'editor during removal')
        self.assertTrue((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_parent_replacement_does_not_redirect_write(self):
        root, _ = self.fixture()
        parent = root / 'parent'; parent.mkdir()
        source = parent / 'source'; source.write_bytes(b'original')
        moved = root / 'moved'
        real = bundle._rename_at
        fired = False
        def exchange(sfd, name, dfd, destination, flags):
            nonlocal fired
            if destination == source.name and not fired:
                fired = True
                parent.rename(moved); parent.mkdir()
                (parent / source.name).write_bytes(b'unrelated replacement')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaisesRegex(ValueError, 'parent changed'):
            bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'unrelated replacement')
        self.assertEqual((moved / 'source').read_bytes(), b'original')

    def test_symlink_parent_is_never_followed(self):
        root, _ = self.fixture()
        outside = root / 'outside'; outside.mkdir()
        (root / 'parent').symlink_to(outside, target_is_directory=True)
        destination = root / 'parent' / 'fresh'
        with self.assertRaises(OSError):
            bundle.commit_preparation(root, [(destination, b'prepared')], [], {}, name='test')
        self.assertFalse((outside / 'fresh').exists())

    def test_unsupported_volume_fails_before_source_mutation(self):
        root, source = self.fixture()
        with patch.object(bundle, '_rename_at', side_effect=OSError(errno.ENOTSUP, 'unsupported')):
            with self.assertRaisesRegex(OSError, 'unsupported'):
                bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertFalse((root / '.trace-benchmark-history').exists())

    def test_cleanup_interrupt_keeps_original_error_and_signal_exit(self):
        for interruption in [KeyboardInterrupt(), bundle.PreparationInterrupted(signal.SIGTERM)]:
            with self.subTest(interruption=repr(interruption)):
                root, source = self.fixture()
                real = bundle._rename_at
                def exchange(sfd, name, dfd, destination, flags):
                    if destination == 'second':
                        raise OSError('original commit failure')
                    return real(sfd, name, dfd, destination, flags)
                with patch.object(bundle, '_rename_at', exchange), \
                     patch.object(bundle, '_retain_created_directories', side_effect=interruption), \
                     self.assertRaises(bundle.PreparationError) as caught:
                    bundle.commit_preparation(root, [(source, b'prepared'), (root/'second', b'second')], [], {}, name='test')
                self.assertIsInstance(caught.exception.original, OSError)
                self.assertIn('original commit failure', str(caught.exception))
                self.assertEqual(caught.exception.exit_code, 128 + getattr(interruption, 'signum', signal.SIGINT))
                self.assertEqual(source.read_bytes(), b'original')
                self.assertTrue((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_repeated_signals_during_cleanup_preserve_first_and_handlers(self):
        root, source = self.fixture()
        handlers = {number: signal.getsignal(number) for number in [signal.SIGINT, signal.SIGTERM]}
        real, cleanup = bundle._rename_at, bundle._retain_created_directories
        def exchange(sfd, name, dfd, destination, flags):
            if destination == 'second':
                raise OSError('original failure')
            return real(sfd, name, dfd, destination, flags)
        def interrupted_cleanup(*args):
            os.kill(os.getpid(), signal.SIGTERM)
            os.kill(os.getpid(), signal.SIGINT)
            cleanup(*args)
        with patch.object(bundle, '_rename_at', exchange), \
             patch.object(bundle, '_retain_created_directories', interrupted_cleanup), \
             self.assertRaises(bundle.PreparationError) as caught:
            bundle.commit_preparation(root, [(source, b'prepared'), (root/'second', b'second')], [], {}, name='test')
        self.assertEqual(caught.exception.exit_code, 143)
        self.assertIn('original failure', str(caught.exception))
        self.assertEqual(source.read_bytes(), b'original')
        self.assertEqual(handlers, {number: signal.getsignal(number) for number in handlers})

    def test_system_exit_settles_before_propagation(self):
        root, source = self.fixture()
        real = bundle._rename_at
        fired = False
        def exchange(sfd, name, dfd, destination, flags):
            nonlocal fired
            result = real(sfd, name, dfd, destination, flags)
            if destination == source.name and not fired:
                fired = True
                raise SystemExit(17)
            return result
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(bundle.PreparationError) as caught:
            bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(caught.exception.exit_code, 17)
        self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertFalse((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_noop_reuse_does_not_copy_source_versions(self):
        root, source = self.fixture()
        bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        versions = len(self.retained(root, b'original'))
        before = {path.name for path in (root / '.trace-benchmark-history').iterdir()}
        bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(len(self.retained(root, b'original')), versions)
        new = [path for path in (root / '.trace-benchmark-history').iterdir() if path.name not in before]
        self.assertEqual(len(new), 1)
        self.assertFalse(any(path.is_file() and path.read_bytes() == b'prepared' for path in new[0].iterdir()))

    def test_identical_bytes_on_a_replacement_inode_are_a_conflict(self):
        root, source = self.fixture()
        real = bundle._rename_at
        fired = False
        def exchange(sfd, name, dfd, destination, flags):
            nonlocal fired
            if destination == source.name and not fired:
                fired = True
                replacement = root / 'replacement'
                replacement.write_bytes(b'original')
                replacement.replace(source)
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(bundle.PreparationError):
            bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertTrue((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_consumers_reject_changed_or_incomplete_exports(self):
        root, source = self.fixture()
        bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        manifest = bundle.verify_preparation(root, name='test')
        self.assertEqual(manifest['preparationFormat'], 3)
        source.write_bytes(b'edited after commit')
        with self.assertRaisesRegex(ValueError, 'before consumption'):
            bundle.verify_preparation(root, name='test')
        (root / '.trace-benchmark-preparation.pending.json').write_text('{}')
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            bundle.verify_preparation(root, name='test')

    def test_successful_settlement_reports_sigterm_as_143(self):
        root, source = self.fixture()
        real = bundle._append_event
        def record(fd, event):
            real(fd, event)
            if event.get('settled') == 'committed':
                os.kill(os.getpid(), signal.SIGTERM)
        with patch.object(bundle, '_append_event', record), self.assertRaises(bundle.PreparationError) as caught:
            bundle.commit_preparation(root, [(source, b'prepared')], [], {}, name='test')
        self.assertEqual(caught.exception.exit_code, 143)
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertEqual(source.read_bytes(), b'prepared')
        self.assertFalse((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_concurrent_deletion_is_not_undone_by_rollback(self):
        root, source = self.fixture()
        real = bundle._rename_at
        def exchange(sfd, name, dfd, destination, flags):
            if destination == 'second':
                source.unlink()
                raise OSError('force rollback after user deletion')
            return real(sfd, name, dfd, destination, flags)
        with patch.object(bundle, '_rename_at', exchange), self.assertRaises(bundle.PreparationError):
            bundle.commit_preparation(root, [(source, b'prepared'), (root/'second', b'second')], [], {}, name='test')
        self.assertFalse(source.exists())
        self.assertTrue(self.retained(root, b'original'))
        self.assertTrue((root / '.trace-benchmark-preparation.pending.json').exists())


if __name__ == '__main__':
    unittest.main()
