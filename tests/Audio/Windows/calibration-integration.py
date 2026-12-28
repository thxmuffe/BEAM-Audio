"""Read Windows endpoints and check /calibrate dispatch via the public CLI.

No microphone or speaker permission is granted; no physical audio is opened.
The measurement itself is covered by the native simulated-hardware unit test.
"""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tests/Swarm/control'))
from local_sntp import SntpServer
spec = importlib.util.spec_from_file_location('local_reception', ROOT / 'tests/Swarm/Reception/local_reception.py')
reception = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reception)
CLI = ROOT / 'scripts/cli/beamaudio.cmd'


def main():
    import socket
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    server = reception.start_reception(port)
    clock = SntpServer()
    try:
        with tempfile.TemporaryDirectory(prefix='ba-windows-calibration-') as home:
            config = Path(home) / 'device.config'
            config.write_text('{runtime,#{clock_reference => {ntp,"127.0.0.1",' + str(clock.port) + '}}}.\n')
            env = dict(os.environ, BA_CLI_HOME=home, BA_DEFAULT_SETTINGS=str(config),
                       BA_AUDIO_ENGINE=str(ROOT / 'builds/Audio/ba_audio_engine.exe'))

            def cli(*args):
                return subprocess.run([str(CLI), *args], env=env, cwd=ROOT, capture_output=True, text=True, timeout=60)

            def call(method, **fields):
                return cli('call', 'device', '--devicename', 'hardware-check',
                           '--request', json.dumps(dict(method=method, **fields)))

            started = cli('new', 'device', '--devicename', 'hardware-check', '--createsession',
                          '--reception', f'ws://127.0.0.1:{port}/reception', '--timeout', '30s')
            try:
                assert started.returncode == 0, started.stderr
                devices = call('audio_devices')
                assert devices.returncode == 0, devices.stderr
                inventory = json.loads(devices.stdout)['result']
                assert isinstance(inventory['inputs'], list) and isinstance(inventory['outputs'], list), inventory
                print('Windows endpoint inventory:', json.dumps(inventory, ensure_ascii=False), flush=True)
                results = call('calibration_results')
                assert results.returncode == 0, results.stderr
                assert 'session' in json.loads(results.stdout)['result']
                denied = call('policy', key='calibration', value='no')
                assert denied.returncode == 0, denied.stderr
                result = call('send', text='/calibrate')
                assert result.returncode != 0, 'Calibration ignored denied permissions'
                error = json.loads(result.stderr)['error']
                assert error == 'Calibration is disabled.', error
                session_round = cli('--calibrate', '--all', '--devicename', 'hardware-check')
                assert session_round.returncode != 0, 'CLI calibration ignored denied permissions'
                error = json.loads(session_round.stderr)['error']
                assert error == 'Calibration is disabled.', error
                print('PASS: /calibrate respects a denied calibration policy; hardware was not opened', flush=True)
            finally:
                stopped = cli('stop', 'device', '--devicename', 'hardware-check', '--timeout', '10s')
                if stopped.returncode:
                    stopped = cli('kill', 'device', '--devicename', 'hardware-check')
                assert stopped.returncode == 0, stopped.stderr
    finally:
        clock.close()
        server.terminate()
        server.wait(timeout=5)


if __name__ == '__main__':
    main()
