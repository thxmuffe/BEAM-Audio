#!/usr/bin/env python3
"""Compile and run the engine clock-estimate check on simulated links; no audio or network."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[3]
DEPS = ROOT / "builds/intermediates/engine-deps/macOS"
OUT = ROOT / "builds/intermediates/clock-filter"
OUT.mkdir(parents=True, exist_ok=True)
binary = OUT / "clock-filter"
subprocess.run([
    "xcrun", "clang++", "-std=c++17", "-O2", "-Wall", "-Wextra",
    "-I", str(ROOT / "src/Audio/native/audio_engine"), "-I", str(DEPS / "include"),
    str(Path(__file__).with_suffix(".cpp")), "-o", str(binary),
], check=True)
subprocess.run([str(binary)], check=True)
