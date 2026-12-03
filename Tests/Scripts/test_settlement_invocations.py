"""All supported individual/discovery command styles load sibling test support."""
import os
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SettlementInvocationTests(unittest.TestCase):
    def test_script_module_path_and_discovery_modes(self):
        cases = [
            ('test_portable_settlement', 'PortableSettlementTests', 'test_v3_seal_binds_stable_transaction_without_persisted_identity'),
            ('test_logical_settlement', 'LogicalSettlementTests', 'test_legacy_empty_and_v1_state_remain_usable'),
            ('test_crash_boundary_support', 'CrashBoundarySupportTests', 'test_timeout_configuration_is_bounded_and_checked_before_launch')]
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1')
        env.pop('PYTHONPATH', None)
        for module, cls, method in cases:
            commands = [
                [f'Tests/Scripts/{module}.py', f'{cls}.{method}'],
                ['-m', 'unittest', f'Tests.Scripts.{module}.{cls}.{method}'],
                ['-m', 'unittest', f'Tests/Scripts/{module}.py', '-k', method],
                ['-m', 'unittest', 'discover', '-s', 'Tests/Scripts', '-p', module+'.py', '-k', method]]
            for args in commands:
                with self.subTest(module=module, args=args):
                    result = subprocess.run([sys.executable, '-B', *args], cwd=ROOT, env=env,
                                            capture_output=True, text=True, timeout=60)
                    evidence = result.stdout+'\n'+result.stderr
                    self.assertEqual(result.returncode, 0, evidence)
                    self.assertIn('Ran 1 test', evidence)
                    self.assertNotIn('skipped', evidence)


if __name__ == '__main__': unittest.main()
