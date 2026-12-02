"""Logical publication and source receipt faults; no hardware durability claims."""
import errno
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from .crash_boundary_support import run_crash_child
else:
    from crash_boundary_support import run_crash_child

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'Scripts'))
import benchmark_workload_bundle as b


class LogicalSettlementTests(unittest.TestCase):
    def fixture(self, existing=False):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        root = Path(area.name).resolve()
        if existing: (root/'source').write_bytes(b'original')
        return root

    def commit(self, root):
        return b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')

    def state(self, root):
        return json.loads((root/b._LOCK_NAME).read_bytes())

    def test_partial_completion_retains_both_installed_outcomes(self):
        for rollback in [False, True]:
            with self.subTest(rollback=rollback):
                root = self.fixture(existing=True); real_write = b.os.pwrite; real_install = b._Preparation.install; cut = []
                def write(fd, data, offset):
                    if offset == 0 and b'"state": "settled"' in data:
                        cut.append(fd); return real_write(fd, data[:14], offset)
                    if fd in cut: raise OSError(errno.EIO, 'partial settled write')
                    return real_write(fd, data, offset)
                def install(owner):
                    real_install(owner)
                    if rollback: raise OSError('original install failure')
                with patch.object(b.os, 'pwrite', write), patch.object(b._Preparation, 'install', install):
                    with self.assertRaises(b.PreparationError) as caught: self.commit(root)
                self.assertEqual(caught.exception.settlement_outcome, 'rolled-back' if rollback else 'committed')
                self.assertEqual((root/'source').read_bytes(), b'original' if rollback else b'new')
                self.assertTrue((root/b._GUARD_NAME).exists())
                with self.assertRaises(ValueError): b._verify_preparation_state(root)

    def test_completion_truncate_error_preserves_outcome_and_live_guard(self):
        root = self.fixture(); real = b.os.ftruncate
        def truncate(fd, length):
            try: value = json.loads(os.pread(fd, 65536, 0))
            except (OSError, ValueError): value = None
            if isinstance(value, dict) and value.get('state') == 'settled':
                raise OSError(errno.EIO, 'completion truncation failure')
            return real(fd, length)
        with patch.object(b.os, 'ftruncate', truncate), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertEqual(caught.exception.publication_state, 'blocked')
        self.assertEqual((root/'source').read_bytes(), b'new')
        self.assertTrue((root/b._GUARD_NAME).exists())
        with self.assertRaises(ValueError): b.verify_preparation(root, name='test')

    def test_fifo_receipt_fails_promptly_and_releases_shared_lock(self):
        root = self.fixture(); self.commit(root); receipt = root/'.trace-test-preparation.json'
        receipt.unlink(); os.mkfifo(receipt)
        program = '''import sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import benchmark_workload_bundle as b
try:b.verify_preparation(Path(sys.argv[2]),name='test')
except ValueError as error:print(error)
'''
        process = subprocess.Popen([sys.executable, '-B', '-c', program, str(ROOT/'Scripts'), str(root)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try: out, err = process.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill(); process.communicate(timeout=3); self.fail('Receipt FIFO blocked verification')
        self.assertEqual(process.returncode, 0, err)
        self.assertIn('not a regular file', out)
        with b._locked_directories(root): pass

    def test_symlink_receipt_is_not_followed(self):
        root = self.fixture(); self.commit(root); receipt = root/'.trace-test-preparation.json'
        target = root/'other.json'; target.write_bytes(receipt.read_bytes()); receipt.unlink(); receipt.symlink_to(target)
        with self.assertRaises((ValueError, OSError)): b.verify_preparation(root, name='test')
        with b._locked_directories(root): pass

    def test_owned_active_failure_restores_prior_coordination_once(self):
        root = self.fixture(); self.commit(root); previous = (root/b._LOCK_NAME).read_bytes()
        real = b._write_coordination; seen = []
        def write(fd, value):
            real(fd, value)
            if value['state'] == 'active': seen.append(True); raise OSError(errno.EIO, 'active sync failure')
        with patch.object(b, '_write_coordination', write), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertEqual(seen, [True])
        self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
        self.assertEqual((root/b._LOCK_NAME).read_bytes(), previous)
        self.assertEqual((root/'source').read_bytes(), b'new')
        self.assertTrue(b.verify_preparation(root, name='test'))
        self.assertNotEqual(caught.exception.exit_code, 0)

    def test_active_error_names_private_journal_and_formats_errno_once(self):
        root = self.fixture(); real = b.os.pwrite; seen = []
        def write(fd, data, offset):
            if not seen: seen.append(True); return real(fd, data[:14], offset)
            raise OSError(errno.EIO, 'active write failure')
        with patch.object(b.os, 'pwrite', write), self.assertRaises(b.PreparationError) as caught: self.commit(root)
        journal = next(root.glob('.trace-benchmark-history/*/pending-journal.json'))
        self.assertIn(str(journal), str(caught.exception))
        original = caught.exception.original
        self.assertEqual(str(original).count('[Errno 5]'), 1)
        self.assertIn(str(root/b._LOCK_NAME), str(caught.exception))

    def test_failed_completion_sync_stays_blocked_without_flush_repair(self):
        root = self.fixture(); real = b.os.fsync
        def sync(fd):
            try: value = json.loads(os.pread(fd, 65536, 0))
            except (OSError, ValueError): value = None
            if isinstance(value, dict) and value.get('state') == 'settled': raise OSError(errno.EIO, 'settled sync failure')
            return real(fd)
        with patch.object(b.os, 'fsync', sync), self.assertRaises(b.PreparationError) as caught: self.commit(root)
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertTrue((root/b._GUARD_NAME).exists())
        with self.assertRaises(ValueError): b.verify_preparation(root, name='test')
        self.assertEqual((root/'source').read_bytes(), b'new')

    def test_v3_completion_binds_claim_hashes_and_validated_seal(self):
        root = self.fixture(); self.commit(root); state = self.state(root)
        self.assertEqual(state['format'], 3); self.assertEqual(state['outcome'], 'committed')
        for label, name in [('journal', b._SETTLED_JOURNAL_NAME), ('guard', b._SETTLED_GUARD_NAME)]:
            path = root/state['history']/name; proof = state['proof'][label]
            self.assertEqual(proof['sha256'], b._sha(path.read_bytes()))
            self.assertNotIn('identity', proof)
        self.assertIn('seal', state['proof'])
        self.assertTrue(b.verify_preparation(root, name='test'))

    def test_settled_claim_identity_is_portable_but_corruption_cannot_verify(self):
        for label in ['guard', 'journal']:
            root = self.fixture(); self.commit(root); state = self.state(root)
            name = b._SETTLED_GUARD_NAME if label == 'guard' else b._SETTLED_JOURNAL_NAME
            path = root/state['history']/name; replacement = path.with_name('replacement')
            replacement.write_bytes(path.read_bytes()); os.replace(replacement, path)
            self.assertTrue(b.verify_preparation(root, name='test'))
            path.write_bytes(b'corrupted')
            with self.assertRaisesRegex(ValueError, 'proof'): b.verify_preparation(root, name='test')

    def test_history_paths_cannot_escape_export_or_follow_symlinks(self):
        for history in ['../outside', '/outside', '.trace-benchmark-history/../outside']:
            root = self.fixture(); self.commit(root); state = self.state(root); state['history'] = history
            (root/b._LOCK_NAME).write_text(json.dumps(state))
            with self.assertRaises(ValueError): b.verify_preparation(root, name='test')
        root = self.fixture(); self.commit(root); state = self.state(root); history = root/state['history']; moved = root/'elsewhere'
        history.rename(moved); history.symlink_to(moved, target_is_directory=True)
        with self.assertRaises((ValueError, OSError)): b.verify_preparation(root, name='test')

    def test_missing_or_incomplete_proof_and_foreign_marker_block(self):
        for mode in ['missing', 'incomplete', 'foreign']:
            root = self.fixture(); self.commit(root); state = self.state(root)
            if mode == 'missing': state.pop('proof', None)
            elif mode == 'incomplete': state['proof'] = {'journal': {}}
            else: (root/b._GUARD_NAME).write_bytes(b'foreign')
            (root/b._LOCK_NAME).write_text(json.dumps(state))
            with self.assertRaises(ValueError): b.verify_preparation(root, name='test')

    def test_legacy_empty_and_v1_state_remain_usable(self):
        root = self.fixture(); self.commit(root)
        for value in [b'', b'{"format":1,"state":"settled","history":"legacy"}']:
            (root/b._LOCK_NAME).write_bytes(value)
            self.assertTrue(b.verify_preparation(root, name='test'))

    def test_verification_does_not_flush_metadata(self):
        root = self.fixture(); self.commit(root)
        with patch.object(b.os, 'fsync', side_effect=AssertionError('Verification cannot certify persistence')):
            self.assertTrue(b.verify_preparation(root, name='test'))

    def test_kill_boundaries_accept_only_independently_valid_claims(self):
        for boundary in ['journal', 'guard', 'foreign-guard', 'seal']:
            root = self.fixture()
            program = '''import os,signal,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import benchmark_workload_bundle as b
root=Path(sys.argv[2]);boundary=sys.argv[3];real=b._rename_at
def rename(sfd,name,dfd,destination,flags):
 if name==b._GUARD_NAME and boundary=='foreign-guard':
  replacement=root/'foreign';replacement.write_bytes((root/name).read_bytes());os.replace(replacement,root/name)
 result=real(sfd,name,dfd,destination,flags)
 if (boundary=='journal' and destination==b._SETTLED_JOURNAL_NAME) or (boundary in ['guard','foreign-guard'] and name==b._GUARD_NAME) or (boundary=='seal' and destination==b._COMPLETION_SEAL_NAME):os.kill(os.getpid(),signal.SIGKILL)
 return result
b._rename_at=rename
b.commit_preparation(root,[(root/'source',b'new')],[],{},name='test')
'''
            result = run_crash_child([sys.executable, '-B', '-c', program, str(ROOT/'Scripts'), str(root), boundary], boundary=boundary)
            self.assertEqual(result.returncode, -signal.SIGKILL)
            if boundary == 'seal': self.assertTrue(b.verify_preparation(root, name='test'))
            else:
                with self.assertRaises(ValueError): b.verify_preparation(root, name='test')

    def test_foreign_active_state_is_not_restored(self):
        root = self.fixture(); real = b._write_coordination
        def write(fd, value):
            real(fd, value)
            if value['state'] == 'active':
                foreign = dict(value, history='.trace-benchmark-history/'+'f'*32)
                real(fd, foreign); raise OSError('original active failure')
        with patch.object(b, '_write_coordination', write), self.assertRaises(b.PreparationError): self.commit(root)
        self.assertEqual(self.state(root)['history'], '.trace-benchmark-history/'+'f'*32)
        with self.assertRaises(ValueError): b.verify_preparation(root, name='test')

    def test_preinstall_unwind_preserves_editor_change(self):
        root = self.fixture(existing=True); real = b._write_coordination
        def write(fd, value):
            real(fd, value)
            if value['state'] == 'active': (root/'source').write_bytes(b'editor'); raise OSError('active failure')
        with patch.object(b, '_write_coordination', write), self.assertRaises(b.PreparationError): self.commit(root)
        self.assertEqual((root/'source').read_bytes(), b'editor')
        self.assertEqual(self.state(root)['state'], 'active')

    def test_preinstall_unwind_preserves_foreign_marker(self):
        root = self.fixture(); real = b._write_coordination
        def write(fd, value):
            real(fd, value)
            if value['state'] == 'active': (root/b._PENDING_NAME).write_bytes(b'foreign'); raise OSError('active failure')
        with patch.object(b, '_write_coordination', write), self.assertRaises(b.PreparationError): self.commit(root)
        self.assertEqual((root/b._PENDING_NAME).read_bytes(), b'foreign')
        self.assertEqual(self.state(root)['state'], 'active')

    def test_failed_unwind_keeps_original_failure_and_nonzero_status(self):
        root = self.fixture(); real_write = b._write_coordination; real_bytes = b._write_coordination_bytes
        def write(fd, value):
            real_write(fd, value)
            if value['state'] == 'active': raise OSError('original active failure')
        def rewrite(fd, data):
            if not data: raise OSError('rollback state failure')
            return real_bytes(fd, data)
        with patch.object(b, '_write_coordination', write), patch.object(b, '_write_coordination_bytes', rewrite):
            with self.assertRaises(b.PreparationError) as caught: self.commit(root)
        self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
        self.assertIn('original active failure', str(caught.exception)); self.assertIn('rollback state failure', str(caught.exception))
        self.assertNotEqual(caught.exception.exit_code, 0)
        self.assertFalse((root/'source').exists())

    def test_lock_replacement_during_proof_verification_is_rejected(self):
        root = self.fixture(); self.commit(root); real = b._read_at; replaced = []
        def read(fd, name):
            result = real(fd, name)
            if name == b._SETTLED_GUARD_NAME and not replaced:
                replaced.append(True)
                replacement = root/'foreign-lock'
                replacement.write_bytes((root/b._LOCK_NAME).read_bytes())
                os.replace(replacement, root/b._LOCK_NAME)
            return result
        with patch.object(b, '_read_at', read), self.assertRaisesRegex(ValueError, 'ownership changed'):
            b.verify_preparation(root, name='test')
        self.assertEqual(replaced, [True])

    def test_active_ownership_is_rechecked_after_captured_inputs(self):
        root = self.fixture(existing=True); real_write = b._write_coordination; real_read = b._read_at
        active = []; changed = []
        def write(fd, value):
            real_write(fd, value)
            if value['state'] == 'active': active.append(value); raise OSError('original active failure')
        def read(fd, name):
            result = real_read(fd, name)
            if name == 'source' and active and not changed:
                foreign = dict(active[0], history='.trace-benchmark-history/'+'d'*32)
                (root/b._LOCK_NAME).write_text(json.dumps(foreign))
                changed.append(True)
            return result
        with patch.object(b, '_write_coordination', write), patch.object(b, '_read_at', read):
            with self.assertRaises(b.PreparationError): self.commit(root)
        self.assertEqual(changed, [True])
        self.assertEqual(self.state(root)['history'], '.trace-benchmark-history/'+'d'*32)
        self.assertEqual((root/'source').read_bytes(), b'original')

    def test_postpublication_error_preserves_published_outcome(self):
        root = self.fixture(); real = b._append_event
        def event(fd, value):
            if value.get('settled') == 'committed': raise OSError('post-publication log failure')
            return real(fd, value)
        with patch.object(b, '_append_event', event), self.assertRaises(b.PreparationError) as caught: self.commit(root)
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertEqual(getattr(caught.exception, 'publication_state', None), 'published')
        self.assertTrue(b.verify_preparation(root, name='test'))
        self.assertNotEqual(caught.exception.exit_code, 0)


if __name__ == '__main__': unittest.main()
