"""Real CLI Devices around a local Reception, for the checks in this folder.

    with cli_session("example", runtime=SYNTH) as cli:
        cli.create("sender", "broadcast")
        cli.join("listener", "speaker")
        cli.ready("sender", "listener")
        cli.on_air("sender")

Everything lives in one temporary folder. On the way out the Devices are killed,
Reception stops and the folder is removed.
"""
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path[1:1] = [str(ROOT / "tests/Swarm" / part) for part in ("control", "Reception")]
import local_reception
from local_sntp import SntpServer

CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")
# Runtime settings for Devices without audio hardware: on air they play the synth.
SYNTH = 'broadcast_capture_source => <<"synth">>,audio_output => null'


class Cli:
    """The public CLI, with its own Devices and Reception."""
    def __init__(self, home, url, env, beamvm, executable):
        self.executable = executable
        self.beamvm = beamvm
        self.home, self.devices, self.url, self.env = home, home / "devices", url, env
        self.invitation = None

    def attempt(self, *command, request=None, env=None):
        """The finished command, also when it failed. A request goes in as JSON on stdin."""
        if self.beamvm and command[:2] == ("new", "device") and "--beamvm" not in command:
            command = (*command, "--beamvm", self.beamvm)
        return subprocess.run([str(self.executable), *command], cwd=ROOT, env={**self.env, **(env or {})},
                              input=None if request is None else json.dumps(request),
                              capture_output=True, text=True, encoding="utf-8", timeout=120)

    def run(self, *command, scalar=False, **options):
        done = self.attempt(*command, **options)
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def api(self, device, method, /, **fields):
        """A Device's whole reply. When it refuses, "error" says why."""
        done = self.attempt("call", "device", "--devicename", device, request=dict(method=method, **fields))
        return json.loads((done.stderr if done.returncode else done.stdout).strip().splitlines()[-1])

    def call(self, device, method, /, **fields):
        """The result of a request that must succeed."""
        reply = self.run("call", "device", "--devicename", device, request=dict(method=method, **fields))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def wait(self, what, seconds, read, done=bool):
        """Reads until done(value), and returns that value."""
        deadline = time.monotonic() + seconds
        while not done(value := read()):
            assert time.monotonic() < deadline, (what, value)
            time.sleep(.5)
        return value

    def until(self, device, predicate, seconds=20):
        """Waits for a Device's snapshot to match. A failure does not print the snapshot."""
        def matching():
            snapshot = self.api(device, "snapshot")
            return snapshot if predicate(snapshot) else None
        return self.wait(f"{device} did not get there", seconds, matching)

    def _new(self, name, enable, env, *how):
        self.run("new", "device", "--devicename", name, *how, "--reception", self.url,
                 *(["--enable", enable] if enable else []), "--timeout", "60s", env=env)

    def create(self, name, enable=None, **env):
        """A new Device with a new Session, which the others join."""
        self._new(name, enable, env, "--createsession")
        self.invitation = self.run("get", "invitation", "--devicename", name, scalar=True)

    def join(self, name, enable=None, **env):
        self._new(name, enable, env, "--joinsession", self.invitation)

    def ready(self, *names):
        self.run("wait", "device", "--devicename", ",".join(names), "--until", "ready", "--timeout", "90s")

    def on_air(self, name, on=True):
        self.run("control", "--devicename", name, "--onair", str(on).lower(), "--timeout", "60s")

    def grant(self, holder, device, privilege="on_air"):
        self.call(holder, "grant_privilege", device=self.call(device, "snapshot")["device"], privilege=privilege)
        return self.wait(f"{device} never got {privilege}", 20,
                         lambda: self.call(device, "snapshot")["session"]["privileges"], lambda held: privilege in held)


@contextmanager
def cli_session(name, runtime="", room=False, beamvm=None, executable=CLI, **env):
    """runtime: settings for every Device, as Erlang map entries. room: they share the
    simulated room of room_engine.cpp. env: more environment for every command."""
    if beamvm == "shared":
        env.setdefault("BA_LOCAL_IP", "127.0.0.1")
        runtime = ",".join(filter(None, [runtime, "direct_stun_urls => []"]))
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix=f"ba-{name}-"))
    with ExitStack() as cleanup:
        cleanup.callback(shutil.rmtree, home, ignore_errors=True)
        (home / "devices").mkdir(mode=0o700)
        inherited = dict(os.environ)
        if room:
            build_room_engine(home / "room_engine")
            inherited.pop("BA_EXTENSIONS", None)
            env = dict(HOME=str(home), BA_AUDIO_ENGINE=str(home / "room_engine"),
                       BA_TEST_ROOM=str(home / "room"), BA_TEST_ROOM_SEAT="0") | env
        sntp = SntpServer()
        cleanup.callback(sntp.close)
        settings = home / "master.config"
        settings.write_text("{runtime,#{" + ",".join(filter(None, [runtime,
            f'clock_reference => {{ntp,"127.0.0.1",{sntp.port}}}'])) + "}}.\n")
        reception = local_reception.start_reception(port)
        cleanup.callback(reception.wait, timeout=10)
        cleanup.callback(reception.terminate)
        cli = Cli(home, f"ws://127.0.0.1:{port}/reception",
                  inherited | dict(BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings)) | env, beamvm, executable)
        cleanup.callback(cli.attempt, "kill", "device", "--all", "--yes")
        yield cli


def build_room_engine(out):
    """The engine core from source, as scripts/platforms/macOS/build-engine.sh builds it, with the fake sound card."""
    objects = sorted((ROOT / "src/Audio/native/audio_engine").glob("*/*.cpp"))
    deps = ROOT / "builds/intermediates/engine-deps/macOS"
    ei = subprocess.run(["erl", "-noshell", "-eval", 'io:format("~s",[code:lib_dir(erl_interface)]),halt().'],
                        capture_output=True, text=True, check=True).stdout
    subprocess.run(["xcrun", "clang++", "-std=c++17", "-O2", "-mmacosx-version-min=14.2",
                    "-I", ROOT / "src/Audio/native/audio_engine", "-I", deps / "include", "-I", f"{ei}/include",
                    ROOT / "tests/Audio/control/room_engine.cpp", *objects, "-L", deps / "lib", "-L", f"{ei}/lib",
                    *"-lFLAC -lsrtp2 -lsamplerate -ljuice -lcpptrace -ldwarf -lzstd -lz -lei".split(),
                    "-o", out], check=True, capture_output=True)
