#!/usr/bin/env python3
"""CLI audio recovery, stream interruption and adaptive response tests.

All Device lifecycle, commands and measurements go through beamaudio. Local
Reception/SNTP are fixtures; no standalone engines or Erlang probe Devices.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import itertools
import json
import os
from pathlib import Path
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

CLI = ROOT / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--baseline-only", action="store_true", help="measure steady playback without interruptions")
    selection.add_argument("--primary-switch-only", action="store_true", help="run the sustained primary-switch case after the baseline")
    selection.add_argument("--all-on-air", action="store_true", help="five simultaneous broadcasters, each playing all five sources")
    selection.add_argument("--stream-sweep", action="store_true", help="ten Devices: interrupt each monitored stream for 60 ms at 200 ms response")
    selection.add_argument("--safe-decrease", action="store_true", help="Safe calibration followed by 30 to 10 Devices")
    selection.add_argument("--automatic-calibration", action="store_true", help="capture-only controller: 350 ms then Automatic, including repeated selection")
    parser.add_argument("--response-ms", type=int, default=200)
    parser.add_argument("--shared-gap", action="store_true", help="interrupt two primaries together after the 150 ms all-on-air check")
    parser.add_argument("--fast", action="store_true", help="switch all five broadcasters from a fixed response to Fast")
    parser.add_argument("--recovery-fraction", type=float, default=.2)
    parser.add_argument("--packet-wait-experiment", action="store_true", help="enable interruptible waits up to half the recovery threshold")
    parser.add_argument("--packet-batch-ms", type=int, default=20, help="maximum receive batching window; 0 wakes for every arrival")
    args = parser.parse_args()
    if args.fast and not args.all_on_air:
        parser.error("--fast requires --all-on-air")
    if args.shared_gap and not (args.all_on_air and args.response_ms == 150 and args.recovery_fraction == .2):
        parser.error("--shared-gap requires --all-on-air --response-ms 150 and the default recovery fraction")
    if args.stream_sweep and args.response_ms != 200:
        parser.error("the stream sweep uses a fixed 200 ms response")
    if not (20 <= args.response_ms <= 5000 and 0 <= args.recovery_fraction <= 1):
        parser.error("use 20–5000 ms response and 0 <= recovery fraction <= 1")
    if not 0 <= args.packet_batch_ms <= 1000:
        parser.error("use 0–1000 ms receive batching")
    artifacts = ROOT / "builds/test-artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="audio-backup-", dir=artifacts))
    home = output / "devices"
    home.mkdir(mode=0o700)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    sntp = SntpServer()
    reception = local_reception.start_reception(port)
    settings = output / "device.config"
    floor_ms, decrease_ms = 3000, 15000
    decrease = (f"test_calibration_floor_ms => {floor_ms},response_decrease_ms => {decrease_ms},"
                if args.safe_decrease else "")
    settings.write_text((HERE / "session-load.config").read_text().replace(
        'broadcast_capture_source => <<"synth">>',
        'broadcast_capture_source => <<"synth">>,'
        f"'secondary-switch-fraction' => {args.recovery_fraction},"
        f"audio_packet_wait_experiment => {str(args.packet_wait_experiment).lower()},"
        f"{decrease}audio_packet_batch_ms => {args.packet_batch_ms},"
        f"clock_reference => {{ntp,\"127.0.0.1\",{sntp.port}}}"))
    env = dict(os.environ, BA_CLI_HOME=str(home), BA_DEFAULT_SETTINGS=str(settings))
    sequence = itertools.count(1)

    def run(*command, scalar=False, missing_ok=False):
        number = next(sequence)
        done = subprocess.run([str(CLI), *command], cwd=ROOT, env=env,
                              capture_output=True, text=True, timeout=90)
        (output / f"{number:03}.json").write_text(done.stdout + done.stderr)
        if done.returncode and missing_ok:
            error = json.loads(done.stderr)
            if error.get("error") in ("No stream from that provider is connected.", "no such stream input"):
                return None  # The graph is a snapshot; routing can close a listed link.
        assert done.returncode == 0, (command[:3], done.stderr, str(output))
        return done.stdout.strip() if scalar else json.loads(done.stdout)

    def call(name, method, missing_ok=False, **kwargs):
        reply = run("call", "device", "--devicename", name,
                    "--request", json.dumps(dict(method=method, **kwargs)), missing_ok=missing_ok)
        return reply.get("result", reply) if isinstance(reply, dict) else reply

    def stream(name):
        rows = call(name, "audio_streams")["speakers"]
        assert len(rows) == 1, (name, rows)
        return rows[0]

    def independent_inputs(name, row):
        # Every registered provider must advertise a path which excludes this
        # receiving Device, including providers currently held as backups.
        local = call_ids[name]
        assert len(row["inputs"]) == len(row["upstreams"]), row
        for provider in row["inputs"]:
            path = provider["path"]
            assert path and path[-1] == provider["peer"] and local not in path, (name, provider)
            assert len(path) == len(set(path)), (name, provider)

    call_ids = {}

    def workers():
        return {name: call(name, "audio_streams")["packet_worker"] for name in names}

    def worker_report(before, after):
        for name in names:
            a, b = before[name], after[name]
            assert b["experiment"] == args.packet_wait_experiment, (name, b)
            assert b["batch_ms"] == args.packet_batch_ms, (name, b)
            assert b["network_queue"]["dropped"] == a["network_queue"]["dropped"], (name, a, b)
            assert b["wait_ms"] > a["wait_ms"] and b["turns"] > a["turns"], (name, a, b)
            if args.packet_wait_experiment:
                source = "capture" if name == "sender" else "network"
                assert b["notifications"][source] > a["notifications"][source], (name, b)
                if name != "sender" and args.recovery_fraction > 0:
                    assert b["wait_limit_ms"] <= args.response_ms * args.recovery_fraction / 2 + .001, (name, b)
                    if min(args.packet_batch_ms, args.response_ms * args.recovery_fraction / 2) > 2:
                        assert b["network_queue"]["deferred_media"] > a["network_queue"]["deferred_media"], (name, a, b)
                        assert b["wait_limit_ms"] <= args.packet_batch_ms + .001, (name, b)
            seconds = (b["host_ns"] - a["host_ns"]) / 1e9
            print(f"Worker {name}: {(b['turns']-a['turns'])/seconds:.0f} turns/s, "
                  f"{(b['timeouts']-a['timeouts'])/seconds:.0f} timeouts/s, "
                  f"wait limit {b['wait_limit_ms']:.2f} ms, "
                  f"max overshoot {b['max_overshoot_ms']:.2f} ms", flush=True)
            if name != "sender":
                packets = b["media_packets"] - a["media_packets"]
                batches = b["media_batches"] - a["media_batches"]
                queued = b["media_queue_ms"] - a["media_queue_ms"]
                assert packets > 0 and batches > 0, (name, a, b)
                print(f"  {packets/batches:.2f} media packets/batch, {queued/packets:.2f} ms mean queue time", flush=True)

    def continuity(before, after, phase):
        for name in names[1:]:
            for counter in ("missing_frames", "late", "jumps"):
                assert after[name][counter] == before[name][counter], (phase, name, counter, before[name], after[name])
            assert after[name]["packets"] > before[name]["packets"], (name, after[name])
            assert after[name]["ssrc"] == before[name]["ssrc"], (name, after[name])
            # Still the same run: no gap since before (an earlier gap may have ended a longer one).
            assert after[name]["current_run_ms"] > before[name]["current_run_ms"], (name, after[name])
            assert after[name]["delay_ms"] == args.response_ms, after[name]

    def safe_decrease():
        def policy():
            value = call("sender", "snapshot")["clock"]["offset_policy"]
            assert value["automatic"] and value["margin"] == 200, value
            return value["offset_ms"], value["revision"]

        # A numeric CLI selection would disable automation. Wait for Safe
        # itself to publish the elevated calibration result.
        deadline = time.monotonic() + 30
        initial, revision = policy()
        while initial < floor_ms:
            assert time.monotonic() < deadline, ("Safe calibration did not finish", initial)
            time.sleep(.25)
            initial, revision = policy()
        survivors = names[1:10]
        time.sleep(initial / 1000)
        before = {name: stream(name) for name in survivors}
        assert all(row["delay_ms"] == initial for row in before.values())
        print(f"30 Devices calibrated at {initial} ms, removing 20 listeners", flush=True)

        def leave(name):
            result = run("kill", "device", "--devicename", name, "--yes")
            assert any(r["device"] == name and r["state"] == "killed" for r in result), result

        started = time.monotonic()
        with ThreadPoolExecutor(4) as pool:
            list(pool.map(leave, names[10:]))
        deadline = time.monotonic() + 180
        # Departed listeners' observations may take about 133 s to expire.
        while True:
            current, changed_at = policy()
            if current < initial or time.monotonic() >= deadline:
                break
            time.sleep(1)
        elapsed = time.monotonic() - started
        print(f"10 Devices after {elapsed:.1f} s: {current} ms", flush=True)
        run("wait", "device", "--devicename", ",".join(survivors),
            "--until", "audio-flowing", "--timeout", "30s")
        after = {name: stream(name) for name in survivors}
        losses = {name: row["missing_frames"] - before[name]["missing_frames"]
                  for name, row in after.items()}
        print("Missing frame deltas:", losses, flush=True)
        assert current < initial, ("No post-calibration decrease within 180 s", initial, current)
        assert changed_at - revision >= decrease_ms, "Premature decrease"
        for name, row in after.items():
            assert row["delay_ms"] == current and row["packets"] > before[name]["packets"], name
            assert row["ssrc"] == before[name]["ssrc"] and losses[name] == 0, name
        print("PASS: Safe decreased and nine listeners continued playing", flush=True)

    def shared_gap(devices):
        # 80 ms exceeds the normal 60 ms stall threshold but leaves 40 ms
        # for both streams to recover before their shared deadline.
        def primaries(device):
            return [s for s in device["speakers"] if len(s["upstreams"]) >= 2
                    and s["selected_conn"] == s["source_conn"]]

        name = max(devices, key=lambda n: len(primaries(devices[n])))
        before = devices[name]
        pair = primaries(before)[:2]
        assert len(pair) == 2, "need two primaries with backups on one Device"
        with ThreadPoolExecutor(2) as pool:
            faults = list(pool.map(lambda s: call(name, "interrupt_audio", ssrc=s["ssrc"], duration_ms=80), pair))
        skew = abs(faults[0]["start_ns"] - faults[1]["start_ns"]) / 1e6
        assert skew < 25, ("CLI interruptions started too far apart", skew)
        time.sleep(.5)
        after = call(name, "audio_streams")
        decisions = {k: after["route_decisions"].get(k, 0) - before["route_decisions"].get(k, 0)
                     for k in ("deferred", "kept", "switched")}
        print(f"{name} shared gap, {skew:.1f} ms start skew, decisions {decisions}", flush=True)
        assert decisions == {"deferred": 2, "kept": 2, "switched": 0}, decisions
        current = {s["ssrc"]: s for s in after["speakers"]}
        for s in pair:
            assert current[s["ssrc"]]["interruption"]["dropped_packets"] > 0
        for a in before["speakers"]:
            b = current[a["ssrc"]]
            assert b["packets"] > a["packets"], a["ssrc"]
            for key in ("source_since_ns", "primary_changes", "missing_frames", "late", "jumps"):
                assert a[key] == b[key], (name, a["ssrc"], key, a[key], b[key])
        print("PASS: both primaries recovered with all routes and playback intact", flush=True)

    def all_on_air():
        def sample():
            return {name: call(name, "audio_streams") for name in names}

        def wait_for_sources(expected):
            deadline = time.monotonic() + 45
            while True:
                devices = sample()
                sources = {c["ssrc"] for device in devices.values() for c in device["captures"]}
                active = {name: {s["ssrc"] for s in device["speakers"] if s["fresh"]}
                          for name, device in devices.items()}
                if len(sources) == expected and all(ids == sources for ids in active.values()):
                    return devices
                assert time.monotonic() < deadline, (sources, active)
                time.sleep(.5)

        for name in names[1:]:
            peer = call(name, "snapshot")["device"]
            call(names[0], "grant_privilege", device=peer, privilege="on_air")
            deadline = time.monotonic() + 10
            while "on_air" not in call(name, "snapshot")["session"]["privileges"]:
                assert time.monotonic() < deadline, name
                time.sleep(.2)
            if name == names[-1]:
                established = wait_for_sources(count - 1)
            run("control", "--devicename", name, "--onair", "true", "--timeout", "60s")

        before = wait_for_sources(count)
        time.sleep(4)
        after = sample()
        for name in names:
            previous = {s["ssrc"]: s for s in before[name]["speakers"]}
            current = {s["ssrc"]: s for s in after[name]["speakers"]}
            print(f"{name} route decisions: {after[name]['route_decisions']}", flush=True)
            for old in established[name]["speakers"]:
                source = old["ssrc"]
                assert previous[source]["source_since_ns"] == old["source_since_ns"], (name, source, "route changed on air")
            for source, a in previous.items():
                b = current[source]
                assert b["fresh"] and b["packets"] > a["packets"], (name, source, a, b)
                assert b["delay_ms"] == args.response_ms, (name, source, b["delay_ms"])
                assert b["source_since_ns"] == a["source_since_ns"], (name, source, "route changed or restarted")
                for counter in ("missing_frames", "late", "jumps"):
                    assert b[counter] == a[counter], (name, source, counter, a[counter], b[counter])
            print(f"PASS: {name} received all {count} sources including itself at {args.response_ms} ms", flush=True)
        if args.shared_gap:
            shared_gap(after)
        if args.fast:
            call(names[0], "offset", offset_ms="fast")
            readings = []
            deadline = time.monotonic() + 25
            while time.monotonic() < deadline:
                policy = call(names[0], "snapshot")["clock"]["offset_policy"]
                assert policy["automatic"] and policy["margin"] == 50, policy
                readings.append(policy["offset_ms"])
                time.sleep(1)
            print(f"Fast response times (ms): {readings}", flush=True)
            assert max(readings) <= args.response_ms and readings[-1] < args.response_ms, readings
            for name, device in sample().items():
                initial = {s["ssrc"]: s["packets"] for s in after[name]["speakers"]}
                assert len(device["speakers"]) == count, name
                for s in device["speakers"]:
                    assert s["fresh"] and s["packets"] > initial[s["ssrc"]], (name, s["ssrc"])
                    assert s["delay_ms"] == readings[-1], (name, s["delay_ms"], readings)
            print(f"PASS: all {count**2} paths followed Fast at {readings[-1]} ms", flush=True)

    count = 30 if args.safe_decrease else 10 if args.stream_sweep else 5 if args.all_on_air else 4
    names = ["sender"] + [f"listener-{i}" for i in range(1, count)]
    print(f"Measurements: {output}", flush=True)
    try:
        url = f"ws://127.0.0.1:{port}/reception"
        run("new", "device", "--devicename", names[0], "--createsession", "--reception", url,
            "--enable", "broadcast,speaker" if args.all_on_air else "broadcast", "--timeout", "60s")
        invitation = run("get", "invitation", "--devicename", names[0], scalar=True)
        call(names[0], "offset", offset_ms="safe" if args.safe_decrease else args.response_ms)
        for name in names[1:]:
            run("new", "device", "--devicename", name, "--joinsession", invitation,
                "--reception", url, "--enable", "broadcast,speaker" if args.all_on_air else "speaker", "--timeout", "60s")
        if not args.safe_decrease:
            # Debug chat is needed for the incident checks.
            for name in names:
                call(name, "debug", enabled=True)
        run("wait", "device", "--devicename", ",".join(names), "--until", "ready", "--timeout", "60s")
        run("control", "--devicename", names[0], "--onair", "true", "--timeout", "60s")
        if args.all_on_air:
            all_on_air()
            return
        run("wait", "device", "--devicename", ",".join(names[1:]), "--until", "audio-flowing", "--timeout", "60s")
        if args.safe_decrease:
            safe_decrease()
            return
        time.sleep(2)
        call_ids.update({name: call(name, "snapshot")["device"] for name in names})
        worker_before = workers()
        worker_at = time.monotonic()
        time.sleep(2)
        worker_after = workers()
        worker_seconds = time.monotonic() - worker_at
        worker_report(worker_before, worker_after)
        (output / "packet-workers.json").write_text(json.dumps(dict(
            experiment=args.packet_wait_experiment, seconds=worker_seconds,
            before=worker_before, after=worker_after), indent=2) + "\n")
        baseline = {name: stream(name) for name in names[1:]}
        for name, row in baseline.items():
            independent_inputs(name, row)
            arrival = row["arrival"]
            assert arrival["recovery_fraction"] == args.recovery_fraction, arrival
            target = args.response_ms * args.recovery_fraction
            assert abs(arrival["overdue_after_ms"] - target) < 1, (name, arrival, target)
            assert row["delay_ms"] == args.response_ms, (name, row)
            assert arrival["samples"] >= 100, (name, arrival)
            ratio = arrival["mean_interval_ms"] / arrival["expected_interval_ms"]
            assert .75 <= ratio <= 1.25, (name, arrival)
            print(f"PASS: {name} average interval {arrival['mean_interval_ms']:.3f} ms "
                  f"(expected {arrival['expected_interval_ms']:.3f} ms)", flush=True)
        if args.automatic_calibration:
            def policy():
                return call(names[0], "snapshot")["clock"]["offset_policy"]

            def select_automatic(requester=names[0], mode="automatic"):
                previous = policy()
                call(requester, "offset", offset_ms=mode)
                deadline = time.monotonic() + 5
                while True:
                    value = policy()
                    if value["automatic"] and value["revision"] > previous["revision"]:
                        # A CLI round trip can outlast the calibration. The unit
                        # test checks the unchanged starting value at selection;
                        # here require a fresh selection and eventual convergence.
                        return value
                    assert time.monotonic() < deadline, ("Automatic did not start a fresh calibration", previous, value)
                    time.sleep(.1)

            # Calibration ends at the mode's floor plus 20% headroom (DESIGN: Response time); Automatic's floor is 400 ms.
            automatic_ms = 480

            def await_calibrated(expected=automatic_ms):
                deadline = time.monotonic() + 25
                while True:
                    value = policy()
                    # Selecting again at the same value starts a fresh calibration: wait for its first measurement.
                    if value["automatic"] and value["offset_ms"] == expected and value["measurement_count"] > 0:
                        break
                    assert time.monotonic() < deadline, (f"Automatic did not recalibrate to {expected} ms", value, str(output))
                    time.sleep(.25)
                # The writer is ON AIR but has no speaker or local delay samples.
                assert call(names[0], "audio_streams")["speakers"] == []
                return value

            call(names[0], "offset", offset_ms=350)
            time.sleep(2)
            manual = policy()
            assert not manual["automatic"] and manual["offset_ms"] == 350, manual
            first = select_automatic()
            repeated = select_automatic()
            assert repeated["revision"] > first["revision"], (first, repeated)
            lowered = await_calibrated()
            print("PASS: 350 ms, wait 2 s, Automatic selected twice; capture-only controller recalibrated to 480 ms", flush=True)
            restarted = select_automatic()
            assert restarted["revision"] > lowered["revision"], (lowered, restarted)
            lowered_again = await_calibrated()
            # A listening Device with on_air asks the capture-only grant holder,
            # exactly as the Mac UI asks the iPhone in the reported Session.
            requester = names[1]
            call(names[0], "grant_privilege", device=call_ids[requester], privilege="on_air")
            deadline = time.monotonic() + 5
            while True:
                snap = call(requester, "snapshot")
                if "on_air" in snap["session"]["privileges"]:
                    break
                assert time.monotonic() < deadline, snap["session"]["privileges"]
                time.sleep(.1)
            assert "grant" not in snap["session"]["privileges"], snap["session"]["privileges"]
            remote_started = select_automatic(requester)
            remote_lowered = await_calibrated()
            (output / "automatic-calibration.json").write_text(json.dumps(dict(
                manual=manual, first=first, repeated=repeated, lowered=lowered,
                restarted=restarted, lowered_again=lowered_again,
                remote_started=remote_started, remote_lowered=remote_lowered), indent=2) + "\n")
            deadline = time.monotonic() + 5
            while True:
                rows = {name: stream(name) for name in names[1:]}
                if all(row["delay_ms"] == automatic_ms for row in rows.values()):
                    break
                assert time.monotonic() < deadline, rows
                time.sleep(.25)
            print("PASS: Automatic selected again at 480 ms stayed at 480 ms, recalibrated to 480 ms, and all listeners followed", flush=True)
            print("PASS: non-controller listener requested recalibration through the capture-only grant holder", flush=True)
            # Fast and Safe are Automatic with half and double the safety margin; they settle at their floors plus 20%.
            for mode, margin, floor in (("fast", 50, 60), ("safe", 200, 240)):
                started = select_automatic(requester, mode)
                assert started["margin"] == margin, started
                settled = await_calibrated(floor)
                assert settled["margin"] == margin, settled
                deadline = time.monotonic() + 5
                while True:
                    rows = {name: stream(name) for name in names[1:]}
                    if all(row["delay_ms"] == floor for row in rows.values()):
                        break
                    assert time.monotonic() < deadline, rows
                    time.sleep(.25)
                print(f"PASS: {mode} settled at {floor} ms (margin {margin} %) and all listeners followed", flush=True)
            # The Response time may grow to 10 s; the native engine accepts it.
            call(requester, "offset", offset_ms=10000)
            deadline = time.monotonic() + 5
            while True:
                rows = {name: stream(name) for name in names[1:]}
                if all(row["delay_ms"] == 10000 for row in rows.values()):
                    break
                assert time.monotonic() < deadline, rows
                time.sleep(.25)
            print("PASS: a fixed 10 s Response time reaches every listener's native engine", flush=True)
        elif args.stream_sweep:
            links = run("monitor", "--devicename", names[0], "--streams", "--wait", "2s", "--no-user-state")
            if not links:
                graph = run("monitor", "--devicename", names[0], "--output", "graph", "--wait", "2s")
                print(f"Empty stream list; graph coverage {graph.get('coverage')}; "
                      f"{len(graph['stream_graph']['edges'])} reported links", flush=True)
            assert links, "Monitor returned no open audio streams"
            by_id = {device: name for name, device in call_ids.items()}
            before = {name: stream(name) for name in names[1:]}
            faults = []
            for link in links:
                receiver = by_id[link["receiver"]]
                fault = call(receiver, "interrupt_audio", ssrc=link["ssrc"],
                             provider=link["provider"], duration_ms=60, wait=True, missing_ok=True)
                if fault is None:
                    print(f"Skipped closed link {by_id[link['provider']]} -> {receiver}", flush=True)
                    continue
                assert not fault["active"] and fault["until_ns"] - fault["start_ns"] == 60_000_000, fault
                faults.append(dict(link, **fault))
                print(f"Interrupted {by_id[link['provider']]} -> {receiver}: 60 ms, "
                      f"{fault['dropped_packets']} packets dropped", flush=True)
            assert sum(fault["dropped_packets"] for fault in faults) > 0, faults
            # Let the 200 ms playback budget pass before reading final counters.
            time.sleep(.5)
            after = {name: stream(name) for name in names[1:]}
            (output / "stream-sweep.json").write_text(json.dumps(
                dict(streams=links, interruptions=faults, before=before, after=after), indent=2) + "\n")
            continuity(before, after, "60 ms stream sweep")
            print(f"PASS: {len(faults)} streams interrupted one at a time; all nine listeners "
                  "played continuously at 200 ms response", flush=True)
        elif not args.baseline_only:
            # Keep one receiver under observation throughout. Production routing
            # supplies its primary and held backup; never set routes in the test.
            # A relay cannot use its own downstream listeners as backups.
            # Select once from the validated routes, independently of join order.
            coverage = {name: len(row["upstreams"]) for name, row in baseline.items()}
            monitored = next((name for name, count in coverage.items() if count >= 2), None)
            print(f"Upstreams: {coverage}. Failover target: {monitored}", flush=True)
            assert monitored is not None, ("No listener has a standby", coverage, str(output))
            observer = next(name for name in reversed(names[1:]) if name != monitored)
            for duration in (() if args.primary_switch_only else (50, 500, 5000)):
                before = {name: stream(name) for name in names[1:]}
                fault = call(monitored, "interrupt_audio", ssrc=before[monitored]["ssrc"], duration_ms=duration)
                time.sleep(duration / 1000 + max(.5, args.response_ms / 1000 + .25))
                after = {name: stream(name) for name in names[1:]}
                row = after[monitored]
                interruption = row["interruption"]
                assert interruption["start_ns"] == fault["start_ns"] and not interruption["active"], interruption
                assert interruption["dropped_packets"] > 0, interruption
                assert interruption["first_backup_ns"] > interruption["first_drop_ns"] > 0, interruption
                elapsed = (interruption["first_backup_ns"] - interruption["first_drop_ns"]) / 1e6
                assert elapsed < args.response_ms, (duration, elapsed)
                assert row["overdue_packets"] > before[monitored]["overdue_packets"], row
                recovered = row["standby_recovered"] - before[monitored]["standby_recovered"]
                assert recovered > 0, row
                continuity(before, after, duration)
                for name, row in after.items():
                    independent_inputs(name, row)
                print(f"PASS: {duration} ms primary interruption; backup recovered {recovered} packets; "
                      f"first backup in {elapsed:.1f} ms; no missing frames, late packets or playback jumps", flush=True)
                # Restore stable original arrivals before the next case.
                time.sleep(1)
            # Recovery and promotion are different assertions. Observe while the
            # original primary is still blocked, then check stability on return.
            before = {name: stream(name) for name in names[1:]}
            original = before[monitored]
            assert original["source_peer"] is not None, original
            started = time.monotonic()
            fault = call(monitored, "interrupt_audio", ssrc=original["ssrc"], duration_ms=5000)
            # Judged on the engine's clock: when the new source was chosen,
            # however long each CLI call takes (about 2 s on Windows).
            deadline_ns = fault["start_ns"] + 4_000_000_000
            promoted = None
            observed = original
            while True:
                observed = stream(monitored)
                assert observed["interruption"]["start_ns"] == fault["start_ns"], observed
                if observed["source_peer"] not in (None, original["source_peer"]):
                    if fault["start_ns"] <= observed["source_since_ns"] <= deadline_ns:
                        promoted = observed
                    break
                if not observed["interruption"]["active"]:
                    break
                time.sleep(.1)
            # Always record the full outage and the old path's restoration,
            # even if promotion failed. Packet counters alone cannot prove it.
            time.sleep(max(0, started + 5 + max(.5, args.response_ms / 1000 + .25) - time.monotonic()))
            after = {name: stream(name) for name in names[1:]}
            recovered = after[monitored]["standby_recovered"] - original["standby_recovered"]
            summary = {
                "promoted_during_interruption": promoted is not None,
                "promotion_deadline_ms": 4000,
                "interruption_ms": 5000,
                "original_peer": original["source_peer"],
                "observed_peer": observed["source_peer"],
                "restored_peer": after[monitored]["source_peer"],
                "backup_recovered_packets": recovered,
                "playback_deltas": {name: {key: after[name][key] - before[name][key]
                    for key in ("missing_frames", "late", "jumps")} for name in names[1:]},
                "interruption": after[monitored]["interruption"],
            }
            (output / "primary-switch.json").write_text(json.dumps(summary, indent=2) + "\n")
            print(f"{'PASS' if promoted is not None else 'FAIL'}: primary promotion during the 4 s observation window; "
                  f"backup recovered {recovered} packets; playback deltas {summary['playback_deltas']}", flush=True)
            assert after[monitored]["interruption"]["dropped_packets"] > 0, summary
            assert not after[monitored]["interruption"]["active"], summary
            assert promoted is not None, (
                f"No other Device became primary within 4000 ms while the primary RTP path was blocked; "
                f"backup recovered {recovered} packets. See {output / 'primary-switch.json'}")
            continuity(before, after, "sustained primary interruption")
            assert after[monitored]["source_peer"] == promoted["source_peer"], (
                "Promoted primary was not retained when the old path returned", summary)
            time.sleep(1)
            stable = {name: stream(name) for name in names[1:]}
            continuity(after, stable, "promoted primary after original path returned")
            for name, row in stable.items():
                independent_inputs(name, row)
            assert stable[monitored]["source_peer"] == promoted["source_peer"], stable[monitored]
            deadline = time.monotonic() + 16
            while True:
                remote = call(observer, "snapshot")
                traces = [m for m in remote["messages"] if m.get("trace_level") == "trace"
                          and m["sender"] == call_ids[monitored]]
                if traces:
                    break
                assert time.monotonic() < deadline, ("No 15-second Device report received", str(output))
                time.sleep(.25)
            reasons = {m["trace"]["reason"] for m in traces}
            assert "audio_status" in reasons, reasons
            assert all(m["level"] == "debug" for m in traces), traces
            (output / "remote-traces.json").write_text(json.dumps(traces, indent=2) + "\n")
            print(f"PASS: {len(traces)} periodic status reports reached another Device's debug chat", flush=True)
            print("PASS: a different Device became primary within 4 s while the old path was blocked; "
                  "kept that primary on restoration, with uninterrupted playback", flush=True)
    finally:
        try:
            subprocess.run([str(CLI), "kill", "device", "--all", "--yes"], cwd=ROOT, env=env,
                           capture_output=True, timeout=60, check=True)
        finally:
            sntp.close()
            reception.terminate()
            try:
                reception.wait(timeout=5)
            except subprocess.TimeoutExpired:
                reception.kill()
                reception.wait()


if __name__ == "__main__":
    main()
