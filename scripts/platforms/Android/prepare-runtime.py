"""Android OTP library and Device code for a native host (arm64 unless --target says otherwise)."""
import argparse
import hashlib
from pathlib import Path
import subprocess
import sys
import urllib.request

ARCHIVES = {
    'arm64': ('otp-android-d199a49a.tar.gz', '4c6a6be625c08a6d062ebe97ced61a28d7fdd935fac890e40c593aab81f4489b'),
    'arm32': ('otp-android-arm32-d199a49a.tar.gz', '1d0137f691956e2fbda9692e1fcdf53117846b1e9882ba53626999ebccaedebe'),
    'x86_64': ('otp-android-x86_64-d199a49a.tar.gz', 'e7edc7779601cecfcdfeb005e11ff6ded0c6d98d934d5f38c0ef0aa5c8cbd016'),
}
parser = argparse.ArgumentParser()
parser.add_argument('--target', choices=ARCHIVES, default='arm64')
target = parser.parse_args().target
name, sha256 = ARCHIVES[target]

root = Path(__file__).resolve().parents[3]
work = root / 'builds/intermediates/Android'
otp = work / f'otp-{target}'
archive = work / name
otp.mkdir(parents=True, exist_ok=True)
if not archive.exists():
    urllib.request.urlretrieve('https://github.com/GenericJam/mob/releases/download/otp-d199a49a/' + archive.name, archive)
if hashlib.sha256(archive.read_bytes()).hexdigest() != sha256:
    sys.exit('Android OTP checksum mismatch')
subprocess.run(['tar', '-xzf', str(archive), '--strip-components', '1', '-C', str(otp)], check=True)
if not (otp / 'erts-17.1.1/lib/libbeam.a').is_file():
    sys.exit('Missing Android libbeam.a')
subprocess.run([sys.executable, str(root / 'scripts/platforms/mobile-runtime.py'), 'Android', target], check=True)
