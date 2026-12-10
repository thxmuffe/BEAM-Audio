"""Windows Reception (run.sh delegates here under Git Bash).

Uses the pinned OTP, Elixir, Hex and rebar3 that scripts/platforms/Windows/setup.py
keeps under builds/intermediates, resolves and compiles the locked dependencies,
then runs Reception unless --setup-only is given. Nothing is installed system-wide.
"""
import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / 'scripts/platforms/Windows'))
import setup  # noqa: E402


def main(args):
    setup.main()
    otp = Path(os.environ.get('BA_OTP_ROOT', setup.WORK / 'otp'))
    env = dict(setup.tool_environment(otp), MIX_REBAR3=str(setup.TOOLS / 'rebar3'))
    mix = setup.TOOLS / 'elixir/bin/mix.bat'
    subprocess.run([mix, 'deps.get'], cwd=HERE, env=env, check=True)
    subprocess.run([mix, 'compile', '--warnings-as-errors'], cwd=HERE, env=env, check=True)
    if '--setup-only' in args:
        return 0
    return subprocess.run([mix, 'run', '--no-halt'], cwd=HERE, env=env).returncode


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f'Reception failed: {error}', file=sys.stderr)
        sys.exit(1)
