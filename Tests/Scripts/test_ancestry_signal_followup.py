"""Ancestry follow-up: evidence, signal ownership and phase-specific diagnostics."""
import errno
import io
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
from textwrap import dedent
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'Scripts'))
import benchmark_workload_bundle as b
if __package__:
    from . import test_crash_boundary_support as crash
else:
    import test_crash_boundary_support as crash


class AncestrySignalFollowupTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory(); self.addCleanup(area.cleanup)
        return Path(area.name).resolve()

    def commit(self, root):
        return b.commit_preparation(root, [(root/'source', b'prepared')], [], {}, name='test')

    def test_signal_cleanup_preserves_structured_recovery_locations(self):
        root = self.fixture(); original = b.PreparationError(ValueError('body'), [], 'KEPT-JOURNAL; KEPT-SEAL', publication_state='blocked')
        leaving = b._Signals.__exit__
        def body(*args, signals, **kwargs):
            signals.publication_state = 'blocked'; raise original
        def leave(owner, *args):
            leaving(owner, *args); raise OSError('restore fault')
        with patch.object(b, '_commit_preparation', body), patch.object(b._Signals, '__exit__', leave), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        self.assertEqual(caught.exception.journal, original.journal)
        self.assertIn('KEPT-SEAL', str(caught.exception))
        self.assertIn('restore fault', str(caught.exception))

    def test_directory_cleanup_preserves_structured_recovery_locations(self):
        root = self.fixture(); closing = b._Directories.close
        original = b.PreparationError(ValueError('body'), [], 'KEPT-JOURNAL; KEPT-SEAL')
        def close(owner): return [*closing(owner), OSError('close fault')]
        with patch.object(b._Directories, 'close', close), self.assertRaises(b.PreparationError) as caught:
            with b._locked_directories(root): raise original
        self.assertEqual(caught.exception.journal, original.journal)
        self.assertIn('KEPT-SEAL', str(caught.exception))

    def test_signal_during_successful_settlement_is_not_operation_failure(self):
        for signum in [signal.SIGINT, signal.SIGTERM]:
            root = self.fixture(); running = b._Preparation.run; persist = b._persist_completion_seal_at; owners = []
            def run(owner, *args): owners.append(owner); return running(owner, *args)
            def write(*args):
                result = persist(*args); owners[-1].signals.collect(signum, None); return result
            with patch.object(b._Preparation, 'run', run), patch.object(b, '_persist_completion_seal_at', write), self.assertRaises(b.PreparationError) as caught:
                self.commit(root)
            error = caught.exception
            self.assertEqual(error.exit_code, 128 + signum)
            self.assertEqual(error.settlement_outcome, 'committed')
            self.assertEqual(error.publication_state, 'published')
            self.assertIsNone(error.failed_phase)
            self.assertEqual(error.interruption_phase, 'completion seal staging')
            self.assertNotIn('staging failure', str(error))
            self.assertNotIn('repair or replace', str(error))
            self.assertTrue(b.verify_preparation(root, name='test'))

    def test_real_failure_and_late_signal_keep_separate_phases(self):
        root = self.fixture(); leaving = b._Signals.__exit__
        def leave(owner, *args): owner.collect(signal.SIGTERM, None); return leaving(owner, *args)
        with patch.object(b._Preparation, 'preflight', side_effect=ValueError('original fault')), patch.object(b._Signals, '__exit__', leave), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        error = caught.exception
        self.assertEqual(error.failed_phase, 'preflight')
        self.assertEqual(error.exit_code, 143)
        self.assertIsNotNone(error.interruption_phase)
        self.assertIn('original fault', str(error))

    def test_read_only_cleanup_is_labeled_verification(self):
        for method in [lambda root: b.verify_preparation(root, name='test'), b._verify_preparation_state]:
            root = self.fixture(); self.commit(root); closing = b._Directories.close
            def close(owner): return [*closing(owner), OSError('verification close fault')]
            with patch.object(b._Directories, 'close', close), self.assertRaises(b.PreparationError) as caught: method(root)
            error = caught.exception
            self.assertEqual(error.operation, 'verification')
            self.assertEqual(error.failed_phase, 'directory descriptor cleanup')
            self.assertNotIn('Activation did not start', str(error))
            self.assertIn('Verification', str(error))
            # Read-only verification never publishes or synchronizes, and a
            # single cleanup fault is the primary failure, not also a diagnostic.
            self.assertNotIn('; publication ', str(error))
            self.assertNotIn('; synchronization ', str(error))
            self.assertNotIn('diagnostics:', str(error))
            self.assertEqual(str(error).count('verification close fault'), 1)

    def test_pending_journal_sync_failure_survives_rollback_sync(self):
        root = self.fixture(); running = b._Preparation.run; rename = b._rename_at; syncing = b.os.fsync; owners = []; armed = []
        def run(owner, *args): owners.append(owner); return running(owner, *args)
        def renamed(s, n, d, destination, flags):
            result = rename(s, n, d, destination, flags)
            if destination == b._PENDING_NAME: armed.append(d)
            return result
        def sync(fd):
            if armed and fd == armed[0]: armed.clear(); raise OSError(errno.EIO, 'pending directory sync fault')
            return syncing(fd)
        with patch.object(b._Preparation, 'run', run), patch.object(b, '_rename_at', renamed), patch.object(b.os, 'fsync', sync), self.assertRaises(OSError): self.commit(root)
        report = owners[0]._context.snapshot()
        self.assertEqual(report['failed_phase'], 'pending journal directory synchronization')
        self.assertEqual(report['sync_steps']['pending journal directory synchronization'], 'failed')
        self.assertEqual(report['sync_steps']['publication directories'], 'completed')
        self.assertEqual(report['settlement_outcome'], 'rolled-back')
        b._verify_preparation_state(root)

    def test_pending_journal_sync_and_failed_rollback_keep_both_faults(self):
        root = self.fixture(); rename = b._rename_at; syncing = b.os.fsync; armed = []
        def renamed(source, name, target, destination, flags):
            result = rename(source, name, target, destination, flags)
            if destination == b._PENDING_NAME: armed.append(target)
            return result
        def sync(fd):
            if armed and fd == armed[0]: armed.clear(); raise OSError(errno.EIO, 'pending directory sync fault')
            return syncing(fd)
        with patch.object(b, '_rename_at', renamed), patch.object(b.os, 'fsync', sync), \
                patch.object(b._Preparation, 'settle', side_effect=OSError('rollback settlement fault')), \
                self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        error = caught.exception
        self.assertEqual(error.failed_phase, 'pending journal directory synchronization')
        self.assertEqual(error.sync_steps['pending journal directory synchronization'], 'failed')
        self.assertIn('pending directory sync fault', str(error))
        self.assertIn('rollback settlement fault', str(error))
        self.assertIn('seal candidates', str(error))
        with self.assertRaises(ValueError): b._verify_preparation_state(root)

    def test_unmask_failure_during_entry_restores_handlers_and_original_mask(self):
        previous = {signal.SIGINT: 'old-int', signal.SIGTERM: 'old-term'}; state = dict(previous); calls = []; failed = []
        def setter(sig, handler): old = state[sig]; state[sig] = handler; return old
        def mask(how, values):
            calls.append((how, values))
            if how == signal.SIG_SETMASK and not failed:
                failed.append(True); raise OSError('unmask fault')
            return {signal.SIGUSR1}
        with patch.object(b.signal, 'getsignal', side_effect=lambda sig: previous[sig]), \
                patch.object(b.signal, 'signal', setter), patch.object(b.signal, 'pthread_sigmask', mask), \
                self.assertRaises(b.PreparationError) as caught:
            b._Signals().__enter__()
        self.assertEqual(state, previous)
        self.assertEqual(calls[-1], (signal.SIG_SETMASK, {signal.SIGUSR1}))
        self.assertIn('unmask fault', str(caught.exception))

    def test_interruption_context_snapshot_is_independent(self):
        context = b._InvocationContext(); owner = b._Signals(context)
        owner.phase = 'completion seal staging'; owner.collect(signal.SIGTERM, None)
        owner.remember(owner.first)
        error = b.PreparationError(owner.first, [], 'evidence', owner.first, **context.snapshot())
        context.interruption_phase = 'later'; context.sync_steps['later'] = 'failed'
        self.assertEqual(error.interruption_phase, 'completion seal staging')
        self.assertIsNone(error.failed_phase)
        self.assertNotIn('later', error.sync_steps)

    def test_completed_message_omits_empty_diagnostics(self):
        error = b.PreparationError(OSError('failure'), [], 'evidence', settlement_outcome='committed', publication_state='published')
        self.assertNotIn('diagnostics:', str(error))

    def test_partial_installation_restores_all_handlers_and_mask(self):
        for failed_signal in [signal.SIGINT, signal.SIGTERM]:
            previous = {signal.SIGINT: 'old-int', signal.SIGTERM: 'old-term'}; state = dict(previous); calls = []; failed = []
            def set_handler(signum, handler):
                calls.append((signum, handler))
                if signum == failed_signal and callable(handler) and not failed:
                    failed.append(True); raise OSError('installation fault')
                old = state[signum]; state[signum] = handler; return old
            with patch.object(b.signal, 'getsignal', side_effect=lambda sig: previous[sig]), patch.object(b.signal, 'signal', set_handler), patch.object(b.signal, 'pthread_sigmask', return_value={signal.SIGUSR1}) as mask:
                with self.assertRaises(b.PreparationError) as caught: b._Signals().__enter__()
            self.assertIn('installation fault', str(caught.exception))
            self.assertEqual(state, previous)
            for sig, handler in previous.items(): self.assertIn((sig, handler), calls)
            self.assertEqual(mask.call_args.args, (signal.SIG_SETMASK, {signal.SIGUSR1}))

    def test_partial_restoration_attempts_every_handler_and_keeps_all_errors(self):
        previous = {signal.SIGINT: 'old-int', signal.SIGTERM: 'old-term'}; state = dict(previous); calls = []
        owner = b._Signals()
        def set_handler(sig, handler):
            calls.append((sig, handler))
            if handler == previous[sig]: raise OSError('restore '+str(int(sig)))
            old = state[sig]; state[sig] = handler; return old
        with patch.object(b.signal, 'getsignal', side_effect=lambda sig: previous[sig]), patch.object(b.signal, 'signal', set_handler), patch.object(b.signal, 'pthread_sigmask', return_value=set()):
            owner.__enter__()
            with self.assertRaises(b.PreparationError) as caught: owner.__exit__(None, None, None)
        for sig, handler in previous.items(): self.assertIn((sig, handler), calls)
        self.assertIn('restore 2', str(caught.exception)); self.assertIn('restore 15', str(caught.exception))

    def run_signal_child(self, program):
        child = subprocess.run(
            [sys.executable, '-B', '-c', dedent(program), str(ROOT/'Scripts'), str(self.fixture())],
            capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(child.returncode, 0, child.stdout + child.stderr)

    def test_signal_transition_retries_restore_real_handlers_and_mask(self):
        self.run_signal_child("""
            from pathlib import Path
            import signal
            import sys
            from unittest.mock import patch

            sys.path.insert(0, sys.argv[1])
            import benchmark_workload_bundle as b

            real_set = signal.signal
            real_mask = signal.pthread_sigmask
            interrupts = {signal.SIGINT, signal.SIGTERM}
            old_mask = real_mask(signal.SIG_BLOCK, {signal.SIGUSR1})
            caller_mask = old_mask | {signal.SIGUSR1}
            for mode in ('entry-fault', 'restore-interruption', 'unrestored'):
                root = Path(sys.argv[2]) / mode
                root.mkdir()
                delivered = []
                def caller(signum, _frame):
                    delivered.append(signum)

                for signum in interrupts:
                    real_set(signum, caller)
                restore_attempts = []
                unmask_faults = []
                interrupted = KeyboardInterrupt('interrupted before restoring SIGINT')
                setup_fault = OSError('installation fault after setter changed SIGTERM')

                def set_handler(signum, handler):
                    if mode == 'entry-fault' and signum == signal.SIGTERM and handler is not caller:
                        real_set(signum, handler)
                        raise setup_fault
                    if signum == signal.SIGINT and handler is caller:
                        restore_attempts.append(signum)
                        if mode == 'entry-fault' and len(restore_attempts) == 1:
                            raise OSError('first restoration attempt failed')
                        if mode == 'unrestored' or (mode == 'restore-interruption' and len(restore_attempts) == 1):
                            raise interrupted
                    return real_set(signum, handler)

                def mask(how, values):
                    if mode == 'entry-fault' and how == signal.SIG_SETMASK and not unmask_faults:
                        unmask_faults.append(True)
                        raise OSError('first mask restoration failed')
                    return real_mask(how, values)

                with patch.object(signal, 'signal', set_handler), patch.object(signal, 'pthread_sigmask', mask):
                    try:
                        b.commit_preparation(root, [(root/'source', b'prepared')], [], {}, name='test')
                    except b.PreparationError as error:
                        if mode == 'entry-fault':
                            assert error.original is setup_fault
                            assert str(error).count('first restoration attempt failed') == 1
                            assert str(error).count('first mask restoration failed') == 1
                            assert error.journal is None
                            assert not (root / b._LOCK_NAME).exists()
                        else:
                            assert mode == 'unrestored', error
                            assert error.interruption is interrupted
                            assert isinstance(error.original, RuntimeError)
                            assert 'Could not restore SIGINT handler' in str(error)
                            assert error.failed_phase == 'signal handler restoration'
                            assert error.settlement_outcome == 'committed'
                    except KeyboardInterrupt as error:
                        assert mode == 'restore-interruption' and error is interrupted
                    else:
                        raise AssertionError('expected a failed signal transition')

                assert len(restore_attempts) == 2, (mode, restore_attempts)
                assert real_mask(signal.SIG_BLOCK, []) == caller_mask, mode
                assert signal.getsignal(signal.SIGTERM) is caller, mode
                if mode == 'unrestored':
                    assert signal.getsignal(signal.SIGINT) is not caller
                    real_set(signal.SIGINT, caller)
                assert signal.getsignal(signal.SIGINT) is caller, mode
                for signum in interrupts:
                    signal.raise_signal(signum)
                assert set(delivered) == interrupts, (mode, delivered)
                if mode != 'entry-fault':
                    assert b.verify_preparation(root, name='test')
        """)

    def test_interruptions_delivered_to_restored_handlers_stay_raw(self):
        self.run_signal_child("""
            from pathlib import Path
            import signal
            import sys
            from unittest.mock import patch

            sys.path.insert(0, sys.argv[1])
            import benchmark_workload_bundle as b

            real_mask = signal.pthread_sigmask
            original_mask = real_mask(signal.SIG_BLOCK, [])
            interrupts = {signal.SIGINT, signal.SIGTERM}
            for signum, interruption in [(signal.SIGINT, KeyboardInterrupt()), (signal.SIGTERM, SystemExit(0))]:
                root = Path(sys.argv[2]) / signal.Signals(signum).name
                root.mkdir()
                mask_blocks = []
                def caller(_signum, _frame):
                    raise interruption
                signal.signal(signum, caller)
                handlers = {managed: signal.getsignal(managed) for managed in interrupts}

                def mask(how, values):
                    result = real_mask(how, values)
                    if how == signal.SIG_BLOCK and set(values) == interrupts:
                        mask_blocks.append(how)
                        if len(mask_blocks) == 2:
                            signal.raise_signal(signum)
                            assert signum in signal.sigpending()
                    return result

                with patch.object(signal, 'pthread_sigmask', mask):
                    try:
                        b.commit_preparation(root, [(root/'source', b'prepared')], [], {}, name='test')
                    except Exception as error:
                        raise AssertionError('The interruption was caught by except Exception') from error
                    except (KeyboardInterrupt, SystemExit) as error:
                        assert error is interruption
                        if isinstance(error, SystemExit):
                            assert error.code == 0
                    else:
                        raise AssertionError('expected a raw interruption')

                assert real_mask(signal.SIG_BLOCK, []) == original_mask
                assert {managed: signal.getsignal(managed) for managed in interrupts} == handlers
                assert b.verify_preparation(root, name='test')
        """)

    def test_teardown_fault_keeps_the_first_genuine_failure(self):
        for body in [b.PreparationInterrupted(signal.SIGTERM), ValueError('staging fault')]:
            with self.subTest(body=body):
                root = self.fixture()
                real_set = signal.signal
                previous = signal.getsignal(signal.SIGINT)
                fault = OSError('restore fault')
                failures = []

                def set_handler(signum, handler):
                    if signum == signal.SIGINT and handler is previous and not failures:
                        failures.append(fault)
                        raise fault
                    return real_set(signum, handler)

                with patch.object(b._Preparation, 'stage', side_effect=body), \
                        patch.object(signal, 'signal', set_handler), self.assertRaises(b.PreparationError) as caught:
                    self.commit(root)
                error = caught.exception
                self.assertEqual(str(error).count('restore fault'), 1)
                self.assertIs(signal.getsignal(signal.SIGINT), previous)
                if isinstance(body, b.PreparationInterrupted):
                    self.assertIs(error.original, fault)
                    self.assertIs(error.interruption, body)
                    self.assertEqual(error.interruption_phase, 'staging')
                    self.assertEqual(error.failed_phase, 'signal handler restoration')
                    self.assertEqual(error.exit_code, 143)
                else:
                    self.assertIs(error.original, body)
                    self.assertIsNone(error.interruption)
                    self.assertEqual(error.failed_phase, 'staging')
                    self.assertEqual(error.errors, [repr(fault)])

    def test_interruption_during_signal_entry_stays_raw(self):
        handlers = {sig: signal.getsignal(sig) for sig in [signal.SIGINT, signal.SIGTERM]}
        for raised, failing_call in [(KeyboardInterrupt(), 0), (KeyboardInterrupt(), 1), (SystemExit(3), 0), (SystemExit(3), 1)]:
            root = self.fixture(); real = signal.pthread_sigmask; calls = []; before = real(signal.SIG_BLOCK, [])
            def mask(how, values):
                calls.append(how); result = real(how, values)
                # CPython checks pending signals after changing the mask, so a
                # delivered interruption leaves the requested mask in effect.
                if len(calls) - 1 == failing_call: raise raised
                return result
            with self.subTest(raised=raised, failing_call=failing_call):
                with patch.object(b.signal, 'pthread_sigmask', mask), self.assertRaises(type(raised)) as caught:
                    self.commit(root)
                self.assertIs(caught.exception, raised)
                self.assertNotIsInstance(caught.exception, b.PreparationError)
                self.assertEqual({sig: signal.getsignal(sig) for sig in handlers}, handlers)
                self.assertEqual(real(signal.SIG_BLOCK, []), before)
                self.assertFalse((root/b._LOCK_NAME).exists())

    def test_installation_fault_with_interruption_keeps_fault_primary(self):
        root = self.fixture(); previous = {signal.SIGINT: 'old-int', signal.SIGTERM: 'old-term'}; state = dict(previous); delivered = []
        def set_handler(sig, handler):
            if sig == signal.SIGTERM and callable(handler): raise OSError('installation fault')
            old = state[sig]; state[sig] = handler; return old
        def mask(how, values):
            if how == signal.SIG_SETMASK and not delivered: delivered.append(True); raise KeyboardInterrupt()
            return {signal.SIGUSR1}
        with patch.object(b.signal, 'getsignal', side_effect=lambda sig: previous[sig]), patch.object(b.signal, 'signal', set_handler), \
                patch.object(b.signal, 'pthread_sigmask', mask), self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        error = caught.exception
        self.assertIsInstance(error.original, OSError)
        self.assertIsInstance(error.interruption, KeyboardInterrupt)
        self.assertEqual(error.exit_code, 130)
        self.assertIsNone(error.journal)
        self.assertNotIn('saved signal handlers', str(error))
        self.assertNotIn('evidence', str(error))
        self.assertIn('installation fault', str(error))
        self.assertEqual(state, previous)
        self.assertFalse((root/b._LOCK_NAME).exists())

    def test_cleanup_fault_after_interruption_keeps_its_operation_label(self):
        root = self.fixture(); staging = b._Preparation.stage; closing = b._Directories.close
        def stage(owner): owner.signals.collect(signal.SIGTERM, None); return staging(owner)
        def close(owner): return [*closing(owner), OSError('close fault')]
        with patch.object(b._Preparation, 'stage', stage), patch.object(b._Directories, 'close', close), \
                self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        error = caught.exception
        self.assertEqual(error.failed_phase, 'directory descriptor cleanup')
        self.assertEqual(error.interruption_phase, 'staging')
        self.assertEqual(error.exit_code, 143)
        self.assertIn('close fault', str(error))
        self.assertIn('failed operation directory descriptor cleanup', str(error))

    def test_read_only_cleanup_fault_after_interruption_keeps_its_operation_label(self):
        root = self.fixture(); self.commit(root); closing = b._Directories.close
        def close(owner): return [*closing(owner), OSError('close fault')]
        with patch.object(b._Directories, 'close', close), self.assertRaises(b.PreparationError) as caught:
            with b._locked_directories(root, shared=True): raise KeyboardInterrupt()
        error = caught.exception
        self.assertEqual(error.operation, 'verification')
        self.assertEqual(error.failed_phase, 'directory descriptor cleanup')
        self.assertEqual(error.interruption_phase, 'verification')
        self.assertIsInstance(error.interruption, KeyboardInterrupt)
        self.assertEqual(error.exit_code, 130)

    def test_rollback_fault_after_interruption_is_labeled_rollback(self):
        root = self.fixture(); running = b._Preparation.run; appending = b._append_event; owners = []
        def run(owner, *args): owners.append(owner); return running(owner, *args)
        def append(fd, event):
            appending(fd, event)
            if event.get('completed') == 'install': owners[-1].signals.collect(signal.SIGINT, None)
        with patch.object(b._Preparation, 'run', run), patch.object(b, '_append_event', append), \
                patch.object(b._Preparation, 'rollback_record', side_effect=OSError('rollback fault')), \
                self.assertRaises(b.PreparationError) as caught:
            self.commit(root)
        error = caught.exception
        self.assertEqual(error.failed_phase, 'rollback')
        self.assertEqual(error.interruption_phase, 'installation')
        self.assertEqual(error.exit_code, 130)
        self.assertIn('rollback fault', str(error))
        self.assertNotIn('failed operation installation', str(error))

    def test_rollback_conflicts_after_interruption_are_labeled_rollback(self):
        for conflict in ('destination removed', 'journal moved'):
            with self.subTest(conflict=conflict):
                root = self.fixture()
                source = root / 'source'
                source.write_bytes(b'original')
                install = b._Preparation.install
                interrupted = b.PreparationInterrupted(signal.SIGINT)

                def installed(owner):
                    install(owner)
                    if conflict == 'destination removed':
                        source.unlink()
                    else:
                        owner.journal.rename(root / 'displaced-journal')
                    raise interrupted

                with patch.object(b._Preparation, 'install', installed), self.assertRaises(b.PreparationError) as caught:
                    self.commit(root)
                error = caught.exception
                self.assertIs(error.interruption, interrupted)
                self.assertEqual(error.interruption_phase, 'installation')
                self.assertEqual(error.failed_phase, 'rollback')
                self.assertEqual(error.publication_state, 'blocked')
                self.assertIn('failed operation rollback', str(error))
                if conflict == 'destination removed':
                    self.assertIn('Destination removed during rollback', str(error))
                    self.assertTrue(any(path.read_bytes() == b'original' for path in root.rglob('*.candidate')))
                else:
                    self.assertIn('Pending journal ownership changed during rollback', str(error))
                    self.assertTrue((root / 'displaced-journal').exists())
                    self.assertEqual(source.read_bytes(), b'original')
                with self.assertRaises(ValueError):
                    b.verify_preparation(root, name='test')

    def test_verification_failure_after_initial_checks_is_labeled_verification(self):
        root = self.fixture(); self.commit(root); (root/'source').write_bytes(b'changed'); closing = b._Directories.close
        def close(owner): return [*closing(owner), OSError('close fault')]
        with patch.object(b._Directories, 'close', close), self.assertRaises(b.PreparationError) as caught:
            b.verify_preparation(root, name='test')
        error = caught.exception
        self.assertEqual(error.failed_phase, 'verification')
        self.assertIn('Prepared output changed before consumption', str(error))
        self.assertIn('failed operation verification', str(error))
        self.assertNotIn('initial verification', str(error))

    def test_foreign_signal_handler_refuses_before_installation(self):
        calls = []; masks = []
        def mask(how, values): masks.append((how, values)); return {signal.SIGUSR1}
        with patch.object(b.signal, 'getsignal', side_effect=lambda sig: None if sig == signal.SIGTERM else 'old-int'), \
                patch.object(b.signal, 'signal', side_effect=lambda *args: calls.append(args)), \
                patch.object(b.signal, 'pthread_sigmask', mask), self.assertRaises(b.PreparationError) as caught:
            b._Signals().__enter__()
        self.assertEqual(calls, [])
        self.assertEqual(masks[-1], (signal.SIG_SETMASK, {signal.SIGUSR1}))
        self.assertIn('cannot be restored', str(caught.exception))
        self.assertEqual(caught.exception.exit_code, 2)

    def test_failed_entry_reports_restoration_fault_once(self):
        previous = {signal.SIGINT: 'old-int', signal.SIGTERM: 'old-term'}; state = dict(previous); failed = []
        def set_handler(sig, handler):
            if sig == signal.SIGTERM and callable(handler): raise OSError('installation fault')
            if sig == signal.SIGINT and handler == 'old-int': raise OSError('restore fault')
            old = state[sig]; state[sig] = handler; return old
        def mask(how, values):
            if how == signal.SIG_SETMASK and not failed: failed.append(True); raise OSError('unmask fault')
            return {signal.SIGUSR1}
        with patch.object(b.signal, 'getsignal', side_effect=lambda sig: previous[sig]), patch.object(b.signal, 'signal', set_handler), \
                patch.object(b.signal, 'pthread_sigmask', mask), self.assertRaises(b.PreparationError) as caught:
            b._Signals().__enter__()
        error = caught.exception
        self.assertIsInstance(error.original, OSError)
        self.assertIn('installation fault', repr(error.original))
        self.assertEqual(str(error).count('restore fault'), 1)
        self.assertIn('unmask fault', str(error))

    def test_failed_readiness_retains_its_own_error_and_reaps_child(self):
        suite = unittest.TestSuite([crash.CrashBoundarySupportTests('test_timeout_preserves_boundary_output_and_reaps_child')]); stream = io.StringIO()
        with patch.object(crash.select, 'select', return_value=([], [], [])):
            result = unittest.TextTestRunner(stream=stream).run(suite)
        self.assertEqual(len(result.failures), 0, stream.getvalue())
        self.assertEqual(len(result.errors), 1, stream.getvalue())
        self.assertIn('RuntimeError: Child startup did not reach readiness', stream.getvalue())
        self.assertNotIn('None is not an instance', stream.getvalue())


if __name__ == '__main__': unittest.main()
