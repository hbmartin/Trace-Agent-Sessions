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
import shutil
import os
from pathlib import Path
import tempfile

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


class PreparationError(Exception):
    """Original outcome and settlement failures remain independent."""
    def __init__(self, original, errors, journal, interruption=None):
        self.original, self.errors, self.journal = original, list(errors), journal
        self.interruption = interruption
        if self.interruption is None and isinstance(original, (KeyboardInterrupt, SystemExit)):
            self.interruption = original
        if isinstance(self.interruption, SystemExit):
            code = self.interruption.code
            self.exit_code = code if isinstance(code, int) else 0 if code is None else 1
        else:
            self.exit_code = 128 + getattr(self.interruption, 'signum', signal.SIGINT) if self.interruption else 2
        super().__init__('Preparation failed: ' + repr(original) + '; recovery failed: ' +
                         '; '.join(map(str, errors)) + '; recovery journal ' + str(journal) +
                         ('; ' + str(self.interruption) if self.interruption else ''))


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


def _sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _persist(path, data, mode):
    with path.open('xb') as file:
        file.write(data)
        file.flush()
        os.fchmod(file.fileno(), mode)
        os.fsync(file.fileno())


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


def _rename_at(source_fd, source, destination_fd, destination, flags):
    library = ctypes.CDLL(None, use_errno=True)
    try:
        rename = library.renameatx_np
    except AttributeError as error:
        raise OSError(errno.ENOTSUP, 'Atomic preparation requires macOS renameatx_np') from error
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(source_fd, os.fsencode(source), destination_fd, os.fsencode(destination), flags):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number), str(destination))


class _Signals:
    """Collect during settlement; repeated signals cannot skip recovery."""
    def __init__(self):
        self.first = None
        self.previous = {}

    def remember(self, error):
        if self.first is None and isinstance(error, (KeyboardInterrupt, SystemExit)):
            self.first = error

    def collect(self, signum, _frame):
        if self.first is None:
            self.first = PreparationInterrupted(signum)

    def check(self):
        if self.first is not None:
            raise self.first

    def __enter__(self):
        if threading.current_thread() is threading.main_thread():
            old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
            try:
                for signum in [signal.SIGINT, signal.SIGTERM]:
                    self.previous[signum] = signal.signal(signum, self.collect)
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, old)
        return self

    def __exit__(self, *_):
        if self.previous:
            old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
            try:
                for signum, handler in self.previous.items():
                    signal.signal(signum, handler)
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, old)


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


class _Directories:
    def __init__(self, root):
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
        for fd in reversed(list(self.handles.values())):
            os.close(fd)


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


def _remove_created_directories(directories, history):
    for parent in reversed(directories.created):
        if parent == history or history in parent.parents or parent in history.parents:
            continue
        try:
            os.rmdir(parent.name, dir_fd=directories.open(parent.parent))
        except FileNotFoundError:
            pass
        except OSError as error:
            if error.errno not in (errno.ENOTEMPTY, errno.EEXIST):
                raise


def commit_preparation(root, outputs, bundle, receipt, *, name):
    """Atomically retain all displaced versions; pending journals forbid use.

    Preparation cannot prevent future editor writes. Consumers verify hashes at
    their use boundary. Retire the complete export to discard version history.
    """
    with _Signals() as signals:
        result = _commit_preparation(root, outputs, bundle, receipt, name=name, signals=signals)
        signals.check()
        return result


