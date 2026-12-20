"""Compile the shared measurement unit test; no hardware, Devices or network."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
output = ROOT / 'builds/intermediates/calibration-unit'
output.mkdir(parents=True, exist_ok=True)
source = Path(__file__).with_name('calibration-engine.cpp')
if os.name == 'nt':
    spec = importlib.util.spec_from_file_location('build_engine', ROOT / 'scripts/platforms/Windows/build-engine.py')
    build = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(build)
    env = build.msvc_environment()
    path = next(value for key, value in env.items() if key.upper() == 'PATH')
    binary = output / 'calibration-engine.exe'
    subprocess.run([shutil.which('cl', path=path), '/nologo', '/std:c++17', '/O2', '/EHsc', '/MT', '/W4', '/utf-8',
                    f'/I{build.DEPS / "include"}', str(source), f'/Fo{output / "calibration-engine.obj"}', f'/Fe{binary}'],
                   env=env, check=True)
else:
    binary = output / 'calibration-engine'
    platform = 'macOS' if os.uname().sysname == 'Darwin' else 'Linux'
    subprocess.run(['c++', '-std=c++17', '-O2', '-pthread', '-Wall', '-Wextra',
                    '-I', str(ROOT / 'builds/intermediates/engine-deps' / platform / 'include'),
                    str(source), '-o', str(binary)], check=True)
with tempfile.TemporaryDirectory(dir=output) as directory:
    subprocess.run([str(binary)], cwd=directory, check=True)
