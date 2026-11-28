#!/usr/bin/env python3
"""Place Elixir's own runtime applications (elixir, logger) beside the core's
applications in builds/intermediates/control/<profile>/lib, where every
launcher and packager finds them. ex_ice, the OTP layer's ICE library
(PLAN 4c), is written in Elixir; rebar3 builds it through rebar_mix but does
not copy Elixir itself. Both are Apache-2.0; the licence travels along."""
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def lib_dir(app):
    elixir = shutil.which('elixir') or sys.exit('place-elixir-runtime: Elixir is required')
    return Path(subprocess.run([elixir, '-e', f'IO.write(:code.lib_dir(:{app}))'],
                               capture_output=True, text=True, check=True).stdout).resolve()


def main():
    for app in ('elixir', 'logger'):
        source = lib_dir(app)
        license = next((p / 'LICENSE' for p in source.parents if (p / 'LICENSE').is_file()), None)
        for profile in ('default', 'test'):
            target = ROOT / f'builds/intermediates/control/{profile}/lib/{app}'
            if target.exists():
                shutil.rmtree(target)
            shutil.copytree(source / 'ebin', target / 'ebin')
            if license:
                shutil.copy2(license, target / 'LICENSE')
    print('Elixir runtime placed beside the core: elixir, logger')


if __name__ == '__main__':
    main()
