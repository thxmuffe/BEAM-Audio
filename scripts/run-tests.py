#!/usr/bin/env python3
"""Sequential repository-wide test runner; unavailable tests never count as passed.

Three levels: automatic (unit, smoke, integration, e2e) by default;
regression (Session load and slow multi-round integration tests);
measurement (traffic and load measurements). --all runs everything.
"""
import argparse
from collections import Counter
from dataclasses import dataclass
import importlib.util
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import sys
import time
import threading

CORE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CORE/'tests/Swarm/control'))
from machine_load import Sampler
# Session load sizes for the regression level.
LOAD_DEVICES = (16, 100, 1000)
REGRESSION_TESTS = {
    'BEAM-Audio/tests/Audio/control/session-volume-integration.py',
    'BEAM-Audio/tests/Audio/control/cli-mix-level-integration.py',
    'BEAM-Audio/tests/Audio/control/audio-backup-integration.py [stream-sweep]',
    'BEAM-Audio/tests/Swarm/control/session-neighbours-integration.py',
    'BEAM-Audio/tests/Apps/control/cli-session-memory-integration.py',
    'AVOIN/tests/control/session-calibration-integration.py',
    'AVOIN/tests/control/calibration-clock-integration.py',
    'AVOIN/tests/control/calibration-playback-integration.py',
    'AVOIN/tests/control/session-volume-integration.py',
    'AVOIN/tests/control/automatic-rights-integration.py',
}
MEASUREMENT_TESTS = {
    'BEAM-Audio/tests/Swarm/control/gossip-load.py',
    'BEAM-Audio/tests/Audio/control/audio-relays.py',
}
# Tests whose file names do not follow the patterns in catalog().
NAMED_TESTS = {'smoke.py', 'naming-check.py', 'srtp-rejoin.py', 'clock-filter.py', 'engine-control.py',
               'gossip-load.py', 'audio-relays.py', 'session_report_test.py', 'process-lifetime.py'}
# Physical memory one load-test Device needs. They share a VM: 256 Devices were
# resident at 1.8 GB (measured 2026-12-28). A larger run swaps and times out.
DEVICE_MEMORY = 8 * 2**20


def physical_memory():
    if sys.platform == 'win32':
        import ctypes

        class Status(ctypes.Structure):
            _fields_ = [('length', ctypes.c_ulong), ('load', ctypes.c_ulong),
                        ('total', ctypes.c_ulonglong), ('available', ctypes.c_ulonglong),
                        ('page_total', ctypes.c_ulonglong), ('page_available', ctypes.c_ulonglong),
                        ('virtual_total', ctypes.c_ulonglong), ('virtual_available', ctypes.c_ulonglong),
                        ('extended', ctypes.c_ulonglong)]
        status = Status(length=ctypes.sizeof(Status))
        return status.total if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)) else None
    try:
        return os.sysconf('SC_PAGE_SIZE') * os.sysconf('SC_PHYS_PAGES')
    except (AttributeError, ValueError, OSError):
        return None  # unknown here: not checked


def prepare_tools(compile_reception=True):
    """Use the same repository-local Windows tools as the product build."""
    if sys.platform == 'win32':
        tools = CORE/'builds/intermediates/tools'
        bins = [CORE/'builds/intermediates/Windows/otp/bin', tools/'elixir/bin']
        os.environ['PATH'] = os.pathsep.join([*(str(p) for p in bins if p.is_dir()), os.environ.get('PATH', '')])
        for name, path in [('MIX_HOME', tools/'mix'), ('HEX_HOME', tools/'hex'), ('MIX_REBAR3', tools/'rebar3')]:
            os.environ.setdefault(name, str(path))
        # Multi-Device checks run a local Reception; compile it once.
        if compile_reception and (tools/'rebar3').is_file() and not (CORE/'builds/Swarm/Reception/default/lib/reception/ebin').is_dir():
            subprocess.run(['escript', str(tools/'rebar3'), 'compile'], cwd=CORE/'services/reception', check=True)


