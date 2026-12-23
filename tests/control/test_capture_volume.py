"""Capture-volume state unit test; no hardware, Devices or network."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
source = Path(__file__).with_name('capture-volume.cpp')
with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    if os.name == 'nt':
        spec = importlib.util.spec_from_file_location('build_engine', ROOT / 'scripts/platforms/Windows/build-engine.py')
        build = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(build)
        env = build.msvc_environment()
        path = next(v for k, v in env.items() if k.upper() == 'PATH')
        binary = work / 'capture-volume.exe'
        subprocess.run([shutil.which('cl', path=path), '/nologo', '/std:c++17', '/EHsc', '/W4', '/WX',
                        f'/I{build.DEPS / "include"}', str(source), f'/Fo{work / "capture-volume.obj"}', f'/Fe{binary}'],
                       env=env, check=True)
    else:
        platform = 'macOS' if os.uname().sysname == 'Darwin' else 'Linux'
        binary = work / 'capture-volume'
        subprocess.run(['c++', '-std=c++17', '-Wall', '-Wextra', '-I',
                        str(ROOT / 'builds/intermediates/engine-deps' / platform / 'include'),
                        str(source), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
