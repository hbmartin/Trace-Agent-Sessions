"""Faults at public preparation boundaries; no performance acceptance assertions."""
import errno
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
sys.path.insert(0, str(ROOT/'Scripts'))
import benchmark_workload_bundle as b
spec = importlib.util.spec_from_file_location('ownership_workload', ROOT/'Scripts/benchmark-preparation.py')
w = importlib.util.module_from_spec(spec)
spec.loader.exec_module(w)


class OwnershipSettlementContracts(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        return Path(area.name).resolve()

    def commit(self, root):
        return b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')

    def test_failed_exit_codes_cannot_wrap_to_success(self):
        for code in [None, 0, 256, 512, -256, -1, 'bad']:
            with self.subTest(code=code):
                self.assertEqual(w.preparation_exit_code(SystemExit(code)), 2)
                wrapped = b.PreparationError(SystemExit(code), ['failure'], Path('pending'))
                self.assertEqual(wrapped.exit_code, 2)
                self.assertEqual(w.preparation_exit_code(wrapped), 2)
        for code in [1, 2, 130, 143, 255]:
            self.assertEqual(w.preparation_exit_code(SystemExit(code)), code)

    def test_replaced_guard_is_preserved_and_blocks_verification(self):
        root = self.fixture()
        real = b._read_at
        fired = []
        def read(fd, name):
            result = real(fd, name)
            if name == b._GUARD_NAME and not fired:
                fired.append(True)
                (root/'foreign').write_bytes(b'foreign guard')
                os.replace(root/'foreign', root/name)
            return result
        with patch.object(b, '_read_at', read), self.assertRaises(b.PreparationError):
            self.commit(root)
        self.assertIn(b'foreign guard', [p.read_bytes() for p in root.rglob('*') if p.is_file()])
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            b.verify_preparation(root, name='test')

    def test_missing_guard_does_not_enable_consumption(self):
        root = self.fixture()
        real = b._read_at
        def read(fd, name):
            if name == b._GUARD_NAME:
                os.unlink(name, dir_fd=fd)
                return None, None, None
            return real(fd, name)
        with patch.object(b, '_read_at', read), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            b.verify_preparation(root, name='test')
        self.assertIn(str(root/b._LOCK_NAME), str(caught.exception))

    def test_hard_kill_after_seal_publication_requires_complete_proof(self):
        root = self.fixture()
        program = '''import os,signal,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import benchmark_workload_bundle as b
real=b._rename_at
def rename(sfd,name,dfd,dest,flags):
 result=real(sfd,name,dfd,dest,flags)
 if dest==b._COMPLETION_SEAL_NAME:os.kill(os.getpid(),signal.SIGKILL)
 return result
b._rename_at=rename
b.commit_preparation(Path(sys.argv[2]),[(Path(sys.argv[2])/'source',b'new')],[],{},name='test')
'''
        result = subprocess.run([sys.executable, '-c', program, str(ROOT/'Scripts'), str(root)], capture_output=True, timeout=10)
        self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr)
        self.assertTrue(b.verify_preparation(root, name='test'))
        self.assertTrue(self.commit(root))

    def test_corrupt_or_active_coordination_state_is_not_legacy_empty(self):
        for value in [b'{', b'{"format":999}', b'{"format":1,"state":"active","history":"history"}']:
            with self.subTest(value=value):
                root = self.fixture(); self.commit(root)
                (root/b._LOCK_NAME).write_bytes(value)
                with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
                    b.verify_preparation(root, name='test')

    def test_foreign_guard_created_after_claim_is_not_overwritten(self):
        root = self.fixture(); real = b._rename_at
        def rename(sfd, name, dfd, destination, flags):
            result = real(sfd, name, dfd, destination, flags)
            if name == b._GUARD_NAME:
                (root/b._GUARD_NAME).write_bytes(b'new foreign guard')
            return result
        with patch.object(b, '_rename_at', rename), self.assertRaises(b.PreparationError): self.commit(root)
        self.assertEqual((root/b._GUARD_NAME).read_bytes(), b'new foreign guard')
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'): b.verify_preparation(root, name='test')

    def test_active_state_sync_failure_precedes_any_output_install(self):
        root = self.fixture(); real = b._write_coordination
        def write(fd, value):
            real(fd, value)
            if value['state'] == 'active': raise OSError('coordination sync fault')
        with patch.object(b, '_write_coordination', write), self.assertRaisesRegex(b.PreparationError, 'coordination sync fault') as caught: self.commit(root)
        self.assertIn(str(root/b._LOCK_NAME), str(caught.exception))
        self.assertFalse((root/'source').exists())
        self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
        self.assertEqual((root/b._LOCK_NAME).read_bytes(), b'')
        b._verify_preparation_state(root)
        with self.assertRaisesRegex(ValueError, 'receipt is missing'): b.verify_preparation(root, name='test')

    def test_reuse_still_rejects_receipt_replacement_after_cached_validation(self):
        root = self.fixture(); self.commit(root)
        receipt = root/'.trace-test-preparation.json'; original = receipt.read_bytes()
        real = b._Preparation.stage
        def stage(owner):
            real(owner)
            replacement = root/'editor-receipt'; replacement.write_bytes(original)
            os.replace(replacement, receipt)
        with patch.object(b._Preparation, 'stage', stage), self.assertRaisesRegex(ValueError, 'output changed during commit'):
            self.commit(root)
        self.assertEqual(receipt.read_bytes(), original)

    def test_rollback_state_check_needs_no_output_manifest(self):
        root = self.fixture(); real = b._Preparation.install
        def install(owner):
            real(owner)
            raise OSError('rollback control')
        with patch.object(b._Preparation, 'install', install), self.assertRaises(OSError): self.commit(root)
        self.assertFalse((root/'.trace-test-preparation.json').exists())
        b._verify_preparation_state(root)
        value = json.loads((root/b._LOCK_NAME).read_bytes()); value['state'] = 'active'
        (root/b._LOCK_NAME).write_text(json.dumps(value))
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'): b._verify_preparation_state(root)

    def test_historical_empty_lock_and_manifest_remain_verifiable(self):
        root = self.fixture(); manifest = self.commit(root)
        (root/b._LOCK_NAME).write_bytes(b'')
        self.assertEqual(b.verify_preparation(root, name='test'), manifest)

    def test_late_signal_keeps_completed_rollback_outcome(self):
        for signum in [signal.SIGINT, signal.SIGTERM]:
            with self.subTest(signum=signum):
                root = self.fixture()
                real_exit, real_install = b._Signals.__exit__, b._Preparation.install
                def install(owner):
                    real_install(owner)
                    raise OSError('original install fault')
                def leaving(owner, *args):
                    result = real_exit(owner, *args)
                    owner.remember(b.PreparationInterrupted(signum))
                    return result
                with patch.object(b._Preparation, 'install', install), patch.object(b._Signals, '__exit__', leaving), self.assertRaises(b.PreparationError) as caught:
                    self.commit(root)
                self.assertEqual(caught.exception.exit_code, 128+signum)
                self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
                self.assertNotIn('recovery failed', str(caught.exception))
                self.assertNotIn('recovery journal', str(caught.exception))

    def test_committed_failure_and_rollback_original_have_distinct_labels(self):
        committed = b.PreparationError(OSError('close fault'), ['detail'], Path('pending'), settlement_outcome='committed', publication_state='published')
        before = b.PreparationError(OSError('proof fault'), [], Path('pending'), settlement_outcome='committed', publication_state='blocked')
        self.assertIn('publication failure', str(before))
        self.assertNotIn('post-publication failure', str(before))
        rolled = b.PreparationError(OSError('install fault'), ['detail'], Path('pending'), settlement_outcome='rolled-back')
        self.assertIn('post-publication failure', str(committed))
        self.assertIn('original failure', str(rolled))

    def test_unconfirmed_capture_does_not_claim_a_verified_edit(self):
        root = self.fixture(); real_read, real_install = b._read_at, b._Preparation.install
        def install(owner):
            real_install(owner)
            raise OSError('install fault')
        def read(fd, name):
            if name.endswith('.rollback'): raise OSError(errno.EMFILE, 'inspection fault')
            return real_read(fd, name)
        with patch.object(b._Preparation, 'install', install), patch.object(b, '_read_at', read), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertIn('inspection fault', str(caught.exception))
        self.assertNotIn('Concurrent rollback edit', str(caught.exception))
        self.assertEqual((root/'source').read_bytes(), b'new')

    def test_other_user_verification_cannot_create_private_lock(self):
        root = self.fixture()
        with patch.object(b.os, 'geteuid', return_value=os.geteuid()+1), self.assertRaises(PermissionError):
            b.verify_preparation(root, name='test')
        self.assertFalse((root/b._LOCK_NAME).exists())

    def test_lock_permission_diagnostic_preserves_cause(self):
        root = self.fixture()
        with patch.object(b, '_open_lock', side_effect=PermissionError(errno.EACCES, 'read-only export')), self.assertRaises(PermissionError) as caught:
            b.verify_preparation(root, name='test')
        self.assertIn('read-only export', str(caught.exception))

    def test_reuse_selects_and_decodes_manifest_once(self):
        root = self.fixture(); initial = self.commit(root)
        real = b._Preparation.select_manifest; count = []
        def select(owner, *args):
            count.append(True); return real(owner, *args)
        with patch.object(b._Preparation, 'select_manifest', select):
            self.assertEqual(self.commit(root), initial)
        self.assertEqual(len(count), 1)

    def test_rejected_stage_records_only_retained_artifacts(self):
        root = self.fixture(); source = root/'source'; source.write_bytes(b'old'); source.chmod(0o640)
        real = b._persist_at
        def persist(fd, name, data, mode):
            real(fd, name, data, mode)
            if name.endswith('.candidate'): os.chmod(name, 0o777, dir_fd=fd)
        with patch.object(b, '_persist_at', persist), self.assertRaises(ValueError): self.commit(root)
        record = json.loads(next(root.glob('.trace-benchmark-history/*/*.rejected.json')).read_bytes())['file']
        self.assertIsNone(record.get('backup'))
        self.assertIsNone(record.get('rollbackCapture'))
        self.assertEqual((root/record['candidate']).read_bytes(), b'new')

    def test_partial_metadata_is_not_published_as_complete_json(self):
        root = self.fixture(); source = root/'source'; source.write_bytes(b'old'); source.chmod(0o640)
        real = b._persist_at
        def persist(fd, name, data, mode):
            if '.rejected.' in name:
                f = os.open(name, os.O_WRONLY|os.O_CREAT|os.O_EXCL, 0o600, dir_fd=fd)
                os.write(f, b'{'); os.close(f)
                raise OSError(errno.ENOSPC, 'partial metadata fault')
            real(fd, name, data, mode)
            if name.endswith('.candidate'): os.chmod(name, 0o777, dir_fd=fd)
        with patch.object(b, '_persist_at', persist), self.assertRaisesRegex(ValueError, 'partial metadata') as caught: self.commit(root)
        self.assertFalse(list(root.glob('.trace-benchmark-history/*/*.rejected.json')))
        partial = list(root.glob('.trace-benchmark-history/*/*.rejected.partial'))
        self.assertEqual(len(partial), 1)
        self.assertIn(str(partial[0]), str(caught.exception))

    def test_claim_restore_error_reports_retained_journal(self):
        root = self.fixture(); real_stat, real_rename = b.os.stat, b._rename_at
        def stat(name, *args, **kwargs):
            if name == 'settled-journal.json': raise OSError('inspection fault')
            return real_stat(name, *args, **kwargs)
        def rename(sfd, name, dfd, destination, flags):
            if name == 'settled-journal.json' and destination == b._PENDING_NAME: raise OSError('restore fault')
            return real_rename(sfd, name, dfd, destination, flags)
        with patch.object(b.os, 'stat', stat), patch.object(b, '_rename_at', rename), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        retained = next(root.glob('.trace-benchmark-history/*/settled-journal.json'))
        self.assertIn(str(retained), str(caught.exception))


if __name__ == '__main__': unittest.main()
