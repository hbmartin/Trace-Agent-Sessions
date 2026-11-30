"""Declared standalone Swift workloads; no baseline TraceTestHooks dependency."""
import hashlib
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

    @classmethod
    def capture(cls, path, data=None):
        path = Path(path)
        old, mode = _read_state(path)
        return cls(path, old if data is None else data, old, mode)

    def replacing(self, data):
        return PreparedWrite(self.path, data, self.expected, self.mode)


class PreparationError(Exception):
    """Failed rollback or settlement; recovery evidence must remain available."""
    def __init__(self, original, errors, journal):
        self.original, self.errors, self.journal = original, list(errors), journal
        super().__init__('Preparation failed: ' + repr(original) + '; recovery failed: ' +
                         '; '.join(map(str, errors)) + '; retained journal ' + str(journal))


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
    path = value.path.resolve()
    path.relative_to(root)
    if not isinstance(value.data, bytes):
        raise ValueError('Preparation output must contain bytes: ' + str(path))
    return PreparedWrite(path, value.data, value.expected, value.mode)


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


def _recipe(value):
    # Original input hashes belong to the immutable first-preparation receipt.
    # A reuse attempt has its own current-input record.
    provenance = {'files', 'workloadBundle', 'inputSHA256', 'instrumentedSHA256',
                  'preparedOutputs', 'preparationFormat', 'recipeVersion'}
    return {key: item for key, item in value.items() if key not in provenance}


