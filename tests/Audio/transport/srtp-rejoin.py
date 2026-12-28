#!/usr/bin/env python3
"""Test native SRTP late join and duplicate observations without audio devices or networking."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[3]
DEPS = ROOT / "builds/intermediates/engine-deps/macOS"
OUT = ROOT / "builds/intermediates/srtp-rejoin"
OUT.mkdir(parents=True, exist_ok=True)
binary = OUT / "srtp-rejoin"
subprocess.run([
    "xcrun", "clang++", "-std=c++17", "-O2", "-Wall", "-Wextra",
    "-I", str(ROOT / "src/Audio/native/audio_engine"), "-I", str(DEPS / "include"),
    str(Path(__file__).with_suffix(".cpp")),
    *(str(ROOT / "src/Audio/native/audio_engine" / source)
      for source in ("transport/net.cpp", "transport/receiver.cpp", "playback/playback.cpp", "transport/recovery.cpp", "transport/ice.cpp")),
    *(str(DEPS / "lib" / archive)
      for archive in ("libsrtp2.a", "libFLAC.a", "libsamplerate.a", "libjuice.a")),
    "-o", str(binary),
], check=True)
subprocess.run([str(binary)], check=True)
