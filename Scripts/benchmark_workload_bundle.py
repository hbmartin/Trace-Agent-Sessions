"""Declared standalone Swift workloads; no baseline TraceTestHooks dependency."""
import hashlib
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
