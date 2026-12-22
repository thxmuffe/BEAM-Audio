"""Local Reception fixture for integration tests: start_reception() runs Reception
on loopback; ERL is the Windows app runtime used to run test Devices."""
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
APP_ROOT = Path(os.environ.get("OPENSOUND_ROOT", ROOT.parent / "OpenSound"))
APP = APP_ROOT / 'builds/Windows/OpenSound'
import shutil
# Windows uses the app's bundled runtime; macOS the installed erl.
ERL = Path(os.environ.get('BA_TEST_ERL', APP / 'runtime/bin/erl.exe' if os.name == 'nt' else shutil.which('erl') or 'erl'))


def start_reception(port):
    paths = sorted((ROOT / 'builds/Reception/default/lib').glob('*/ebin'))
    assert paths, 'Compile Reception first: services/reception/build.sh'
    env = {name: value for name, value in os.environ.items() if not name.startswith('BA_TURN_')}
    env.update(PORT=str(port), BA_RECEPTION_BIND='127.0.0.1')
    proc = subprocess.Popen([str(ERL), '-noshell', '-noinput', '-pa', *map(str, paths),
                             '-eval', '{ok,_}=application:ensure_all_started(reception,permanent).'], env=env,
                            stdout=None if '--verbose' in sys.argv else subprocess.DEVNULL,
                            stderr=None if '--verbose' in sys.argv else subprocess.DEVNULL)
    for _ in range(100):
        if proc.poll() is not None:
            raise RuntimeError('Reception startup failed')
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{port}/health', timeout=.2):
                return proc
        except OSError:
            time.sleep(.1)
    proc.kill()
    proc.wait()
    raise TimeoutError('Reception startup')
