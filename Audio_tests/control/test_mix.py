"""Compile and run the speaker mix's level test (Audio_tests/control/mix.cpp); no Devices."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
source = Path(__file__).with_name('mix.cpp')
with tempfile.TemporaryDirectory() as directory:
    if os.name == 'nt':
        import importlib.util
        spec = importlib.util.spec_from_file_location('build_engine', ROOT / 'scripts/platforms/Windows/build-engine.py')
        build = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(build)
        env = build.msvc_environment()
        path = next(value for key, value in env.items() if key.upper() == 'PATH')
        binary = Path(directory) / 'mix.exe'
        subprocess.run([shutil.which('cl', path=path), '/nologo', '/std:c++17', '/O2', '/EHsc', '/W4', str(source),
                        f'/Fo{Path(directory) / "mix.obj"}', f'/Fe{binary}'], env=env, check=True)
    else:
        binary = Path(directory) / 'mix'
        # Asserts stay on (no -DNDEBUG).
        subprocess.run(['c++', '-std=c++17', '-O2', '-Wall', '-Wextra', str(source), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
