#!/usr/bin/env python3
"""Native engine/control component check; no Devices, Sessions or audio hardware."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[3]
DEPS = ROOT / "builds/intermediates/engine-deps/macOS"
EI = Path(subprocess.check_output([
    "erl", "-noshell", "-eval", 'io:put_chars(code:lib_dir(erl_interface)),halt().'
], text=True))
OUT = ROOT / "builds/intermediates/engine-control"
OUT.mkdir(parents=True, exist_ok=True)
binary = OUT / "engine-control"
subprocess.run([
    "xcrun", "clang++", "-std=c++17", "-O2", "-g", "-Wall", "-Wextra", "-mmacosx-version-min=14.2",
    "-I", str(ROOT / "src/Audio/native/audio_engine"), "-I", str(DEPS / "include"), "-I", str(EI / "include"),
    str(Path(__file__).with_suffix(".cpp")),
    *(str(p) for p in (ROOT / "src/Audio/native/audio_engine").glob("*/*.cpp")),
    "-L", str(DEPS / "lib"), "-L", str(EI / "lib"),
    "-lFLAC", "-lsrtp2", "-lsamplerate", "-ljuice", "-lcpptrace", "-ldwarf", "-lzstd", "-lz", "-lei",
    "-o", str(binary),
], check=True)
subprocess.run([str(binary)], check=True)
