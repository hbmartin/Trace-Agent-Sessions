"""Portable logical completion, live claim fencing and truthful unwind state."""
import errno
import json
import os
from pathlib import Path
import shutil
import signal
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


class PortableSettlementTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory(); self.addCleanup(area.cleanup)
        root = Path(area.name).resolve(); (root/'source').write_bytes(b'original')
        self.commit(root); return root

    def commit(self, root, data=b'prepared', name='first'):
        return b.commit_preparation(root, [(root/'source', data)], [], {}, name=name)

    def state(self, root):
        return json.loads((root/b._LOCK_NAME).read_bytes())

    def caught(self, operation):
        with self.assertRaises(b.PreparationError) as caught: operation()
        self.assertNotEqual(caught.exception.exit_code, 0)
        return caught.exception

    def legacy(self, root, *, matching=True, finished=True):
        state = self.state(root); state['format'] = 2
        state['proof'] = {key: value for key, value in state['proof'].items() if key in ('journal', 'guard')}
        for label, name in [('journal', b._SETTLED_JOURNAL_NAME), ('guard', b._SETTLED_GUARD_NAME)]:
            info = (root/state['history']/name).stat()
            state['proof'][label]['identity'] = [info.st_dev + (0 if matching else 100), info.st_ino + (0 if matching else 100)]
        (root/b._LOCK_NAME).write_text(json.dumps(state))
        if not finished:
            events = root/state['history']/'events.jsonl'; lines = events.read_bytes().splitlines(keepends=True)
            self.assertIn('settled', json.loads(lines[-1])); events.write_bytes(b''.join(lines[:-1]))
        return state

    def test_completed_copy_verifies_and_can_be_prepared_again(self):
        root = self.fixture(); copied = root/'copy'
        shutil.copytree(root, copied, ignore=shutil.ignore_patterns('copy'))
        self.assertTrue(b.verify_preparation(copied, name='first'))
        self.commit(copied); self.assertTrue(b.verify_preparation(copied, name='first'))
        self.assertEqual((copied/'source').read_bytes(), b'prepared')
        moved = copied.with_name('relocated'); copied.rename(moved)
        self.assertTrue(b.verify_preparation(moved, name='first'))

    def test_v3_seal_binds_stable_transaction_without_persisted_identity(self):
        root = self.fixture(); state = self.state(root)
        self.assertEqual(state['format'], 3)
        self.assertEqual(set(state['proof']), {'journal', 'guard', 'seal'})
        for entry in state['proof'].values(): self.assertEqual(set(entry), {'sha256'})
        seal = json.loads((root/state['history']/b._COMPLETION_SEAL_NAME).read_bytes())
        self.assertEqual(seal, {'format': 1, 'history': state['history'], 'outcome': 'committed',
            'journalSHA256': state['proof']['journal']['sha256'], 'guardSHA256': state['proof']['guard']['sha256']})
        self.assertEqual(b._sha((root/state['history']/b._COMPLETION_SEAL_NAME).read_bytes()), state['proof']['seal']['sha256'])

    def test_finished_v2_portability_requires_complete_final_event(self):
        root = self.fixture(); self.legacy(root)
        copied = root/'copy'; shutil.copytree(root, copied, ignore=shutil.ignore_patterns('copy'))
        self.assertTrue(b.verify_preparation(copied, name='first'))
        self.commit(copied); self.assertEqual(self.state(copied)['format'], 3)
        for suffix in [b'', b'{partial', b'{"settled":"rolled-back"}\n']:
            with self.subTest(suffix=suffix):
                root = self.fixture(); state = self.legacy(root, matching=False)
                events = root/state['history']/'events.jsonl'; events.write_bytes(events.read_bytes()+suffix)
                if suffix:
                    with self.assertRaises(ValueError): b.verify_preparation(root, name='first')
                else: self.assertTrue(b.verify_preparation(root, name='first'))

    def test_interrupted_v2_requires_matching_live_claim_identities(self):
        for matching in [True, False]:
            with self.subTest(matching=matching):
                root = self.fixture(); self.legacy(root, matching=matching, finished=False)
                if matching: self.assertTrue(b.verify_preparation(root, name='first'))
                else:
                    with self.assertRaisesRegex(ValueError, 'legacy|completion'): b.verify_preparation(root, name='first')

    def test_legacy_event_proof_rejects_symlinks_nonregular_and_unbounded_tail(self):
        for kind in ['symlink', 'fifo', 'long', 'invalid']:
            with self.subTest(kind=kind):
                root = self.fixture(); state = self.legacy(root, matching=False)
                events = root/state['history']/'events.jsonl'
                if kind in ['symlink', 'fifo']:
                    saved = events.with_name('events-saved'); events.rename(saved)
                    if kind == 'symlink': events.symlink_to(saved)
                    else: os.mkfifo(events)
                else: events.write_bytes((b'x'*65537+b'\n') if kind == 'long' else b'\xff\n')
                with self.assertRaises((ValueError, OSError)): b.verify_preparation(root, name='first')

    def test_missing_changed_or_nonregular_seal_cannot_verify(self):
        for kind in ['missing', 'changed', 'symlink', 'fifo']:
            with self.subTest(kind=kind):
                root = self.fixture(); state = self.state(root); seal = root/state['history']/b._COMPLETION_SEAL_NAME
                original = seal.read_bytes(); seal.unlink()
                if kind == 'changed': seal.write_bytes(b'{}\n')
                elif kind == 'symlink':
                    target = seal.with_name('other'); target.write_bytes(original); seal.symlink_to(target)
                elif kind == 'fifo': os.mkfifo(seal)
                with self.assertRaises((ValueError, OSError)): b.verify_preparation(root, name='first')

    def test_seal_stage_failure_retains_completed_work_but_blocks_publication(self):
        for sync in [False, True]:
            with self.subTest(sync=sync):
                root = self.fixture(); real = b._persist_completion_seal_at
                def persist(fd, name, data, mode):
                    if name == b._COMPLETION_SEAL_CANDIDATE:
                        real(fd, name, data if sync else data[:12], mode)
                        raise OSError(errno.EIO, 'seal sync failure' if sync else 'partial seal write')
                    return real(fd, name, data, mode)
                with patch.object(b, '_persist_completion_seal_at', persist): error = self.caught(lambda: self.commit(root))
                self.assertEqual(error.settlement_outcome, 'committed'); self.assertEqual(error.publication_state, 'blocked')
                with self.assertRaises(ValueError): b.verify_preparation(root, name='first')

    def test_crash_boundaries_require_validated_claim_and_published_seal(self):
        for boundary in ['guard-claim', 'guard-validated', 'seal-staged', 'seal-published', 'foreign-guard']:
            with self.subTest(boundary=boundary):
                area = tempfile.TemporaryDirectory(); self.addCleanup(area.cleanup); root = Path(area.name).resolve()
                program = '''import os,signal,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1]);import benchmark_workload_bundle as b
root=Path(sys.argv[2]);boundary=sys.argv[3];rename=b._rename_at;claim=b._Preparation.claim_guard;persist=b._persist_completion_seal_at
def kill():os.kill(os.getpid(),signal.SIGKILL)
def renamed(sfd,name,dfd,destination,flags):
 if name==b._GUARD_NAME and boundary=='foreign-guard':
  other=root/'foreign';other.write_bytes((root/name).read_bytes());os.replace(other,root/name)
 result=rename(sfd,name,dfd,destination,flags)
 if (name==b._GUARD_NAME and boundary in ['guard-claim','foreign-guard']) or (destination==b._COMPLETION_SEAL_NAME and boundary=='seal-published'):kill()
 return result
def claimed(owner,*args):
 result=claim(owner,*args)
 if boundary=='guard-validated':kill()
 return result
def persisted(fd,name,data,mode):
 result=persist(fd,name,data,mode)
 if name==b._COMPLETION_SEAL_CANDIDATE and boundary=='seal-staged':kill()
 return result
b._rename_at=renamed;b._Preparation.claim_guard=claimed;b._persist_completion_seal_at=persisted
b.commit_preparation(root,[(root/'source',b'prepared')],[],{},name='first')
'''
                result = run_crash_child([sys.executable, '-B', '-c', program, str(ROOT/'Scripts'), str(root), boundary], boundary=boundary)
                self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr)
                if boundary == 'seal-published': self.assertTrue(b.verify_preparation(root, name='first'))
                else:
                    with self.assertRaises((ValueError, OSError)): b.verify_preparation(root, name='first')

    def test_seal_publication_rechecks_lock_and_context_ownership(self):
        for replacement in [True, False]:
            with self.subTest(replacement=replacement):
                root=self.fixture();real=b._persist_completion_seal_at
                def persist(fd,name,data,mode):
                    result=real(fd,name,data,mode)
                    if replacement:
                        other=root/'foreign-lock';other.write_bytes((root/b._LOCK_NAME).read_bytes());os.replace(other,root/b._LOCK_NAME)
                    else:
                        value=self.state(root);value['state']='active';(root/b._LOCK_NAME).write_text(json.dumps(value))
                    return result
                with patch.object(b,'_persist_completion_seal_at',persist):error=self.caught(lambda:self.commit(root))
                self.assertEqual(error.settlement_outcome,'committed');self.assertEqual(error.publication_state,'blocked')
                history=root/self.state(root)['history'];self.assertFalse((history/b._COMPLETION_SEAL_NAME).exists())
                self.assertTrue((history/b._COMPLETION_SEAL_CANDIDATE).exists())
                with self.assertRaises((ValueError,OSError)):b.verify_preparation(root,name='first')

    def test_zero_write_activation_keeps_prior_usable_state_without_rewrite(self):
        root = self.fixture(); previous = (root/b._LOCK_NAME).read_bytes(); real = b._write_coordination
        def write(fd, value):
            if value['state'] == 'active': raise OSError(errno.EIO, 'before bytes')
            return real(fd, value)
        with patch.object(b, '_write_coordination', write): error = self.caught(lambda: self.commit(root))
        self.assertEqual(error.publication_state, 'not-installed'); self.assertEqual(error.settlement_outcome, 'rolled-back')
        self.assertEqual(error.sync_status, 'not-started'); self.assertNotIn('repair or replace', str(error))
        self.assertEqual((root/b._LOCK_NAME).read_bytes(), previous); self.assertTrue(b.verify_preparation(root, name='first'))

    def test_complete_unwind_with_failed_sync_reports_logical_restoration(self):
        root = self.fixture(); previous = (root/b._LOCK_NAME).read_bytes(); real = b._write_coordination; sync = b.os.fsync; active = []
        def write(fd, value):
            real(fd, value)
            if value['state'] == 'active': active.append(fd); raise OSError(errno.EIO, 'active failure')
        def syncing(fd):
            if fd in active and os.pread(fd,65537,0)==previous: raise OSError(errno.EIO, 'unwind sync failed')
            return sync(fd)
        with patch.object(b,'_write_coordination',write),patch.object(b.os,'fsync',syncing): error = self.caught(lambda: self.commit(root))
        self.assertEqual(error.publication_state,'not-installed');self.assertEqual(error.sync_status,'failed')
        self.assertEqual(error.settlement_outcome,'rolled-back');self.assertEqual((root/b._LOCK_NAME).read_bytes(),previous)
        self.assertTrue(b.verify_preparation(root,name='first'))

    def test_successful_unwind_drops_obsolete_repair_advice(self):
        root = self.fixture(); real = b._write_coordination
        def write(fd,value):
            real(fd,value)
            if value['state']=='active':raise OSError('active failure')
        with patch.object(b,'_write_coordination',write):error=self.caught(lambda:self.commit(root))
        self.assertEqual(error.publication_state,'not-installed');self.assertEqual(error.sync_status,'completed')
        self.assertNotIn('repair or replace',str(error));self.assertTrue(b.verify_preparation(root,name='first'))

    def test_same_snapshot_is_validated_and_used_for_final_comparison(self):
        root=self.fixture();real=b._verify_coordination_proof;changed=[]
        def proof(d,value):
            real(d,value)
            if not changed:
                changed.append(True);(root/b._LOCK_NAME).write_text(json.dumps(dict(value,state='active')))
        with patch.object(b,'_verify_coordination_proof',proof),self.assertRaisesRegex(ValueError,'Coordination state changed'):
            b.verify_preparation(root,name='first')
        self.assertEqual(changed,[True])

    def test_preinstall_unwind_checks_existing_receipt_and_payload(self):
        for name in ['source','.trace-first-preparation.json']:
            with self.subTest(name=name):
                root=self.fixture();real=b._write_coordination
                def write(fd,value):
                    real(fd,value)
                    if value['state']=='active':(root/name).write_bytes(b'editor');raise OSError('active failure')
                with patch.object(b,'_write_coordination',write):error=self.caught(lambda:self.commit(root))
                self.assertEqual((root/name).read_bytes(),b'editor');self.assertEqual(error.publication_state,'blocked')
                self.assertEqual(self.state(root)['state'],'active')

    def test_early_settlement_error_uses_publication_phase_not_file_outcome(self):
        root=self.fixture();real=b._append_event
        def event(fd,value):
            if 'settlementStarted' in value:raise OSError('first settlement operation')
            return real(fd,value)
        with patch.object(b,'_append_event',event):error=self.caught(lambda:self.commit(root,b'new',name='second'))
        self.assertEqual(error.settlement_outcome,'committed');self.assertEqual(error.publication_state,'blocked')
        self.assertNotIn('post-settlement failure',str(error));self.assertNotIn('post-publication failure',str(error))

    def test_prewrite_ownership_failure_does_not_claim_sync_attempt(self):
        root=self.fixture();real=b._Preparation.coordinate
        def coordinate(owner,state):
            if state=='settled':
                with patch.object(b,'_lock_attached',side_effect=OSError(errno.EACCES,'ownership stat')):return real(owner,state)
            return real(owner,state)
        with patch.object(b._Preparation,'coordinate',coordinate):error=self.caught(lambda:self.commit(root,b'new',name='second'))
        self.assertEqual(error.sync_status,'not-started');self.assertIn('ownership stat',str(error))

    def test_write_truncate_and_sync_failures_keep_distinct_phase(self):
        for phase in ['write','truncate','sync']:
            with self.subTest(phase=phase):
                with tempfile.TemporaryFile() as file:
                    name={'write':'pwrite','truncate':'ftruncate','sync':'fsync'}[phase]
                    with patch.object(b.os,name,side_effect=OSError(errno.EIO,phase)),self.assertRaises(b._CoordinationWriteError) as caught:
                        b._write_coordination_bytes(file.fileno(),b'new')
                    self.assertEqual(caught.exception.phase,phase)
                    self.assertEqual(caught.exception.errno,errno.EIO)

    def test_rollback_audit_errors_allow_verified_publication_but_fail_operation(self):
        root=self.fixture();install=b._Preparation.install;event=b._append_event
        def installed(owner):install(owner);raise OSError('original install failure')
        def logging(fd,value):
            if value.get('operation','').startswith('rollback-'):raise OSError('rollback audit failure')
            return event(fd,value)
        with patch.object(b._Preparation,'install',installed),patch.object(b,'_append_event',logging):error=self.caught(lambda:self.commit(root,b'new',name='second'))
        self.assertEqual((root/'source').read_bytes(),b'prepared');self.assertEqual(error.settlement_outcome,'rolled-back')
        self.assertEqual(error.publication_state,'published');self.assertIn('rollback audit failure',str(error))
        self.assertTrue(b.verify_preparation(root,name='first'))


if __name__=='__main__':unittest.main()
