"""Declared standalone Swift workloads; no baseline TraceTestHooks dependency."""
import hashlib
import ctypes
import fcntl
import signal
import threading
import errno
import re
import stat
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Optional
import json
import os
from pathlib import Path
import tempfile
from contextlib import contextmanager

_PREPARATION_PREFIX = '.trace-'
_PENDING_NAME = '.trace-benchmark-preparation.pending.json'
_GUARD_NAME = '.trace-benchmark-preparation.settling.json'
_PRIVATE_JOURNAL_NAME = 'pending-journal.json'
_SETTLED_JOURNAL_NAME = 'settled-journal.json'
_LOCK_NAME = '.trace-benchmark-preparation.lock'
_SETTLED_GUARD_NAME = 'settled-guard.json'
_COMPLETION_SEAL_NAME = 'completion-seal.json'
_COMPLETION_SEAL_CANDIDATE = '.completion-seal.candidate'

NAMES = ('BenchmarkFixtureRoot.swift', 'benchmark-link-qualification.swift',
         'benchmark-link-discovery.swift', 'benchmark-incremental-reconciliation.swift')


def planned_bundle(root):
    inputs = []
    source = Path(__file__).resolve().parent
    for name in NAMES:
        data = (source / name).read_bytes()
        text = data.decode('utf-8')
        if name == NAMES[0]:
            if text.count('enum BenchmarkFixtureRoot {') != 1:
                raise ValueError('Invalid shared fixture resolver')
        elif 'TraceTestHooks.fixtureRoot' in text or text.count('BenchmarkFixtureRoot.resolve(for:') != 1:
            raise ValueError('Workload has an unsupported fixture-root dependency: ' + name)
        inputs.append((root / 'Scripts' / name, data))
    return inputs


def install_bundle(inputs):
    records = {}
    for path, data in inputs:
        old = path.read_bytes() if path.is_file() else None
        if old != data:
            path.parent.mkdir(parents=True, exist_ok=True)
            temporary = None
            try:
                with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
                    temporary = Path(output.name)
                    output.write(data)
                os.chmod(temporary, path.stat().st_mode & 0o777 if path.exists() else 0o644)
                temporary.replace(path)
            finally:
                if temporary is not None:
                    temporary.unlink(missing_ok=True)
        records['Scripts/' + path.name] = {'previousSHA256': hashlib.sha256(old).hexdigest() if old is not None else None,
            'workloadSHA256': hashlib.sha256(data).hexdigest()}
    return {'compileWith': 'Scripts/BenchmarkFixtureRoot.swift', 'files': records}


@dataclass(frozen=True)
class PreparedWrite:
    """Output plus the exact input snapshot used to derive it."""
    path: Path
    data: bytes
    expected: Optional[bytes]
    mode: Optional[int]
    identity: Optional[tuple] = None
    parent_identity: Optional[tuple] = None

    @classmethod
    def capture(cls, path, data=None):
        path = Path(path)
        try:
            parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        except FileNotFoundError:
            old, mode, identity, parent_identity = None, None, None, None
        else:
            try:
                old, mode, identity = _read_at(parent, path.name)
                info = os.fstat(parent)
                parent_identity = (info.st_dev, info.st_ino)
            finally:
                os.close(parent)
        return cls(path, old if data is None else data, old, mode, identity, parent_identity)

    def replacing(self, data):
        return PreparedWrite(self.path, data, self.expected, self.mode, self.identity, self.parent_identity)


class PreparationInterrupted(KeyboardInterrupt):
    def __init__(self, signum):
        self.signum = signum
        super().__init__('Preparation interrupted by ' + signal.Signals(signum).name)


def _failure_exit_code(code):
    return code if isinstance(code, int) and 1 <= code <= 255 else 2


class _InvocationContext:
    """One invocation's mutable report; errors receive independent snapshots."""
    def __init__(self, operation='preparation'):
        self.operation = operation
        self.interruption_phase = None
        self.phase = 'setup'
        self.failed_phase = None
        self.settlement_outcome = None
        self.settlement_durability = None
        self.publication_state = 'not-started'
        self.sync_status = 'not-started'
        self.sync_phase = None
        self.sync_steps = {}

    def failed(self, error, phase=None):
        interruption = error if isinstance(error, (KeyboardInterrupt, SystemExit)) else getattr(error, 'interruption', None)
        if interruption is not None and self.interruption_phase is None:
            self.interruption_phase = getattr(error, 'interruption_phase', None) or phase or self.phase
        if isinstance(error, (KeyboardInterrupt, SystemExit)) or (
                isinstance(error, PreparationError) and error.failed_phase is None
                and isinstance(error.original, (KeyboardInterrupt, SystemExit))):
            return
        if self.failed_phase is None:
            self.failed_phase = getattr(error, 'failed_phase', None) or phase or self.phase

    def snapshot(self):
        return dict(operation=self.operation, interruption_phase=self.interruption_phase,
                    settlement_outcome=self.settlement_outcome,
                    settlement_durability=self.settlement_durability,
                    publication_state=self.publication_state, sync_status=self.sync_status,
                    failed_phase=self.failed_phase, phase=self.phase,
                    sync_phase=self.sync_phase, sync_steps=dict(self.sync_steps))

    def sync(self, status, phase=None):
        if phase is not None:
            self.sync_phase = phase
        self.sync_status = status
        if self.sync_phase is not None:
            self.sync_steps[self.sync_phase] = status


def _context_field(name):
    return property(lambda owner: getattr(owner._context, name),
                    lambda owner, value: setattr(owner._context, name, value))


class _ReportingOwner:
    phase = _context_field('phase')
    settlement_outcome = _context_field('settlement_outcome')
    settlement_durability = _context_field('settlement_durability')
    publication_state = _context_field('publication_state')
    sync_status = _context_field('sync_status')

    def failure_context(self):
        return self._context.snapshot()


class PreparationError(Exception):
    """Original outcome and settlement failures remain independent."""
    def __init__(self, original, errors, journal, interruption=None, *, settlement_outcome=None,
                 settlement_durability=None, publication_state=None, sync_status=None,
                 failed_phase=None, phase=None, sync_phase=None, sync_steps=None,
                 operation=None, interruption_phase=None):
        self.original, self.errors, self.journal = original, list(errors), journal
        self.operation, self.interruption_phase = operation, interruption_phase
        self.interruption = interruption
        self.settlement_outcome = settlement_outcome
        self.settlement_durability = settlement_durability
        self.publication_state, self.sync_status = publication_state, sync_status
        self.failed_phase, self.phase = failed_phase, phase
        self.sync_phase, self.sync_steps = sync_phase, dict(sync_steps or {})
        if self.interruption is None and isinstance(original, (KeyboardInterrupt, SystemExit)):
            self.interruption = original
        if isinstance(self.interruption, SystemExit):
            self.exit_code = _failure_exit_code(self.interruption.code)
        else:
            self.exit_code = 128 + getattr(self.interruption, 'signum', signal.SIGINT) if self.interruption else 2
        if operation == 'verification':
            message = 'Verification failed: ' + repr(original)
        elif settlement_outcome is not None:
            label = (failed_phase + ' failure' if failed_phase else
                     'interrupted' if isinstance(original, (KeyboardInterrupt, SystemExit)) else
                     'original failure' if settlement_outcome == 'rolled-back' else
                     'post-publication failure' if publication_state == 'published' else 'publication failure')
            message = 'Preparation ' + settlement_outcome + '; ' + label + ': ' + repr(original)
        elif publication_state == 'not-started':
            message = 'Activation did not start; original failure: ' + repr(original)
        else:
            message = 'Preparation failed: ' + repr(original)
        if errors:
            message += '; diagnostics: ' + '; '.join(map(str, errors))
        # Process-only failures, such as signal handler setup, have no on-disk evidence.
        if journal is not None:
            message += '; evidence ' + str(journal)
        if failed_phase is not None:
            message += '; failed operation ' + failed_phase
        if interruption_phase is not None:
            message += '; interrupted during ' + interruption_phase
        # Read-only verification never publishes or synchronizes.
        if operation != 'verification':
            if publication_state is not None:
                message += '; publication ' + publication_state
            if sync_status is not None:
                message += '; synchronization ' + sync_status + (' (' + sync_phase + ')' if sync_phase else '')
            if publication_state == 'blocked':
                message += '; export remains blocked; preserve retained evidence before you repair or replace it'
        if settlement_durability == 'unconfirmed':
            message += '; power-loss persistence is not certified'
        super().__init__(message + ('; ' + str(self.interruption) if self.interruption else ''))


