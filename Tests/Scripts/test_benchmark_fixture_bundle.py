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
        cls.area=tempfile.TemporaryDirectory();root=Path(cls.area.name)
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
