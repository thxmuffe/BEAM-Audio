"""Compile and check Windows cleanup without starting real user runtimes/audio.

Checks production launcher job inheritance (including grandchildren), abrupt
launcher/VM death, and the engine guard's graceful and stuck cleanup paths.
"""
import argparse
import ctypes
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

CORE = Path(__file__).resolve().parents[2]
PRODUCT = Path(os.environ.get("OPENSOUND_ROOT", CORE.parent / "OpenSound"))
WIN = ctypes.WinDLL("kernel32", use_last_error=True)
for name, args, result in [
    ("OpenProcess", [ctypes.c_ulong, ctypes.c_int, ctypes.c_ulong], ctypes.c_void_p),
    ("CreateEventW", [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_wchar_p], ctypes.c_void_p),
    ("WaitForSingleObject", [ctypes.c_void_p, ctypes.c_ulong], ctypes.c_ulong),
    ("TerminateProcess", [ctypes.c_void_p, ctypes.c_uint], ctypes.c_int),
    ("SetEvent", [ctypes.c_void_p], ctypes.c_int),
    ("CloseHandle", [ctypes.c_void_p], ctypes.c_int),
]:
    getattr(WIN, name).argtypes = args
    getattr(WIN, name).restype = result


def ready(path, process):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if path.exists():
            text = path.read_text().strip()
            if text:
                return list(map(int, text.split()))
        assert process.poll() is None, f"fixture exited: {process.returncode}"
        time.sleep(.02)
    raise AssertionError("fixture did not start")


def exited(handle):
    assert WIN.WaitForSingleObject(handle, 5000) == 0, "child survived shutdown"


def tree_check(folder, mode):
    marker = folder / f"{mode}.ready"
    event_name = "Local\\ba-lifetime-" + uuid.uuid4().hex
    event = WIN.CreateEventW(None, True, False, event_name)
    assert event
    handles = []
    launcher = subprocess.Popen([str(folder / "OpenSound.exe")], env=dict(
        os.environ, BA_LIFETIME_READY=str(marker), BA_LIFETIME_STOP=event_name))
    try:
        for pid in ready(marker, launcher):
            handle = WIN.OpenProcess(0x100001, False, pid)  # SYNCHRONIZE | TERMINATE
            assert handle, ctypes.get_last_error()
            handles.append(handle)
        assert len(handles) == 2
        if mode == "normal":
            assert WIN.SetEvent(event)
        elif mode == "vm-killed":
            assert WIN.TerminateProcess(handles[0], 0)
        else:
            launcher.kill()
        launcher.wait(timeout=5)
        for handle in handles:
            exited(handle)
        print(f"PASS: process tree, {mode}", flush=True)
    finally:
        if launcher.poll() is None:
            launcher.kill()
            launcher.wait(timeout=5)
        for handle in handles:
            if WIN.WaitForSingleObject(handle, 0) != 0:
                WIN.TerminateProcess(handle, 1)
                WIN.WaitForSingleObject(handle, 5000)
            WIN.CloseHandle(handle)
        WIN.CloseHandle(event)


def guard_check(folder, mode):
    marker = folder / f"guard-{mode}.ready"
    parent = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    guard = subprocess.Popen([str(folder / "guard.exe"), "--guard", str(parent.pid), mode],
        env=dict(os.environ, BA_LIFETIME_READY=str(marker)))
    try:
        ready(marker, guard) if mode != "normal" else None
        if mode == "parent-killed":
            time.sleep(2.2)
            assert guard.poll() is None, "guard killed engine with live parent"
            parent.kill()
            parent.wait(timeout=5)
        assert guard.wait(timeout=5) == (0 if mode == "normal" else 1)
        print(f"PASS: engine guard, {mode}", flush=True)
    finally:
        for process in [guard, parent]:
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)


def port_check(folder, engine, mode):
    marker = folder / f"port-{mode}.ready"
    action = {"port-close": "Owner ! close", "owner-exit": "Owner ! stop",
              "owner-killed": "exit(Owner,kill)", "vm-stop": "init:stop()",
              "vm-killed": "ok"}[mode]
    code = '''Parent=self(), Owner=spawn(fun() ->
        P=open_port({spawn_executable,%s},[{packet,4},binary,exit_status,use_stdio,hide,
            {args,["--parent-pid",os:getpid()]}]),
        port_command(P,term_to_binary(#{op=>hello,id=>1})),
        receive {P,{data,_}} -> ok after 5000 -> exit(no_hello) end,
        {os_pid,Pid}=erlang:port_info(P,os_pid), Parent ! {ready,Pid},
        receive close -> port_close(P); stop -> ok end end),
        receive {ready,Pid} -> file:write_file(%s,io_lib:format("~s ~b~n",[os:getpid(),Pid]))
        after 6000 -> halt(2) end,
        receive after 200 -> ok end, %s, receive after infinity -> ok end.
    ''' % (json.dumps(str(engine.resolve())), json.dumps(str(marker)), action)
    process = subprocess.Popen([str(CORE / "builds/intermediates/Windows/otp/bin/erl.exe"),
        "+S", "2", "-noshell", "-noinput", "-eval", code],
        env=dict(os.environ, ERL_CRASH_DUMP=str(folder / "erl_crash.dump")))
    handles = []
    try:
        for pid in ready(marker, process):
            handle = WIN.OpenProcess(0x100001, False, pid)
            assert handle, ctypes.get_last_error()
            handles.append(handle)
        if mode == "vm-killed":
            assert WIN.TerminateProcess(handles[0], 1)
        exited(handles[1])
        print(f"PASS: real Erlang port, {mode}", flush=True)
    finally:
        for handle in reversed(handles):
            if WIN.WaitForSingleObject(handle, 0) != 0:
                WIN.TerminateProcess(handle, 1)
                WIN.WaitForSingleObject(handle, 5000)
            WIN.CloseHandle(handle)
        if process.poll() is None:
            process.kill()
        process.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", type=Path, help="also test a freshly built engine with real Erlang ports")
    args = parser.parse_args()
    spec = importlib.util.spec_from_file_location("engine_build", CORE / "scripts/platforms/Windows/build-engine.py")
    builder = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(builder)
    env = builder.msvc_environment()
    search = next(value for key, value in env.items() if key.upper() == "PATH")
    cl = shutil.which("cl", path=search)
    work = CORE / "builds/intermediates/lifetime-check"
    work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, dir=work) as temporary:
        folder = Path(temporary)
        for source, output, flags in [
            (Path(__file__).with_suffix(".cpp"), folder / "guard.exe", ["/std:c++17", "/EHsc"]),
            (PRODUCT / "src/Apps/Windows/launcher.c", folder / "OpenSound.exe", ["/link", "/SUBSYSTEM:WINDOWS", "user32.lib"]),
        ]:
            subprocess.run([cl, "/nologo", "/W4", "/WX", "/MT", str(source),
                f"/Fo{folder / (output.stem + '.obj')}", f"/Fe{output}", *flags],
                cwd=folder, env=env, check=True)
        runtime = folder / "runtime/bin"
        runtime.mkdir(parents=True)
        shutil.copy2(folder / "guard.exe", runtime / "erl.exe")
        for mode in ["normal", "vm-killed", "launcher-killed"]:
            tree_check(folder, mode)
        for mode in ["normal", "disconnect", "parent-killed"]:
            guard_check(folder, mode)
        if args.engine:
            for mode in ["port-close", "owner-exit", "owner-killed", "vm-stop", "vm-killed"]:
                port_check(folder, args.engine, mode)


if __name__ == "__main__":
    main()
