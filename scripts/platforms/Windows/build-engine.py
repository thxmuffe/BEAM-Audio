"""Build the audio engine executable for Windows from the pinned libraries.

Output: builds/Audio/ba_audio_engine.exe and its .pdb (crash traces need the
PDB for file:line), ba_audio_engine_host.exe, ba_synth.exe and ba_analysis.exe.
Requires Visual Studio's C++ tools; CMake and Ninja come with them. OTP's
ei.lib comes from the pinned OTP that setup.py fetches.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
DEPS = ROOT / "builds/intermediates/engine-deps/Windows"
WORK = ROOT / "builds/intermediates/engine/Windows"
OUTPUT = ROOT / "builds/Audio/ba_audio_engine.exe"
HOST_SOURCE = ROOT / "src/Audio/native/audio_engine/adapters/Windows/process_host.cpp"
HOST_OUTPUT = ROOT / "builds/Audio/ba_audio_engine_host.exe"
OTP = ROOT / "builds/intermediates/Windows/otp"
SOURCES = sorted((ROOT / "src/Audio/native/audio_engine").glob("*/*.cpp")) + [ROOT / "src/Audio/native/audio_engine/adapters/Windows/adapter.cpp"]
LIBRARIES = ["FLAC.lib", "srtp2.lib", "samplerate.lib", "juice.lib", "cpptrace.lib", "ei.lib",
             "ws2_32.lib", "bcrypt.lib", "iphlpapi.lib", "dbghelp.lib", "ole32.lib", "avrt.lib", "mmdevapi.lib",
             "advapi32.lib", "user32.lib"]


def msvc_environment():
    """The environment VsDevCmd.bat sets up for 64-bit builds."""
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.check_output([str(vswhere), "-latest", "-products", "*", "-requires",
                                  "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property",
                                  "installationPath"], text=True).strip()
    if not vs:
        raise RuntimeError("Install Visual Studio Desktop development with C++ tools.")
    dev = Path(vs) / "Common7/Tools/VsDevCmd.bat"
    # VsDevCmd.bat runs vswhere by name; its folder is not on PATH by default.
    env = dict(os.environ, PATH=os.pathsep.join([str(vswhere.parent), os.environ["PATH"]]))
    listing = subprocess.check_output(f'"{dev}" -no_logo -arch=x64 -host_arch=x64 && set', shell=True, text=True, env=env)
    return dict(line.split("=", 1) for line in listing.splitlines() if "=" in line)


def main():
    if os.name != "nt":
        raise SystemExit("Windows only; use scripts/platforms/macOS/build-engine.sh on a Mac.")
    if not (OTP / "bin/erl.exe").is_file():
        subprocess.run([sys.executable, ROOT / "scripts/platforms/Windows/setup.py"], check=True)
    (ei,) = list((OTP / "lib").glob("erl_interface-*"))
    env = msvc_environment()
    subprocess.run([sys.executable, ROOT / "scripts/platforms/prepare-engine-deps.py", "--platform", "Windows"],
                   check=True, env=env)
    WORK.mkdir(parents=True, exist_ok=True)
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    # __WIN32__ is OTP's own platform macro, which ei.h reads.
    flags = ["/nologo", "/std:c++17", "/O2", "/Zi", "/EHsc", "/MT", "/W3", "/utf-8",
             "/D__WIN32__", "/DFLAC__NO_DLL", "/DJUICE_STATIC", "/DCPPTRACE_STATIC_DEFINE", "/D_CRT_SECURE_NO_WARNINGS",
             "/DNTDDI_VERSION=0x0A00000A",
             f"/I{DEPS / 'include'}", f"/I{ei / 'include'}", f"/Fd{WORK / 'engine.pdb'}"]
    # Windows finds programs on the caller's PATH, not the child's: resolve them here.
    path = next(v for k, v in env.items() if k.upper() == "PATH")
    cl, link = (shutil.which(tool, path=path) for tool in ("cl", "link"))
    objects = []
    for source in SOURCES:
        # Same basename in engine/ and adapters/ never occurs; keep names readable.
        obj = WORK / (source.name + ".obj")
        subprocess.run([cl, *flags, "/c", str(source), f"/Fo{obj}"], check=True, env=env)
        objects.append(str(obj))
    subprocess.run([link, "/nologo", "/DEBUG", "/INCREMENTAL:NO", "/SUBSYSTEM:CONSOLE", f"/OUT:{OUTPUT}",
                    f"/PDB:{OUTPUT.with_suffix('.pdb')}", f"/LIBPATH:{DEPS / 'lib'}", f"/LIBPATH:{ei / 'lib'}",
                    *objects, *LIBRARIES], check=True, env=env)
    print(f"Built audio engine: {OUTPUT}", flush=True)
    subprocess.run([cl, "/nologo", "/std:c++17", "/EHsc", "/MT", "/W4", "/WX", str(HOST_SOURCE),
                    f"/Fo{WORK / 'process_host.obj'}", f"/Fe{HOST_OUTPUT}", "/link", "advapi32.lib"],
                   check=True, env=env)
    test = subprocess.run([HOST_OUTPUT, "--self-test"], capture_output=True, text=True, timeout=20)
    if test.returncode:
        raise RuntimeError(f"Windows audio host self-test failed: {test.stderr.strip() or test.stdout.strip()}")
    if "PASS: shared process tree and inherited pipes" not in test.stdout:
        raise RuntimeError("Windows audio host self-test did not report success.")
    print(f"Built and tested audio process host: {HOST_OUTPUT}", flush=True)
    # The synth: its own program beside the engine (docs/PLAN.md, Synth and DSP processes).
    synth = OUTPUT.with_name("ba_synth.exe")
    subprocess.run([cl, "/nologo", "/std:c++17", "/O2", "/EHsc", "/MT", "/W3", str(ROOT / "src/Audio/native/synth/synth.cpp"),
                    f"/Fo{WORK / 'synth.obj'}", f"/Fe{synth}", "/link", "ws2_32.lib"], check=True, env=env)
    print(f"Built synth: {synth}", flush=True)
    # The analysis: measurements on recordings, its own program too.
    analysis = OUTPUT.with_name("ba_analysis.exe")
    subprocess.run([cl, "/nologo", "/std:c++17", "/O2", "/EHsc", "/MT", "/W3", str(ROOT / "src/Audio/native/analysis/analysis.cpp"),
                    f"/Fo{WORK / 'analysis.obj'}", f"/Fe{analysis}"], check=True, env=env)
    print(f"Built analysis: {analysis}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"Engine build failed: {error}", file=sys.stderr)
        sys.exit(1)
