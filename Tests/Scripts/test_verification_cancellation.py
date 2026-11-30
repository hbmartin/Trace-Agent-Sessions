import importlib.util
import json
from pathlib import Path
import signal
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[2]
spec=importlib.util.spec_from_file_location('ui_fixture_tests',ROOT/'Tests/Scripts/test_background_ui_verification.py')
fixtures=importlib.util.module_from_spec(spec);spec.loader.exec_module(fixtures)
ui=fixtures.module


class VerificationCancellationTests(unittest.TestCase):
    def test_all_main_hashing_entries_receive_current_cancellation(self):
        driver=fixtures.BackgroundUIVerificationTests()
        for reuse in [False,True]:
            for interruption_at in range(1,7):
                with self.subTest(reuse=reuse,hashingCall=interruption_at), tempfile.TemporaryDirectory() as temp:
                    area=Path(temp); derived=area/'derived'
                    if reuse:
                        driver.products(derived)
                        ui.record_preparation(derived,{'revision':'fixture'},driver.context())
                    original=ui.product_hashes; calls=[]
                    def hashes(*args,**kwargs):
                        self.assertIn('check_cancelled',kwargs)
                        calls.append(True)
                        if len(calls)==interruption_at:
                            signal.getsignal(signal.SIGTERM)(signal.SIGTERM,None)
                        return original(*args,**kwargs)
                    output=area/'attempt'
                    with patch.object(ui,'product_hashes',side_effect=hashes):
                        result=driver.invoke(output,derived=derived if reuse else None)
                    self.assertGreaterEqual(len(calls),interruption_at)
                    self.assertEqual(result,143)
                    receipt=json.loads((output/'verification.json').read_text())
                    self.assertEqual(receipt['status'],'interrupted')
                    self.assertFalse(any(v['status']=='running' for v in receipt['tests']))
                    if interruption_at<= (3 if not reuse else 2):self.assertEqual(receipt['tests'],[])
                    self.assertNotIn('finalizationErrors',receipt)

    def test_final_input_and_artifact_cancellation_are_incomplete_not_errors(self):
        for target in ['inputs','artifacts','manifests']:
            with self.subTest(target=target), tempfile.TemporaryDirectory() as temp:
                runner=ui.Runner(Path(temp)/'attempt',{})
                runner.receipt.update(status='finalizing',executionOutcome={'status':'passed'})
                def cancel(*args,**kwargs):
                    runner.observe_signal(signal.SIGTERM)
                    runner.check_cancelled()
                with patch.object(ui,'capture_inputs',side_effect=cancel if target=='inputs' else lambda *a,**k:{'revision':'fixture'}), \
                     patch.object(ui,'product_hashes',side_effect=cancel if target=='artifacts' else lambda *a,**k:{'manifests':{},'products':{}}), \
                     patch.object(ui,'manifest_hashes',side_effect=cancel if target=='manifests' else lambda *a,**k:{}):
                    result=ui.finalize_verification(runner,ROOT,Path(temp),{'revision':'fixture'},{'manifests':{},'products':{}},runner.pending_signals,0)
                self.assertEqual(result,143); self.assertEqual(runner.receipt['status'],'interrupted')
                key='finalInputVerification' if target=='inputs' else 'finalArtifactVerification'
                self.assertEqual(runner.receipt[key],'not completed after interruption')
                self.assertNotIn('finalizationErrors',runner.receipt)

    def test_pending_hashing_cancellation_creates_no_case_record(self):
        with tempfile.TemporaryDirectory() as temp:
            runner=ui.Runner(Path(temp)/'attempt',{}); runner.observe_signal(signal.SIGTERM)
            with patch.object(runner,'command') as command, self.assertRaises(ui.RunInterrupted):
                ui.run_case(runner,['unused'],'TraceUITests/TraceUITests/testExample',1,360)
            command.assert_not_called(); self.assertEqual(runner.receipt['tests'],[])

    def test_stream_and_manifest_hashing_stop_between_blocks(self):
        driver = fixtures.BackgroundUIVerificationTests()
        with tempfile.TemporaryDirectory() as temp:
            derived = Path(temp) / 'derived'
            driver.products(derived)
            large = derived / 'Build/Products/Debug/large'
            large.write_bytes(b'x' * (3 * 1024 * 1024))
            reads = []
            original_open = Path.open

            class TrackedStream:
                def __init__(self, stream):
                    self.stream = stream
                def __enter__(self):
                    self.stream.__enter__()
                    return self
                def __exit__(self, *args):
                    return self.stream.__exit__(*args)
                def read(self, size):
                    result = self.stream.read(size)
                    reads.append(len(result))
                    return result

            def open_stream(path, *args, **kwargs):
                stream = original_open(path, *args, **kwargs)
                return TrackedStream(stream) if path == large else stream

            def cancel_after_actual_read():
                if reads:
                    raise ui.RunInterrupted(signal.SIGTERM)

            with patch.object(Path, 'open', open_stream), self.assertRaises(ui.RunInterrupted):
                ui.product_hashes(derived, check_cancelled=cancel_after_actual_read)
            self.assertEqual(reads, [1024 * 1024], 'Cancellation must reach block hashing, not just directory traversal')
            with self.assertRaises(ui.RunInterrupted):
                ui.manifest_hashes(derived, check_cancelled=lambda: (_ for _ in ()).throw(ui.RunInterrupted(signal.SIGTERM)))


if __name__=='__main__':unittest.main()
