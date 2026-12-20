"""Compile the routing unit test without opening audio or changing OS settings."""
import importlib.util
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('build_engine', ROOT / 'scripts/platforms/Windows/build-engine.py')
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)
env = build.msvc_environment()
path = next(value for key, value in env.items() if key.upper() == 'PATH')
output = ROOT / 'builds/intermediates/output-route-unit'
output.mkdir(parents=True, exist_ok=True)
binary = output / 'output-route.exe'
subprocess.run([shutil.which('cl', path=path), '/nologo', '/std:c++17', '/EHsc', '/MT', '/W4', '/WX',
                str(Path(__file__).with_name('output-route.cpp')), f'/Fo{output / "output-route.obj"}', f'/Fe{binary}'],
               env=env, check=True)
subprocess.run([str(binary)], check=True)
