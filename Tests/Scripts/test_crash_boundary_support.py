"""Backstop configuration and timeout evidence for crash-boundary children."""
import os
import select
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import crash_boundary_support as support
else:
    import crash_boundary_support as support

crash_child_timeout = support.crash_child_timeout
run_crash_child = support.run_crash_child


class CrashBoundarySupportTests(unittest.TestCase):
    def test_timeout_configuration_is_bounded_and_checked_before_launch(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(crash_child_timeout(), 30)
        for value in ['1', '45.5', '300']:
            with patch.dict(os.environ, TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS=value):
                self.assertEqual(crash_child_timeout(), float(value))
        for value in ['', '0', '-1', '301', 'inf', 'nan', 'slow']:
            with self.subTest(value=value), patch.dict(os.environ, TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS=value), \
                    patch.object(support.subprocess, 'run') as launch:
                with self.assertRaisesRegex(ValueError, 'finite number'):
                    run_crash_child(['unused'], boundary='configuration')
                launch.assert_not_called()

    def test_timeout_diagnostics_use_actual_captured_output(self):
        command = ['fixture-child']
        expired = subprocess.TimeoutExpired(command, 30, output=b'OUTPUT-MARKER', stderr=b'ERROR-MARKER')
        with patch.object(support.subprocess, 'run', side_effect=expired):
            with self.assertRaises(AssertionError) as caught:
                run_crash_child(command, boundary='held-guard')
        self.assertIs(caught.exception.__cause__, expired)
        self.assertIn('stdout:\nOUTPUT-MARKER\nstderr:\nERROR-MARKER', str(caught.exception))
        self.assertIn('held-guard', str(caught.exception))

    def test_timeout_preserves_boundary_output_and_reaps_child(self):
        with tempfile.TemporaryDirectory() as directory:
            pid_path = Path(directory)/'pid'
            ready_read, ready_write = os.pipe()
            processes = []
            real_popen = subprocess.Popen
            program = ('import os,sys,time;from pathlib import Path;'
                       'Path(sys.argv[1]).write_text(str(os.getpid()));'
                       'print("child stdout",flush=True);print("child stderr",file=sys.stderr,flush=True);'
                       'os.write(int(sys.argv[2]),b"R");os.close(int(sys.argv[2]));time.sleep(30)')
            def ready_popen(*args, **kwargs):
                kwargs['pass_fds'] = (*kwargs.get('pass_fds', ()), ready_write)
                process = real_popen(*args, **kwargs)
                processes.append(process)
                try:
                    ready, _, _ = select.select([ready_read], [], [], 30)
                    if not ready or os.read(ready_read, 1) != b'R':
                        raise AssertionError('Child startup did not reach readiness within 30 seconds')
                except BaseException:
                    process.kill(); process.communicate(timeout=5)
                    raise
                return process
            try:
                # subprocess.run starts communicate's deadline after Popen returns.
                # The fixture gate waits for startup/output before that deadline.
                with patch.dict(os.environ, TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS='1'), \
                        patch.object(support.subprocess, 'Popen', ready_popen):
                    with self.assertRaises(AssertionError) as caught:
                        run_crash_child([sys.executable, '-B', '-c', program, str(pid_path), str(ready_write)], boundary='held-guard')
                self.assertIsInstance(caught.exception.__cause__, subprocess.TimeoutExpired)
                self.assertEqual(caught.exception.__cause__.stdout, b'child stdout\n')
                self.assertEqual(caught.exception.__cause__.stderr, b'child stderr\n')
                self.assertEqual(len(processes), 1)
                self.assertEqual(processes[0].returncode, -9)
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pid_path.read_text()), 0)
            finally:
                for process in processes:
                    if process.poll() is None:
                        process.kill(); process.communicate(timeout=5)
                os.close(ready_read); os.close(ready_write)

    def test_completed_child_preserves_exit_status_and_output(self):
        result = run_crash_child([sys.executable, '-B', '-c',
            'import os,signal;print("before crash",flush=True);os.kill(os.getpid(),signal.SIGKILL)'], boundary='seal')
        self.assertEqual(result.returncode, -9)
        self.assertEqual(result.stdout, b'before crash\n')


if __name__ == '__main__':
    unittest.main()
