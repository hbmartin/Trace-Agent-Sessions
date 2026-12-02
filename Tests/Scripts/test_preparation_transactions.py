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
import benchmark_workload_bundle as bundle


class PreparationTransactionTests(unittest.TestCase):
    def test_post_replace_interrupt_restores_exact_input_and_mode(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve(); source = root / 'source'; source.write_bytes(b'original'); source.chmod(0o640)
            write = bundle.PreparedWrite.capture(source, b'changed')
            real = bundle._rename_at
            fired = False
            def replace(source_fd, path, destination_fd, target, flags):
                nonlocal fired
                result = real(source_fd, path, destination_fd, target, flags)
                if target == source.name and not fired:
                    fired = True
                    raise KeyboardInterrupt()
                return result
            with patch.object(bundle, '_rename_at', replace), self.assertRaises(bundle.PreparationError) as caught:
                bundle.commit_preparation(root, [write], [], {}, name='test')
            self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
            self.assertEqual(caught.exception.exit_code, 130)
            self.assertTrue(fired)
            self.assertEqual(source.read_bytes(), b'original')
            self.assertEqual(source.stat().st_mode & 0o777, 0o640)
            self.assertFalse((root / '.trace-benchmark-preparation.pending.json').exists())
            self.assertTrue((root / '.trace-benchmark-history').is_dir())

    def test_hard_termination_preserves_journal_and_refuses_reuse(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve(); source = root / 'source'; source.write_bytes(b'original')
            program = '''import os,signal,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import benchmark_workload_bundle as b
root=Path(sys.argv[2]);source=root/'source';real=b._rename_at
def replace(sfd,path,dfd,target,flags):
 result=real(sfd,path,dfd,target,flags)
 if target==source.name:os.kill(os.getpid(),signal.SIGKILL)
 return result
b._rename_at=replace
b.commit_preparation(root,[b.PreparedWrite.capture(source,b'changed')],[],{},name='test')
'''
            result = subprocess.run([sys.executable, '-c', program, str(ROOT/'Scripts'), str(root)],
                capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, -signal.SIGKILL)
            journal = root / '.trace-benchmark-preparation.pending.json'
            self.assertTrue(journal.exists())
            value = json.loads(journal.read_text())
            self.assertEqual(source.read_bytes(), b'changed')
            self.assertTrue((root / value['files'][0]['backup']).is_file())
            self.assertFalse((root / '.trace-test-preparation.json').exists())
            with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
                bundle.commit_preparation(root, [], [], {}, name='test')

    def test_relative_and_dotdot_roots_are_normalized(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve(); (root/'prefix').mkdir(); (root/'export').mkdir()
            original = Path.cwd()
            try:
                os.chdir(root)
                for path in [Path('export'), root/'prefix'/'..'/'export']:
                    with self.subTest(path=path):
                        source = path/'source'; source.write_bytes(b'original')
                        bundle.commit_preparation(path, [(source,b'changed')], [], {'path':'normalized'}, name='test')
                        self.assertEqual(source.read_bytes(), b'changed')
                        # Use a fresh export for the next independently tested invocation.
                        for p in (root/'export').iterdir():
                            if p.is_dir():
                                import shutil
                                shutil.rmtree(p)
                            else: p.unlink()
            finally: os.chdir(original)

    def test_original_snapshot_detects_edit_before_staging(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); source=root/'source'; source.write_bytes(b'original')
            write=bundle.PreparedWrite.capture(source, b'instrumented original')
            source.write_bytes(b'concurrent edit')
            with self.assertRaisesRegex(ValueError, 'before staging'):
                bundle.commit_preparation(root, [write], [], {}, name='test')
            self.assertEqual(source.read_bytes(), b'concurrent edit')
            self.assertEqual({p.name for p in root.iterdir()}, {'source', '.trace-benchmark-preparation.lock'})
            self.assertFalse((root/'.trace-benchmark-history').exists())

    def test_mid_commit_edit_is_preserved_and_earlier_write_is_rolled_back(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve(); first=root/'first'; second=root/'second'
            first.write_bytes(b'first'); second.write_bytes(b'second')
            writes=[bundle.PreparedWrite.capture(first,b'new first'),bundle.PreparedWrite.capture(second,b'new second')]
            real=bundle._rename_at
            def replace(sfd,path,dfd,target,flags):
                result=real(sfd,path,dfd,target,flags)
                if target==first.name:second.write_bytes(b'concurrent edit')
                return result
            with patch.object(bundle,'_rename_at',replace), self.assertRaisesRegex(ValueError,'before replacement'):
                bundle.commit_preparation(root,writes,[],{},name='test')
            self.assertEqual(first.read_bytes(),b'first')
            self.assertEqual(second.read_bytes(),b'concurrent edit')
            self.assertFalse((root/'.trace-benchmark-preparation.pending.json').exists())

    def test_reuse_keeps_initial_manifest_and_records_each_attempt(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve(); source=root/'source'; source.write_bytes(b'original')
            first=bundle.commit_preparation(root,[(source,b'changed')],[],{'layout':'test'},name='test')
            path=root/'.trace-test-preparation.json'; original=path.read_bytes()
            second=bundle.commit_preparation(root,[(source,b'changed')],[],{'layout':'test'},name='test')
            self.assertEqual(first,second); self.assertEqual(path.read_bytes(),original)
            attempts=[json.loads(p.read_text()) for p in (root/'.trace-test-attempts').glob('*.json')]
            self.assertEqual(len(attempts),2)
            self.assertEqual(sorted(v['reused'] for v in attempts),[False,True])
            self.assertEqual(len({v['preparationManifestSHA256'] for v in attempts}),1)
            with self.assertRaisesRegex(ValueError,'Conflicting preparation'):
                bundle.commit_preparation(root,[(source,b'changed')],[],{'layout':'other'},name='test')
            source.write_bytes(b'tampered')
            with self.assertRaisesRegex(ValueError,'Prepared output changed'):
                bundle.commit_preparation(root,[(source,b'changed')],[],{'layout':'test'},name='test')
            self.assertEqual(path.read_bytes(),original)

    def test_rollback_retains_created_directories_and_preserves_unrelated_entries(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve(); scripts=root/'Scripts'; scripts.mkdir(); retained=scripts/'keep'; retained.write_bytes(b'keep')
            source=root/'source'; source.write_bytes(b'original'); helper=scripts/'new'/'nested'/'helper'
            real=bundle._rename_at
            def replace(sfd,path,dfd,target,flags):
                if target==helper.name:raise OSError('injected failure')
                return real(sfd,path,dfd,target,flags)
            with patch.object(bundle,'_rename_at',replace), self.assertRaisesRegex(OSError,'injected failure'):
                bundle.commit_preparation(root,[(source,b'new')],[(helper,b'helper')],{},name='test')
            self.assertEqual(source.read_bytes(),b'original')
            self.assertTrue(scripts.is_dir())
            self.assertEqual(retained.read_bytes(), b'keep')
            self.assertTrue(helper.parent.is_dir())
            self.assertEqual(list(helper.parent.iterdir()), [])
            self.assertFalse(helper.exists())
            self.assertFalse((root/'.trace-test-attempts').exists())

    def test_incomplete_recovery_has_clean_cli_error_and_retained_journal(self):
        for filename, layout in [('prepare-link-qualification-benchmark.py','live-admission'),('prepare-reconciliation-benchmark.py','connection-matcher')]:
            with self.subTest(filename=filename), tempfile.TemporaryDirectory() as temp:
                program='''import importlib.util,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
from benchmark_workload_bundle import PreparationError
spec=importlib.util.spec_from_file_location('preparer',Path(sys.argv[1])/sys.argv[2]);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
def fail(*a,**k):raise PreparationError(OSError('original failure'),['rollback failure'],Path(sys.argv[3])/'pending.json')
m.prepare=fail
sys.argv=['preparer','--source-root',sys.argv[3],'--layout',sys.argv[4]]
sys.exit(m.main())
'''
                result=subprocess.run([sys.executable,'-c',program,str(ROOT/'Scripts'),filename,temp,layout],capture_output=True,text=True,timeout=10)
                self.assertEqual(result.returncode,2)
                self.assertIn('original failure',result.stderr); self.assertIn('rollback failure',result.stderr)
                self.assertIn('pending.json',result.stderr); self.assertNotIn('Traceback',result.stderr)
                self.assertTrue(result.stderr.endswith('\n'))


if __name__=='__main__': unittest.main()
