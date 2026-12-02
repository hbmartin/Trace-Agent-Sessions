"""Backstop configuration and timeout evidence for crash-boundary children."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from crash_boundary_support import crash_child_timeout, run_crash_child


class CrashBoundarySupportTests(unittest.TestCase):
    def test_timeout_configuration_is_bounded_and_checked_before_launch(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(crash_child_timeout(), 30)
        for value in ['1', '45.5', '300']:
            with patch.dict(os.environ, TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS=value):
                self.assertEqual(crash_child_timeout(), float(value))
        for value in ['', '0', '-1', '301', 'inf', 'nan', 'slow']:
            with self.subTest(value=value), patch.dict(os.environ, TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS=value), \
                    patch('crash_boundary_support.subprocess.run') as launch:
                with self.assertRaisesRegex(ValueError, 'finite number'):
                    run_crash_child(['unused'], boundary='configuration')
                launch.assert_not_called()

    def test_timeout_preserves_boundary_output_and_reaps_child(self):
        with tempfile.TemporaryDirectory() as directory:
            pid_path = Path(directory)/'pid'
            program = ('import os,sys,time;from pathlib import Path;'
                       'Path(sys.argv[1]).write_text(str(os.getpid()));'
                       'print("child stdout",flush=True);print("child stderr",file=sys.stderr,flush=True);time.sleep(30)')
            with patch.dict(os.environ, TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS='1'):
                with self.assertRaises(AssertionError) as caught:
                    run_crash_child([sys.executable, '-B', '-c', program, str(pid_path)], boundary='held-guard')
            self.assertIsInstance(caught.exception.__cause__, subprocess.TimeoutExpired)
            for text in ['held-guard', '1s', 'child stdout', 'child stderr', str(pid_path)]:
                self.assertIn(text, str(caught.exception))
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid_path.read_text()), 0)

    def test_completed_child_preserves_exit_status_and_output(self):
        result = run_crash_child([sys.executable, '-B', '-c',
            'import os,signal;print("before crash",flush=True);os.kill(os.getpid(),signal.SIGKILL)'], boundary='seal')
        self.assertEqual(result.returncode, -9)
        self.assertEqual(result.stdout, b'before crash\n')


if __name__ == '__main__':
    unittest.main()
