#!/usr/bin/env python3
"""Prepare a pinned iOS BEAM runtime and the shared Erlang application."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[3]
HASHES = {
    'device': '437475e8abb721f3ffbbfe6f17ddb495e8bddd13503eaee87aea5e2c14e5dd1d',
    'sim': 'a6066a1cce2391f78e1cbf45f89f758f78e42cf8f8fda7363660940f4a7b6755',
}
parser = argparse.ArgumentParser()
parser.add_argument('--target', choices=HASHES, default='device')
args = parser.parse_args()
target = args.target
archive = ROOT / f'builds/intermediates/iOS/downloads/otp-ios-{target}-d199a49a.tar.gz'
archive.parent.mkdir(parents=True, exist_ok=True)
if not archive.exists():
    url = f'https://github.com/GenericJam/mob/releases/download/otp-d199a49a/{archive.name}'
    print('Downloading', url, flush=True)
    urllib.request.urlretrieve(url, archive)
assert hashlib.sha256(archive.read_bytes()).hexdigest() == HASHES[target], 'Runtime SHA-256 mismatch'
otp = ROOT / f'builds/intermediates/iOS/otp-{target}'
if not (otp / 'erts-17.1.1/lib/libbeam.a').exists():
    otp.mkdir(parents=True, exist_ok=True)
    # The release tarball contains one temporary staging directory at its root.
    subprocess.run(['tar', '-xzf', str(archive), '--strip-components', '1', '-C', str(otp)], check=True)
# The in-process audio engine links the runtime's own ei library.
subprocess.run(['bash', str(ROOT / 'scripts/platforms/iOS/build-engine.sh'), target], check=True)
subprocess.run([sys.executable, str(ROOT / 'scripts/platforms/mobile-runtime.py'),
                'iOS', target], check=True)