def _commit_preparation(root, outputs, bundle, receipt, *, name, signals):
    declared_root = Path(os.path.abspath(root))
    root = declared_root.resolve(strict=True)
    if not re.fullmatch(r'[a-z][a-z0-9-]*', name):
        raise ValueError('Invalid preparation name')
    directories = _Directories(root)
    root_fd = directories.open('.')
    lock = os.open('.trace-benchmark-preparation.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600, dir_fd=root_fd)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return _prepare_locked(root, outputs, bundle, receipt, name, signals, directories, declared_root)
    finally:
        os.close(lock)
        directories.close()


def _prepare_locked(root, outputs, bundle, receipt, name, signals, directories, declared_root):
    root_fd = directories.open('.')
    journal = root / '.trace-benchmark-preparation.pending.json'
    if journal.exists() or journal.is_symlink():
        raise ValueError('Incomplete preparation; repair the export using ' + str(journal))
    def normalized(item):
        value = _as_write(item)
        path = Path(os.path.abspath(value.path))
        if declared_root != root and path.is_relative_to(declared_root):
            value = PreparedWrite(root / path.relative_to(declared_root), value.data, value.expected, value.mode, value.identity, value.parent_identity)
        return _normalize_write(root, value)
    writes = [normalized(item) for item in [*outputs, *bundle]]
    if len({value.path for value in writes}) != len(writes):
        raise ValueError('Duplicate preparation destination')
    for value in writes:
        if _read_state(value.path) != (value.expected, value.mode):
            raise ValueError('Preparation input changed before staging: ' + str(value.path.relative_to(root)))
    prepared = {value.path.relative_to(root).as_posix(): _sha(value.data) for value in writes}
    prepared_modes = {value.path.relative_to(root).as_posix(): value.mode if value.mode is not None else 0o644 for value in writes}
    receipt_path = root / ('.trace-' + name + '-preparation.json')
    receipt_input = PreparedWrite.capture(receipt_path)
    reused = receipt_input.expected is not None
    if reused:
        manifest = json.loads(receipt_input.expected)
        if not isinstance(manifest, dict) or manifest.get('preparationFormat') != 3 or manifest.get('recipeVersion') != 3:
            raise ValueError('Unverifiable preparation receipt; use a fresh export')
        if _recipe(manifest) != _recipe(receipt) or manifest.get('preparedOutputs') != prepared or manifest.get('preparedModes') != prepared_modes:
            raise ValueError('Conflicting preparation recipe; use a fresh export')
        if any(value.expected != value.data for value in writes):
            raise ValueError('Prepared output changed; use a fresh export')
        manifest_bytes = receipt_input.expected
    else:
        manifest = dict(receipt, preparationFormat=3, recipeVersion=3, preparedOutputs=prepared, preparedModes=prepared_modes,
                        history='Retained until the complete export is explicitly retired')
        manifest_bytes = (json.dumps(manifest, indent=2) + '\n').encode()
    transaction = uuid.uuid4().hex
    history = Path('.trace-benchmark-history') / transaction
    attempt = {'name': name, 'reused': reused, 'status': 'validated',
               'history': history.as_posix(), 'recordedAt': datetime.now(timezone.utc).isoformat(),
               'preparationManifestSHA256': _sha(manifest_bytes),
               'inputs': {value.path.relative_to(root).as_posix(): {
                   'inputSHA256': _sha(value.expected), 'inputMode': value.mode,
                   'outputSHA256': _sha(value.data)} for value in writes}}
    attempt_path = root / ('.trace-' + name + '-attempts') / (transaction + '.json')
    changes = [*writes, PreparedWrite.capture(attempt_path, (json.dumps(attempt, indent=2) + '\n').encode())]
    if not reused:
        changes.append(receipt_input.replacing(manifest_bytes))
    # Check the volume before source mutations, including destination creation.
    for value in changes:
        parent = value.path.relative_to(root).parent
        while True:
            try:
                parent_fd = directories.open(parent)
                break
            except FileNotFoundError:
                parent = parent.parent
        directories.attached(parent)
        if os.fstat(parent_fd).st_dev != os.fstat(root_fd).st_dev:
            raise OSError(errno.EXDEV, 'Preparation destinations must share the export volume')
    _preflight(root_fd)
    signals.check()
    records, attempted, errors = [], [], []
    journal_owned = False
    event_fd = None
    history_fd = directories.open(history, create=True)
    try:
        for index, value in enumerate(changes):
            signals.check()
            relative = value.path.relative_to(root)
            if value.expected == value.data:
                continue
            candidate, backup = str(index) + '.candidate', str(index) + '.input'
            _persist_at(history_fd, candidate, value.data, value.mode if value.mode is not None else 0o644)
            if value.expected is not None:
                _persist_at(history_fd, backup, value.expected, value.mode)
            records.append({'path': relative.as_posix(), 'existed': value.expected is not None,
                'inputIdentity': value.identity, 'parentIdentity': value.parent_identity,
                'inputMode': value.mode, 'outputMode': value.mode if value.mode is not None else 0o644,
                'backup': (history/backup).as_posix(), 'candidate': (history/candidate).as_posix(),
                'inputSHA256': _sha(value.expected), 'outputSHA256': _sha(value.data),
                'candidateIdentity': tuple(getattr(os.stat(candidate, dir_fd=history_fd, follow_symlinks=False), key) for key in ['st_dev', 'st_ino']),
                'rollbackCapture': str(index) + '.rollback'})
        os.fsync(history_fd)
        _persist_at(root_fd, journal.name, (json.dumps({'format': 3, 'name': name, 'history': history.as_posix(),
            'files': records}, indent=2) + '\n').encode(), 0o600)
        journal_owned = True
        os.fsync(root_fd)
        event_fd = os.open('events.jsonl', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=history_fd)
        for record in records:
            signals.check()
            path = Path(record['path'])
            parent = directories.open(path.parent, create=True)
            directories.attached(path.parent)
            parent_info = os.fstat(parent)
            if record['parentIdentity'] is not None and (parent_info.st_dev, parent_info.st_ino) != tuple(record['parentIdentity']):
                raise ValueError('Preparation parent changed since capture: ' + record['path'])
            old, mode, identity = _read_at(parent, path.name)
            if identity != record['inputIdentity']:
                raise ValueError('Preparation input identity changed before replacement: ' + record['path'])
            if (_sha(old), mode) != (record['inputSHA256'], record['inputMode']):
                raise ValueError('Preparation input changed before replacement: ' + record['path'])
            _append_event(event_fd, {'operation': 'install', 'path': record['path']})
            attempted.append(record)  # syscall may succeed before interruption is observed
            _rename_at(history_fd, Path(record['candidate']).name, parent, path.name,
                       RENAME_SWAP if record['existed'] else RENAME_EXCL)
            os.fsync(parent); os.fsync(history_fd)
            if record['existed']:
                displaced, displaced_mode, identity = _read_at(history_fd, Path(record['candidate']).name)
                if identity != record['inputIdentity'] or (_sha(displaced), displaced_mode) != (record['inputSHA256'], record['inputMode']):
                    errors.append('Concurrent edit retained during atomic exchange: ' + record['path'])
                    raise ValueError(errors[-1])
            _append_event(event_fd, {'completed': 'install', 'path': record['path']})
            signals.check()
        # Include no-op inputs: a manifest only certifies this verification boundary.
        for value in changes:
            parent = directories.open(value.path.relative_to(root).parent)
            directories.attached(value.path.relative_to(root).parent)
            data, mode, _ = _read_at(parent, value.path.name)
            if (data, mode) != (value.data, value.mode if value.mode is not None else 0o644):
                raise ValueError('Preparation output changed during commit: ' + str(value.path.relative_to(root)))
        signals.check()
    except BaseException as original:
        signals.remember(original)
        for record in reversed(attempted):
            path = Path(record['path'])
            try:
                parent = directories.open(path.parent)
                value, mode, value_identity = _read_at(parent, path.name)
                candidate = Path(record['candidate']).name
                displaced, displaced_mode, displaced_identity = _read_at(history_fd, candidate)
                # If installation did not occur, leave both the editor and candidate untouched.
                if (displaced, displaced_mode) == (value, mode) == (None, None):
                    continue
                if displaced_identity == record['candidateIdentity']:
                    # An exclusive refusal or an exchange that did not happen.
                    continue
                if record['existed']:
                    _append_event(event_fd, {'operation': 'rollback-exchange', 'path': record['path']})
                    if value is None:
                        # A concurrent deletion is intent too. Keep the original
                        # inode in history; do not silently recreate the path.
                        errors.append('Destination removed during rollback; input retained in ' + record['candidate'])
                        continue
                    _rename_at(history_fd, candidate, parent, path.name, RENAME_SWAP)
                    captured, captured_mode, captured_identity = _read_at(history_fd, candidate)
                    if captured_identity != record['candidateIdentity'] or (_sha(captured), captured_mode) != (record['outputSHA256'], record['outputMode']):
                        errors.append('Concurrent rollback edit retained in ' + record['candidate'])
                else:
                    if value is None:
                        continue
                    _append_event(event_fd, {'operation': 'rollback-retain-new', 'path': record['path']})
                    _rename_at(parent, path.name, history_fd, record['rollbackCapture'], RENAME_EXCL)
                    captured, captured_mode, _ = _read_at(history_fd, record['rollbackCapture'])
                    if (_sha(captured), captured_mode) != (record['outputSHA256'], record['outputMode']):
                        errors.append('Concurrent rollback edit retained in ' + str(history/record['rollbackCapture']))
                        # Restore only if the path is still absent; never overwrite another editor.
                        _rename_at(history_fd, record['rollbackCapture'], parent, path.name, RENAME_EXCL)
                os.fsync(parent); os.fsync(history_fd)
            except BaseException as error:
                signals.remember(error)
                errors.append(repr(error))
        try:
            _remove_created_directories(directories, history)
            if not errors and journal_owned:
                _append_event(event_fd, {'settled': 'rolled-back', 'original': repr(original)})
                _rename_at(root_fd, journal.name, history_fd, 'settled-journal.json', RENAME_EXCL)
                os.fsync(root_fd); os.fsync(history_fd)
        except BaseException as error:
            signals.remember(error)
            errors.append(repr(error))
        if errors or (signals.first is not None and not isinstance(original, (KeyboardInterrupt, SystemExit))):
            raise PreparationError(original, errors, journal, signals.first) from original
        raise
    else:
        try:
            _append_event(event_fd, {'settled': 'committed'})
            _rename_at(root_fd, journal.name, history_fd, 'settled-journal.json', RENAME_EXCL)
            os.fsync(root_fd); os.fsync(history_fd)
        except BaseException as error:
            signals.remember(error)
            raise PreparationError(error, ['Committed output settlement did not complete'], journal, signals.first) from error
    finally:
        if event_fd is not None:
            os.close(event_fd)
    return manifest


def verify_preparation(root, *, name):
    """Consumer boundary: reject incomplete or edited exports before build/use."""
    root = Path(root).resolve(strict=True)
    pending = root / '.trace-benchmark-preparation.pending.json'
    if pending.exists() or pending.is_symlink():
        raise ValueError('Incomplete preparation; export cannot be consumed')
    manifest = json.loads((root / ('.trace-' + name + '-preparation.json')).read_bytes())
    if manifest.get('preparationFormat') != 3 or manifest.get('recipeVersion') != 3:
        raise ValueError('Unverifiable preparation receipt; use a fresh export')
    directories = _Directories(root)
    try:
        for relative, expected in manifest['preparedOutputs'].items():
            path = Path(relative)
            if path.is_absolute() or '..' in path.parts:
                raise ValueError('Invalid prepared output path')
            parent = directories.open(path.parent)
            directories.attached(path.parent)
            data, mode, _ = _read_at(parent, path.name)
            if _sha(data) != expected or mode != manifest['preparedModes'].get(relative):
                raise ValueError('Prepared output changed before consumption: ' + relative)
    finally:
        directories.close()
    return manifest
