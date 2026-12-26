#!/usr/bin/env python3
"""Chat /calibrate runs one round per neighbour group, without a leader.

Four CLI Devices share a simulated room (room_engine.cpp: the real engine core
with a fake sound card, two outputs and one microphone each, 50 ms of air).
A neighbour target of 1 keeps the neighbour graph sparse (a chain or a tree).
The test reads the graph and picks a first starter, one of its neighbours with
calibration turned off, a shared neighbour, and a second starter two hops away.

One Device starts with its microphone and speaker off (the CLI default), the
others with the speaker on. The quiet Device never refuses, so it takes part in
one of the rounds.

Round 1: the first starter alone, started with `beamaudio calibrate all`,
which prints the starter's result. Exactly its consenting neighbours and itself
calibrate. Each measures every member's two outputs, all detected at the
simulated 53 ms (its own) or 58 ms (the others'), with a frequency response. The starter's result also lists
what every other member's microphone heard (their arrivals, for the two-way
fit). No other Device saves anything.
Overlapping rounds: the first starter again, and a second later from the
starter two hops away. The shared neighbour is busy in the first round and
counts itself out of the second. Both rounds complete with their own members.
Their sweeps overlap in the one room, so only membership is checked there.
Last round: a starter with two consenting neighbours, enough to tell loudness.
Every Device takes the starter's volume, and each seat measures 3 dB quieter
than the one before although its microphone is 2 dB more sensitive.
Frozen neighbour: the round starts with those that answered.
Afterwards the quiet Device has calibrated, and its microphone and speaker are
still off.
"""
import json
import math
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
import local_reception
from local_sntp import SntpServer

CLI = ROOT / "scripts/cli/beamaudio"
NAMES = ("d0", "d1", "d2", "d3")
QUIET = "d3"  # microphone and speaker off
SIMULATED_MS, APART_MS = 53, 5  # its own outputs; every other seat's arrive later


def build_room_engine(out):
    """The engine core from source, as scripts/platforms/macOS/build-engine.sh builds it, with the fake sound card."""
    objects = sorted((ROOT / "native/audio_engine").glob("*/*.cpp"))
    deps = ROOT / "builds/intermediates/engine-deps/macOS"
    ei = subprocess.run(["erl", "-noshell", "-eval", 'io:format("~s",[code:lib_dir(erl_interface)]),halt().'],
                        capture_output=True, text=True, check=True).stdout
    subprocess.run(["xcrun", "clang++", "-std=c++17", "-O2", "-mmacosx-version-min=14.2",
                    "-I", ROOT / "native/audio_engine", "-I", deps / "include", "-I", f"{ei}/include",
                    HERE / "room_engine.cpp", *objects, "-L", deps / "lib", "-L", f"{ei}/lib",
                    *"-lFLAC -lsrtp2 -lsamplerate -ljuice -lcpptrace -ldwarf -lzstd -lz -lei".split(),
                    "-o", out], check=True, capture_output=True)


def roles(neighbours):
    """A starter, a refusing neighbour of it, a shared neighbour and a starter two hops away,
    with the quiet Device in one of the two starters' rounds."""
    for first, near in neighbours.items():
        for shared in near:
            for second in neighbours[shared] - near - {first}:
                for refuser in near - {shared}:
                    round1 = {first} | near - {refuser}
                    round2 = {second} | neighbours[second] - round1 - {refuser}
                    if refuser not in (second, QUIET) and QUIET in round1 | round2:
                        return first, refuser, shared, second
    raise AssertionError(("no chain of three with a fourth neighbour in this graph", neighbours))


