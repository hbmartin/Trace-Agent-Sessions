#!/usr/bin/env python3
"""Paired end-to-end preparation workload; fixture setup and post-checks are untimed."""
import argparse
import ctypes
from contextlib import nullcontext
import gc
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parent))
from benchmark_workload_bundle import _failure_exit_code


class PhysicalUsage(ctypes.Structure):
    # rusage_info_v2, sys/resource.h: phys_footprint is the eighth uint64.
    _fields_ = [('uuid', ctypes.c_ubyte * 16), ('values', ctypes.c_uint64 * 18)]


def footprint():
    usage = PhysicalUsage()
    function = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True).proc_pid_rusage
    function.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    function.restype = ctypes.c_int
    if function(os.getpid(), 2, ctypes.byref(usage)):
        raise OSError(ctypes.get_errno(), 'proc_pid_rusage failed')
    return usage.values[7]


def fixture_parent():
    value = os.environ.get('TRACE_BENCHMARK_TMPDIR', tempfile.gettempdir())
    path = Path(value)
    if not value or not path.is_absolute() or not path.is_dir() or not os.access(path, os.W_OK):
        raise ValueError('TRACE_BENCHMARK_TMPDIR must be an existing writable absolute directory')
    return path


def load_module(path):
    spec = importlib.util.spec_from_file_location('measured_preparation_bundle', path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def execution_control(module, mode, last):
    if mode != 'rollback':
        return nullcontext()
    if hasattr(module, '_rename_at'):
        real = module._rename_at
        def fail(sfd, source, dfd, destination, flags):
            if destination == last.name:
                raise OSError('expected rollback control')
            return real(sfd, source, dfd, destination, flags)
        owner, attribute = module, '_rename_at'
    else:
        real = Path.replace
        def fail(source, destination):
            if destination == last:
                raise OSError('expected rollback control')
            return real(source, destination)
        owner, attribute = Path, 'replace'
    return patch.object(owner, attribute, fail)


def workload(args):
    module = load_module(args.module)
    before = footprint()
    with tempfile.TemporaryDirectory(prefix='TracePreparation-', dir=fixture_parent()) as area:
        root = Path(area).resolve()
        sources = root / 'Sources'; sources.mkdir()
        paths = [sources / ('file-' + str(index)) for index in range(args.count)]
        original = b'original source\n'
        prepared = b'instrumented source\n'
        for path in paths:
            path.write_bytes(original)
        if args.mode == 'noop':
            module.commit_preparation(root, [(path, prepared) for path in paths], [],
                                      {'workload': 'preparation-v1'}, name='measurement')
        outputs = [module.PreparedWrite.capture(path, prepared) for path in paths]
        setup = footprint()
        stopped, started = threading.Event(), threading.Event()
        samples = []
        sampler_errors = []
        def sample():
            try:
                samples.append(footprint()); started.set()
                while not stopped.wait(0.05):
                    samples.append(footprint())
            except BaseException as error:
                sampler_errors.append(repr(error)); started.set()
        sampler = threading.Thread(target=sample, daemon=True)
        sampler.start()
        if not started.wait(5):
            raise TimeoutError('Footprint sampler did not start')
        # No gates, payload construction, correctness checks or exports in this interval.
        failure = None
        with execution_control(module, args.mode, paths[-1]):
            cpu, thread_cpu, start = time.process_time(), time.thread_time(), time.perf_counter()
            try:
                module.commit_preparation(root, outputs, [], {'workload': 'preparation-v1'}, name='measurement')
            except OSError as error:
                failure = error
            finally:
                elapsed = time.perf_counter() - start
                worker = time.thread_time() - thread_cpu
                process = time.process_time() - cpu
                stopped.set()
        sampler.join(5)
        if args.mode == 'rollback':
            if failure is None or str(failure) != 'expected rollback control':
                raise ValueError('Rollback control failed: ' + repr(failure))
        elif failure is not None:
            raise failure
        if sampler.is_alive() or sampler_errors:
            raise ValueError('Footprint sampling failed: ' + repr(sampler_errors))
        expected = original if args.mode == 'rollback' else prepared
        if any(path.read_bytes() != expected for path in paths):
            raise ValueError('Preparation output correctness failed')
        for marker in ['.trace-benchmark-preparation.pending.json', '.trace-benchmark-preparation.settling.json']:
            path = root/marker
            if path.exists() or path.is_symlink():
                raise ValueError('Preparation left unfinished recovery: ' + str(path))
        if hasattr(module, '_verify_preparation_state'):
            module._verify_preparation_state(root)
        if hasattr(module, 'verify_preparation') and args.mode != 'rollback':
            module.verify_preparation(root, name='measurement')
        # Release all payload-sized Python collections before retained sampling.
        if failure is not None:
            failure.__traceback__ = None
        failure = None
        del outputs, paths
        gc.collect()
        time.sleep(2)
        retained = footprint()
        history = root / '.trace-benchmark-history'
        history_count, history_bytes = 0, 0
        if history.exists():
            for path in history.rglob('*'):
                if path.is_file():
                    history_count += 1; history_bytes += path.stat().st_size
        return {'revision': args.revision, 'mode': args.mode, 'count': args.count,
                'elapsedSeconds': elapsed, 'processCPUSeconds': process, 'executionThreadCPUSeconds': worker,
                'cpuDefinition': 'Process CPU includes sampler during commit/rollback only; thread CPU covers synchronous preparation. Transaction locking and validation included; fixture setup, independent post-checks, history exports and idle excluded.',
                'prePayloadFootprintBytes': before, 'postSetupFootprintBytes': setup,
                'sampledPeakFootprintBytes': max(samples + [before, setup]),
                'retainedFootprintBytes': retained, 'retainedGrowthBytes': retained - before,
                'retainedHistoryFiles': history_count, 'retainedHistoryBytes': history_bytes,
                'historyDefinition': 'On-disk retained versions and transaction events; distinct from physical footprint. Temporary workload export is explicitly retired after sampling.',
                'payloadCollectionsReleased': True, 'correct': True}


def preparation_exit_code(error):
    module = sys.modules.get(type(error).__module__)
    failure_type = getattr(module, 'PreparationError', None)
    if failure_type is not None and isinstance(error, failure_type):
        code = getattr(error, 'exit_code', None)
        if code is not None:
            return _failure_exit_code(code)
        interruption = getattr(error, 'interruption', None) or getattr(error, 'original', None)
        if isinstance(interruption, KeyboardInterrupt):
            return 128 + getattr(interruption, 'signum', 2)
        if isinstance(interruption, SystemExit):
            code = interruption.code
            return _failure_exit_code(code)
        return 2
    if isinstance(error, SystemExit):
        return _failure_exit_code(error.code)
    if isinstance(error, KeyboardInterrupt):
        return 128 + getattr(error, 'signum', 2)
    return 2


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--module', type=Path, required=True)
    parser.add_argument('--revision', required=True)
    parser.add_argument('--count', type=int, choices=[1000, 10000], required=True)
    parser.add_argument('--mode', choices=['commit', 'rollback', 'noop'], required=True)
    args = parser.parse_args()
    try:
        print(json.dumps(workload(args), sort_keys=True))
        return 0
    except BaseException as error:
        print(json.dumps({'correct': False, 'error': repr(error), 'revision': args.revision,
                          'mode': args.mode, 'count': args.count}), flush=True)
        print('Preparation workload failed: ' + repr(error), file=sys.stderr)
        return preparation_exit_code(error)


if __name__ == '__main__':
    raise SystemExit(main())
