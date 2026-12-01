"""Exercise bounded startup, relay callbacks, and saved-neighbour fallback."""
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
    paths = list((control.ROOT / 'builds/intermediates/control/default/lib').glob('*/ebin'))
    output = control.ROOT / 'builds/intermediates/session-neighbours-check'
    output.mkdir(parents=True, exist_ok=True)
    subprocess.run([shutil.which('erlc'), '-Werror', '-o', str(output),
                    str(HERE / 'ba_session_probe.erl')], check=True)
    url = f'ws://127.0.0.1:{port}/reception'
    reception = local.start_reception(port)
    runtimes = []
    try:
        with tempfile.TemporaryDirectory() as state:
            def runtime(name, seed=None, **options):
                result = control.Runtime([output, *paths], seed=seed, state=str(Path(state) / name),
                                         extra_env={'BA_TEST_LOOPBACK_ICE': '1', **options})
                runtimes.append(result)
                return result

            def meets(device, peer):
                control.wait(device, lambda s: peer.identity['id'] in s['membership']['participants'])

            def join(device):
                assert device.request('join', invitation=link, reception=url)['ok']

            a = runtime('a', BA_TEST_NEIGHBOUR_TARGET='1')
            b, c = runtime('b'), runtime('c')
            started = time.monotonic()
            assert a.request('create', receptions=[url])['ok']
            link = a.request('invite')['value']
            control.wait(a, lambda s: s['membership']['neighbour_discovery'] == 'no_neighbours')
            assert 7.5 <= time.monotonic() - started < 10
            assert a.request('start_app')['connection']['message'] == 'No neighbour reached'

            join(b)
            meets(a, b)
            meets(b, a)
            # C can only use A as the Reception contact. B's ICE callback must
            # go through A over the existing gossip links.
            assert b.request('reception_detach')['ok']
            assert not b.request('snapshot')['reception']['connections']
            join(c)
            meets(c, a)
            meets(c, b)
            meets(b, c)
            control.wait(c, lambda s: s['membership']['name'] == 'Test gathering')

            # B was accepted last and is tried first after startup, but it is
            # unavailable. A's old ICE details must be exchanged again.
            seed = c.seed
            c.close()
            b.close()
            resumed = runtime('c', seed)
            started = time.monotonic()
            resumed.request('start_app')
            meets(resumed, a)
            assert 0.9 <= time.monotonic() - started < 8
            meets(a, resumed)
            print('PASS: startup deadline, first link, ICE callback through a neighbour, saved-neighbour fallback')
    finally:
        for runtime in runtimes:
            runtime.close()
        reception.terminate()
        try:
            reception.wait(timeout=5)
        except subprocess.TimeoutExpired:
            reception.kill()
            reception.wait()


if __name__ == '__main__':
    main()