def main(product_env=None):
    """product_env: a calibration provider's environment for every Device; without it the core only measures."""
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    home = Path(tempfile.mkdtemp(prefix="ba-session-calibration-"))
    build_room_engine(home / "room_engine")
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = home / "master.config"
    settings.write_text(f"{{runtime,#{{neighbour_target => 1,clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}}}}}.\n")
    env = dict(os.environ, HOME=str(home), BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings),
               BA_AUDIO_ENGINE=str(home / "room_engine"), BA_TEST_ROOM=str(home / "room"))
    env.pop("BA_EXTENSIONS", None)
    env.update(product_env or {})
    (home / "devices").mkdir(mode=0o700)

    def run(*command, scalar=False, seat=None):
        done = subprocess.run([str(CLI), *command], cwd=ROOT, capture_output=True, text=True, timeout=90,
                              env=env if seat is None else dict(env, BA_TEST_ROOM_SEAT=str(seat)))
        assert done.returncode == 0, (command[:3], done.stderr)
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, **kwargs):
        reply = run("call", "device", "--devicename", name, "--request", json.dumps(dict(method=method, **kwargs)))
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def saved(name):
        """The Device's latest Session round, held in memory only."""
        return call(name, "calibration_results")["session"]

    def chat():
        """Every Device's calibration lines, to explain a failed round."""
        return {name: [m.get("text") for m in call(name, "snapshot").get("messages", []) if "alibrat" in str(m.get("text"))]
                for name in NAMES}

    def round_of(starter, previous, timeout=60):
        """The members of the starter's next round, once every member has saved it."""
        deadline = time.monotonic() + timeout
        while not (saved(starter) and saved(starter)["round"] != previous):
            assert time.monotonic() < deadline, (starter, "saved no new round", chat())
            time.sleep(1)
        result = saved(starter)
        members = {name for name in NAMES if ids[name] in {p["output_device"] for p in result["pairs"]}}
        while not all((saved(m) or {}).get("round") == result["round"] for m in members):
            assert time.monotonic() < deadline, (starter, "members did not all save the round", members, chat())
            time.sleep(1)
        for m in members:
            outputs = sorted((p["output_device"], p["output_channel"]) for p in saved(m)["pairs"])
            assert outputs == sorted((ids[d], ch) for d in members for ch in (1, 2)), (m, "measured other outputs")
        return result["round"], members

    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", NAMES[0], "--createsession", "--reception", url,
            "--enable", "speaker", "--timeout", "60s", seat=0)
        invitation = run("get", "invitation", "--devicename", NAMES[0], scalar=True)
        for seat, name in enumerate(NAMES[1:], 1):
            enable = [] if name == QUIET else ["--enable", "speaker"]
            run("new", "device", "--devicename", name, "--joinsession", invitation, "--reception", url,
                *enable, "--timeout", "60s", seat=seat)
        run("wait", "device", "--devicename", ",".join(NAMES), "--until", "ready", "--timeout", "60s")
        time.sleep(5)  # neighbour paths settle
        snapshots = {name: call(name, "snapshot") for name in NAMES}
        ids = {name: s["device"] for name, s in snapshots.items()}
        names = {i: name for name, i in ids.items()}
        neighbours = {name: {names[i] for i in s["session"]["neighbours"]} for name, s in snapshots.items()}
        first, refuser, shared, second = roles(neighbours)
        print("neighbours:", {n: sorted(v) for n, v in neighbours.items()},
              f"| starters {first}, {second}; {refuser} refuses; {shared} is shared", flush=True)
        # Auto accept would grant every use regardless of the choices.
        for name in NAMES:
            call(name, "auto_accept", enabled=False)
            call(name, "policy", key="calibration", value="no" if name == refuser else "always")

        def travel(mic, pair):
            return SIMULATED_MS + (0 if pair["output_device"] == ids[mic] else APART_MS)

        def quiet_audio():
            consent = call(QUIET, "snapshot")["consent"]
            return consent["microphone"], consent["speaker"]
        assert quiet_audio() == (False, False), ("the quiet Device started with audio on", quiet_audio())

        printed = run("calibrate", "all", first)
        expected = {first} | neighbours[first] - {refuser}
        round1, members = round_of(first, None)
        assert printed == saved(first), ("--calibrate --all printed another result", printed["round"], round1)
        assert members == expected, ("round 1 members", members, expected)
        for name in NAMES:
            result = saved(name)
            if name in members:
                for p in result["pairs"]:
                    assert p["detected"] and abs(p["arrival_ms"] - travel(name, p)) < 1, (name, p)
                    assert len(p["bands"]) > 20 and "strongest_after_ms" in p, (name, "no frequency response", p)
            else:
                assert result is None, (name, "calibrated outside its neighbour group")
        # The starter also holds what every other member's microphone heard.
        peers = {names[q["device"]]: q["pairs"] for q in printed["peers"]}
        assert set(peers) == members - {first}, ("the starter is missing members' arrivals", sorted(peers), sorted(members))
        for name, pairs in peers.items():
            assert sorted((p["output_device"], p["output_channel"]) for p in pairs) == \
                sorted((ids[d], ch) for d in members for ch in (1, 2)), (name, "heard other outputs", pairs)
            assert all(abs(p["arrival_ms"] - travel(name, p)) < 1 for p in pairs), (name, pairs)
        # Without a provider the core corrects nothing. With one, every path
        # arrives equally late, so every playback offset is 0, and the starter
        # applied its own from this round.
        held = call(first, "calibration_results")
        if not product_env:
            assert held["offsets"] == {} and held["applied"]["round"] is None and held["applied"]["ms"] == 0, held["applied"]
        offsets = {names[d]: ms for d, ms in held["offsets"].items()}
        assert not product_env or set(offsets) == members and all(abs(ms) < 1 for ms in offsets.values()), ("playback offsets", offsets)
        assert not product_env or held["applied"]["round"] == held["session"]["round"] and abs(held["applied"]["ms"]) < 1, ("applied correction", held["applied"])
        if product_env:
            # Another output has no correction yet; the calibrated one gets its own back.
            for output, corrected in (("headphones", None), ("", held["session"]["round"])):
                call(first, "choose_speaker", output=output)
                began = time.monotonic()
                while (applied := call(first, "calibration_results")["applied"])["round"] != corrected:
                    assert time.monotonic() - began < 10, ("the output's own correction", output, applied)
                    time.sleep(.2)
                assert [(o["id"], o["playing"]) for o in applied["outputs"]] == [("room", not output)], applied
            assert any("not calibrated in this Session" in str(m.get("text")) for m in call(first, "snapshot")["messages"])
            print("PASS: each output has its own correction, applied when the speaker changes", flush=True)
        print(f"PASS: round 1 calibrated {sorted(members)} with every path at {SIMULATED_MS} ms; "
              f"{refuser} refused and the rest of the Session took no part", flush=True)

        # The first sound: the starter's own volume became the Session's, before the round.
        own = 50 + 10 * NAMES.index(first)
        assert {snapshots[n]["session_volume"] for n in NAMES} == {None}
        assert {call(n, "snapshot")["session_volume"] for n in NAMES} == {own}, own
        print(f"PASS: calibration started the Session's volume at {first}'s own, {own}%", flush=True)

        call(first, "send", text="/calibrate")
        time.sleep(1)  # the shared neighbour has joined the first round
        call(second, "send", text="/calibrate")
        round2, members2 = round_of(first, round1)
        round3, members3 = round_of(second, None)
        assert members2 == expected, ("overlapping round 1 members", members2, expected)
        assert members3 == {second} | neighbours[second] - members2 - {refuser}, ("round 2 members", members3)
        assert shared in members2 and shared not in members3
        print(f"PASS: overlapping rounds completed side by side: {sorted(members2)} and {sorted(members3)}; "
              f"{shared} counted itself out of the second", flush=True)
        call(refuser, "policy", key="calibration", value="always")
        call(first, "send", text="/calibrate")
        _, members4 = round_of(first, round2)
        assert members4 == {first} | neighbours[first] and len(members4) >= 3, ("loudness round members", members4)
        deadline = time.monotonic() + 40
        while not all("loudness " in " ".join(filter(None, chat()[n])) for n in members4) and time.monotonic() < deadline:
            time.sleep(1)
        # Nobody is on air, so each Device plays at its own knob, and nothing moves it.
        volume = {n: 50 + 10 * i for i, n in enumerate(NAMES)}
        for name in members4:
            loud = {(names[l["output_device"]], l["output_channel"]): l for l in saved(name)["loudness"]}
            assert set(loud) == {(m, ch) for m in members4 for ch in (1, 2)}, (name, loud, chat()[name])
            for (m, ch), l in loud.items():
                expected_db = -3 * (NAMES.index(m) - NAMES.index(first)) + 20 * math.log10(volume[m] / volume[first])
                assert abs(l["db"] - loud[first, ch]["db"] - expected_db) < 0.5, (name, m, l, loud)
                assert l["volume"] == volume[m], (name, "saw another volume", m, l, volume)
        print(f"PASS: {sorted(members4)} kept their own volumes and agree on each one's loudness", flush=True)
        # A frozen neighbour stays connected for a while but answers nothing: the round goes on without it.
        frozen = next(n for n in sorted(neighbours[first]) if n != QUIET)
        held = call(first, "calibration_results")["session"]["round"]
        pid = int(call(frozen, "snapshot")["managed"]["os_pid"])
        os.kill(pid, signal.SIGSTOP)
        try:
            began = time.monotonic()
            call(first, "send", text="/calibrate")
            while saved(first)["round"] == held:
                assert time.monotonic() - began < 60, ("the frozen neighbour stopped the round", call(first, "snapshot").get("messages", [])[-6:])
                time.sleep(1)
        finally:
            os.kill(pid, signal.SIGCONT)
        assert {names[p["output_device"]] for p in saved(first)["pairs"]} == members4 - {frozen}
        assert any("without everyone" in str(m.get("text")) and ids[frozen][:12] in m["text"] for m in call(first, "snapshot")["messages"])
        print(f"PASS: with {frozen} frozen, the round went on without it and says so", flush=True)
        assert QUIET in members | members3, ("the quiet Device did not calibrate", members, members3)
        assert quiet_audio() == (False, False), ("calibration left the quiet Device's audio on", quiet_audio())
        print(f"PASS: {QUIET} calibrated with its microphone and speaker off, and they are still off")
        assert not list(home.glob(".beamaudio/session-*")), "a Session round was saved to a file"
    finally:
        subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env, capture_output=True, timeout=60)
        reception.terminate()
        sntp.close() if hasattr(sntp, "close") else None
        shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    main()