def _read_state(path):
    if path.is_symlink():
        raise ValueError('Preparation destination is a symlink: ' + str(path))
    try:
        mode = path.stat().st_mode
    except FileNotFoundError:
        return None, None
    if not stat.S_ISREG(mode):
        raise ValueError('Preparation destination is not a regular file: ' + str(path))
    return path.read_bytes(), stat.S_IMODE(mode)


def _sha(data):
    return hashlib.sha256(data).hexdigest() if data is not None else None


def _as_write(item):
    return item if isinstance(item, PreparedWrite) else PreparedWrite.capture(*item)


def _normalize_write(root, item):
    value = _as_write(item)
    if value.path.is_symlink():
        raise ValueError('Preparation destination is a symlink: ' + str(value.path))
    path = Path(os.path.abspath(value.path))
    path.relative_to(root)
    if not isinstance(value.data, bytes):
        raise ValueError('Preparation output must contain bytes: ' + str(path))
    return PreparedWrite(path, value.data, value.expected, value.mode, value.identity, value.parent_identity)


def bundle_manifest(inputs):
    values = [_as_write(item) for item in inputs]
    return {'compileWith': 'Scripts/BenchmarkFixtureRoot.swift', 'files': {
        'Scripts/' + value.path.name: {
            'previousSHA256': _sha(value.expected), 'workloadSHA256': _sha(value.data)}
        for value in values}}


def _persist_at(directory, name, data, mode):
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=directory)
    with os.fdopen(fd, 'wb') as file:
        file.write(data)
        file.flush()
        os.fchmod(file.fileno(), mode)
        os.fsync(file.fileno())


def _recipe(value):
    # Original input hashes belong to the immutable first-preparation receipt.
    # A reuse attempt has its own current-input record.
    provenance = {'files', 'workloadBundle', 'inputSHA256', 'instrumentedSHA256',
                  'preparedOutputs', 'preparedModes', 'preparationFormat', 'recipeVersion', 'history'}
    return {key: item for key, item in value.items() if key not in provenance}


# macOS descriptor-relative rename operations. No compare/replace fallback: the
# displaced inode, including later writes through an open descriptor, is history.
RENAME_SWAP = 2
RENAME_EXCL = 4


def _bind_rename():
    try:
        function = ctypes.CDLL(None, use_errno=True).renameatx_np
    except AttributeError:
        return None
    function.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    function.restype = ctypes.c_int
    return function


_RENAME_AT = _bind_rename()


def _rename_at(source_fd, source, destination_fd, destination, flags):
    if _RENAME_AT is None:
        raise OSError(errno.ENOTSUP, 'Atomic preparation requires macOS renameatx_np')
    if _RENAME_AT(source_fd, os.fsencode(source), destination_fd, os.fsencode(destination), flags):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number), str(destination))


class _Signals(_ReportingOwner):
    """Collect during settlement; repeated signals cannot skip recovery."""
    def __init__(self, context=None):
        self._context = context or _InvocationContext()
        self.first = None
        self.signal_phase = None
        self.previous = {}

    def remember(self, error, phase=None):
        interruption = error.interruption if isinstance(error, PreparationError) else error
        if self.first is None and isinstance(interruption, (KeyboardInterrupt, SystemExit)):
            self.first = interruption
            self.signal_phase = getattr(error, 'interruption_phase', None) or phase or self.phase
            self._context.interruption_phase = self.signal_phase
        self._context.failed(error, phase or (self.signal_phase if error is self.first else None))

    def collect(self, signum, _frame):
        if self.first is None:
            self.first = PreparationInterrupted(signum)
            self.signal_phase = self.phase
            self._context.interruption_phase = self.signal_phase

    def check(self):
        if self.first is not None:
            raise self.first

    def _restore_handlers(self, record):
        for _ in range(2):
            if not self.previous:
                return
            for signum, handler in tuple(self.previous.items()):
                try:
                    signal.signal(signum, handler)
                except BaseException as error:
                    record(('handler restoration', signum), error)
                else:
                    del self.previous[signum]
        # A setter can raise after changing the handler. Check only the saved
        # handlers for which neither attempt returned successfully.
        for signum, handler in tuple(self.previous.items()):
            try:
                if signal.getsignal(signum) != handler:
                    raise RuntimeError('Could not restore ' + signal.Signals(signum).name + ' handler')
            except BaseException as error:
                if isinstance(error, (KeyboardInterrupt, SystemExit)):
                    record(('handler verification', signum), error)
                    error = RuntimeError('Could not verify ' + signal.Signals(signum).name + ' handler')
                record(('handler verification', signum), error)
            else:
                del self.previous[signum]

    def _change_handlers(self, install):
        if threading.current_thread() is not threading.main_thread():
            return
        phase = 'signal handler installation' if install else 'signal handler restoration'
        signums = {signal.SIGINT, signal.SIGTERM}
        old_mask, errors = None, {}

        def record(operation, error):
            errors.setdefault((operation, type(error), repr(error)), error)
            self.remember(error, phase=phase)

        try:
            # Capture before mutation, including a blocking call that may raise.
            old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, [])
            signal.pthread_sigmask(signal.SIG_BLOCK, signums)
            if install:
                previous = {signum: signal.getsignal(signum) for signum in (signal.SIGINT, signal.SIGTERM)}
                # A handler installed outside Python reads as None and cannot be restored.
                foreign = [signal.Signals(signum).name for signum, handler in previous.items() if handler is None]
                if foreign:
                    raise RuntimeError('Signal handlers not installed from Python cannot be restored: '
                                       + ', '.join(foreign) + '; preparation not started')
                self.previous.update(previous)
                for signum in self.previous:
                    signal.signal(signum, self.collect)
        except BaseException as error:
            record('transition', error)
        finally:
            restore_handlers = not install or bool(errors)
            if restore_handlers:
                self._restore_handlers(record)
            if old_mask is not None:
                try:
                    signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
                except BaseException as error:
                    record('mask restoration', error)
                    if not restore_handlers:
                        # Unmasking can raise after changing the mask. Block again
                        # while undoing the just-installed handlers.
                        try:
                            signal.pthread_sigmask(signal.SIG_BLOCK, signums)
                        except BaseException as blocking_error:
                            record('mask block before unwind', blocking_error)
                        self._restore_handlers(record)
                    try:
                        signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
                    except BaseException as retry_error:
                        record('mask restoration', retry_error)
                        try:
                            restored = signal.pthread_sigmask(signal.SIG_BLOCK, []) == old_mask
                        except BaseException as inspection_error:
                            record('mask verification', inspection_error)
                            restored = False
                        if not restored:
                            record('mask verification', RuntimeError('Could not verify the restored signal mask'))
        if errors:
            self.phase = phase
            faults = [error for error in errors.values() if not isinstance(error, (KeyboardInterrupt, SystemExit))]
            if not faults:
                raise next(iter(errors.values()))
            raise _extend_failure(faults[0], faults[1:], None, self.first,
                                  **self.failure_context()) from faults[0]

    def __enter__(self):
        self._change_handlers(True)
        return self

    def __exit__(self, *_):
        self._change_handlers(False)



def _read_at(directory, name):
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    except FileNotFoundError:
        return None, None, None
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError('Preparation destination is not a regular file: ' + name)
        with os.fdopen(fd, 'rb', closefd=False) as file:
            data = file.read()
        return data, stat.S_IMODE(info.st_mode), (info.st_dev, info.st_ino)
    finally:
        os.close(fd)


