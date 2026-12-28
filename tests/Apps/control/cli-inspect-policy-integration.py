#!/usr/bin/env python3
"""The target Device alone decides whether `beamaudio inspect` may read it.

Two real CLI Devices share a Session. The target's Inspect choice goes
Don't -> Always -> Don't; the asking Device's `inspect logs` must be refused,
then work, then be refused again. Auto accept stays off (no master config).
"""
from cli_session import cli_session


def main():
    with cli_session("inspect-policy", beamvm="shared") as cli:
        call = cli.call
        cli.create('target')
        cli.join('asker')
        cli.ready('target', 'asker')
        target_id = call('target', 'snapshot')['device']
        assert call('target', 'snapshot')['configuration']['auto_accept'] is False

        log = cli.home / 'target.log'

        def read_log():
            log.unlink(missing_ok=True)
            return cli.attempt('inspect', 'logs', '--devicename', 'asker', '--deviceid', target_id, '--output', str(log))

        def choose(value):
            call('target', 'policy', key='inspect', value=value)

        choose('no')
        refused = read_log()
        assert refused.returncode != 0 and not log.exists(), ('Don\'t must refuse', refused.stdout, refused.stderr)

        choose('always')
        allowed = read_log()
        assert allowed.returncode == 0 and log.stat().st_size > 0, ('Always must allow', allowed.stdout, allowed.stderr)

        choose('no')
        refused_again = read_log()
        assert refused_again.returncode != 0 and not log.exists(), (
            'Don\'t must refuse again', refused_again.stdout, refused_again.stderr)
        print('PASS: Inspect Don\'t refused the log, Always allowed it, Don\'t refused it again.')


if __name__ == "__main__":
    main()
