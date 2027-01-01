"""Record which checkout actually produced each local platform runtime."""
import hashlib
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "builds"
STATE = BUILD / "intermediates" / "build-state"
PRODUCTS = {
    "android": [path for abi in ("arm64", "x86_64") for path in (
        f"intermediates/Android/Resources-{abi}/runtime/lib/ba_device-0.1.0/ebin/ba_device.app",
        f"intermediates/Android/otp-{abi}/erts-17.1.1/lib/libbeam.a",
        f"intermediates/engine-deps/Android-{abi}/lib/libjuice.a")],
    "mac": ["Audio/ba_audio_engine", "Audio/ba_synth", "Audio/ba_analysis"],
    "ios": ["intermediates/iOS/Resources-device/runtime/lib/ba_device-0.1.0/ebin/ba_device.app",
            "intermediates/iOS/engine-device/libba_audio_engine.a",
            "intermediates/iOS/engine-device/libba_audio_engine_broadcast.a"],
    "linux": ["Apps/webapp/default/lib/ba_device_web/ebin/ba_device_web.app"],
    "windows": ["Audio/ba_audio_engine.exe", "Audio/ba_audio_engine_host.exe", "Audio/ba_synth.exe", "Audio/ba_analysis.exe"],
}


def fingerprint():
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=ROOT)
    digest = hashlib.sha256(git("rev-parse", "HEAD"))
    files = git("ls-files", "-co", "--exclude-standard", "-z", "--", "build.sh", "rebar.*",
                "scripts", "src", "services").decode().split("\0")
    for name in sorted(set(files) | {"src/Swarm/base/configuration/device.local.config"}):
        path = ROOT / name
        if name and path.is_file():
            digest.update(name.encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def main(action, *targets):
    current = fingerprint()
    if action == "begin":
        print(current)
        return
    if action == "finish":
        before, *targets = targets
        if current != before:
            sys.exit("BEAM-Audio changed during the build. Run build again.")
        STATE.mkdir(parents=True, exist_ok=True)
    for target in targets:
        stamp = STATE / target
        files = ["intermediates/control/default/lib/ba_device/ebin/ba_device.app",
                 "intermediates/control/default/lib/swarm/ebin/swarm.app", *PRODUCTS[target]]
        if any(not (BUILD / f).is_file() for f in files):
            sys.exit(f"Missing BEAM-Audio {target} products. Run build {target} in the workspace root.")
        if action == "finish":
            stamp.write_text(current)
        elif not stamp.is_file() or stamp.read_text() != current:
            sys.exit(f"Stale or unverified BEAM-Audio {target} build. Run build {target} in the workspace root.")


if __name__ == "__main__":
    main(*sys.argv[1:])
