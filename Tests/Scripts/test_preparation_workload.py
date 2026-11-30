import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('preparation_workload', ROOT / 'Scripts/benchmark-preparation.py')
WORKLOAD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(WORKLOAD)


class PreparationWorkloadTests(unittest.TestCase):
    def test_fixture_override_rejects_relative_empty_and_missing(self):
        for value in ['', 'relative', '/nonexistent-trace-workload-root']:
            with self.subTest(value=value), patch.dict(os.environ, {'TRACE_BENCHMARK_TMPDIR': value}):
                with self.assertRaises(ValueError):
                    WORKLOAD.fixture_parent()
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {'TRACE_BENCHMARK_TMPDIR': temp}):
            self.assertEqual(WORKLOAD.fixture_parent(), Path(temp))

    def test_atomic_and_legacy_controls_are_configured_before_execution(self):
        calls = []
        class Current:
            def _rename_at(self, *args): calls.append(args)
        current = Current()
        original = current._rename_at
        with WORKLOAD.execution_control(current, 'rollback', Path('/last')):
            current._rename_at(1, 'candidate', 2, 'earlier', 2)
            with self.assertRaisesRegex(OSError, 'expected rollback control'):
                current._rename_at(1, 'candidate', 2, 'last', 2)
        self.assertEqual(current._rename_at, original)
        self.assertEqual(calls, [(1, 'candidate', 2, 'earlier', 2)])
        with WORKLOAD.execution_control(object(), 'rollback', Path('/last')):
            with self.assertRaisesRegex(OSError, 'expected rollback control'):
                Path('/candidate').replace(Path('/last'))

    def test_missing_module_reports_original_error_and_nonzero_exit(self):
        result = subprocess.run([sys.executable, str(ROOT / 'Scripts/benchmark-preparation.py'),
            '--module', '/nonexistent-preparation-module.py', '--revision', 'control',
            '--count', '1000', '--mode', 'commit'], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 2)
        self.assertFalse(json.loads(result.stdout)['correct'])
        self.assertIn('FileNotFoundError', result.stderr)

    @unittest.skipUnless(sys.platform == 'darwin', 'Physical footprint requires macOS')
    def test_physical_footprint_is_not_a_node_or_resident_count(self):
        self.assertGreater(WORKLOAD.footprint(), 0)
        self.assertEqual(WORKLOAD.PhysicalUsage.values.offset + 7 * 8, 72)


if __name__ == '__main__':
    unittest.main()
