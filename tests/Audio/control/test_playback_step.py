"""Compile and run the player's clock-correction unit test; no hardware, Devices or network."""
import os
from pathlib import Path
import subprocess
import tempfile

if os.name == 'nt':
    print('Skipped: the player code is shared; this test builds on macOS and Linux.')
    raise SystemExit(0)
ROOT = Path(__file__).resolve().parents[3]
platform = 'macOS' if os.uname().sysname == 'Darwin' else 'Linux'
deps = ROOT / 'builds/intermediates/engine-deps' / platform
with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / 'playback-step'
    subprocess.run(['c++', '-std=c++17', '-O2', '-pthread', '-Wall', '-Wextra', '-I', str(deps / 'include'),
                    str(Path(__file__).with_name('playback-step.cpp')), str(ROOT / 'src/Audio/native/audio_engine/playback/playback.cpp'),
                    '-L', str(deps / 'lib'), '-lFLAC', '-lsamplerate', '-lm', '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
