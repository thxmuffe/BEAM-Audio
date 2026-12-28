"""Exercise bounded startup, neighbour acceptance, and fresh discovery on return."""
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
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as state:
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
            assert 19.5 <= time.monotonic() - started < 25
            assert a.request('start_app')['connection']['message'] == 'No neighbour reached'

            join(b)
            meets(a, b)
            meets(b, a)
            # A and B already have a working link. C should complete mutual
            # links with both and learn the Session's name.
            join(c)
            meets(c, a)
            meets(c, b)
            meets(b, c)
            control.wait(c, lambda s: s['membership']['name'] == 'Test gathering')
            peer_b = b.identity['id']
            assert peer_b in c.request('start_app')['connected_this_run']
            assert b.request('leave_session')['ok']
            control.wait(c, lambda s: peer_b not in s['membership']['participants'])
            snapshot = c.request('start_app')
            assert peer_b in snapshot['connected_this_run']
            assert next(row for row in snapshot['devices'] if row['id'] == peer_b)['state'] == 'disconnected'

            # B is now offline. A's fresh ICE details must be exchanged again
            # before C can count it in this run.
            seed = c.seed
            c.close()
            b.close()
            resumed = runtime('c', seed)
            started = time.monotonic()
            resumed.request('start_app')
            meets(resumed, a)
            assert time.monotonic() - started < 8
            meets(a, resumed)
            assert peer_b not in resumed.request('start_app')['connected_this_run']

            # Both lose every path long after startup ended, as in a network
            # drop on both ends. Neither starts up again, so neighbour
            # maintenance must bring them back together.
            for device in (a, resumed):
                assert device.request('restart_direct_paths')['ok']
            started = time.monotonic()
            meets(a, resumed)
            meets(resumed, a)
            assert time.monotonic() - started < 20
            # A network handover renews ICE without restarting either owner.
            # Both roles must restore the already accepted link.
            for device in (a, resumed):
                assert device.request('api', request={'method': 'network_changed'}).get('error') is None
                device.request('direct')  # process the queued renewal before reading membership
            meets(a, resumed)
            meets(resumed, a)

            # No Leave/departure message: ICE's own checks must release the
            # dead neighbour and leave identity/history/privileges intact.
            before = a.request('snapshot')['membership']
            dead = resumed.identity['id']
            resumed.process.kill()
            resumed.process.wait(timeout=5)
            after = control.wait(a, lambda s: dead not in s['membership']['neighbours'])['membership']
            assert dead not in after['participants'], after
            assert dead in after['members'], after
            assert after['privileges'] == before['privileges']
            print('PASS: startup deadline, mutual neighbours, fresh discovery, run-only connection history '
                  'and recovery after losing every neighbour; ICE renewal and silent-peer removal preserve identity and rights')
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
