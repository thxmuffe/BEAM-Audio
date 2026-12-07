"""Runner behavior checks; no application, hardware or network is opened."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('repository_test_runner', Path(__file__).with_name('run-tests.py'))
runner = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = runner
spec.loader.exec_module(runner)


class RunnerTests(unittest.TestCase):
    def test_background_samples_share_test_log_without_changing_test_exit(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder)/'slow.log'
            test = runner.Test('slow', [sys.executable, '-u', '-c',
                'import os,time; print("child sampler:", os.environ["BA_TEST_RESOURCE_SAMPLER"]); time.sleep(1.2); raise SystemExit(7)'], Path(folder))
            console = io.StringIO()
            with contextlib.redirect_stdout(console), patch.dict(os.environ, {}, clear=True), \
                 patch('machine_load.Machine') as machine, patch('machine_load.Devices.line', return_value='RSS sample'):
                machine.return_value.line.return_value = 'CPU sample'
                machine.return_value.compact = 'CPU short'
                machine.return_value.total_gib = 24
                self.assertEqual(runner.run(test, dict(os.environ), log), 7)
            text = log.read_text()
            self.assertIn('child sampler: 1', text)
            self.assertIn('CPU sample', text)
            self.assertIn('RSS sample', text)
            self.assertIn('CPU short', console.getvalue())
            self.assertNotIn('CPU sample', console.getvalue())
            self.assertNotIn('RSS sample', console.getvalue())

    def test_failure_and_unavailable_do_not_stop_later_tests(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            tests = [runner.Test('failure', [sys.executable, '-c', 'raise SystemExit(7)'], root),
                     runner.Test('missing', [sys.executable], root, required=(root/'absent',)),
                     runner.Test('later', [sys.executable, '-c', 'from pathlib import Path; Path("ran").touch()'], root)]
            with contextlib.redirect_stdout(io.StringIO()):
                results = runner.execute(tests, dict(os.environ))
            self.assertEqual(['FAILED', 'UNAVAILABLE', 'PASSED'], [r['status'] for r in results])
            self.assertTrue((root/'ran').exists())
            self.assertEqual(1, runner.exit_code(results))
            self.assertEqual(2, runner.exit_code(results[1:]))
            self.assertEqual(0, runner.exit_code(results[2:]))

    def test_inventory_contains_all_discovered_runners_and_audio_cases(self):
        tests = runner.catalog(runner.CORE.parent/'OpenSound')
        self.assertEqual(f'{runner.CORE.name}/rebar.config (EUnit)', tests[0].name)
        self.assertEqual(['do', 'compile,', 'eunit'], tests[0].command[-3:])
        paths = {str(Path(t.command[1]).resolve()) for t in tests if len(t.command)>1}
        for p in runner.files(runner.CORE/'tests'):
            if p.name.endswith(('-smoke.py', '-e2e.py', '.escript')) or p.name in {'smoke.py', 'naming-check.py'}:
                self.assertIn(str(p.resolve()), paths, str(p))
        self.assertTrue(any('src/webapp/rebar.config' in t.name for t in tests))
        self.assertTrue(any('OpenSoundKit/Package.swift' in t.name for t in tests))
        self.assertFalse(any('/.claude/' in t.name for t in tests), 'agent worktree copies are not tests')

    def test_regression_level_is_session_load_at_three_sizes(self):
        tests = runner.catalog(runner.CORE.parent/'OpenSound')
        regression = [t for t in tests if t.level == 'regression']
        self.assertEqual(['16', '100', '1000'], [t.command[-1] for t in regression])
        self.assertTrue(all(t.command[1].endswith('session-load.py') for t in regression))
        self.assertFalse(any('session-load' in t.name for t in tests if t.level == 'automatic'))

    def test_a_load_too_large_for_this_host_is_unavailable(self):
        total = runner.physical_memory()
        if total is None:
            self.skipTest('physical memory unknown on this host')
        test = runner.Test('load', [sys.executable], Path('.'), memory=total+1)
        self.assertIn('needs', test.unavailable())
        self.assertEqual('', runner.Test('load', [sys.executable], Path('.'), memory=1).unavailable())


if __name__ == '__main__':
    unittest.main()
