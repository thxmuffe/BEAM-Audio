"""Opt-in headless gossip traffic comparisons. Run after rebar3 compile."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from local_sntp import SntpServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/Reception"))
import local_reception


def test_cli(directory, mode):
    # Isolate test modules in a temporary copy of the CLI.
    launcher = directory / "scripts/cli/beamaudio"
    for relative in ("scripts/cli/beamaudio", "src/cli/beamaudio.escript"):
        (directory / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / relative, directory / relative)
    lib = Path("builds/intermediates/control/default/lib")
    target = directory / lib / "ba_device/ebin"
    shutil.copytree(ROOT / lib / "ba_device/ebin", target)
    for dependency in (ROOT / lib).iterdir():
        if dependency.name != "ba_device":
            (directory / lib / dependency.name).symlink_to(dependency)
    if mode == "latency":
        # Only the test CLI recognises tagged chat. The real relay algorithm,
        # record validation, repair and Device measurement clocks stay intact.
        for module, changes in {
            "ba_chat": [
                ('publish(Text,S) ->\n    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),',
                 'publish(Text,S) ->\n    Id=case Text of <<"probe ",Tag:4/binary>> -> <<Tag/binary,(binary:encode_hex(crypto:strong_rand_bytes(14)))/binary>>; '
                 '_ -> binary:encode_hex(crypto:strong_rand_bytes(16)) end,')],
            "ba_gossip_record": [
                ('priority(<<"chat:",_/binary>>,_) -> 2;',
                 'priority(<<"chat:",P,_/binary>>,#{<<"text">> := <<"probe ",P,_/binary>>}) when P >= $1,P =< $2 -> P-$0;\n'
                 'priority(<<"chat:",_/binary>>,_) -> 2;')],
            "ba_gossip": [
                ('measure_gossip(Action,Scope,Topic,Packet,Copies) ->',
                 'measure_gossip(Action,_,<<"chat:",Id/binary>>,_,Copies) ->\n'
                 '    ba_measurements:record(<<"probe">>,#{id => Id,action => Action,copies => Copies});\n'
                 'measure_gossip(Action,Scope,Topic,Packet,Copies) ->'),
                # Keep the CLI readback small. Transport counters and repair events remain active.
                ('Name=case Direction of sent -> <<"network.send">>;received -> <<"network.receive">> end,\n'
                 '    ba_measurements:record(Name,#{peer => Peer,bytes => byte_size(Packet)}),ok.',
                 '_=Peer,ok.')],
        }.items():
            source = directory / (module + ".erl")
            folder = ROOT / ("src/session" if module == "ba_chat" else "src/session/gossip")
            code = (folder / source.name).read_text()
            for old, new in changes:
                assert code.count(old) == 1, old
                code = code.replace(old, new)
            source.write_text(code)
            subprocess.run(["erlc", "-o", target, source], check=True)
        return launcher
    revision, module = ("b113639", "ba_gossip.erl") if mode == "full" else ("a1104d6", "ba_chat.erl")
    source = directory / module
    code = subprocess.check_output(
        ["git", "show", f"{revision}:src/session/gossip/{module}"], cwd=ROOT, text=True)
    if mode == "river":
        # The old chat predates the incident/2 sink required by today's runtime.
        # Keep the current input API and the original report publisher.
        boundary = "on_info(send_report,S0) ->"
        current = (ROOT / "src/session" / module).read_text()
        code = current.split(boundary, 1)[0] + boundary + code.split(boundary, 1)[1]
    source.write_text(code)
    subprocess.run(["erlc", "-o", target, source], check=True)
    return launcher


def churn(run, status, graph, url):
    """Lose a highly connected peer, then check live and replayed chat."""
    peers = [d for d in status if not d["name"].startswith("ba-monitor-")]
    degree = lambda d: len(graph["devices"][d["id"]]["neighbours"])
    victim = max(peers, key=degree)
    sender = next(d["name"] for d in peers if d != victim)

    def call(name, method, **fields):
        response = json.loads(run("call", "device", "--devicename", name, "--request",
                                  json.dumps(dict(method=method, **fields))))
        assert not response.get("error"), (name, method, response.get("error"))
        return response

    def delivered(name):
        texts = [m["text"] for m in call(name, "snapshot")["messages"]]
        return all(texts.count(marker) == 1 for marker in ("before loss", "after loss", "after join"))

    call(sender, "send", text="before loss")
    time.sleep(2)
    killed = json.loads(run("kill", "device", "--devicename", victim["name"]))
    assert len(killed) == 1 and killed[0]["state"] == "killed"
    call(sender, "send", text="after loss")
    run("devices", "1", "--prefix", "replacement", "--reception", url, "--timeout", "60s")
    active = [d["name"] for d in json.loads(run("status", "--json")) if d["running"]]
    assert len(active) == len(status) and victim["name"] not in active
    newcomer, = set(active) - {d["name"] for d in status}
    call(newcomer, "send", text="after join")
    pending = active
    deadline = time.monotonic() + 60
    with ThreadPoolExecutor(5) as pool:
        while pending and time.monotonic() < deadline:
            time.sleep(1)
            pending = [n for n, ok in zip(pending, pool.map(delivered, pending)) if not ok]
    print("Lost peer with", degree(victim), "links. Missing or duplicate chat:", pending, flush=True)
    return dict(lost_degree=degree(victim), checked=len(active), failed=pending)


def trial(mode, count, seconds, home, port, clock):
    cli = test_cli(home, mode) if mode in ("full", "river", "latency") else ROOT / "scripts/cli/beamaudio"
    settings = home / "settings.config"
    debug = mode in ("river", "neighbour")
    settings.write_text('{debug,%s}.\n{automation,#{choices => #{inspect => always}}}.\n'
                        '{runtime,#{neighbour_target => 4,audio_output => null,'
                        'clock_reference => {ntp,"127.0.0.1",%d}}}.\n' % (str(debug).lower(), clock))
    env = dict(os.environ, BA_CLI_HOME=str(home / "devices"), BA_DEFAULT_SETTINGS=str(settings),
               BA_TEST_LOOPBACK_ICE="1")
    url = f"ws://127.0.0.1:{port}/reception"

    def run(*args):
        p = subprocess.run([cli, *args], env=env, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if p.returncode:
            raise RuntimeError((args[:2], p.returncode, p.stderr[-350:]))
        return p.stdout

    def measure(name, *args):
        return json.loads(run("measure", "--devicename", name, *args))

    def send(name, text):
        request = json.dumps(dict(method="send", text=text))
        reply = json.loads(run("call", "device", "--devicename", name, "--request", request))
        assert not reply.get("error"), reply

    events = {}

    def read(name):
        events[name] = []
        after = 0
        totals = Counter()
        while True:
            page = measure(name, "--read", "--after", str(after), "--limit", "250")
            for row in page["records"]:
                if not start <= row["at_us"] < end:
                    continue
                value = row["value"]
                if row["name"] == "sample" and isinstance(value.get("network"), dict):
                    totals["samples"] += 1
                if row["name"] == "probe":
                    events[name].append((value["id"], value["action"], row["at_us"], value["copies"]))
                if row["name"] == "network.send":
                    totals["envelopes"] += 1
                    totals["envelope_bytes"] += value["bytes"]
                if row["name"] == "gossip.repair":
                    totals["repair." + value["kind"]] += 1
                    totals["repair.bytes"] += value["bytes"]
                if row["name"] != "gossip.record":
                    continue
                topic = value["topic"]
                action = value["action"]
                totals[topic + "." + action] += value["copies"]
                if action in ("published", "forwarded", "greeting"):
                    totals[topic + ".bytes"] += value["bytes"]
                    if action == "published":
                        totals[topic + ".reports"] += 1
            if page["eof"]:
                return totals
            after = page["next"]

    try:
        print(mode, "starting", count, "Devices including Monitor", flush=True)
        run("monitor", "--createsession", "--reception", url, "--timeout", "60s")
        run("devices", str(count-1), "--reception", url, "--timeout", "90s")
        graph = json.loads(run("monitor", "--output", "graph", "--until", "settled",
                               "--expect", str(count), "--wait", "90s"))["graph"]
        degrees = [len(d["neighbours"]) for d in graph["devices"].values()]
        status = json.loads(run("status", "--json"))
        assert len(status) == count and all(d["running"] and d["debug"] == debug for d in status)
        names = [d["name"] for d in status]
        print(mode, "settled, degree mean", sum(degrees)/count, "min", min(degrees), "max", max(degrees), flush=True)
        # The target is 4; no Device may hold more than twice that many neighbours.
        assert max(degrees) <= 8, Counter(degrees)
        with ThreadPoolExecutor(5) as pool:
            list(pool.map(lambda n: measure(n, "--start", "--sources", "network", "--interval", "1000"), names))
            start = time.time_ns() // 1000
            end = start + seconds * 1000000
            if mode == "latency":
                for i in range(100):
                    for j in range(2):
                        priority = 1 + (i + j) % 2
                        send(names[i % count], f"probe {priority}{i:03}")
                    if i % 20 == 19:
                        print(i + 1, "messages per priority sent", flush=True)
                end = time.time_ns() // 1000 + seconds * 1000000
            print(mode, "recording", seconds, "s", flush=True)
            if mode in ("full", "selective"):
                list(pool.map(lambda i: send(names[i % count], f"sample {i:03}"), range(70)))
                assert time.time_ns() // 1000 < end - 5000000, "increase --seconds for this machine"
            time.sleep(max(0, end / 1000000 - time.time()))
            list(pool.map(lambda n: measure(n, "--stop"), names))
            print(mode, "reading recorders", flush=True)
            rows = list(pool.map(read, names))
        total = sum(rows, Counter())
        result = dict(mode=mode, devices=count, seconds=seconds, target=4,
                      degree_histogram=dict(Counter(degrees)), mean_degree=sum(degrees)/count,
                      min_degree=min(degrees), max_degree=max(degrees),
                      totals=dict(total), per_device=rows)
        print(mode, dict(total), flush=True)
        if mode in ("full", "selective"):
            assert total["chat.reports"] == 70
            assert all(row["chat.reports"] + row["chat.received"] == 70 for row in rows)
            # For a stable graph each receiver excludes its first sender.
            result["estimated_full_copies"] = 70 * (sum(degrees) - count + 1)
        if mode == "latency":
            result["events"] = events
            result["grace_seconds"] = seconds
            result["seconds"] = (end - start) / 1000000
        if mode == "idle":
            assert all(row["samples"] for row in rows) and not total["health.reports"]
            result["churn"] = churn(run, status, graph, url)
        return result
    finally:
        run("kill", "device", "--all", "--yes")


def compare(output):
    results = {}
    for mode in ("neighbour", "river"):
        data = json.loads((output / (mode + ".json")).read_text())
        totals = data["totals"]
        assert all(row.get("samples", 0) for row in data["per_device"])
        if mode == "neighbour":
            assert not totals.get("health.reports") and not totals.get("chat.reports"), totals
        else:
            assert all(row.get("chat.reports", 0) for row in data["per_device"]), "missing publisher"
            assert all(row.get("chat.received", 0) for row in data["per_device"]), "silent receiver"
        results[mode] = {key: totals.get(key, 0) / data["devices"] for key in ("envelopes", "envelope_bytes")}
    savings = {key: round(100 * (1 - results["neighbour"][key] / old), 2)
               for key, old in results["river"].items()}
    print("Reduction per Device (%)", savings)
    (output / "comparison.json").write_text(json.dumps(
        dict(per_device=results, reduction_percent=savings), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--devices", type=int, default=50)
    parser.add_argument("--seconds", type=int, default=30)
    parser.add_argument("--debug-off", action="store_true", help="Measure idle traffic, then test peer loss and a late join")
    parser.add_argument("--forwarding", action="store_true", help="Compare 70 chat publications with full and selective forwarding")
    parser.add_argument("--latency", action="store_true", help="Time 100 chat messages per priority, then allow --seconds for repair")
    args = parser.parse_args()
    if sum([args.forwarding, args.debug_off, args.latency]) > 1:
        parser.error("Choose only one experiment")
    if args.devices < 3 or args.seconds < 15:
        parser.error("Use at least three Devices and 15 seconds")
    artifacts = ROOT / "builds/test-artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="gossip-load-", dir=artifacts))
    print(output, flush=True)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    reception = local_reception.start_reception(port)
    clock = SntpServer()
    try:
        modes = ("idle",) if args.debug_off else ("neighbour", "river")
        if args.forwarding:
            modes = ("full", "selective")
        if args.latency:
            modes = ("latency",)
        for mode in modes:
            with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix="ba-gossip-") as directory:
                result = trial(mode, args.devices, args.seconds, Path(directory), port, clock.port)
                (output / (mode + ".json")).write_text(json.dumps(result, indent=2))
        if args.latency:
            from gossip_latency import analyse
            analyse(output)
        elif args.forwarding:
            full, selective = [json.loads((output / (mode + ".json")).read_text()) for mode in ("full", "selective")]
            copies = selective["totals"]["chat.published"] + selective["totals"]["chat.forwarded"]
            print("Estimated chat copies saved on selective graph (%)",
                  round(100 * (1 - copies / selective["estimated_full_copies"]), 2))
            for key in ("envelopes", "envelope_bytes"):
                print(key, "reduction (%)", round(100 * (1 - selective["totals"][key] / full["totals"][key]), 2))
        elif args.debug_off:
            assert not result["churn"]["failed"], result["churn"]
        else:
            compare(output)
    finally:
        clock.close()
        reception.terminate()
        reception.wait(timeout=10)


if __name__ == "__main__":
    main()
