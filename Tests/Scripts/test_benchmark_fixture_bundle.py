import hashlib
import importlib.util
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('workload_bundle', ROOT/'Scripts/benchmark_workload_bundle.py')
MODULE = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(MODULE)


class BenchmarkWorkloadBundleTests(unittest.TestCase):

    def test_preparation_commit_failure_restores_bytes_modes_and_bundle(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); source = root / 'source.swift'; source.write_bytes(b'original'); source.chmod(0o640)
            bundle = [(root / 'Scripts' / 'helper.swift', b'helper')]
            original = MODULE._rename_at
            calls = 0
            def replace(sfd, path, dfd, target, flags):
                nonlocal calls
                if not path.startswith('.atomic-probe-'):
                    calls += 1
                    if calls == 2: raise OSError('bundle commit failed')
                return original(sfd, path, dfd, target, flags)
            with patch.object(MODULE, '_rename_at', replace):
                with self.assertRaisesRegex(OSError, 'bundle commit'):
                    MODULE.commit_preparation(root, [(source, b'changed')], bundle, {'ok': True}, name='test')
            self.assertEqual(source.read_bytes(), b'original')
            self.assertEqual(source.stat().st_mode & 0o777, 0o640)
            self.assertFalse(bundle[0][0].exists())
            self.assertFalse((root / '.trace-test-preparation.json').exists())
            self.assertFalse((root / '.trace-benchmark-preparation.pending.json').exists())
            MODULE.commit_preparation(root, [(source, b'changed')], bundle, {'ok': True}, name='test')
            self.assertEqual(source.read_bytes(), b'changed')
            self.assertTrue((root / '.trace-test-preparation.json').exists())

    def test_incomplete_rollback_keeps_recovery_journal_and_rejects_reuse(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); source = root / 'source'; source.write_bytes(b'original')
            original = MODULE._rename_at
            calls = 0
            def replace(sfd, path, dfd, target, flags):
                nonlocal calls
                if not path.startswith('.atomic-probe-'):
                    calls += 1
                    if calls > 1: raise OSError('injected replacement failure')
                return original(sfd, path, dfd, target, flags)
            with patch.object(MODULE, '_rename_at', replace):
                with self.assertRaises(MODULE.PreparationError) as caught:
                    MODULE.commit_preparation(root, [(source, b'changed')], [(root / 'helper', b'helper')], {}, name='test')
            self.assertEqual(caught.exception.settlement_outcome, 'rolled-back')
            self.assertEqual(caught.exception.publication_state, 'blocked')
            self.assertIn('injected replacement failure', str(caught.exception))
            self.assertEqual(source.read_bytes(), b'original')
            journal = root / '.trace-benchmark-preparation.pending.json'
            self.assertTrue(journal.exists())
            with self.assertRaisesRegex(ValueError, 'Incomplete preparation'):
                MODULE.commit_preparation(root, [], [], {}, name='test')

    def test_staging_failure_leaves_inputs_untouched(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); source = root / 'source'; source.write_bytes(b'original')
            with patch.object(MODULE, '_persist_at', side_effect=OSError('no space during staging')):
                with self.assertRaises(OSError): MODULE.commit_preparation(root, [(source, b'new')], [], {}, name='test')
            self.assertEqual(source.read_bytes(), b'original')
            self.assertFalse((root / '.trace-benchmark-preparation.pending.json').exists())

    def test_bundle_installs_all_harness_dependencies_with_stable_hashes(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            planned=MODULE.planned_bundle(root)
            self.assertFalse((root/'Scripts').exists())
            first=MODULE.install_bundle(planned)
            again=MODULE.install_bundle(MODULE.planned_bundle(root))
            self.assertEqual(first['compileWith'],'Scripts/BenchmarkFixtureRoot.swift')
            self.assertEqual(len(first['files']),4)
            for name,record in first['files'].items():
                self.assertEqual(record['workloadSHA256'],hashlib.sha256((root/name).read_bytes()).hexdigest())
                self.assertEqual(record['workloadSHA256'],again['files'][name]['previousSHA256'])
                if name.endswith('BenchmarkFixtureRoot.swift'): continue
                self.assertNotIn('TraceTestHooks.fixtureRoot',(root/name).read_text())

    def test_missing_bundle_dependency_fails_before_installation(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp,patch.object(MODULE,'NAMES',('missing-workload.swift',)):
            root=Path(temp)
            with self.assertRaises(FileNotFoundError):MODULE.planned_bundle(root)
            self.assertEqual(list(root.iterdir()),[])


@unittest.skipUnless(sys.platform=='darwin' and shutil.which('swiftc'),'Native standalone resolver validation requires macOS Swift')
class StandaloneFixtureRootTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.area=tempfile.TemporaryDirectory();cls.addClassCleanup(cls.area.cleanup);root=Path(cls.area.name)
        main=root/'main.swift'
        main.write_text('''import Foundation
@main struct Probe {
    static func main() {
        let value = CommandLine.arguments[1]
        let environment: [String:String] = value == "unset" ? [:] : ["ROOT": value == "nul" ? "/bad\\0root" : value]
        do { print(try BenchmarkFixtureRoot.resolve(for: "ROOT", environment: environment).path) }
        catch { FileHandle.standardError.write(Data((String(describing:error)+"\\n").utf8)); exit(2) }
    }
}
''')
        cls.binary=root/'resolver'
        result=subprocess.run(['swiftc','-parse-as-library',str(ROOT/'Scripts/BenchmarkFixtureRoot.swift'),str(main),'-o',str(cls.binary)],capture_output=True,text=True,timeout=60)
        if result.returncode:
            cls.area.cleanup();raise RuntimeError(result.stderr)

    @classmethod
    def tearDownClass(cls):cls.area.cleanup()

    def test_standalone_resolver_matches_fixture_policy_without_core(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);file=root/'file';file.write_text('file')
            readonly=root/'readonly';readonly.mkdir();readonly.chmod(0o500)
            try:
                for value in ['', 'relative', str(root/'missing'),str(file),'nul'] + ([str(readonly)] if os.geteuid()!=0 else []):
                    with self.subTest(value=value):
                        result=subprocess.run([str(self.binary),value],capture_output=True,text=True,timeout=5)
                        self.assertEqual(result.returncode,2,result.stdout)
                        self.assertIn('existing, writable absolute directory',result.stderr)
                for value in [str(root),'unset']:
                    result=subprocess.run([str(self.binary),value],capture_output=True,text=True,timeout=5)
                    self.assertEqual(result.returncode,0,result.stderr)
                    self.assertTrue(result.stdout.strip().startswith('/'))
                self.assertFalse((root/'missing').exists())
            finally:readonly.chmod(0o700)


class StandaloneFixtureCleanupTests(unittest.TestCase):
    def test_compiler_timeout_registers_cleanup_before_setup_can_fail(self):
        from unittest.mock import patch
        class Probe(StandaloneFixtureRootTests): pass
        with patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired('swiftc', 60)):
            try:
                with self.assertRaises(subprocess.TimeoutExpired): Probe.setUpClass()
                root = Path(Probe.area.name)
                self.assertTrue(root.exists())
            finally: Probe.doClassCleanups()
        self.assertFalse(root.exists())
