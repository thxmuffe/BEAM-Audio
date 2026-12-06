"""Each Monitor/graph request collects fresh reports and drops departed Devices."""
import importlib.util
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    control = load('control', HERE / 'session-gossip-integration.py')
    local = load('local_reception', HERE.parent / 'Reception/local_reception.py')
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    output = control.ROOT / 'builds/intermediates/session-monitor-check'
    output.mkdir(parents=True, exist_ok=True)
    subprocess.run([shutil.which('erlc'), '-Werror', '-o', str(output),
                    str(HERE / 'ba_session_probe.erl')], check=True)
    paths = [output, *list((control.ROOT / 'builds/intermediates/control/default/lib').glob('*/ebin'))]
    reception = local.start_reception(port)
    devices = []
    try:
        with tempfile.TemporaryDirectory() as state:
            def device(name):
                d = control.Runtime(paths, state=str(Path(state) / name),
                                    extra_env={'BA_TEST_LOOPBACK_ICE': '1', 'BA_TEST_NEIGHBOUR_TARGET': '1'})
                devices.append(d)
                return d

            a, monitor = device('a'), device('monitor')
            assert a.request('create', receptions=[f'ws://127.0.0.1:{port}/reception'])['ok']
            invitation = a.request('invite')['value']
            assert monitor.request('join', invitation=invitation)['ok']
            control.wait(monitor, lambda s: a.identity['id'] in s['membership']['neighbours'])

            def frame():
                reply = monitor.request('api', request={'method': 'monitor', 'full_graph': True, 'die_off_ms': 200, 't_max_ms': 1500})
                assert reply.get('error') is None, reply
                return reply['result']

            def coverage(count):
                until = time.monotonic() + 15
                while time.monotonic() < until:
                    f = frame()
                    if f.get('graph_coverage', {}).get('reported') == count and not f['graph_coverage']['missing']:
                        return f
                    time.sleep(.2)
                raise AssertionError(f'Incomplete fresh graph: {f}')

            coverage(2)
            graph = monitor.request('api', request={'method': 'session_connection_graph', 't_max_ms': 500})
            assert graph.get('error') is None, graph
            assert graph['result']['coverage']['reported'] == 2
            assert 'mode' not in graph['result'], graph
            topics = monitor.request('gossip')['topics']
            assert any(t.startswith('collect_request:') for t in topics), topics
            assert not any(t.startswith('monitor_report:') or t == 'monitor_interest' for t in topics), topics

            c = device('c')
            assert c.request('join', invitation=invitation)['ok']
            latest = coverage(3)
            assert c.identity['id'] in latest['graph']['devices']
            # No departure message: the next collection must not reuse C's
            # report or its capability row, even before neighbour ICE expires.
            dead = c.identity['id']
            c.process.kill()
            c.process.wait(timeout=5)
            immediate = frame()
            assert dead not in immediate['graph']['devices'], immediate
            assert dead not in [row['id'] for row in immediate['devices']], immediate
            latest = coverage(2)
            assert c.identity['id'] not in latest['graph']['devices']
            print('PASS: fresh Monitor/graph collections; no retained report subscription; abrupt departure absent from next collection')
    finally:
        for d in reversed(devices):
            d.close()
        reception.terminate()
        reception.wait(timeout=5)


if __name__ == '__main__':
    main()
