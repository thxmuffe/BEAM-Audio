"""Stage Device modules against the target runtime, never the host OTP libraries."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
platform, target = sys.argv[1:]
work = ROOT / 'builds/intermediates' / platform
otp = work / ('otp-' + target)
# Same OTP version/compiler as the phone runtime; do not copy host OTP libraries.
version = subprocess.check_output(['erl', '-noshell', '-eval',
    'io:put_chars(erlang:system_info(version)), halt().'], text=True)
assert version == '17.1.1', f'Expected ERTS 17.1.1 compiler, got {version}'
env = dict(os.environ, REBAR_CACHE_DIR=str(ROOT / 'builds/intermediates/rebar-cache'),
           ERL_CRASH_DUMP=str(work / 'prepare-erl_crash.dump'))
if not os.environ.get('BA_PREBUILT_MODULES'):
    subprocess.run(['rebar3', 'compile'], cwd=ROOT, env=env, check=True)
    subprocess.run([sys.executable, str(ROOT / 'scripts/place-elixir-runtime.py')], check=True)
resources = work / f'Resources-{target}/runtime'
# Resources are generated: replace, never merge obsolete modules into the app.
if resources.exists():
    shutil.rmtree(resources)
resources.mkdir(parents=True, exist_ok=True)
# compiler: the elixir application depends on it (ex_ice and cbor need elixir).
for name in ['kernel', 'stdlib', 'compiler', 'inets', 'crypto', 'asn1', 'public_key', 'ssl']:
    matches = list((otp / 'lib').glob(f'{name}-*'))
    assert len(matches) == 1, (name, matches)
    app = matches[0]
    # The Android archive carries macOS metadata files, ._name.beam, that are no modules.
    shutil.copytree(app / 'ebin', resources / 'lib' / app.name / 'ebin', dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('._*'))
shutil.copytree(ROOT / 'builds/intermediates/control/default/lib/ba_device/ebin',
                resources / 'lib/ba_device-0.1.0/ebin', dirs_exist_ok=True)
# ex_ice (the OTP layer's direct paths), cbor (gossip and control encoding,
# swarm_cose) and the Elixir runtime they need.
for name in ['swarm', 'gun', 'cowlib', 'ex_ice', 'ex_stun', 'ex_turn', 'elixir_uuid', 'cbor', 'elixir', 'logger']:
    shutil.copytree(ROOT / f'builds/intermediates/control/default/lib/{name}/ebin',
                    resources / f'lib/{name}/ebin', dirs_exist_ok=True)
    for license in (ROOT / f'builds/intermediates/control/default/lib/{name}').glob('LICENSE*'):
        shutil.copy2(license, resources / f'{name}-{license.name}')
# Embedded devices do not expose the host's certificate-store loading commands to BEAM.
# Export public trust anchors at build time; never disable TLS verification.
ca_bundle = subprocess.check_output(['erl', '-noshell', '-eval',
    "Certs = [case C of {cert, DER, _} -> DER; DER when is_binary(DER) -> DER end "
    "|| C <- public_key:cacerts_get()], "
    "io:put_chars(public_key:pem_encode([{'Certificate', C, not_encrypted} || C <- Certs])), halt()."], env=env)
(resources / 'cacerts.pem').write_bytes(ca_bundle)
shutil.copy2(otp / 'releases/29/start_clean.boot', resources / 'start_clean.boot')
(resources / 'erts-17.1.1/bin').mkdir(parents=True, exist_ok=True)
shutil.copy2(ROOT / 'LICENSE', resources / 'LICENSE')
shutil.copy2(ROOT / 'scripts/platforms/iOS/MOB-LICENSE', resources / 'MOB-LICENSE')
(resources / 'prepared.stamp').write_text(f'{target}\n')
subprocess.run(['escript', str(ROOT / 'scripts/check-runtime-calls.escript'), str(resources)], check=True)
print(f'Prepared {target}: {resources}', flush=True)