def files(root):
    for directory, names, filenames in os.walk(root):
        names[:] = sorted(n for n in names if n not in
            # Generated output, and agents' worktree copies under .claude.
            {'.git', '.claude', 'builds', '.build', '_build', 'deps', 'node_modules', '__pycache__'})
        for name in sorted(filenames):
            yield Path(directory) / name


@dataclass
class Test:
    name: str
    command: list
    cwd: Path
    platform: str = ''
    required: tuple = ()
    modules: tuple = ()
    variables: tuple = ()
    level: str = 'automatic'
    memory: int = 0

    def unavailable(self):
        if self.platform and sys.platform != self.platform:
            return f'requires {self.platform}; this host is {sys.platform}'
        if not shutil.which(str(self.command[0])):
            return f'missing command: {self.command[0]}'
        missing = [v for v in self.variables if not os.environ.get(v)]
        if missing:
            return 'missing environment setting: ' + ', '.join(missing)
        missing = [str(p) for p in self.required if not p.exists()]
        if missing:
            return 'missing build/prerequisite: ' + ', '.join(missing)
        total = physical_memory()
        if self.memory and total is not None and total < self.memory:
            return f'needs {self.memory/2**30:.0f} GB of memory; this host has {total/2**30:.0f} GB'
        missing = [m for m in self.modules if importlib.util.find_spec(m) is None]
        return 'missing Python module: ' + ', '.join(missing) if missing else ''


def unit_modules(project):
    """A rebar3 project's EUnit files: the core's are in tests/Audio, tests/Swarm and tests/Apps."""
    return [*project.glob('test/*.erl'), *project.glob('tests/*/unit/*.erl')]


