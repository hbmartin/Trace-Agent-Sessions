import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('link_measurement', ROOT/'Scripts/prepare-link-qualification-benchmark.py')
MODULE = importlib.util.module_from_spec(SPEC); SPEC.loader.exec_module(MODULE)

class LinkQualificationInstrumentationTests(unittest.TestCase):
    def export_sources(self, root):
        for name in ['Sources/TraceCore/Indexing/IndexCoordinator.swift', 'Sources/TraceCore/Support/FileIO.swift', 'Sources/TraceCore/SessionSource.swift']:
            path=root/name;path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes((ROOT/name).read_bytes())

    def test_cli_relative_and_dotdot_roots_preserve_initial_provenance(self):
        import subprocess, sys, json
        for argument in ['export', 'prefix/../export']:
            with self.subTest(argument=argument), tempfile.TemporaryDirectory() as temp:
                root=Path(temp);(root/'prefix').mkdir();self.export_sources(root/'export')
                command=[sys.executable,str(ROOT/'Scripts/prepare-link-qualification-benchmark.py'),'--source-root',argument,'--layout','live-admission']
                first=subprocess.run(command,cwd=root,capture_output=True,text=True,timeout=15)
                self.assertEqual(first.returncode,0,first.stderr)
                path=root/'export/.trace-link-qualification-preparation.json'; original=path.read_bytes()
                again=subprocess.run(command,cwd=root,capture_output=True,text=True,timeout=15)
                self.assertEqual(again.returncode,0,again.stderr);self.assertEqual(path.read_bytes(),original)
                self.assertEqual(json.loads(first.stdout),json.loads(again.stdout))
                self.assertEqual(len(list((root/'export/.trace-link-qualification-attempts').glob('*.json'))),2)

    def test_distinct_admission_layouts_cannot_accept_each_other(self):
        source=(ROOT/'Sources/TraceCore/SessionSource.swift').read_text()
        self.assertEqual(MODULE.validate_admission_contract(source,'live-admission'),'live-admission')
        with self.assertRaisesRegex(ValueError,'Admission contract'):
            MODULE.transform(source,kind='session-source',layout='component-index')
        component='func verifiedDiscoveryResult() { let regular = file.capturedRegularNonLink || oldType }\nfunc sourceFormat('
        self.assertEqual(MODULE.validate_admission_contract(component,'component-index'),'component-index')
        with self.assertRaisesRegex(ValueError,'Admission contract'):
            MODULE.validate_admission_contract(component,'live-admission')
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);self.export_sources(root)
            before={p:p.read_bytes() for p in root.rglob('*.swift')}
            with self.assertRaisesRegex(ValueError,'Admission contract'):
                MODULE.prepare(root,layout='component-index')
            self.assertEqual(before,{p:p.read_bytes() for p in root.rglob('*.swift')})
            self.assertFalse([path for path in root.glob('.trace-*') if path.name != '.trace-benchmark-preparation.lock'])

    def test_edit_after_transform_is_detected_before_staging(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);self.export_sources(root)
            path=root/'Sources/TraceCore/Indexing/IndexCoordinator.swift'; original=path.read_text(); real=MODULE.transform
            def transform(source,*,kind,layout):
                value=real(source,kind=kind,layout=layout)
                if kind=='coordinator':path.write_text(original+'\n// concurrent edit\n')
                return value
            with patch.object(MODULE,'transform',side_effect=transform),self.assertRaisesRegex(ValueError,'before staging'):
                MODULE.prepare(root,layout='live-admission')
            self.assertEqual(path.read_text(),original+'\n// concurrent edit\n')
            self.assertFalse([path for path in root.glob('.trace-*') if path.name != '.trace-benchmark-preparation.lock'])

    def test_explicit_layouts_use_same_logical_metrics_and_synchronous_cpu(self):
        candidate = (ROOT/'Sources/TraceCore/Indexing/IndexCoordinator.swift').read_text()
        baseline = candidate.replace('private final class DiscoveredLinks', 'private struct DiscoveredLinks')
        for layout,source in [('live-admission',candidate),('pr110',baseline)]:
            with self.subTest(layout=layout):
                value = MODULE.transform(source,kind='coordinator',layout=layout)
                self.assertEqual(MODULE.transform(value,kind='coordinator',layout=layout),value)
                self.assertEqual(value.count(MODULE.ABSORB_PROBE),1)
                expected='value.targets.count' if layout=='pr110' else 'value.count'
                self.assertIn(expected,value)
                self.assertIn('CLOCK_THREAD_CPUTIME_ID',value)
                self.assertNotIn('await',MODULE.ABSORB_PROBE)
        with self.assertRaisesRegex(ValueError,'layout|anchor'):
            MODULE.transform(candidate,kind='coordinator',layout='pr110')
        fileio=(ROOT/'Sources/TraceCore/Support/FileIO.swift').read_text()
        measured=MODULE.transform(fileio,kind='fileio',layout='live-admission')
        self.assertEqual(MODULE.transform(measured,kind='fileio',layout='live-admission'),measured)
        self.assertEqual(measured.count(MODULE.CANONICAL_CALL),1)

    def test_missing_duplicate_and_conflicting_anchors_fail_before_output(self):
        coordinator=(ROOT/'Sources/TraceCore/Indexing/IndexCoordinator.swift').read_text()
        fileio=(ROOT/'Sources/TraceCore/Support/FileIO.swift').read_text()
        for bad in [fileio.replace(MODULE.CANONICAL_ANCHOR,''),fileio+MODULE.CANONICAL_ANCHOR]:
            with self.subTest(bad=bad[-80:]),tempfile.TemporaryDirectory() as temp:
                root=Path(temp)
                a=root/'Sources/TraceCore/Indexing/IndexCoordinator.swift';a.parent.mkdir(parents=True);a.write_text(coordinator)
                b=root/'Sources/TraceCore/Support/FileIO.swift';b.parent.mkdir(parents=True);b.write_text(bad)
                (root/'Sources/TraceCore/SessionSource.swift').write_bytes((ROOT/'Sources/TraceCore/SessionSource.swift').read_bytes())
                with self.assertRaises(ValueError):MODULE.prepare(root,layout='live-admission')
                self.assertEqual(a.read_text(),coordinator)
                self.assertEqual(b.read_text(),bad)
        measured=MODULE.transform(coordinator,kind='coordinator',layout='live-admission')
        with self.assertRaises(ValueError):MODULE.transform(measured.replace(MODULE.ABSORB_PROBE,''),kind='coordinator',layout='live-admission')

    def test_preparation_is_export_only_and_repetition_is_idempotent(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            for name in ['Sources/TraceCore/Indexing/IndexCoordinator.swift','Sources/TraceCore/Support/FileIO.swift','Sources/TraceCore/SessionSource.swift']:
                p=root/name;p.parent.mkdir(parents=True,exist_ok=True);p.write_bytes((ROOT/name).read_bytes())
            first=MODULE.prepare(root,layout='live-admission');again=MODULE.prepare(root,layout='live-admission')
            for name,record in first['files'].items():
                self.assertEqual(record['instrumentedSHA256'],again['files'][name]['instrumentedSHA256'])
                self.assertEqual(record['inputSHA256'],again['files'][name]['inputSHA256'])
            (root/'.git').mkdir()
            with self.assertRaisesRegex(ValueError,'exported'):MODULE.prepare(root,layout='live-admission')

    def test_verification_counter_is_idempotent_and_preserves_actual_queries(self):
        source=(ROOT/'Sources/TraceCore/SessionSource.swift').read_text()
        value=MODULE.transform(source,kind='session-source',layout='live-admission')
        self.assertEqual(MODULE.transform(value,kind='session-source',layout='live-admission'),value)
        section=value[value.index('func verifiedDiscoveryResult('):value.index('func sourceFormat(')]
        self.assertEqual(section.count('linkQualificationRegularAttributes(atPath: file.url.path)'),2)
        self.assertNotIn('file.capturedRegularNonLink ||',section)
        self.assertIn('let currentIdentity',section)
        for bad in [source.replace('FileManager.default.attributesOfItem(atPath: file.url.path)','missing',1), value.replace(MODULE.SOURCE_PROBE,'// LINK QUALIFICATION TYPE CHECKS conflicting')]:
            with self.assertRaises(ValueError):MODULE.transform(bad,kind='session-source',layout='live-admission')

    def test_older_verifier_layout_has_one_explicit_type_check(self):
        source=(ROOT/'Sources/TraceCore/SessionSource.swift').read_text()
        start=source.index('        // Captured enumeration metadata')
        end=source.index('        files.append(.init',start)
        baseline=(source[:start]+source[end:]).replace('let currentIdentity = TraceFileIO.canonicalPath(file.discoveryPath)', 'let oldIdentity = TraceFileIO.canonicalPath(file.discoveryPath)')
        value=MODULE.transform(baseline,kind='session-source',layout='pr110')
        self.assertEqual(MODULE.transform(value,kind='session-source',layout='pr110'),value)
        section=value[value.index('func verifiedDiscoveryResult('):value.index('func sourceFormat(')]
        self.assertEqual(section.count('linkQualificationRegularAttributes(atPath: file.url.path)'),1)
        with self.assertRaises(ValueError):MODULE.transform(source,kind='session-source',layout='pr110')
        with self.assertRaises(ValueError):MODULE.transform(baseline,kind='session-source',layout='live-admission')