class _Directories(_ReportingOwner):
    def __init__(self, root, context=None):
        self._context = context or _InvocationContext()
        self.root = root
        self.handles = {'.': os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)}
        self.created = []

    def open(self, relative, create=False):
        relative = Path(relative)
        if str(relative) in self.handles:
            return self.handles[str(relative)]
        parent = self.open(relative.parent, create)
        if create:
            try:
                os.mkdir(relative.name, dir_fd=parent)
                self.created.append(relative)
                os.fsync(parent)
            except FileExistsError:
                pass
        fd = os.open(relative.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        self.handles[str(relative)] = fd
        return fd

    def attached(self, relative):
        # Resolve only through held descriptors, never through a replacement parent.
        for path in [Path('.'), *reversed(Path(relative).parents), Path(relative)]:
            if str(path) == '.':
                info = os.stat(self.root, follow_symlinks=False)
            else:
                info = os.stat(path.name, dir_fd=self.open(path.parent), follow_symlinks=False)
            held = os.fstat(self.open(path))
            if (info.st_dev, info.st_ino) != (held.st_dev, held.st_ino):
                raise ValueError('Preparation parent changed: ' + str(path))

    def close(self):
        descriptors = list(self.handles.values())
        self.handles.clear()
        errors = []
        for descriptor in reversed(descriptors):
            try:
                os.close(descriptor)
            except BaseException as error:
                errors.append(error)
        return errors


def _preflight(directory):
    # Only disposable capability probes are removed, never displaced user files.
    names = ['.atomic-probe-' + uuid.uuid4().hex for _ in range(2)]
    try:
        for name in names:
            fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
            os.close(fd)
        _rename_at(directory, names[0], directory, names[1], RENAME_SWAP)
        try:
            _rename_at(directory, names[0], directory, names[1], RENAME_EXCL)
        except FileExistsError:
            pass
        else:
            raise OSError(errno.ENOTSUP, 'Exclusive rename did not refuse overwrite')
    finally:
        for name in names:
            try:
                os.unlink(name, dir_fd=directory)
            except FileNotFoundError:
                pass


def _append_event(fd, event):
    data = (json.dumps(event, sort_keys=True) + '\n').encode()
    with os.fdopen(os.dup(fd), 'ab') as output:
        output.write(data)
        output.flush()
        os.fsync(output.fileno())


def _retain_created_directories(directories, history):
    # Live directory names may now belong to an editor. Do not remove or move
    # them, even after an identity check. Whole-export retirement owns cleanup.
    return [str(path) for path in directories.created
            if path != history and history not in path.parents and path not in history.parents]


def _paths(root, name):
    if not re.fullmatch(r'[a-z][a-z0-9-]*', name):
        raise ValueError('Invalid preparation name')
    prefix = _PREPARATION_PREFIX + name
    return root / (prefix + '-preparation.json'), root / (prefix + '-attempts')


def _extend_failure(original, errors, journal, interruption=None, *, settlement_outcome=None,
                    settlement_durability=None, publication_state=None, sync_status=None,
                    failed_phase=None, phase=None, sync_phase=None, sync_steps=None,
                    operation=None, interruption_phase=None):
    """Extend diagnostics without nesting away the original operation outcome."""
    if isinstance(original, PreparationError):
        interruption = interruption or original.interruption
        operation = operation or original.operation
        interruption_phase = interruption_phase or original.interruption_phase
        settlement_outcome = settlement_outcome or original.settlement_outcome
        settlement_durability = settlement_durability or original.settlement_durability
        publication_state = publication_state or original.publication_state
        sync_status = sync_status or original.sync_status
        failed_phase = original.failed_phase or failed_phase
        phase = phase or original.phase
        sync_phase = sync_phase or original.sync_phase
        sync_steps = {**original.sync_steps, **(sync_steps or {})}
        previous, original = original.errors, original.original
    else:
        previous = []
    if interruption is None:
        interruption = next((error for error in [original, *errors]
                             if isinstance(error, (KeyboardInterrupt, SystemExit))), None)
    if original is None:
        # The first error becomes the primary failure; do not repeat it as a diagnostic.
        original, errors = errors[0], errors[1:]
    descriptions = [repr(error) if isinstance(error, BaseException) else str(error) for error in errors]
    return PreparationError(original, [*previous, *descriptions], journal, interruption,
                            settlement_outcome=settlement_outcome, settlement_durability=settlement_durability,
                            publication_state=publication_state, sync_status=sync_status,
                            failed_phase=failed_phase, phase=phase, sync_phase=sync_phase, sync_steps=sync_steps,
                            operation=operation, interruption_phase=interruption_phase)


def _open_lock(directory, shared):
    if not shared:
        return os.open(_LOCK_NAME, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=directory)
    try:
        return os.open(_LOCK_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    except FileNotFoundError:
        if os.fstat(directory).st_uid != os.geteuid():
            raise PermissionError(errno.EACCES, 'Only the export owner may create a missing private preparation lock')
        try:
            return os.open(_LOCK_NAME, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_NONBLOCK,
                           0o600, dir_fd=directory)
        except FileExistsError:
            return os.open(_LOCK_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)


@dataclass(frozen=True)
class _CoordinationSnapshot:
    data: bytes
    value: Optional[dict]


def _coordination_snapshot(descriptor):
    data = os.pread(descriptor, 65537, 0)
    if not data:
        return _CoordinationSnapshot(data, None)
    try:
        value = json.loads(data)
    except (ValueError, UnicodeError) as error:
        raise ValueError('Incomplete preparation; invalid coordination state') from error
    if (len(data) > 65536 or not isinstance(value, dict) or type(value.get('format')) is not int
            or value['format'] not in (1, 2, 3) or value.get('state') not in ('active', 'settled')
            or not isinstance(value.get('history'), str)):
        raise ValueError('Incomplete preparation; unsupported coordination state')
    if value['format'] in (2, 3):
        history = Path(value['history'])
        if (len(history.parts) != 2 or history.parts[0] != '.trace-benchmark-history'
                or re.fullmatch(r'[a-f0-9]{32}', history.parts[1]) is None):
            raise ValueError('Incomplete preparation; invalid completion proof history')
        if value['state'] == 'settled':
            proof = value.get('proof')
            if value.get('outcome') not in ('committed', 'rolled-back') or not isinstance(proof, dict):
                raise ValueError('Incomplete preparation; missing completion proof')
            labels = ['journal', 'guard'] if value['format'] == 2 else ['journal', 'guard', 'seal']
            for name in labels:
                item = proof.get(name)
                if (not isinstance(item, dict) or not isinstance(item.get('sha256'), str)
                        or re.fullmatch(r'[a-f0-9]{64}', item['sha256']) is None):
                    raise ValueError('Incomplete preparation; invalid completion proof ' + name)
                if value['format'] == 2:
                    identity = item.get('identity')
                    if (not isinstance(identity, list) or len(identity) != 2
                            or any(type(x) is not int or x < 0 for x in identity)):
                        raise ValueError('Incomplete preparation; invalid legacy completion identity ' + name)
                elif set(item) != {'sha256'}:
                    raise ValueError('Incomplete preparation; unsupported portable completion proof ' + name)
    return _CoordinationSnapshot(data, value)


def _coordination_state(descriptor):
    return _coordination_snapshot(descriptor).value


def _legacy_finished_event(directory, outcome):
    # Only legacy identity mismatch needs audit evidence. New proofs use a seal.
    fd = os.open('events.jsonl', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError('Legacy completion event is not a regular file')
        start = max(0, info.st_size - 65536)
        tail = os.pread(fd, 65536, start)
        if not tail.endswith(b'\n'):
            return False
        body = tail[:-1]; split = body.rfind(b'\n')
        if start and split < 0:
            return False
        try:
            event = json.loads(body[split + 1:])
        except (ValueError, UnicodeError):
            return False
        after = os.fstat(fd)
        attached = os.stat('events.jsonl', dir_fd=directory, follow_symlinks=False)
        key = lambda x: (x.st_dev, x.st_ino, x.st_size, x.st_mtime_ns)
        return key(info) == key(after) == key(attached) and event == {'settled': outcome}
    finally:
        os.close(fd)


def _seal_value(value):
    return {'format': 1, 'history': value['history'], 'outcome': value['outcome'],
            'journalSHA256': value['proof']['journal']['sha256'],
            'guardSHA256': value['proof']['guard']['sha256']}


def _verify_coordination_proof(directories, value):
    if value is None or value['format'] == 1:
        return
    history = Path(value['history'])
    descriptor = directories.open(history)
    directories.attached(history)
    contents = {}; identities_match = True
    for label, name in [('journal', _SETTLED_JOURNAL_NAME), ('guard', _SETTLED_GUARD_NAME)]:
        data, _, identity = _read_at(descriptor, name)
        expected = value['proof'][label]
        if _sha(data) != expected['sha256']:
            raise ValueError('Incomplete preparation; completion proof changed: ' + str(directories.root/history/name))
        if value['format'] == 2:
            identities_match &= identity == tuple(expected['identity'])
        contents[label] = json.loads(data)
    guard, journal = contents['guard'], contents['journal']
    if (not isinstance(guard, dict) or guard.get('format') != 1 or guard.get('history') != value['history']
            or guard.get('journalSHA256') != value['proof']['journal']['sha256']
            or not isinstance(journal, dict) or journal.get('format') != 3 or journal.get('history') != value['history']):
        raise ValueError('Incomplete preparation; completion proof does not bind this transaction')
    if value['format'] == 3:
        data, _, _ = _read_at(descriptor, _COMPLETION_SEAL_NAME)
        if _sha(data) != value['proof']['seal']['sha256'] or json.loads(data) != _seal_value(value):
            raise ValueError('Incomplete preparation; completion seal proof is missing or changed: ' + str(directories.root/history/_COMPLETION_SEAL_NAME))
    elif not identities_match:
        try:
            finished = _legacy_finished_event(descriptor, value['outcome'])
        except (OSError, ValueError) as error:
            raise ValueError('Incomplete legacy completion evidence; use a fresh export: ' + str(directories.root/history)) from error
        if not finished:
            raise ValueError('Incomplete legacy completion evidence after filesystem identity change; use a fresh export: ' + str(directories.root/history))
    directories.attached(history)


def _require_idle_coordination(descriptor, root, *, snapshot=None):
    try:
        value = (snapshot or _coordination_snapshot(descriptor)).value
    except ValueError as error:
        raise ValueError(str(error) + '; coordination ' + str(root/_LOCK_NAME)
                         + '; repair or replace the export using retained transaction history') from error
    if value is not None and value['state'] != 'settled':
        raise ValueError('Incomplete preparation; active coordination state in ' + str(root/_LOCK_NAME)
                         + '; retained transaction ' + value['history'])
    # Logical verification does not flush or certify physical persistence.
    return value


class _CoordinationWriteError(OSError):
    def __init__(self, original, published, phase="write"):
        self.original, self.published, self.phase = original, published, phase
        super().__init__(*original.args)


def _write_coordination_bytes(descriptor, data):
    published = False
    phase = 'write'
    try:
        offset = 0
        while offset < len(data):
            written = os.pwrite(descriptor, data[offset:], offset)
            if not written:
                raise OSError(errno.EIO, 'Could not write preparation coordination state')
            offset += written
        phase = 'truncate'
        os.ftruncate(descriptor, len(data))
        published = True
        phase = 'sync'
        os.fsync(descriptor)
    except OSError as error:
        if not published:
            try:
                published = os.pread(descriptor, len(data) + 1, 0) == data
            except OSError:
                pass
        raise _CoordinationWriteError(error, published, phase) from error


def _write_coordination(descriptor, value):
    _write_coordination_bytes(descriptor, (json.dumps(value, sort_keys=True) + '\n').encode())


def _persist_completion_seal_at(directory, name, data, mode):
    fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=directory)
    try:
        _write_coordination_bytes(fd, data)
    finally:
        os.close(fd)


def _lock_attached(directories):
    directories.attached(Path('.'))
    actual = os.stat(_LOCK_NAME, dir_fd=directories.open('.'), follow_symlinks=False)
    expected = os.fstat(directories.lock_fd)
    if not stat.S_ISREG(actual.st_mode) or (actual.st_dev, actual.st_ino) != (expected.st_dev, expected.st_ino):
        raise ValueError('Preparation coordination ownership changed: ' + str(directories.root/_LOCK_NAME))


@contextmanager
def _locked_directories(root, *, shared=False, context=None):
    context = context or _InvocationContext('verification' if shared else 'preparation')
    context.phase = 'initial verification'
    directories = _Directories(root, context)
    lock, original = None, None
    try:
        try:
            lock = _open_lock(directories.open('.'), shared)
        except PermissionError as error:
            raise PermissionError(error.errno,
                'Private preparation lock is unavailable: ' + str(error) + '; check export permissions and ownership (same user)',
                str(root / _LOCK_NAME)) from error
        if not stat.S_ISREG(os.fstat(lock).st_mode):
            raise ValueError('Preparation lock is not a regular file')
        fcntl.flock(lock, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
        directories.lock_fd = lock
        _require_complete(root)
        try:
            snapshot = _coordination_snapshot(lock)
        except ValueError as error:
            raise ValueError(str(error) + '; coordination ' + str(root/_LOCK_NAME)
                             + '; preserve retained history or use a fresh export') from error
        value = _require_idle_coordination(lock, root, snapshot=snapshot)
        _verify_coordination_proof(directories, value)
        directories.previous_coordination_bytes = snapshot.data
        directories.previous_coordination_state = snapshot.value
        _lock_attached(directories)
        if os.pread(lock, 65537, 0) != snapshot.data:
            raise ValueError('Coordination state changed during initial verification: ' + str(root/_LOCK_NAME))
        # Initial verification is complete; later failures belong to the caller's work.
        context.phase = 'verification' if shared else 'preparation setup'
        yield directories
    except BaseException as error:
        original = error
        context.failed(error)
        raise
    finally:
        errors = []
        if lock is not None:
            try:
                os.close(lock)
            except BaseException as error:
                errors.append(error)
        errors.extend(directories.close())
        if errors:
            context.phase = 'directory descriptor cleanup'
            # Label the cleanup faults themselves: an earlier real failure keeps
            # its first-wins label, and an interruption never claims one.
            for error in errors:
                context.failed(error)
            evidence = (original.journal if isinstance(original, PreparationError) else None) or root / _LOCK_NAME
            raise _extend_failure(original, errors, evidence,
                                  **context.snapshot()) from original


def _require_complete(root):
    for name in [_PENDING_NAME, _GUARD_NAME]:
        marker = root / name
        if marker.exists() or marker.is_symlink():
            raise ValueError('Incomplete preparation; repair or replace the export using ' + str(marker))


def commit_preparation(root, outputs, bundle, receipt, *, name, requires_manifest=False,
                       report_settled_interruption=False):
    """Retain displaced versions and optionally report settlement on teardown interruption."""
    signals = _Signals()
    failure = None
    entered = False
    try:
        with signals:
            entered = True
            try:
                result = _commit_preparation(root, outputs, bundle, receipt, name=name, signals=signals,
                                             requires_manifest=requires_manifest)
                signals.check()
            except BaseException as error:
                failure = error
                signals.remember(error)
                raise
    except BaseException as error:
        if error is not failure:
            signals.phase = 'signal handler restoration' if entered else 'signal handler installation'
            signals.remember(error)
            if not entered:
                if isinstance(error, (KeyboardInterrupt, SystemExit)):
                    raise signals.first
                raise
            if isinstance(error, (KeyboardInterrupt, SystemExit)):
                if failure is None and signals.first is error:
                    # An interruption delivered to a restored caller handler is
                    # distinct from a signal the preparation collector observed.
                    if report_settled_interruption and signals.settlement_outcome is not None:
                        raise _extend_failure(error, [], Path(root) / _LOCK_NAME, signals.first,
                                              **signals.failure_context()) from error
                    raise
            else:
                body = failure.original if isinstance(failure, PreparationError) else failure
                interruption_only = isinstance(body, (KeyboardInterrupt, SystemExit)) and (
                    not isinstance(failure, PreparationError) or failure.failed_phase is None)
                evidence = failure.journal if isinstance(failure, PreparationError) else None
                if evidence is None and signals.settlement_outcome is not None:
                    evidence = Path(root) / _LOCK_NAME
                if failure is None or interruption_only:
                    diagnostics = failure.errors if isinstance(failure, PreparationError) else []
                    raise _extend_failure(error, diagnostics, evidence, signals.first,
                                          **signals.failure_context()) from error
                diagnostics = [error.original, *error.errors] if isinstance(error, PreparationError) else [error]
                evidence = evidence if isinstance(failure, PreparationError) else Path(root) / _LOCK_NAME
                raise _extend_failure(failure, diagnostics, evidence, signals.first,
                                      **signals.failure_context()) from error
    # A collector may run between the body check and __exit__. Teardown must
    # finish before selecting the outcome, on failure as well as success.
    if signals.first is not None:
        if isinstance(failure, PreparationError):
            raise _extend_failure(failure, [], failure.journal, signals.first,
                                  **signals.failure_context()) from failure
        if signals.settlement_outcome is not None or (failure is not None and failure is not signals.first):
            raise PreparationError(failure if failure is not None else signals.first, [],
                                   Path(root) / _LOCK_NAME, signals.first,
                                   **signals.failure_context()) from failure
        raise signals.first
    if failure is not None:
        raise failure
    return result


def _commit_preparation(root, outputs, bundle, receipt, *, name, signals, requires_manifest=False):
    declared_root = Path(os.path.abspath(root))
    root = declared_root.resolve(strict=True)
    _paths(root, name)
    with _locked_directories(root, context=signals._context) as directories:
        return _Preparation(root, declared_root, directories, signals, name, requires_manifest).run(outputs, bundle, receipt)


class _Preparation(_ReportingOwner):
    """One invocation owns its staged files, journal identity and execution records."""
    def __init__(self, root, declared_root, directories, signals, name, requires_manifest=False):
        self._context = signals._context
        assert self._context is directories._context
        self.phase = 'preparation setup'
        self.root, self.declared_root = root, declared_root
        self.directories, self.signals, self.name = directories, signals, name
        self.root_fd = directories.open('.')
        self.journal = root / _PENDING_NAME
        self.receipt_path, self.attempts_path = _paths(root, name)
        self.history = Path('.trace-benchmark-history') / uuid.uuid4().hex
        self.records, self.attempted, self.conflicts = [], [], []
        self.event_fd = None
        self.publication_attempted = False
        self.published = False
        self.journal_identity = None
        self.requires_manifest = requires_manifest
        self.activation_attempted = False
        self.journal_claimed = False
        self.rollback_evidence_errors = []
        self.phase = 'staging'

    def recovery_evidence(self):
        return ('phase ' + self.phase + '; coordination ' + str(self.root/_LOCK_NAME)
                + '; retained journal candidates (staged, public, claimed): '
                + str(self.root/self.history/_PRIVATE_JOURNAL_NAME) + ', ' + str(self.journal)
                + ', ' + str(self.root/self.history/_SETTLED_JOURNAL_NAME)
                + '; seal candidates ' + str(self.root/self.history/_COMPLETION_SEAL_CANDIDATE)
                + ' and ' + str(self.root/self.history/_COMPLETION_SEAL_NAME))

    def active_value(self):
        return {'format': 3, 'state': 'active', 'history': self.history.as_posix()}

    def coordinate(self, state):
        _lock_attached(self.directories)
        if state == 'active':
            value = self.active_value()
        else:
            if _coordination_state(self.directories.lock_fd) != self.active_value():
                raise ValueError('Preparation coordination ownership changed: ' + str(self.root/_LOCK_NAME))
            value = dict(self.active_value(), state='settled', outcome=self.settlement_outcome,
                         proof=self.completion_proof)
        _write_coordination(self.directories.lock_fd, value)
        return value

    def record_outcome(self, outcome, durability='unconfirmed'):
        self.settlement_outcome = outcome
        self.settlement_durability = durability  # Compatibility metadata, never a power-loss certificate.

    def record_publication(self, value):
        self.publication_state = value

    def record_sync(self, value, phase=None):
        self._context.sync(value, phase)

    def completed(self, outcome):
        self.record_outcome(outcome)
        self.record_sync('not-started', 'completion record')
        try:
            value = self.coordinate('settled')
        except _CoordinationWriteError as error:
            if error.phase == 'sync':
                self.record_sync('failed')
            raise
        self.record_sync('completed')
        return value

    def run(self, outputs, bundle, receipt):
        original = None
        try:
            self.execute(outputs, bundle, receipt)
            return self.manifest
        except BaseException as error:
            original = error
            raise
        finally:
            event_fd, self.event_fd = self.event_fd, None
            if event_fd is not None:
                try:
                    os.close(event_fd)
                except BaseException as error:
                    self.phase = 'event descriptor cleanup'
                    self.signals.remember(error)
                    raise _extend_failure(original, [error], self.recovery_evidence(), self.signals.first,
                                          **self.failure_context()) from original

    def execute(self, outputs, bundle, receipt):
        try:
            self.phase = 'planning'
            self.plan(outputs, bundle, receipt)
            self.phase = 'preflight'
            self.preflight()
            self.phase = 'staging'
            self.stage()
            self.phase = 'activation'
            self.publish()
            self.phase = 'installation'
            self.install()
            self.phase = 'validation'
            self.validate()
        except BaseException as original:
            self.original_failure_description = repr(original)
            self.signals.remember(original)
            errors = self.rollback()
            if errors or isinstance(original, PreparationError) or (self.signals.first is not None and not isinstance(original, (KeyboardInterrupt, SystemExit))):
                raise _extend_failure(original, errors, self.recovery_evidence(), self.signals.first,
                                      **self.failure_context()) from original
            raise
        try:
            self.settle('committed')
        except BaseException as error:
            self.signals.remember(error)
            detail = 'Operation failed during ' + (self._context.failed_phase or self.phase)
            raise _extend_failure(error, [detail], self.recovery_evidence(), self.signals.first,
                                  **self.failure_context()) from error

    def normalized(self, item):
        value = _as_write(item)
        path = Path(os.path.abspath(value.path))
        if self.declared_root != self.root and path.is_relative_to(self.declared_root):
            value = PreparedWrite(self.root / path.relative_to(self.declared_root), value.data,
                                  value.expected, value.mode, value.identity, value.parent_identity)
        return _normalize_write(self.root, value)

    def plan(self, outputs, bundle, receipt):
        _require_complete(self.root)
        self.writes = [self.normalized(item) for item in [*outputs, *bundle]]
        if len({value.path for value in self.writes}) != len(self.writes):
            raise ValueError('Duplicate preparation destination')
        for value in self.writes:
            if _read_state(value.path) != (value.expected, value.mode):
                raise ValueError('Preparation input changed before staging: ' + str(value.path.relative_to(self.root)))
        self.prepared = {value.path.relative_to(self.root).as_posix(): _sha(value.data) for value in self.writes}
        self.output_modes = {value.path: value.mode for value in self.writes if value.mode is not None}
        self.receipt_input = PreparedWrite.capture(self.receipt_path)
        self.reused = self.receipt_input.expected is not None
        if self.requires_manifest and not self.reused:
            raise ValueError('Instrumented inputs require the original preparation manifest; use a fresh export')
        self.receipt_description = receipt
        if self.reused:
            # Reject conflicts before staging; unchanged outputs already supply
            # their actual modes. Stage reuses this manifest; install and validate
            # still check captured identities, live output bytes and actual modes.
            self.manifest_bytes = self.select_manifest(receipt, self.prepared, self.prepared_modes())
        self.attempt_input = PreparedWrite.capture(self.attempts_path / (self.history.name + '.json'), b'')
        self.changes = [*self.writes, self.attempt_input]
        if not self.reused:
            self.changes.append(self.receipt_input.replacing(b''))

    def output_mode(self, value):
        return self.output_modes.get(value.path, value.mode if value.mode is not None else 0o644)

    def prepared_modes(self):
        return {value.path.relative_to(self.root).as_posix(): self.output_mode(value) for value in self.writes}

    def select_manifest(self, receipt, prepared, modes):
        if not self.reused:
            self.manifest = dict(receipt, preparationFormat=3, recipeVersion=3,
                                 preparedOutputs=prepared, preparedModes=modes,
                                 history='Retained until the complete export is explicitly retired')
            return (json.dumps(self.manifest, indent=2) + '\n').encode()
        self.manifest = json.loads(self.receipt_input.expected)
        if not isinstance(self.manifest, dict) or self.manifest.get('preparationFormat') != 3 or self.manifest.get('recipeVersion') != 3:
            raise ValueError('Unverifiable preparation receipt; use a fresh export')
        if _recipe(self.manifest) != _recipe(receipt) or self.manifest.get('preparedOutputs') != prepared or self.manifest.get('preparedModes') != modes:
            raise ValueError('Conflicting preparation recipe; use a fresh export')
        if any(value.expected != value.data for value in self.writes):
            raise ValueError('Prepared output changed; use a fresh export')
        return self.receipt_input.expected

    def preflight(self):
        for value in self.changes:
            parent = value.path.relative_to(self.root).parent
            while True:
                try:
                    descriptor = self.directories.open(parent)
                    break
                except FileNotFoundError:
                    parent = parent.parent
            self.directories.attached(parent)
            if os.fstat(descriptor).st_dev != os.fstat(self.root_fd).st_dev:
                raise OSError(errno.EXDEV, 'Preparation destinations must share the export volume')
        _preflight(self.root_fd)
        self.signals.check()

    def stage_write(self, index, value):
        self.signals.check()
        if value.expected == value.data:
            self.output_modes[value.path] = value.mode
            return
        candidate, backup = str(index) + '.candidate', str(index) + '.input'
        _persist_at(self.history_fd, candidate, value.data, self.output_mode(value))
        info = os.stat(candidate, dir_fd=self.history_fd, follow_symlinks=False)
        actual_mode = stat.S_IMODE(info.st_mode)
        record = {'path': value.path.relative_to(self.root).as_posix(), 'existed': value.expected is not None,
            'inputIdentity': value.identity, 'parentIdentity': value.parent_identity,
            'inputMode': value.mode, 'outputMode': actual_mode,
            'backup': (self.history/backup).as_posix(), 'candidate': (self.history/candidate).as_posix(),
            'inputSHA256': _sha(value.expected), 'outputSHA256': _sha(value.data),
            'candidateIdentity': (info.st_dev, info.st_ino), 'rollbackCapture': str(index) + '.rollback'}
        # Own staged payloads before validation can reject them. No live output
        # has changed; retain their provenance with the transaction's history.
        self.records.append(record)
        if value.expected is not None and actual_mode != value.mode:
            rejection = ValueError('Cannot preserve existing file permissions on this export volume: ' + record['path'])
            retained = {key: value for key, value in record.items() if key not in ('backup', 'rollbackCapture')}
            details = {'phase': 'staging-rejected', 'reason': str(rejection), 'file': retained}
            partial = str(index) + '.rejected.partial'
            try:
                _persist_at(self.history_fd, partial,
                            (json.dumps(details, indent=2) + '\n').encode(), 0o600)
                _rename_at(self.history_fd, partial, self.history_fd, str(index) + '.rejected.json', RENAME_EXCL)
                os.fsync(self.history_fd)
            except BaseException as error:
                self.signals.remember(error)
                raise ValueError(str(rejection) + '; rejection metadata failed: ' + repr(error) +
                                 '; metadata locations ' + str(self.root/self.history/partial) + ' or ' +
                                 str(self.root/self.history/(str(index) + '.rejected.json')) +
                                 '; staged candidate retained at ' + str(self.root/self.history/candidate)) from error
            raise rejection
        self.output_modes[value.path] = actual_mode
        if value.expected is not None:
            _persist_at(self.history_fd, backup, value.expected, value.mode)

    def stage(self):
        self.history_fd = self.directories.open(self.history, create=True)
        for index, value in enumerate(self.writes):
            self.stage_write(index, value)
        # New-output permissions are observed, not assumed. The manifest and
        # attempt can only be constructed once payload staging supplies them.
        manifest_bytes = self.manifest_bytes if self.reused else self.select_manifest(
            self.receipt_description, self.prepared, self.prepared_modes())
        attempt = {'name': self.name, 'reused': self.reused, 'status': 'validated',
                   'history': self.history.as_posix(), 'recordedAt': datetime.now(timezone.utc).isoformat(),
                   'preparationManifestSHA256': _sha(manifest_bytes),
                   'inputs': {value.path.relative_to(self.root).as_posix(): {
                       'inputSHA256': _sha(value.expected), 'inputMode': value.mode,
                       'outputSHA256': _sha(value.data)} for value in self.writes}}
        metadata = [self.attempt_input.replacing((json.dumps(attempt, indent=2) + '\n').encode())]
        if not self.reused:
            metadata.append(self.receipt_input.replacing(manifest_bytes))
        else:
            self.output_modes[self.receipt_path] = self.receipt_input.mode
        self.changes = [*self.writes, *metadata]
        self.checks = [*self.changes, *([self.receipt_input] if self.reused else [])]
        for index, value in enumerate(metadata, start=len(self.writes)):
            self.stage_write(index, value)
        # Both dependencies are durable before pending state becomes visible.
        self.event_fd = os.open('events.jsonl', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.history_fd)
        os.fsync(self.event_fd)
        self.journal_bytes = (json.dumps({'format': 3, 'name': self.name, 'history': self.history.as_posix(),
                             'files': self.records}, indent=2) + '\n').encode()
        _persist_at(self.history_fd, _PRIVATE_JOURNAL_NAME, self.journal_bytes, 0o600)
        info = os.stat(_PRIVATE_JOURNAL_NAME, dir_fd=self.history_fd, follow_symlinks=False)
        self.journal_identity = (info.st_dev, info.st_ino)
        os.fsync(self.history_fd)

    def publish(self):
        self.phase = 'activation'
        self.activation_attempted = True
        self.record_publication('blocked')
        self.record_sync('not-started', 'activation')
        try:
            self.coordinate('active')
        except OSError as error:
            self.signals.remember(error)
            if isinstance(error, _CoordinationWriteError) and error.phase == 'sync':
                self.record_sync('failed')
            raise _extend_failure(error, ['No output installed; activation did not complete'],
                                  self.recovery_evidence(), self.signals.first) from error
        self.record_sync('completed')
        self.publication_attempted = True
        _rename_at(self.history_fd, _PRIVATE_JOURNAL_NAME, self.root_fd, self.journal.name, RENAME_EXCL)
        self.published = True
        self.phase = 'pending journal directory synchronization'
        self.record_sync('not-started', self.phase)
        try:
            os.fsync(self.root_fd)
        except OSError:
            self.record_sync('failed')
            raise
        self.record_sync('completed')
        self.signals.check()

    def owns_pending(self):
        try:
            info = os.stat(self.journal.name, dir_fd=self.root_fd, follow_symlinks=False)
        except FileNotFoundError:
            return False
        return (info.st_dev, info.st_ino) == self.journal_identity

    def install(self):
        for record in self.records:
            self.signals.check()
            path = Path(record['path']);parent = self.directories.open(path.parent, create=True)
            self.directories.attached(path.parent)
            info = os.fstat(parent)
            if record['parentIdentity'] is not None and (info.st_dev, info.st_ino) != tuple(record['parentIdentity']):
                raise ValueError('Preparation parent changed since capture: ' + record['path'])
            old, mode, identity = _read_at(parent, path.name)
            if identity != record['inputIdentity'] or (_sha(old), mode) != (record['inputSHA256'], record['inputMode']):
                raise ValueError('Preparation input changed before replacement: ' + record['path'])
            _append_event(self.event_fd, {'operation': 'install', 'path': record['path']})
            self.attempted.append(record)
            _rename_at(self.history_fd, Path(record['candidate']).name, parent, path.name,
                       RENAME_SWAP if record['existed'] else RENAME_EXCL)
            os.fsync(parent); os.fsync(self.history_fd)
            if record['existed']:
                displaced, mode, identity = _read_at(self.history_fd, Path(record['candidate']).name)
                if identity != record['inputIdentity'] or (_sha(displaced), mode) != (record['inputSHA256'], record['inputMode']):
                    self.conflicts.append('Concurrent edit retained during atomic exchange: ' + record['path'])
                    raise ValueError(self.conflicts[-1])
            _append_event(self.event_fd, {'completed': 'install', 'path': record['path']})
            self.signals.check()

    def validate(self):
        for value in self.checks:
            parent = self.directories.open(value.path.relative_to(self.root).parent)
            self.directories.attached(value.path.relative_to(self.root).parent)
            data, mode, identity = _read_at(parent, value.path.name)
            changed_receipt = self.reused and value.path == self.receipt_path and identity != value.identity
            if changed_receipt or (data, mode) != (value.data, self.output_mode(value)):
                raise ValueError('Preparation output changed during commit: ' + str(value.path.relative_to(self.root)))
        self.signals.check()

    def rollback_event(self, payload, errors):
        try:
            _append_event(self.event_fd, payload)
        except BaseException as error:
            self.signals.remember(error)
            self.rollback_evidence_errors.append(error)

    def rollback_record(self, record, errors):
        path = Path(record['path']);parent = self.directories.open(path.parent)
        value, mode, _ = _read_at(parent, path.name)
        candidate = Path(record['candidate']).name
        _, _, displaced_identity = _read_at(self.history_fd, candidate)
        if displaced_identity == record['candidateIdentity'] or value is None and displaced_identity is None:
            return None
        if record['existed']:
            return self.restore_existing(record, parent, path, candidate, value, errors)
        if value is None:
            return None
        self.rollback_event({'operation': 'rollback-retain-new', 'path': record['path']}, errors)
        _rename_at(parent, path.name, self.history_fd, record['rollbackCapture'], RENAME_EXCL)
        unexpected = self.unconfirmed_capture(record, errors)
        if unexpected is not False:
            _rename_at(self.history_fd, record['rollbackCapture'], parent, path.name, RENAME_EXCL)
        os.fsync(parent); os.fsync(self.history_fd)
        if unexpected is None:
            return 'Unverified rollback capture restored for ' + record['path']
        return 'Concurrent rollback edit retained for ' + record['path'] if unexpected else None

    def unconfirmed_capture(self, record, errors):
        try:
            captured, mode, identity = _read_at(self.history_fd, record['rollbackCapture'])
            return identity != record['candidateIdentity'] or (_sha(captured), mode) != (record['outputSHA256'], record['outputMode'])
        except BaseException as error:
            # O_NOFOLLOW rejects symlinks. An unconfirmed capture still belongs
            # at its live name if that name is free; inspection is not disposal.
            self.signals.remember(error)
            errors.append(repr(error))
            return None

    def restore_existing(self, record, parent, path, candidate, value, errors):
        self.rollback_event({'operation': 'rollback-exchange', 'path': record['path']}, errors)
        if value is None:
            return 'Destination removed during rollback; input retained in ' + record['candidate']
        _rename_at(self.history_fd, candidate, parent, path.name, RENAME_SWAP)
        captured, mode, identity = _read_at(self.history_fd, candidate)
        os.fsync(parent); os.fsync(self.history_fd)
        if identity != record['candidateIdentity'] or (_sha(captured), mode) != (record['outputSHA256'], record['outputMode']):
            return 'Concurrent rollback edit retained in ' + record['candidate']
        return None

    def preinstall_inputs_unchanged(self):
        for value in self.checks:
            relative = value.path.relative_to(self.root)
            try:
                parent = self.directories.open(relative.parent)
            except FileNotFoundError:
                if value.expected is None and value.parent_identity is None:
                    continue
                raise
            self.directories.attached(relative.parent)
            data, mode, identity = _read_at(parent, relative.name)
            if (data, mode, identity) != (value.expected, value.mode, value.identity):
                raise ValueError('Captured input changed before pre-install unwind: ' + str(relative))

    def prior_coordination_visible(self):
        _lock_attached(self.directories)
        _require_complete(self.root)
        self.preinstall_inputs_unchanged()
        snapshot = _coordination_snapshot(self.directories.lock_fd)
        if snapshot.data != self.directories.previous_coordination_bytes:
            raise ValueError('Prior coordination was not completely restored; export remains blocked')
        _verify_coordination_proof(self.directories, snapshot.value)
        _lock_attached(self.directories)
        _require_complete(self.root)
        if os.pread(self.directories.lock_fd, 65537, 0) != snapshot.data:
            raise ValueError('Coordination changed during pre-install verification; export remains blocked')

    def restore_preinstall_coordination(self):
        self.phase = 'pre-install unwind'
        _lock_attached(self.directories)
        _require_complete(self.root)
        current = _coordination_snapshot(self.directories.lock_fd)
        prior = self.directories.previous_coordination_bytes
        if self.attempted or (current.data != prior and current.value != self.active_value()):
            raise ValueError('Cannot establish owned pre-install coordination; export remains blocked')
        self.preinstall_inputs_unchanged()
        _verify_coordination_proof(self.directories, self.directories.previous_coordination_state)
        _lock_attached(self.directories)
        _require_complete(self.root)
        if os.pread(self.directories.lock_fd, 65537, 0) != current.data:
            raise ValueError('Coordination changed before pre-install unwind; export remains blocked')
        self.record_outcome('rolled-back')
        if current.data == prior:
            self.record_publication('not-installed')
        else:
            self.record_sync('not-started', 'pre-install unwind')
            try:
                _write_coordination_bytes(self.directories.lock_fd, prior)
            except _CoordinationWriteError as error:
                if error.phase == 'sync':
                    self.record_sync('failed')
                if error.published:
                    try:
                        self.prior_coordination_visible()
                    except BaseException as inspection:
                        raise _extend_failure(error, [inspection], self.recovery_evidence(), self.signals.first,
                                              **self.failure_context()) from error
                    self.record_publication('not-installed')
                raise
            self.record_sync('completed')
            self.prior_coordination_visible()
            self.record_publication('not-installed')
        _append_event(self.event_fd, {'settled': 'rolled-back', 'preInstall': True})

    def rollback(self):
        self.phase = 'rollback'
        errors = list(self.conflicts)
        if errors:
            self._context.failed(errors[0])

        def report(error):
            self.signals.remember(error)
            errors.append(repr(error) if isinstance(error, BaseException) else error)

        for record in reversed(self.attempted):
            try:
                error = self.rollback_record(record, errors)
                if error is not None:
                    report(error)
            except BaseException as error:
                report(error)
        try:
            self.retained_directories = _retain_created_directories(self.directories, self.history)
            if not errors:
                if self.owns_pending():
                    self.settle('rolled-back')
                elif self.published:
                    report('Pending journal ownership changed during rollback')
                elif self.activation_attempted:
                    self.restore_preinstall_coordination()
        except BaseException as error:
            report(error)
        return errors + [repr(error) for error in self.rollback_evidence_errors]

    def require_completion_context(self, value):
        _require_complete(self.root)
        _lock_attached(self.directories)
        if _coordination_state(self.directories.lock_fd) != value:
            raise ValueError('Coordination changed before completion seal publication')

    def settle(self, outcome):
        self.record_outcome(outcome)
        self.phase = 'logical completion'
        _append_event(self.event_fd, {'settlementStarted': outcome,
            'retainedDirectories': getattr(self, 'retained_directories', []),
            'original': getattr(self, 'original_failure_description', None)})
        guard = (json.dumps({'format': 1, 'history': self.history.as_posix(),
                             'journalSHA256': _sha(self.journal_bytes)}, sort_keys=True) + '\n').encode()
        _persist_at(self.root_fd, _GUARD_NAME, guard, 0o600)
        info = os.stat(_GUARD_NAME, dir_fd=self.root_fd, follow_symlinks=False)
        guard_identity = (info.st_dev, info.st_ino)
        os.fsync(self.root_fd)
        self.claim_and_verify_journal()
        os.fsync(self.root_fd); os.fsync(self.history_fd)
        data, _, identity = _read_at(self.root_fd, _GUARD_NAME)
        if identity != guard_identity or data != guard:
            raise ValueError('Settlement guard ownership changed; export remains blocked')
        _append_event(self.event_fd, {'journalVerified': outcome})
        self.completion_proof = {
            'journal': {'sha256': _sha(self.journal_bytes)},
            'guard': {'sha256': _sha(guard)}}
        seal = (json.dumps(_seal_value(dict(self.active_value(), outcome=outcome, proof=self.completion_proof)), sort_keys=True) + '\n').encode()
        self.completion_proof['seal'] = {'sha256': _sha(seal)}
        # The expected portable proof is recorded while the guard remains live.
        # It is not usable until a seal is published after live claim validation.
        self.phase = 'completion record'
        value = self.completed(outcome)
        self.phase = 'guard claim'
        self.claim_guard(guard_identity, guard)
        _require_complete(self.root)
        self.phase = 'completion seal staging'
        self.record_sync('not-started', 'completion seal staging')
        try:
            _persist_completion_seal_at(self.history_fd, _COMPLETION_SEAL_CANDIDATE, seal, 0o600)
        except _CoordinationWriteError as error:
            if error.phase == 'sync':
                self.record_sync('failed')
            raise
        self.record_sync('completed')
        staged, _, _ = _read_at(self.history_fd, _COMPLETION_SEAL_CANDIDATE)
        if staged != seal:
            raise ValueError('Completion seal candidate changed before publication')
        self.phase = 'completion seal publication'
        self.record_sync('not-started', 'publication directories')
        self.require_completion_context(value)
        try:
            _rename_at(self.history_fd, _COMPLETION_SEAL_CANDIDATE, self.history_fd, _COMPLETION_SEAL_NAME, RENAME_EXCL)
        except BaseException as original:
            self.signals.remember(original)
            try:
                data, _, _ = _read_at(self.history_fd, _COMPLETION_SEAL_NAME)
                if data is not None:
                    # Live guard ownership was already validated. Published seals
                    # use the same portable content/context proof as verification.
                    self.require_completion_context(value)
                    _verify_coordination_proof(self.directories, value)
                    self.record_publication('published')
            except BaseException as inspection:
                raise _extend_failure(original, [inspection], self.recovery_evidence(), self.signals.first,
                                      **self.failure_context()) from original
            raise
        self.require_completion_context(value)
        _verify_coordination_proof(self.directories, value)
        self.record_publication('published')
        self.phase = 'publication directory synchronization'
        try:
            os.fsync(self.root_fd); os.fsync(self.history_fd)
        except OSError:
            self.record_sync('failed')
            raise
        self.record_sync('completed')
        self.phase = 'post-publication audit'
        _append_event(self.event_fd, {'settled': outcome})

    def claim_guard(self, expected_identity, expected_data):
        claimed = False
        try:
            _rename_at(self.root_fd, _GUARD_NAME, self.history_fd, _SETTLED_GUARD_NAME, RENAME_EXCL)
            claimed = True
            data, _, identity = _read_at(self.history_fd, _SETTLED_GUARD_NAME)
            if identity != expected_identity or data != expected_data:
                raise ValueError('Settlement guard ownership changed; retained claimed guard in ' +
                                 str(self.root/self.history/_SETTLED_GUARD_NAME))
        except BaseException as original:
            self.signals.remember(original)
            if not claimed:
                raise
            try:
                _rename_at(self.history_fd, _SETTLED_GUARD_NAME, self.root_fd, _GUARD_NAME, RENAME_EXCL)
                os.fsync(self.root_fd); os.fsync(self.history_fd)
            except BaseException as error:
                raise _extend_failure(original, [error], self.recovery_evidence(), self.signals.first) from original
            raise

    def claim_and_verify_journal(self):
        claimed = False
        try:
            _rename_at(self.root_fd, self.journal.name, self.history_fd, _SETTLED_JOURNAL_NAME, RENAME_EXCL)
            claimed = True
            self.journal_claimed = True
            info = os.stat(_SETTLED_JOURNAL_NAME, dir_fd=self.history_fd, follow_symlinks=False)
            valid = (info.st_dev, info.st_ino) == self.journal_identity
            if valid:
                valid = _read_at(self.history_fd, _SETTLED_JOURNAL_NAME)[0] == self.journal_bytes
            if not valid:
                raise ValueError('Pending journal changed before settlement')
        except BaseException as original:
            self.signals.remember(original)
            if not claimed:
                raise
            try:
                _rename_at(self.history_fd, _SETTLED_JOURNAL_NAME, self.root_fd, self.journal.name, RENAME_EXCL)
                os.fsync(self.root_fd); os.fsync(self.history_fd)
            except BaseException as error:
                self.signals.remember(error)
                raise _extend_failure(original, [error], self.recovery_evidence(), self.signals.first,
                                      settlement_outcome=self.settlement_outcome) from original
            raise


def _verify_preparation_state(root):
    """Also usable after rollback, when no prepared-output manifest exists."""
    root = Path(root).resolve(strict=True)
    with _locked_directories(root, shared=True):
        _require_complete(root)


def verify_preparation(root, *, name):
    """Verify unchanged outputs under a shared lock, creating only a missing lock."""
    root = Path(root).resolve(strict=True)
    receipt, _ = _paths(root, name)
    with _locked_directories(root, shared=True) as directories:
        _require_complete(root)
        data, _, _ = _read_at(directories.open('.'), receipt.name)
        if data is None:
            raise ValueError('Preparation receipt is missing: ' + str(receipt))
        try:
            manifest = json.loads(data)
        except (ValueError, UnicodeError) as error:
            raise ValueError('Invalid preparation receipt: ' + str(receipt)) from error
        if (not isinstance(manifest, dict) or manifest.get('preparationFormat') != 3 or manifest.get('recipeVersion') != 3
                or not isinstance(manifest.get('preparedOutputs'), dict) or not isinstance(manifest.get('preparedModes'), dict)):
            raise ValueError('Unverifiable preparation receipt; use a fresh export')
        for relative, expected in manifest['preparedOutputs'].items():
            if not isinstance(relative, str) or not isinstance(expected, str) or re.fullmatch(r'[a-f0-9]{64}', expected) is None:
                raise ValueError('Invalid prepared output record: ' + str(receipt))
            path = Path(relative)
            if path.is_absolute() or '..' in path.parts:
                raise ValueError('Invalid prepared output path')
            parent = directories.open(path.parent);directories.attached(path.parent)
            data, mode, _ = _read_at(parent, path.name)
            if _sha(data) != expected or mode != manifest['preparedModes'].get(relative):
                raise ValueError('Prepared output changed before consumption: ' + relative)
        _require_complete(root)
        _lock_attached(directories)
        if os.pread(directories.lock_fd, 65537, 0) != directories.previous_coordination_bytes:
            raise ValueError('Coordination state changed during verification: ' + str(root/_LOCK_NAME))
        return manifest