def catalog(product, load_sizes=LOAD_DEVICES, scope='both'):
    result = []
    node = shutil.which('node') or 'node'
    roots = {'core': (CORE,), 'product': (product,), 'both': (CORE, product)}
    for root in roots[scope]:
        paths = list(files(root))
        for p in paths:
            label = f'{root.name}/{p.relative_to(root).as_posix()}'
            if p.name == 'rebar.config' and unit_modules(p.parent):
                rebar = CORE/'builds/intermediates/tools/rebar3'
                command = ['escript', str(rebar)] if sys.platform == 'win32' and rebar.is_file() else ['rebar3']
                result.append(Test(label+' (EUnit)', command + ['do', 'compile,', 'eunit'], p.parent))
            elif p.name == 'mix.exs' and (p.parent/'test').is_dir():
                result.append(Test(label+' (ExUnit)', [shutil.which('mix') or 'mix', 'test'], p.parent))
            elif p.name == 'Package.swift' and (p.parent/'Tests').is_dir():
                result.append(Test(label+' (Swift)', ['swift', 'test', '--package-path', str(p.parent),
                    '--scratch-path', str(root/'builds/test-artifacts'/p.parent.name)], p.parent, 'darwin'))
        for directory in sorted({p.parent for p in paths if p.name.endswith('.test.mjs')}):
            result.append(Test(f'{root.name}/{directory.relative_to(root).as_posix()} (Node)',
                [node, '--test', *map(str, sorted(directory.glob('*.test.mjs')))], directory))
        for p in paths:
            relative = p.relative_to(root).as_posix()
            # The core keeps tests/Audio, tests/Swarm and tests/Apps; a product has one tests folder.
            area = re.sub(r'^tests/(Audio|Swarm|Apps)/', 'tests/', relative)
            if relative == 'src/Apps/WebApp/tests/device-view-browser.mjs':
                chrome = os.environ.get('BA_TEST_CHROME') or ('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
                    if sys.platform == 'darwin' else 'C:/Program Files/Google/Chrome/Application/chrome.exe')
                result.append(Test(f'{root.name}/{relative} (Chromium)',
                    [node, str(p)], root, required=(Path(chrome),)))
            python = p.suffix == '.py' and (p.name.startswith('test_') or
                (area.startswith('tests/') and (p.name.endswith(('-smoke.py', '-integration.py', '-e2e.py'))
                 or p.name in NAMED_TESTS)))
            if not python and not (area.startswith('tests/') and p.suffix == '.escript'):
                continue
            command = [sys.executable, str(p)] if python else ['escript', str(p)]
            platform, required, modules = '', [], ()
            if area.startswith('tests/apple/'):
                platform = 'darwin'
            if p.name in ('srtp-rejoin.py', 'engine-control.py'):
                platform = 'darwin'
                required.append(CORE/'builds/intermediates/engine-deps/macOS/lib/libsrtp2.a')
            # The simulated room (room_engine.cpp) is built with Xcode.
            if p.name in ('session-calibration-integration.py', 'calibration-clock-integration.py', 'calibration-playback-integration.py',
                          'measure-over-music-integration.py', 'session-volume-integration.py'):
                platform = 'darwin'
                required.append(CORE/'builds/intermediates/engine-deps/macOS/lib/libsrtp2.a')
            if p.name == 'clock-filter.py':
                platform = 'darwin'
                required.append(CORE/'builds/intermediates/engine-deps/macOS/include/nlohmann')
            # The Windows app's own tests build with MSVC.
            if relative.startswith('src/Apps/Windows/tests/'):
                platform = 'win32'
            # The MCP client library is an optional install (pip install mcp).
            if relative == 'tests/Apps/mcp/test_integration.py':
                modules = ('mcp',)
            if area.startswith('tests/Windows/'):
                platform = 'win32'
                if root == product:
                    required.append(product/('builds/WebApp' if p.name == 'web-session-rejoin-integration.py'
                                             else 'builds/Windows/AVOIN'))
            if area == 'tests/Reception/release-smoke.py':
                required.append(CORE/'builds/Swarm/Reception/default/rel/reception/bin')
            # Lab VM code (bash, load average, POSIX file modes) runs on Linux; macOS can test it too.
            if (area.startswith('tests/lab/azure/') or p.name == 'test_azure_status.py') and sys.platform == 'win32':
                platform = 'linux'
            if (area.startswith('tests/control/cli-') and p.name != 'cli-self-listen-integration.py') or p.name in (
                    'desktop-web-instances-smoke.py',):
                platform = 'darwin'
            if area.startswith('tests/control/'):
                required.append(CORE/'builds/intermediates/control/default/lib/ba_device/ebin')
            if p.name == 'desktop-web-instances-smoke.py':
                required.append(CORE/'builds/Apps/webapp/assets/index.html')
            if p.name == 'audio-backup-integration.py' or area.startswith('tests/control/automatic-'):
                required.extend((CORE/'builds/Audio'/('ba_audio_engine.exe' if os.name == 'nt' else 'ba_audio_engine'),
                                 CORE/'builds/Audio'/('ba_synth.exe' if os.name == 'nt' else 'ba_synth'),
                                 CORE/'builds/Swarm/Reception/default/lib/reception/ebin'))
            if p.name in ('measure-over-music-integration.py', 'cli-synth-tones-integration.py', 'cli-self-listen-integration.py', 'cli-mix-level-integration.py',
                          'cli-response-time-rights-integration.py'):
                exe = '.exe' if os.name == 'nt' else ''
                required.extend(CORE/'builds/Audio'/f'{name}{exe}' for name in ('ba_audio_engine', 'ba_synth', 'ba_analysis'))
            variants = [('default', [])]
            if p.name == 'audio-backup-integration.py':
                variants.append(('stream-sweep', ['--stream-sweep']))
            if area == 'tests/macOS/audio-engine-sync.escript':
                variants.append(('routing', ['--routing']))
                variants.append(('recording', ['--recording']))
            if p.name in ('gossip-load.py', 'audio-relays.py'):
                required.extend((CORE/'builds/intermediates/control/default/lib/ba_device/ebin',
                                 CORE/'builds/Swarm/Reception/default/lib/reception/ebin'))
            for name, args in variants:
                test_name = f'{root.name}/{relative} [{name}]'
                base_name = f'{root.name}/{relative}'
                level = ('measurement' if base_name in MEASUREMENT_TESTS or test_name in MEASUREMENT_TESTS
                         else 'regression' if base_name in REGRESSION_TESTS or test_name in REGRESSION_TESTS
                         else 'automatic')
                result.append(Test(test_name, command+args,
                    p.parent if p.name.startswith('test_') else root, platform, tuple(required), modules, (), level=level))
    if scope == 'product':
        return result
    load = CORE/'tests/Swarm/control/session-load.py'
    for devices in load_sizes:
        required = (CORE/'builds/intermediates/control/default/lib/ba_device/ebin',)
        result.append(Test(f'{CORE.name}/tests/Swarm/control/session-load.py [{devices} Devices]',
            [sys.executable, str(load), '--devices', str(devices)], CORE,
            required=required, level='regression', memory=devices*DEVICE_MEMORY))
    # Integration scripts load the default core ebin, not EUnit's test profile.
    # Build it first, even on a checkout where only test-profile artifacts exist.
    result.sort(key=lambda t: (not t.name.startswith(CORE.name+'/'),
                               t.name != f'{CORE.name}/rebar.config (EUnit)'))
    return result


