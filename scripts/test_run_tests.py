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
    def test_failure_excerpt_names_the_exception_and_the_line(self):
        python = ('[resources 1] noise\nTraceback (most recent call last):\n  File "/x/t.py", line 118, in <module>\n'
                  '    main()\n  File "/x/t.py", line 84, in main\n    connect(a, x)\nAssertionError: State did not converge: {}\n')
        self.assertEqual(runner.failure_excerpt(python),
                         ['AssertionError: State did not converge: {}', '  at /x/t.py:84   connect(a, x)', '  at /x/t.py:118   main()'])
        node = 'file:///x/b.mjs:95\n const until=1;\n\nError: Browser condition timed out: ok\n    at until (file:///x/b.mjs:95:139)\n'
        self.assertEqual(runner.failure_excerpt(node), ['Error: Browser condition timed out: ok', '  at until (file:///x/b.mjs:95:139)'])
        swift = "/x/T.swift:113: error: -[T testA] : XCTAssertTrue failed - Opens on the page\nTest Case failed\n"
        self.assertEqual(runner.failure_excerpt(swift), ["/x/T.swift:113: error: -[T testA] : XCTAssertTrue failed - Opens on the page"])
        self.assertEqual(runner.failure_excerpt('FAIL module not in a layer: ba_x\n'), ['FAIL module not in a layer: ba_x'])

    def test_unit_test_suites_are_counted_in_the_summary(self):
        self.assertEqual(runner.unit_counts('\x1b[0;32m.\x1b[0m\nFinished in 19.2 seconds\n\x1b[0;32m544 tests, 0 failures\n\x1b[0m'), (544, 0))
        self.assertEqual(runner.unit_counts('Executed 4 tests, with 0 failures (0 unexpected)\nExecuted 21 tests, with 1 failure (0 unexpected)\n'), (21, 1))
        self.assertEqual(runner.unit_counts('ℹ tests 116\nℹ pass 116\nℹ fail 0\n'), (116, 0))
        self.assertIsNone(runner.unit_counts('Error: could not compile\n'))
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
            results = runner.execute([runner.Test(name, [sys.executable, '-c', f'print("{line}"); raise SystemExit({code})'], Path(folder))
                for name, line, code in (('a (EUnit)', '5 tests, 0 failures', 0), ('b (ExUnit)', '7 tests, 2 failures', 1),
                                         ('smoke', '9 tests, 0 failures', 0))], dict(os.environ), folder)
        self.assertEqual(runner.unit_lines(results), ['Unit tests: 10 passed, 2 failed', '    5 passed · a (EUnit)', '    5 passed, 2 failed · b (ExUnit)'])
        self.assertEqual(runner.unit_lines([]), [])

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
                quiet = console.getvalue()
                self.assertEqual(runner.run(test, dict(os.environ), log, verbose=True), 7)
            text = log.read_text()
            self.assertIn('child sampler: 1', quiet)
            self.assertNotIn('CPU', quiet)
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
        tests = runner.catalog(runner.CORE.parent/'AVOIN', scope='core')
        self.assertEqual(f'{runner.CORE.name}/rebar.config (EUnit)', tests[0].name)
        self.assertEqual(['do', 'compile,', 'eunit'], tests[0].command[-3:])
        paths = {str(Path(t.command[1]).resolve()) for t in tests if len(t.command)>1}
        for p in runner.files(runner.CORE/'tests'):
            if p.name.endswith(('-smoke.py', '-e2e.py', '.escript')) or p.name in {'smoke.py', 'naming-check.py'}:
                self.assertIn(str(p.resolve()), paths, str(p))
        self.assertTrue(any('src/Apps/webapp/rebar.config' in t.name for t in tests))
        self.assertTrue(all(t.name.startswith(runner.CORE.name+'/') for t in tests))
        self.assertFalse(any('/.claude/' in t.name for t in tests), 'agent worktree copies are not tests')

    def test_every_runnable_test_script_belongs_to_a_level(self):
        # Checks that play sound or need a person, tools that read other runs' results, neighbour comparisons and offline experiments.
        manual = {'acoustic-tones.py', 'system-audio-recording.py', 'system-audio-route.py', 'gossip_latency.py',
                  'neighbour-baseline.py', 'neighbour-comparison.py', 'neighbour_swaps.py', 'playback-markers.py'}
        registered = {str(Path(a).resolve()) for t in runner.catalog(runner.CORE.parent/'AVOIN', scope='core') for a in t.command[1:]}
        missing = [p.name for p in runner.files(runner.CORE/'tests')
                   if p.suffix == '.py' and '__main__' in p.read_text(encoding='utf-8') and str(p.resolve()) not in registered]
        self.assertEqual(manual, set(missing))

    def test_regression_level_is_session_load_at_three_sizes(self):
        tests = runner.catalog(runner.CORE.parent/'AVOIN', scope='core')
        regression = [t for t in tests if t.level == 'regression']
        load_tests = [t for t in regression if t.command[1].endswith('session-load.py')]
        self.assertEqual(['16', '100', '1000'], [t.command[-1] for t in load_tests])
        self.assertFalse(any('session-load' in t.name for t in tests if t.level == 'automatic'))
        self.assertTrue(any('gossip-load' in t.name for t in tests if t.level == 'measurement'))

    def test_a_load_too_large_for_this_host_is_unavailable(self):
        total = runner.physical_memory()
        if total is None:
            self.skipTest('physical memory unknown on this host')
        test = runner.Test('load', [sys.executable], Path('.'), memory=total+1)
        self.assertIn('needs', test.unavailable())
        self.assertEqual('', runner.Test('load', [sys.executable], Path('.'), memory=1).unavailable())


if __name__ == '__main__':
    unittest.main()
