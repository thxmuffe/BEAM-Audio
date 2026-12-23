#!/usr/bin/env python3
"""Place Elixir's own runtime applications (elixir, logger) beside the core's
applications in builds/intermediates/control/<profile>/lib, where every
launcher and packager finds them. ex_ice, the OTP layer's ICE library
(PLAN 4c), is written in Elixir; rebar3 builds it through rebar_mix but does
not copy Elixir itself. Both are Apache-2.0; the licence travels along.
Every build and package runs this, so it also corrects ex_turn (see below)."""
from pathlib import Path
import os
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def lib_dir(app):
    elixir = shutil.which('elixir') or sys.exit('place-elixir-runtime: Elixir is required')
    return Path(subprocess.run([elixir, '-e', f'IO.write :code.lib_dir(:{app})'],
                               capture_output=True, text=True, check=True).stdout).resolve()


# A TURN server may pad channel data over UDP to four bytes (RFC 8656, 12.5), and
# Cloudflare's does. ex_turn 0.2.3 drops every padded packet, so accept the padding.
CHANNEL_DATA = '<<channel_number::16, len::16, data::binary-size(len)>>)'
PADDED = CHANNEL_DATA.replace('>>)', ', _padding::binary>>)')


def accept_padding(lib):
    source = lib / 'ex_turn/lib/ex_turn/client.ex'
    if not source.is_file():
        return
    text = source.read_text('utf-8')
    if PADDED in text:
        return
    if text.count(CHANNEL_DATA) != 1:
        sys.exit('place-elixir-runtime: ex_turn changed; check whether it accepts padded channel data')
    elixirc = shutil.which('elixirc') or sys.exit('place-elixir-runtime: elixirc is required')
    patched = text.replace(CHANNEL_DATA, PADDED)
    source.write_text(patched, 'utf-8')
    done = subprocess.run([elixirc, '--ignore-module-conflict', '-o', str(lib / 'ex_turn/ebin'), str(source)],
                          env=dict(os.environ, ERL_LIBS=str(lib)))
    if done.returncode:
        source.write_text(text, 'utf-8')
        sys.exit('place-elixir-runtime: could not compile the ex_turn correction')
    print('ex_turn: accepts padded channel data')


def main():
    for profile in ('default', 'test'):
        accept_padding(ROOT / f'builds/intermediates/control/{profile}/lib')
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
