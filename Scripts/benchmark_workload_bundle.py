"""Declared standalone Swift workloads; no baseline TraceTestHooks dependency."""
import hashlib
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


def bundle_manifest(inputs):
    return {'compileWith': 'Scripts/BenchmarkFixtureRoot.swift', 'files': {
        'Scripts/' + path.name: {
            'previousSHA256': hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None,
            'workloadSHA256': hashlib.sha256(data).hexdigest()}
        for path, data in inputs}}


def commit_preparation(root, outputs, bundle, receipt, *, name):
    """Commit a validated export recipe, or restore its exact prior bytes/modes.

    A crash or incomplete rollback leaves a journal and durable backups. Such an
    export is rejected until repaired; it never has an implied success receipt.
    """
    journal = root / '.trace-benchmark-preparation.pending.json'
    if journal.exists():
        raise ValueError('Incomplete preparation; repair the export using ' + str(journal))
    receipt_path = root / ('.trace-' + name + '-preparation.json')
    changes = [*outputs, *bundle, (receipt_path, (json.dumps(receipt, indent=2) + '\n').encode())]
    stage = Path(tempfile.mkdtemp(prefix='.trace-benchmark-stage-', dir=root))
    records, committed, rollback_errors = [], [], []
    journal_owned = False
    try:
        for index, (path, data) in enumerate(changes):
            path.relative_to(root)
            old = path.read_bytes() if path.is_file() else None
            mode = path.stat().st_mode & 0o777 if old is not None else 0o644
            candidate = stage / (str(index) + '.new')
            candidate.write_bytes(data); os.chmod(candidate, mode)
            backup = stage / (str(index) + '.old')
            if old is not None:
                backup.write_bytes(old); os.chmod(backup, mode)
            records.append({'path': str(path.relative_to(root)), 'existed': old is not None,
                            'backup': str(backup.relative_to(root)), 'candidate': str(candidate.relative_to(root)),
                            'inputSHA256': hashlib.sha256(old).hexdigest() if old is not None else None})
        # Claim exclusive mutation ownership only after every output was staged.
        with journal.open('x') as file:
            journal_owned = True
            json.dump({'name': name, 'stage': str(stage), 'files': records}, file, indent=2)
            file.flush(); os.fsync(file.fileno())
        for record in records:
            path = root / record['path']
            old = path.read_bytes() if path.is_file() else None
            if (hashlib.sha256(old).hexdigest() if old is not None else None) != record['inputSHA256']:
                raise ValueError('Preparation input changed: ' + record['path'])
        for record in records:
            path = root / record['path']; candidate = root / record['candidate']
            if path.is_file() and path.read_bytes() == candidate.read_bytes():
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            candidate.replace(path)
            committed.append(record)
    except BaseException as error:
        for record in reversed(committed):
            try:
                path = root / record['path']
                if record['existed']: (root / record['backup']).replace(path)
                else: path.unlink(missing_ok=True)
            except BaseException as rollback_error:
                rollback_errors.append(str(rollback_error))
        if rollback_errors:
            raise RuntimeError('Preparation failed: ' + repr(error) + '; rollback failed: ' +
                               '; '.join(rollback_errors) + '; retained journal ' + str(journal)) from error
        raise
    finally:
        if not rollback_errors:
            if journal_owned: journal.unlink(missing_ok=True)
            shutil.rmtree(stage)
    return receipt
