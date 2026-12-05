"""Monitor subscriptions converge, discover arrivals, and remain quiet while idle."""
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
                reply = monitor.request('api', request={'method': 'monitor', 'follow': True, 'full_graph': True})
                assert reply.get('error') is None, reply
                return reply['result']

            def coverage(count):
                until = time.monotonic() + 15
                while time.monotonic() < until:
                    f = frame()
                    if f.get('graph_coverage', {}).get('reported') == count and not f['graph_coverage']['missing']:
                        return f
                    time.sleep(.2)
                raise AssertionError(f'Incomplete subscription graph: {f}')

            coverage(2)
            # Settle the initial greeting; repainting locally must send no polls.
            for _ in range(10):
                frame()
                graph = monitor.request('api', request={'method': 'session_connection_graph', 'follow': True})
                assert graph.get('error') is None, graph
                assert graph['result']['coverage']['reported'] == 2
                time.sleep(.2)
            before = frame()['gossip_stats']['received']
            for _ in range(10):
                frame()
                graph = monitor.request('api', request={'method': 'session_connection_graph', 'follow': True})
                assert graph.get('error') is None, graph
                time.sleep(.2)
            after = frame()['gossip_stats']['received']
            assert after == before, f'Idle Monitor received {after-before} new records'
            assert not any(t.startswith('collect_') for t in monitor.request('gossip')['topics'])
            assert 'here' not in a.request('gossip')['topics']

            c = device('c')
            assert c.request('join', invitation=invitation)['ok']
            latest = coverage(3)
            assert c.identity['id'] in latest['graph']['devices']
            assert c.request('leave_session')['ok']
            latest = coverage(2)
            assert c.identity['id'] not in latest['graph']['devices']
            print('PASS: 2 initial reports; zero idle gossip during Monitor/graph refreshes; arrival and departure pushed correctly')
    finally:
        for d in reversed(devices):
            d.close()
        reception.terminate()
        reception.wait(timeout=5)


if __name__ == '__main__':
    main()