def run(test, env, log, verbose=False):
    """The test's exit code; its output goes to the console and to log.
    CPU and memory samples go to the log, and with verbose to the console too."""
    child_env = dict(env, BA_TEST_RESOURCE_SAMPLER='1')
    with subprocess.Popen(test.command, cwd=test.cwd, env=child_env,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process, open(log, 'wb') as file:
        lock = threading.Lock()
        def emit(line, console=True, record=True):
            data = line.encode() + b'\n' if isinstance(line, str) else line
            with lock:
                if console:
                    if hasattr(sys.stdout, 'buffer'):
                        sys.stdout.buffer.write(data)
                    else:
                        sys.stdout.write(data.decode(errors='replace'))
                    sys.stdout.flush()
                if record:
                    file.write(data)
                    file.flush()
        with Sampler(pid=process.pid, emit=lambda line: emit(line, console=verbose, record=False),
                     record=lambda line: emit(line, console=False)):
            for line in process.stdout:
                emit(line)
    return process.returncode


def failure_excerpt(text, limit=6, width=300):
    """What failed, from a test's log: the exception and its message, and the
    file:line it came from. Python tracebacks, Node errors, Swift/XCTest
    `file:line: error:` lines and `FAIL` lines are recognised; otherwise the last lines."""
    lines = [l.rstrip() for l in text.splitlines() if l.strip() and not l.startswith('[resources')]
    cut = lambda l: l if len(l) <= width else l[:width] + ' …'
    found = []
    trace = max((i for i, l in enumerate(lines) if l.startswith('Traceback (most recent call last)')), default=None)
    if trace is not None:
        rest = lines[trace+1:]
        frames = [(m.group(1), m.group(2), rest[i+1].strip() if i+1 < len(rest) and not rest[i+1].lstrip().startswith('File ') else '')
                  for i, l in enumerate(rest) if (m := re.match(r'\s*File "(.+)", line (\d+)', l))]
        error = next((l for l in rest if re.match(r'[A-Za-z_.]*(Error|Exception|Exit)\b', l)), rest[-1] if rest else '')
        found.append(cut(error))
        for path, number, code in frames[-3:][::-1]:
            found.append(cut(f'  at {path}:{number}' + (f'   {code}' if code else '')))
    else:
        node = next((i for i, l in enumerate(lines) if l.startswith('Error:') or re.match(r'\w*Error: ', l)), None)
        if node is not None:
            found.append(cut(lines[node]))
            found += [cut('  ' + l.strip()) for l in lines[node+1:node+3] if l.strip().startswith('at ')]
        found += [cut(l) for l in lines if re.search(r'\.\w+:\d+: error: ', l)][:limit]
        found += [cut(l) for l in lines if l.startswith('FAIL')][:limit]
    return (found or [cut(l) for l in lines[-3:]])[:limit]


def unit_counts(text):
    """(tests, failed) from a unit test suite's output, or None when it printed no total.
    EUnit and ExUnit, Swift and Node each have their own last line."""
    text = re.sub(r'\x1b\[[0-9;]*m', '', text)
    if found := re.findall(r'^\D*(\d+) tests?, (\d+) failures?', text, re.M):
        return tuple(map(int, found[-1]))
    if found := re.findall(r'Executed (\d+) tests?, with (?:\d+ tests? skipped and )?(\d+) failures?', text):
        return tuple(map(int, found[-1]))
    node = dict(re.findall(r'^(?:ℹ|#) (tests|fail) (\d+)', text, re.M))
    return (int(node['tests']), int(node['fail'])) if len(node) == 2 else None


def unit_lines(results):
    """One line per unit test suite, and their total."""
    suites = [(r, r['unit_tests']) for r in results if r.get('unit_tests')]
    if not suites:
        return []
    count = lambda tests, failed: f'{tests-failed} passed, {failed} failed' if failed else f'{tests} passed'
    return ['Unit tests: ' + count(*map(sum, zip(*(units for _, units in suites))))] + [
        f'    {count(*units)} · {r["name"]}' for r, units in suites]


def execute(tests, env, folder=None, verbose=False):
    """Run tests in order. A failed test's output stays in folder/logs."""
    logs = Path(folder or tempfile.mkdtemp(prefix='ba-test-logs-'))/'logs'
    logs.mkdir(parents=True, exist_ok=True)
    results = []
    for index, test in enumerate(tests, 1):
        print(f'\n== [{index}/{len(tests)}] {test.name}', flush=True)
        reason, started = test.unavailable(), time.monotonic()
        status, code, log = 'UNAVAILABLE', None, logs/f'{index:02d}.log'
        if not reason:
            try:
                code = run(test, env, log, verbose)
                status = 'PASSED' if code == 0 else 'FAILED'
            except OSError as error:
                reason = str(error)
        unit = re.search(r'\((EUnit|EUnit modules|ExUnit|Swift|Node)\)$', test.name)
        units = unit_counts(log.read_text(errors='replace')) if unit and code is not None else None
        if status != 'FAILED':
            log.unlink(missing_ok=True)
        results.append(dict(name=test.name, status=status, exit_code=code, reason=reason,
                            seconds=round(time.monotonic()-started, 3), command=test.command, unit_tests=units,
                            log=str(log) if status == 'FAILED' else None,
                            failure=failure_excerpt(log.read_text(errors='replace')) if status == 'FAILED' else None))
        print(f'== {test.name}: {status}' + (f' — {reason}' if reason else ''), flush=True)
    return results


def exit_code(results):
    if any(r['status'] == 'FAILED' for r in results):
        return 1
    return 2 if any(r['status'] != 'PASSED' for r in results) else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scope', choices=('core','product','both'), default='both')
    parser.add_argument('--product-root', type=Path, default=Path(os.environ.get('AVOIN_ROOT', CORE.parent/'AVOIN')))
    parser.add_argument('--list', action='store_true', help='List all suites/variants without executing')
    regression = parser.add_mutually_exclusive_group()
    regression.add_argument('--level', choices=('automatic', 'regression', 'measurement', 'all'), default='automatic',
                            help='Test level to run (default: automatic)')
    regression.add_argument('--all', action='store_true', help='Run all levels (automatic, regression, measurement)')
    regression.add_argument('--regression-size', type=int, choices=LOAD_DEVICES,
                            help='Run automatic tests plus one Session load regression')
    parser.add_argument('--verbose', action='store_true', help='Also print CPU and memory each second; failed tests always have them in their log')
    parser.add_argument('--match', help='Run only names containing this string; explicitly a partial run')
    parser.add_argument('words', nargs='*', metavar='list | all | NAME', help='the same as --list, --all and --match NAME')
    args = parser.parse_intermixed_args()
    for word in args.words:
        if word in ('list', 'all'):
            setattr(args, word, True)
        elif word == 'help':
            parser.print_help()
            return 0
        elif args.match:
            parser.error('only one test name at a time')
        else:
            args.match = word
    product = args.product_root.resolve()
    if args.scope != 'core' and not (product/'src/Apps').is_dir():
        parser.error(f'AVOIN product checkout not found: {product}')
    prepare_tools(not args.list and args.scope != 'product')
    level_choice = 'all' if args.all else args.level
    tests = catalog(product, scope=args.scope)
    in_level = lambda t: (level_choice in ('all', t.level)
                          or t.name.endswith(f'session-load.py [{args.regression_size} Devices]'))
    selected = [t for t in tests if in_level(t) and (not args.match or args.match in t.name)]
    if args.match:
        # Also match individual EUnit modules and Node test files by name, unless their whole suite already ran.
        for t in tests:
            if t in selected or not in_level(t):
                continue
            if t.name.endswith('(EUnit)'):
                modules = sorted(m.stem for m in unit_modules(t.cwd) if args.match in m.stem)
                if modules:
                    selected.append(Test(f'{t.cwd.name}/test/{",".join(modules)} (EUnit modules)',
                                         t.command[:-1] + ['eunit', '--module=' + ','.join(modules)], t.cwd))
            elif t.name.endswith('(Node)'):
                found = [f for f in t.command[2:] if args.match in Path(f).name]
                if found:
                    selected.append(Test(f'{t.name[:-7]}/{",".join(Path(f).name for f in found)} (Node)',
                                         t.command[:2] + found, t.cwd))
    if args.scope == 'both':
        selected.sort(key=lambda t: product in t.cwd.parents or t.cwd == product)
    if not selected:
        if args.match:
            parser.error('no matching tests')
        print(f'0 registered {level_choice} tests for scope {args.scope}; nothing to run.')
        return 0
    if args.list:
        for test in selected:
            reason = test.unavailable()
            print(f'{test.name} ({test.level})' + (' — UNAVAILABLE: '+reason if reason else ''))
        print(f'{len(selected)}/{len(tests)} registered suites/scenarios; no tests executed.')
        return 0
    env = dict(os.environ, BEAM_AUDIO_ROOT=str(CORE), AVOIN_ROOT=str(product), BA_TEST_ERL=shutil.which('erl') or 'erl')
    env.setdefault('ERL_LIBS', str(CORE/'builds/intermediates/control/default/lib'))
    env.setdefault('REBAR_CACHE_DIR', str(CORE/'builds/intermediates/rebar-cache'))
    if sys.platform == 'darwin':
        env.setdefault('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer')
        if Path('/opt/homebrew/opt/openssl@3/lib').exists():
            env.setdefault('BA_TEST_NATIVE_LIBRARY_DIR', '/opt/homebrew/opt/openssl@3/lib')
    folder = (product if args.scope == 'product' else CORE)/'builds/test-results'/time.strftime('%Y%m%d-%H%M%S')
    folder.mkdir(parents=True, exist_ok=True)
    print('Running registered tests sequentially; some open windows or contact public Reception.\n'
          'Failures do not stop subsequent tests. Unavailable tests make the run incomplete.', flush=True)
    results = execute(selected, env, folder, args.verbose)
    report = folder/'summary.json'
    report.write_text(json.dumps(dict(registered=len(tests), selected=len(selected), results=results), indent=2)+'\n')
    # Failures come last, so a small terminal shows them without scrolling.
    print(f'\n== Final summary ({len(selected)}/{len(tests)} selected) · report: {report}')
    for line in unit_lines(results):
        print(line)
    for status in ('UNAVAILABLE', 'FAILED'):
        for r in (r for r in results if r['status'] == status):
            print(f'{status}: {r["name"]}' + (f' — {r["reason"]}' if r['reason'] else ''))
            for line in r.get('failure') or []:
                print(f'    {line}')
            if r.get('log'):
                print(f'    log: {r["log"]}')
    counts = Counter(r['status'] for r in results)
    print(' · '.join(f'{s} {counts[s]}' for s in ('PASSED', 'UNAVAILABLE', 'FAILED')))
    level = (f'automatic and {args.regression_size}-Device regression' if args.regression_size
             else 'all (automatic, regression, measurement)' if level_choice == 'all'
             else level_choice)
    expected_count = len([t for t in tests if in_level(t)])
    print(f'ALL registered {level} tests passed.' if len(selected)==expected_count and exit_code(results)==0
          else f'{counts["FAILED"]} FAILED (listed above).' if counts['FAILED']
          else 'Incomplete or limited to a subset; nothing failed.')
    return exit_code(results)


if __name__ == '__main__':
    sys.exit(main())
