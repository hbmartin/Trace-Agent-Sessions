"""Admission and settlement faults; focused correctness, not performance acceptance."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'Scripts'))
import benchmark_workload_bundle as b


class ProvenanceDurabilityTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        return Path(area.name).resolve()

    def commit(self, root):
        return b.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')

    def test_late_successful_signal_preserves_commit_at_body_and_teardown(self):
        for signum in [signal.SIGINT, signal.SIGTERM]:
            for boundary in ['body', 'teardown']:
                with self.subTest(signum=signum, boundary=boundary):
                    root = self.fixture()
                    real_run, real_exit = b._Preparation.run, b._Signals.__exit__
                    def run(owner, *args):
                        result = real_run(owner, *args)
                        if boundary == 'body': owner.signals.collect(signum, None)
                        return result
                    def leaving(owner, *args):
                        result = real_exit(owner, *args)
                        if boundary == 'teardown': owner.collect(signum, None)
                        return result
                    with patch.object(b._Preparation, 'run', run), patch.object(b._Signals, '__exit__', leaving):
                        try: self.commit(root)
                        except BaseException as error: caught = error
                        else: self.fail('Missing interruption')
                    self.assertIsInstance(caught, b.PreparationError)
                    self.assertEqual(caught.settlement_outcome, 'committed')
                    self.assertEqual(caught.exit_code, 128+signum)
                    self.assertEqual((root/'source').read_bytes(), b'new')
                    self.assertTrue(b.verify_preparation(root, name='test'))

    def test_failed_guard_claim_does_not_restore_an_unmoved_guard(self):
        root = self.fixture(); real = b._rename_at
        def rename(source, name, destination, target, flags):
            if name == b._GUARD_NAME: raise OSError('initial guard claim refused')
            return real(source, name, destination, target, flags)
        with patch.object(b, '_rename_at', rename), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertIn('initial guard claim refused', str(caught.exception))
        self.assertNotIn('FileNotFoundError', str(caught.exception))
        self.assertTrue((root/b._GUARD_NAME).exists())
        self.assertFalse(list(root.rglob(b._SETTLED_GUARD_NAME)))
        with self.assertRaises(ValueError): b.verify_preparation(root, name='test')

    def test_fifo_lock_is_rejected_without_blocking(self):
        for operation in ['verify', 'prepare']:
            with self.subTest(operation=operation):
                root = self.fixture(); os.mkfifo(root/b._LOCK_NAME)
                program = '''import json,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import benchmark_workload_bundle as b
root=Path(sys.argv[2])
try:
 if sys.argv[3]=='verify':b.verify_preparation(root,name='test')
 else:b.commit_preparation(root,[(root/'source',b'new')],[],{},name='test')
except ValueError as e:print(json.dumps({'error':str(e)}))
'''
                process = subprocess.Popen([sys.executable, '-B', '-c', program, str(ROOT/'Scripts'), str(root), operation],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try: out, err = process.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill(); process.communicate(timeout=3)
                    self.fail('FIFO lock blocked '+operation)
                self.assertEqual(process.returncode, 0, err)
                self.assertIn('not a regular file', json.loads(out)['error'])

    def test_partial_active_state_has_recovery_context_and_no_installed_output(self):
        root = self.fixture(); real = b.os.pwrite; writes = []
        def write(fd, data, offset):
            if not writes:
                writes.append(True)
                return real(fd, data[:14], offset)
            raise OSError('partial active write fault')
        with patch.object(b.os, 'pwrite', write):
            try: self.commit(root)
            except BaseException as error: caught = error
            else: self.fail('Missing state error')
        self.assertIsInstance(caught, b.PreparationError)
        self.assertIn('partial active write fault', str(caught))
        self.assertIn(str(root/b._LOCK_NAME), str(caught))
        self.assertIn('.trace-benchmark-history', str(caught))
        self.assertIn('repair or replace', str(caught).lower())
        self.assertFalse((root/'source').exists())
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'): b.verify_preparation(root, name='test')

    @staticmethod
    def settled_sync_fault(real):
        def sync(fd):
            try: value = json.loads(os.pread(fd, 65536, 0))
            except (OSError, ValueError): value = None
            if isinstance(value, dict) and value.get('state') == 'settled':
                raise OSError('settled state sync fault')
            return real(fd)
        return sync

    def test_settled_write_failure_preserves_outcome_and_requires_later_sync(self):
        root = self.fixture(); sync = self.settled_sync_fault(b.os.fsync)
        with patch.object(b.os, 'fsync', sync), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertEqual(caught.exception.settlement_outcome, 'committed')
        self.assertEqual(getattr(caught.exception, 'settlement_durability', None), 'unconfirmed')
        self.assertIn('durability unconfirmed', str(caught.exception).lower())
        self.assertEqual((root/'source').read_bytes(), b'new')
        for operation in [lambda: b.verify_preparation(root, name='test'), lambda: self.commit(root)]:
            with patch.object(b.os, 'fsync', sync), self.assertRaisesRegex(OSError, 'durability unconfirmed'):
                operation()
        self.assertTrue(b.verify_preparation(root, name='test'))
        self.assertTrue(self.commit(root))

    def test_active_truncation_failure_retains_context_without_installing(self):
        root = self.fixture()
        with patch.object(b.os, 'ftruncate', side_effect=OSError('active truncation fault')):
            with self.assertRaises(b.PreparationError) as caught:
                self.commit(root)
        self.assertIsNone(caught.exception.settlement_outcome)
        self.assertIn('active truncation fault', str(caught.exception))
        self.assertIn(str(root/b._LOCK_NAME), str(caught.exception))
        self.assertFalse((root/'source').exists())
        with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
            b.verify_preparation(root, name='test')

    def test_rolled_back_output_survives_unconfirmed_state_sync(self):
        root = self.fixture(); (root/'source').write_bytes(b'original')
        real = b._Preparation.install
        def install(owner):
            real(owner)
            raise OSError('original install fault')
        with patch.object(b._Preparation, 'install', install), patch.object(b.os, 'fsync', self.settled_sync_fault(b.os.fsync)):
            with self.assertRaises(b.PreparationError) as caught:
                self.commit(root)
        self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
        self.assertEqual(caught.exception.settlement_durability, 'unconfirmed')
        self.assertIn('original install fault', str(caught.exception))
        self.assertEqual((root/'source').read_bytes(), b'original')
        with patch.object(b.os, 'fsync', self.settled_sync_fault(b.os.fsync)):
            with self.assertRaisesRegex(OSError, 'durability unconfirmed'):
                b._verify_preparation_state(root)
        b._verify_preparation_state(root)

    def test_successful_verify_synchronizes_readonly_coordination(self):
        root = self.fixture(); self.commit(root)
        inode = (root/b._LOCK_NAME).stat().st_ino
        real = b.os.fsync; seen = []
        def sync(fd):
            if os.fstat(fd).st_ino == inode: seen.append(True)
            return real(fd)
        with patch.object(b.os, 'fsync', sync): b.verify_preparation(root, name='test')
        self.assertTrue(seen)

    def test_generator_version_ignores_stderr_but_preserves_diagnostics(self):
        for exit_code in [0, 7]:
            root = self.fixture(); (root/'Scripts').mkdir(); (root/'Trace.xcodeproj').mkdir(); (root/'bin').mkdir()
            (root/'.mise.toml').write_text('[tools]\nxcodegen="2.46.0"\n')
            script = root/'Scripts/check-project-drift.sh'; script.write_bytes((ROOT/'Scripts/check-project-drift.sh').read_bytes())
            generator = root/'bin/xcodegen'
            generator.write_text('#!/bin/sh\nif [ "$1" = "--version" ]; then\n echo "Version: 2.46.0"\n echo "shim diagnostic" >&2\n exit '+str(exit_code)+'\nfi\nexit 0\n')
            generator.chmod(0o755)
            result = subprocess.run(['/bin/bash', str(script)], env=dict(os.environ, PATH=str(root/'bin')+':'+os.environ['PATH']),
                capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0 if exit_code == 0 else 2, result.stderr)
            self.assertIn('shim diagnostic', result.stderr)

    def test_mise_provisions_supported_python_and_generator(self):
        tools = tomllib.loads((ROOT/'.mise.toml').read_text())['tools']
        self.assertEqual(tools['python'], '3.13.18')
        self.assertEqual(tools['xcodegen'], '2.46.0')


if __name__ == '__main__': unittest.main()
