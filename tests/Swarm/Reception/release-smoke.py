"""Boot the packaged Reception release on a temporary loopback port.
Build it first: rebar3 release, in services/reception."""
import os
from pathlib import Path
import socket
import subprocess
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[3]
BIN = ROOT / 'builds/Swarm/Reception/default/rel/reception/bin'


def main():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    launcher = BIN / ('reception.cmd' if os.name == 'nt' else 'reception')
    assert launcher.exists(), 'Build the release first: rebar3 release, in services/reception'
    env = {**os.environ, 'PORT': str(port), 'BA_RECEPTION_BIND': '127.0.0.1'}
    command = [os.environ['COMSPEC'], '/d', '/c', str(launcher)] if os.name == 'nt' else [str(launcher)]
    proc = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(150):
            if proc.poll() is not None:
                raise RuntimeError('Release exited before health check')
            try:
                with urllib.request.urlopen(f'http://127.0.0.1:{port}/health', timeout=.2) as response:
                    assert response.status == 200
                    print('PASS: the Reception release boots from its environment settings')
                    break
            except OSError:
                time.sleep(.1)
        else:
            raise TimeoutError('Release startup')
    finally:
        # Only this test's launcher and its children.
        if os.name == 'nt':
            subprocess.run(['taskkill', '/PID', str(proc.pid), '/T', '/F'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            proc.terminate()
        proc.wait(timeout=10)


if __name__ == '__main__':
    main()
