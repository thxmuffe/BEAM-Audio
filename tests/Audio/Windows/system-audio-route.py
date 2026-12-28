"""Manual Windows check: WASAPI process-loopback ON AIR capture and clean stop.

Close AVOIN first. The process-loopback prototype does not change playback
defaults or require VB-CABLE. Only silent samples play; no real Session is
joined and the engine uses null playback.
"""
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import wave
import winsound

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tests/Swarm/control'))
sys.path.insert(0, str(ROOT / 'tests/Swarm/Reception'))
from local_sntp import SntpServer
from local_reception import start_reception


def main():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    reception = start_reception(port)
    clock = SntpServer()
    try:
        with tempfile.TemporaryDirectory(prefix='ba-system-audio-') as home:
            config = Path(home) / 'device.config'
            config.write_text('{runtime,#{audio_output => null,clock_reference => {ntp,"127.0.0.1",' + str(clock.port) + '}}}.\n')
            engine = os.environ.get('BA_AUDIO_ENGINE', str(ROOT / 'builds/Audio/ba_audio_engine.exe'))
            env = dict(os.environ, BA_CLI_HOME=str(Path(home) / 'devices'), BA_DEFAULT_SETTINGS=str(config),
                       BA_AUDIO_ENGINE=engine, BA_WINDOWS_SYSTEM_CAPTURE='process')

            def run(*args, check=True):
                result = subprocess.run([str(ROOT / 'scripts/cli/beamaudio.cmd'), *args], cwd=ROOT, env=env,
                                        capture_output=True, text=True, timeout=90)
                if check:
                    assert result.returncode == 0, result.stderr
                return result

            def call(method, **fields):
                result = run('call', 'device', '--devicename', 'route-check', '--request',
                             json.dumps(dict(method=method, **fields)))
                reply = json.loads(result.stdout)
                return reply.get('result', reply)

            def wait(read, ready):
                deadline = time.monotonic() + 30
                while True:
                    value = read()
                    assert value.get('state') != 'error', value
                    if ready(value):
                        return value
                    assert time.monotonic() < deadline, value
                    time.sleep(.2)

            try:
                run('new', 'device', '--devicename', 'route-check', '--createsession', '--reception',
                    f'ws://127.0.0.1:{port}/reception', '--enable', 'broadcast', '--timeout', '30s')
                run('wait', 'device', '--devicename', 'route-check', '--until', 'ready', '--timeout', '30s')
                call('capability', capability='broadcast', enabled=True)
                wait(lambda: call('snapshot').get('handler', {}).get('audio', {}).get('broadcast', {}),
                     lambda row: row.get('state') == 'running')
                silent = io.BytesIO()
                with wave.open(silent, 'wb') as wav:
                    wav.setparams((2, 2, 48000, 0, 'NONE', 'not compressed'))
                    wav.writeframes(bytes(48000 * 2 * 2))
                winsound.PlaySound(silent.getvalue(), winsound.SND_MEMORY)
                streams = wait(lambda: call('audio_streams'),
                               lambda value: sum(c.get('frames', 0) for c in value.get('captures', [])) > 0)
                frames = sum(c['frames'] for c in streams['captures'])
                call('capability', capability='broadcast', enabled=False)
                wait(lambda: call('audio_streams'), lambda value: value.get('captures') == [])
                print(f'PASS: WASAPI process loopback captured {frames} frames; OFF AIR closed capture')
            finally:
                run('control', '--devicename', 'route-check', '--onair', 'false', '--timeout', '15s', check=False)
                run('kill', 'device', '--all', '--yes', check=False)
    finally:
        reception.terminate()
        reception.wait(timeout=10)
        clock.close()


if __name__ == '__main__':
    main()
