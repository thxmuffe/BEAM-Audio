"""Android arm64 OTP library and Device code for a native host."""
import hashlib
from pathlib import Path
import subprocess
import sys
import urllib.request

root = Path(__file__).resolve().parents[3]
work = root / 'builds/intermediates/Android'
otp = work / 'otp-arm64'
archive = work / 'otp-android-d199a49a.tar.gz'
otp.mkdir(parents=True, exist_ok=True)
if not archive.exists():
    urllib.request.urlretrieve('https://github.com/GenericJam/mob/releases/download/otp-d199a49a/' + archive.name, archive)
if hashlib.sha256(archive.read_bytes()).hexdigest() != '4c6a6be625c08a6d062ebe97ced61a28d7fdd935fac890e40c593aab81f4489b':
    sys.exit('Android OTP checksum mismatch')
subprocess.run(['tar', '-xzf', str(archive), '--strip-components', '1', '-C', str(otp)], check=True)
if not (otp / 'erts-17.1.1/lib/libbeam.a').is_file():
    sys.exit('Missing Android libbeam.a')
subprocess.run([sys.executable, str(root / 'scripts/platforms/mobile-runtime.py'), 'Android', 'arm64'], check=True)
