"""Bounded subprocess execution for the two settlement crash-boundary suites."""
import math
import os
import subprocess

_TIMEOUT_ENV = 'TRACE_TEST_CRASH_CHILD_TIMEOUT_SECONDS'


def crash_child_timeout():
    value = os.environ.get(_TIMEOUT_ENV, '30')
    try:
        seconds = float(value)
    except ValueError:
        seconds = float('nan')
    if not math.isfinite(seconds) or not 1 <= seconds <= 300:
        raise ValueError(_TIMEOUT_ENV + ' must be a finite number from 1 through 300 seconds')
    return seconds


def run_crash_child(command, *, boundary):
    timeout = crash_child_timeout()
    try:
        # run() kills and reaps its child before raising TimeoutExpired.
        return subprocess.run(command, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        def output(data):
            return data.decode('utf-8', errors='replace') if isinstance(data, bytes) else data or ''
        raise AssertionError(
            f'Crash boundary {boundary!r} exceeded {timeout:g}s; command: {command!r}\n'
            f'stdout:\n{output(error.stdout)}\nstderr:\n{output(error.stderr)}'
        ) from error