def commit_preparation(root, outputs, bundle, receipt, *, name):
    """Apply one snapshot-derived recipe; leave proof of any incomplete recovery.

    The first manifest is immutable. A validated no-op reuse appends an attempt,
    with current input hashes, rather than overwriting original provenance.
    Consumers must reject an export while its pending journal exists.
    """
    root = Path(root).resolve(strict=True)
    if not re.fullmatch(r'[a-z][a-z0-9-]*', name):
        raise ValueError('Invalid preparation name')
    journal = root / '.trace-benchmark-preparation.pending.json'
    if journal.exists():
        raise ValueError('Incomplete preparation; repair the export using ' + str(journal))
    writes = [_normalize_write(root, item) for item in [*outputs, *bundle]]
    if len({value.path for value in writes}) != len(writes):
        raise ValueError('Duplicate preparation destination')
    for value in writes:
        if _read_state(value.path) != (value.expected, value.mode):
            raise ValueError('Preparation input changed before staging: ' + str(value.path.relative_to(root)))
    prepared = {value.path.relative_to(root).as_posix(): _sha(value.data) for value in writes}
    receipt_path = root / ('.trace-' + name + '-preparation.json')
    receipt_input = PreparedWrite.capture(receipt_path)
    reused = receipt_input.expected is not None
    if reused:
        manifest = json.loads(receipt_input.expected)
        if not isinstance(manifest, dict) or manifest.get('preparationFormat') != 2 or manifest.get('recipeVersion') != 2:
            raise ValueError('Unverifiable preparation receipt; use a fresh export')
        if _recipe(manifest) != _recipe(receipt) or manifest.get('preparedOutputs') != prepared:
            raise ValueError('Conflicting preparation recipe; use a fresh export')
        if any(value.expected != value.data for value in writes):
            raise ValueError('Prepared output changed; use a fresh export')
        manifest_bytes = receipt_input.expected
    else:
        manifest = dict(receipt, preparationFormat=2, recipeVersion=2, preparedOutputs=prepared)
        manifest_bytes = (json.dumps(manifest, indent=2) + '\n').encode()
    attempt = {'name': name, 'reused': reused, 'status': 'validated',
               'recordedAt': datetime.now(timezone.utc).isoformat(),
               'preparationManifestSHA256': _sha(manifest_bytes),
               'inputs': {value.path.relative_to(root).as_posix(): {
                   'inputSHA256': _sha(value.expected), 'inputMode': value.mode,
                   'outputSHA256': _sha(value.data)} for value in writes}}
    attempt_path = root / ('.trace-' + name + '-attempts') / (uuid.uuid4().hex + '.json')
    attempt_write = PreparedWrite.capture(attempt_path, (json.dumps(attempt, indent=2) + '\n').encode())
    changes = [*writes, attempt_write]
    if not reused:
        changes.append(receipt_input.replacing(manifest_bytes))
    stage = Path(tempfile.mkdtemp(prefix='.trace-benchmark-stage-', dir=root))
    records, attempted, created, rollback_errors = [], [], [], []
    journal_owned = False
    parents = set()
    for value in changes:
        parent = value.path.parent
        while not parent.exists() and parent != root:
            parents.add(parent)
            parent = parent.parent
    planned_directories = sorted(parents, key=lambda path: (len(path.parts), str(path)))
    try:
        for index, value in enumerate(changes):
            if _read_state(value.path) != (value.expected, value.mode):
                raise ValueError('Preparation input changed during staging: ' + str(value.path.relative_to(root)))
            candidate = stage / (str(index) + '.new')
            _persist(candidate, value.data, value.mode if value.mode is not None else 0o644)
            backup = stage / (str(index) + '.old')
            if value.expected is not None:
                _persist(backup, value.expected, value.mode)
            records.append({'path': value.path.relative_to(root).as_posix(),
                'existed': value.expected is not None, 'inputMode': value.mode,
                'outputMode': value.mode if value.mode is not None else 0o644,
                'backup': backup.relative_to(root).as_posix(), 'candidate': candidate.relative_to(root).as_posix(),
                'inputSHA256': _sha(value.expected), 'outputSHA256': _sha(value.data)})
        _sync_directory(stage)
        with journal.open('x') as file:
            journal_owned = True
            json.dump({'name': name, 'stage': stage.relative_to(root).as_posix(), 'files': records,
                'plannedDirectories': [path.relative_to(root).as_posix() for path in planned_directories]}, file, indent=2)
            file.flush()
            os.fsync(file.fileno())
        _sync_directory(root)
        for parent in planned_directories:
            # Register before mutation, including interruption immediately after mkdir.
            created.append(parent)
            try:
                parent.mkdir()
            except FileExistsError:
                created.pop()
                if not parent.is_dir():
                    raise
            _sync_directory(parent.parent)
        for record in records:
            path = root / record['path']
            old, mode = _read_state(path)
            if (_sha(old), mode) != (record['inputSHA256'], record['inputMode']):
                raise ValueError('Preparation input changed before replacement: ' + record['path'])
            if record['inputSHA256'] == record['outputSHA256']:
                continue
            # Attempt ownership precedes replace: an interrupt after rename must
            # never make the successful mutation disappear from rollback.
            attempted.append(record)
            (root / record['candidate']).replace(path)
            _sync_directory(path.parent)
        for record in records:
            value, mode = _read_state(root / record['path'])
            if (_sha(value), mode) != (record['outputSHA256'], record['outputMode']):
                raise ValueError('Preparation output changed during commit: ' + record['path'])
    except BaseException as error:
        for record in reversed(attempted):
            try:
                path = root / record['path']
                value, mode = _read_state(path)
                if (_sha(value), mode) == (record['inputSHA256'], record['inputMode']):
                    continue
                if (_sha(value), mode) != (record['outputSHA256'], record['outputMode']):
                    raise ValueError('Refusing to overwrite a subsequent edit: ' + record['path'])
                if record['existed']:
                    (root / record['backup']).replace(path)
                else:
                    path.unlink(missing_ok=True)
                _sync_directory(path.parent)
            except BaseException as rollback_error:
                rollback_errors.append(repr(rollback_error))
        for parent in reversed(created):
            try:
                parent.rmdir()
            except FileNotFoundError:
                pass
            except OSError as directory_error:
                # Unrelated new contents must survive rollback.
                if directory_error.errno not in (errno.ENOTEMPTY, errno.EEXIST):
                    rollback_errors.append(repr(directory_error))
        if rollback_errors:
            raise PreparationError(error, rollback_errors, journal) from error
        try:
            shutil.rmtree(stage)
            _sync_directory(root)
            if journal_owned:
                journal.unlink()
        except BaseException as cleanup_error:
            raise PreparationError(error, [repr(cleanup_error)], journal) from error
        raise
    try:
        shutil.rmtree(stage)
        _sync_directory(root)
        journal.unlink()
    except BaseException as error:
        raise PreparationError(error, ['Committed output cleanup did not complete'], journal) from error
    return manifest
