"""Failure-path regressions for scoped discovery and truthful local evidence."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'Scripts'))
import benchmark_workload_bundle as bundle

spec = importlib.util.spec_from_file_location('evidence_ui', ROOT / 'Scripts/run-selected-ui-verification.py')
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)


class DiscoveryEvidenceToolingTests(unittest.TestCase):
    def fixture(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        return Path(area.name).resolve()

    def runner(self, signals):
        class Runner:
            receipt = {'status': 'finalizing', 'executionOutcome': {'status': 'passed'}}
            def save(self): pass
            def observe_signal(self, error): signals.append(error.signum)
            def check_cancelled(self):
                if signals: raise ui.RunInterrupted(signals[0])
        return Runner()

    def test_signal_during_input_check_marks_captured_artifacts_incomplete(self):
        signals = []
        runner = self.runner(signals)
        with patch.object(ui, 'capture_inputs', side_effect=ui.RunInterrupted(signal.SIGTERM)), \
             patch.object(ui, 'product_hashes') as artifacts:
            code = ui.finalize_verification(runner, ROOT, ROOT/'build', {}, {'manifests': {}}, signals, 0)
        self.assertEqual(code, 143)
        self.assertEqual(runner.receipt['status'], 'interrupted')
        self.assertEqual(runner.receipt['finalArtifactVerification'], ui.INCOMPLETE_AFTER_INTERRUPTION)
        artifacts.assert_not_called()

    def test_signal_preserves_uncaptured_and_completed_checks(self):
        for captured in [False, True]:
            with self.subTest(captured=captured):
                signals = []
                runner = self.runner(signals)
                with patch.object(ui, 'capture_inputs', return_value={}), \
                     patch.object(ui, 'product_hashes', side_effect=ui.RunInterrupted(signal.SIGINT)):
                    code = ui.finalize_verification(runner, ROOT, ROOT/'build', {},
                        {'manifests': {}} if captured else None, signals, 0)
                self.assertEqual(runner.receipt['finalInputVerification'], 'completed')
                self.assertEqual(runner.receipt['finalArtifactVerification'],
                    ui.INCOMPLETE_AFTER_INTERRUPTION if captured else 'not-started')
                self.assertEqual(code, 130 if captured else 0)

    def test_successful_finalization_still_completes_both_checks(self):
        signals = []
        runner = self.runner(signals)
        with patch.object(ui, 'capture_inputs', return_value={}), \
             patch.object(ui, 'product_hashes', return_value={'manifests': {}}), \
             patch.object(ui, 'manifest_hashes', return_value={}):
            code = ui.finalize_verification(runner, ROOT, ROOT/'build', {}, {'manifests': {}}, signals, 0)
        self.assertEqual(code, 0)
        self.assertEqual(runner.receipt['status'], 'passed')
        self.assertEqual(runner.receipt['finalInputVerification'], 'completed')
        self.assertEqual(runner.receipt['finalArtifactVerification'], 'completed')

    def test_rollback_does_not_relabel_original_failure_as_post_settlement(self):
        for signum in [signal.SIGINT, signal.SIGTERM]:
            with self.subTest(signal=signum):
                root = self.fixture()
                def install(preparation):
                    preparation.signals.remember(bundle.PreparationInterrupted(signum))
                    raise OSError('installation failed before rollback')
                with patch.object(bundle._Preparation, 'install', install), self.assertRaises(bundle.PreparationError) as caught:
                    bundle.commit_preparation(root, [(root/'source', b'new')], [], {}, name='test')
                error = caught.exception
                self.assertEqual(error.settlement_outcome, 'rolled-back')
                self.assertEqual(error.exit_code, 128 + signum)
                self.assertIn('installation failed before rollback', str(error))
                self.assertNotIn('post-settlement failure', str(error))
                self.assertFalse((root/bundle._PENDING_NAME).exists())

    def rejected_mode(self, root, metadata_error=False):
        source = root/'source'
        source.write_bytes(b'original')
        source.chmod(0o640)
        original = bundle._persist_at
        def persist(fd, name, data, mode):
            if name.endswith('.rejected.partial') and metadata_error:
                raise OSError('rejection metadata disk full')
            original(fd, name, data, mode)
            if name.endswith('.candidate'):
                os.chmod(name, 0o777, dir_fd=fd)
        return source, patch.object(bundle, '_persist_at', persist)

    def test_rejected_stage_retains_ownership_and_reason_without_publishing(self):
        root = self.fixture()
        source, modes = self.rejected_mode(root)
        with modes, self.assertRaisesRegex(ValueError, 'preserve.*permissions'):
            bundle.commit_preparation(root, [(source, b'candidate')], [], {}, name='test')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertEqual(stat.S_IMODE(source.stat().st_mode), 0o640)
        records = list(root.glob('.trace-benchmark-history/*/*.rejected.json'))
        self.assertEqual(len(records), 1)
        record = json.loads(records[0].read_bytes())
        self.assertEqual(record['phase'], 'staging-rejected')
        self.assertEqual(record['file']['path'], 'source')
        self.assertEqual(record['file']['inputMode'], 0o640)
        self.assertEqual(record['file']['outputMode'], 0o777)
        self.assertEqual(record['file']['inputSHA256'], hashlib.sha256(b'original').hexdigest())
        self.assertEqual(record['file']['outputSHA256'], hashlib.sha256(b'candidate').hexdigest())
        candidate = root/record['file']['candidate']
        self.assertEqual(candidate.read_bytes(), b'candidate')
        self.assertEqual(record['file']['candidateIdentity'], [candidate.stat().st_dev, candidate.stat().st_ino])
        self.assertFalse((root/bundle._PENDING_NAME).exists())
        self.assertFalse((root/'.trace-test-preparation.json').exists())

    def test_rejection_metadata_failure_keeps_primary_error_and_candidate(self):
        root = self.fixture()
        source, modes = self.rejected_mode(root, metadata_error=True)
        with modes, self.assertRaisesRegex(ValueError, 'preserve.*permissions') as caught:
            bundle.commit_preparation(root, [(source, b'candidate')], [], {}, name='test')
        self.assertIn('rejection metadata disk full', str(caught.exception))
        candidate = next(root.glob('.trace-benchmark-history/*/*.candidate'))
        self.assertIn(str(candidate), str(caught.exception))
        self.assertEqual(candidate.read_bytes(), b'candidate')
        self.assertEqual(source.read_bytes(), b'original')
        self.assertEqual(len(list(root.glob('.trace-benchmark-history/*/*.candidate'))), 1)
        self.assertFalse((root/bundle._PENDING_NAME).exists())

    def generator_fixture(self, version):
        root = self.fixture()
        (root/'Scripts').mkdir()
        (root/'Trace.xcodeproj').mkdir()
        (root/'Trace.xcodeproj/fixture').write_text('unchanged')
        (root/'.mise.toml').write_text('[tools]\nxcodegen = "2.46.0"\n')
        script = root/'Scripts/check-project-drift.sh'
        script.write_bytes((ROOT/'Scripts/check-project-drift.sh').read_bytes())
        binary = root/'bin';binary.mkdir()
        fake = binary/'xcodegen'
        fake.write_text('#!/bin/sh\nif [ "$1" = "--version" ]; then echo "Version: '+version+'"; else touch "'+str(root/'generated')+'"; fi\n')
        fake.chmod(0o755)
        env = dict(os.environ, PATH=str(binary)+':'+os.environ['PATH'])
        return root, subprocess.run(['bash', str(script)], env=env, capture_output=True, text=True, timeout=10)

    def test_wrong_generator_is_rejected_before_generation(self):
        root, result = self.generator_fixture('2.49.0')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((root/'generated').exists())
        self.assertIn('2.46.0', result.stderr)
        self.assertIn('2.49.0', result.stderr)

    def test_matching_generator_is_logged_and_used(self):
        root, result = self.generator_fixture('2.46.0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((root/'generated').exists())
        self.assertIn('2.46.0', result.stdout)

    def test_pin_parser_obeys_tables_comments_and_version_objects(self):
        for config in ['[tools]\nxcodegen = "2.46.0" # pinned\n',
                       '[tools]\nxcodegen = {version = "2.46.0"}\n[other]\nxcodegen = "wrong"\n']:
            root, result = self.generator_fixture('2.46.0')
            (root/'.mise.toml').write_text(config)
            result = subprocess.run(['bash', str(root/'Scripts/check-project-drift.sh')],
                env=dict(os.environ, PATH=str(root/'bin')+':'+os.environ['PATH']), capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_pin_is_rejected_before_generation(self):
        for config in ['[other]\nxcodegen = "2.46.0"\n', '[tools]\nxcodegen = [broken\n']:
            root, _ = self.generator_fixture('2.46.0')
            (root/'generated').unlink()
            (root/'.mise.toml').write_text(config)
            result = subprocess.run(['/bin/bash', str(root/'Scripts/check-project-drift.sh')],
                env=dict(os.environ, PATH=str(root/'bin')+':'+os.environ['PATH']), capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('XcodeGen pin', result.stderr)
            self.assertFalse((root/'generated').exists())

    def test_missing_generator_prints_installation_hint(self):
        root, _ = self.generator_fixture('2.46.0')
        (root/'generated').unlink()
        (root/'bin/xcodegen').unlink()
        (root/'bin/python3').symlink_to(sys.executable)
        (root/'bin/dirname').symlink_to('/usr/bin/dirname')
        result = subprocess.run(['/bin/bash', str(root/'Scripts/check-project-drift.sh')],
            env=dict(os.environ, PATH=str(root/'bin')), capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 2)
        self.assertIn('mise install', result.stderr)
        self.assertFalse((root/'generated').exists())

    def test_duplication_exclusion_is_limited_to_historical_fixtures(self):
        content = (ROOT/'.sonarcloud.properties').read_text()
        settings = dict(line.split('=', 1) for line in content.splitlines() if line and not line.startswith('#'))
        self.assertEqual(settings, {'sonar.cpd.exclusions': 'Tests/Scripts/fixtures/qualification-layouts/**'})
        self.assertTrue(list(ROOT.glob(settings['sonar.cpd.exclusions']+'/*.swift')))


if __name__ == '__main__':
    unittest.main()
