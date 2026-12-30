"""Matched local silent recovery checks. Population includes the Monitor."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import subprocess
import tempfile
import time

load = runpy.run_path(str(Path(__file__).with_name("session-load.py")))
swaps = runpy.run_path(str(Path(__file__).with_name("neighbour_swaps.py")))
distance = swaps["distance"]
ROOT = load["ROOT"]


def reception_counts(path):
    token = str(time.monotonic_ns())
    path.with_suffix(".request").write_text(token)
    for _ in range(100):
        if path.exists():
            stamp, *values = path.read_text().split()
            if stamp == token:
                return dict(zip(("lookup", "send", "other"), map(int, values)))
        time.sleep(.025)
    raise RuntimeError("Reception counter unavailable")


def local_read(record, method):
    run = json.loads(record.read_text())
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(20)
        sock.connect(run["socket"])
        sock.sendall(json.dumps(dict(method=method, instance=run["instance"])).encode() + b"\n")
        reply = json.loads(sock.makefile("rb").readline())
    return reply.get("result", reply)


def own_view(record):
    name = record.parent.name
    try:
        view = local_read(record, "snapshot")
        return name, {k: view.get(k) for k in ("device", "session", "connected_neighbours", "direct", "receptions", "error")}
    except (OSError, ValueError, KeyError) as error:
        return name, dict(unreadable=repr(error))


def own_views(home):
    with ThreadPoolExecutor(8) as pool:
        return dict(pool.map(own_view, sorted(home.glob("*/running.json"))))


def groups(views):
    """Sets of Devices joined by links that either end reports, largest first."""
    names = {v["device"]: n for n, v in views.items() if v.get("device")}
    links = {n: set() for n in names.values()}
    for name, view in views.items():
        for peer in view.get("connected_neighbours") or []:
            if peer in names:
                links[name].add(names[peer])
                links[names[peer]].add(name)
    found, left = [], set(links)
    while left:
        group, todo = set(), {left.pop()}
        while todo:
            name = todo.pop()
            group.add(name)
            todo |= links[name] - group
        left -= group
        found.append(sorted(group))
    return sorted(found, key=len, reverse=True)


def timings(graph, since_ms):
    """The Devices' own join times, from the graph: exact, where the settlement
    check only looks every few seconds. Searches begun before the phase are left out."""
    rows = graph["join_graph"]["observations"]
    begun = {}
    for row in sorted(rows, key=lambda r: (r["started_ms"], r["attempt"], r["seq"])):
        if row["started_ms"] >= since_ms:
            begun[row["device"]] = row
    result = dict(joined=len(begun),
                  last_change_s=round(max([r["at_ms"] - since_ms for r in rows] + [0]) / 1000, 3))
    for key in ("half_ms", "full_ms"):
        values = sorted(r[key] for r in begun.values() if r[key] is not None)
        result[key] = {f"p{p}": values[max(0, -(-len(values) * p // 100) - 1)] for p in (50, 95, 100)} if values else None
        result[key + "_missing"] = len(begun) - len(values)
    return result


def traffic(graph, previous):
    # A departing Device's final counters cannot be read. Compare surviving
    # counters only, plus newly started Devices during growth.
    totals = dict(sent_bytes=0, spare_records=0, spare_bytes=0)
    for peer, row in graph.items():
        old = previous.get(peer)
        now = row["gossip_transport"]
        if old and old["gossip_transport"]["started_at_ms"] != now["started_at_ms"]:
            old = None
        for sign, sample in ((1, row), (-1, old)):
            if sample:
                n, size = sample["gossip_kinds"].get("spares", {}).get("received", [0, 0])
                totals["sent_bytes"] += sign * sample["gossip_transport"]["sent_bytes"]
                totals["spare_records"] += sign * n
                totals["spare_bytes"] += sign * size
    return totals


def locations(folder, total):
    """Five regions around a ring, interleaved in launch order."""
    ebin = ROOT / "builds/intermediates/control/default/lib/ba_device/ebin"
    code = """
        lists:foreach(fun(Dir) ->
            ok=swarm_device_store:private_dir(Dir),
            Seed=swarm_device_store:identity(Dir),
            {Public,_}=crypto:generate_key(eddsa,ed25519,binary:decode_hex(Seed)),
            io:format("~s~n",[binary:encode_hex(Public)])
        end,init:get_plain_arguments()), halt()."""
    dirs = [folder / f"device-{n}" for n in range(1, total)]
    ids = subprocess.check_output(["erl", "-noshell", "-pa", ebin, "-eval", code,
                                   "-extra", *dirs], text=True).splitlines()
    assert len(set(ids)) == len(ids) == len(dirs)
    return {peer: i % 5 for i, peer in enumerate(ids)}


def prepare_locations(home, folder, regions, settings, ranked, observe):
    for n, (peer, region) in enumerate(regions.items(), 1):
        device = home / f"device-{n}"
        device.mkdir(mode=0o700)
        shutil.copy(folder / device.name / "identity.seed", device)
        config = settings.read_text()
        if ranked or observe:
            bands = ",".join(f'<<"{p}">> => {distance(region, r)}'
                             for p, r in regions.items() if p != peer)
            if observe:
                config = config.replace("neighbour_target =>", 'neighbourhoods => #{<<"observe_proximity">> => #{' + bands + '}},neighbour_target =>')
        if ranked:
            config = config.replace('<<"roles">>', '<<"proximity">> => #{' + bands + '},<<"roles">>')
            config = config.replace('<<"reliability">>,<<"responsiveness">>', '<<"proximity">>')
        (device / "user.device.config").write_text(config)


def locality(graph, regions):
    assert set(regions) <= set(graph["devices"])
    links = {p: [] for p in regions}
    bands = [0, 0, 0]
    # The transport graph includes discovery probes. Count each mutually
    # admitted neighbour pair once, excluding the unlocated Monitor.
    active = {p: set(graph["devices"][p]["neighbours"]) & regions.keys() for p in regions}
    for a, peers in active.items():
        for b in peers:
            if a < b and a in active[b]:
                links[a].append(b)
                links[b].append(a)
                bands[distance(regions[a], regions[b])] += 1
    components = groups({p: dict(device=p, connected_neighbours=v) for p, v in links.items()})
    return dict(bands=bands, unilateral=sum(map(len, active.values())) - 2*sum(bands),
                components=list(map(len, components)),
                with_local=sum(any(regions[p] == regions[q] for q in v) for p, v in links.items()))


def reciprocal(views, offers):
    """Dry run in Device order. No credit for links that might be dropped later."""
    remaining = {peer: v.get("slots", 0) for peer, v in views.items()}
    incoming = remaining.copy()
    admitted = preferred_admissions = mutual = reverse = full = 0
    links, improving, paired = set(), set(), set()
    for sender, proposal in offers:
        target = proposal["to"]
        receiver = views[target]
        if sender not in receiver.get("eligible", []):
            continue
        better = sender in receiver["better"]
        mutual += better
        reverse += (receiver["proposal"] or {}).get("to") == sender
        if receiver["busy"]:
            continue
        if not incoming[target]:
            full += 1
        else:
            incoming[target] -= 1
            admitted += 1
            preferred_admissions += better
        # A new link needs room at both ends before any old link closes.
        # A crossed request consumes only one slot at each end.
        edge = frozenset((sender, target))
        if edge in links or not remaining[sender] or not remaining[target]:
            continue
        links.add(edge)
        remaining[sender] -= 1
        remaining[target] -= 1
        if better:
            improving.add(edge)
            if paired.isdisjoint(edge):
                paired.update(edge)
    return dict(preferred=mutual, crossed=reverse, receiver_accepts=admitted,
                preferred_admissions=preferred_admissions, no_receiver_slot=full, feasible_links=len(links),
                bilateral_links=len(improving), disjoint_pairs=len(paired)//2)


def fallback_choices(views):
    """One new link per endpoint. Compare rank-first offers with an offline upper bound."""
    import networkx as nx

    available, feasible = nx.Graph(), nx.Graph()
    paired, result = set(), []
    for rank in range(3):
        offered = 0
        for sender, view in views.items():
            if len(view["choices"]) <= rank:
                continue
            offered += 1
            target = view["choices"][rank]["to"]
            receiver = views[target]
            if sender not in receiver.get("better", []) or receiver["busy"]:
                continue
            available.add_edge(sender, target)
            if not view["slots"] or not receiver["slots"]:
                continue
            feasible.add_edge(sender, target)
            if sender not in paired and target not in paired:
                paired.update((sender, target))
        result.append(dict(rank=rank+1, offered=offered, beneficial=available.number_of_edges(),
                           feasible=feasible.number_of_edges(), greedy=len(paired)//2,
                           maximum=len(nx.max_weight_matching(feasible, maxcardinality=True))))
    return result


def snapshot(views, regions):
    keep = ("active", "eligible", "outside", "contacts", "slots", "busy")
    return {peer: dict({k: v[k] for k in keep}, choices=[p["to"] for p in v["choices"]])
            for peer, v in views.items()}


def observe_locations(home, regions, compare_choices, target, saved):
    def read(n):
        view = local_read(home / f"device-{n}" / "running.json", "neighbourhoods")
        assert not view["exchange"] and not view["ranking"]
        return view["observation"]

    samples, previous, sustained = [], set(), None
    start = time.monotonic()
    with ThreadPoolExecutor(4) as pool:
        for tick in range(7):
            time.sleep(max(0, start + tick * 10 - time.monotonic()))
            views = list(pool.map(read, range(1, len(regions)+1)))
            by_peer = dict(zip(regions, views))
            offers = [(peer, v["proposal"]) for peer, v in by_peer.items() if v["proposal"]]
            pairs = {(n, p["from"], p["to"]) for n, p in offers}
            sustained = pairs if sustained is None else sustained & pairs
            demand = Counter(p["to"] for _, p in offers)
            samples.append(dict(seconds=round(time.monotonic()-start, 2),
                                reciprocal=reciprocal(by_peer, offers),
                                candidates=sum(v["candidates"] for v in views),
                                proposals=len(pairs), repeated=len(previous & pairs),
                                sustained=len(sustained), targets=len(demand),
                                peak=max(demand.values(), default=0),
                                nearby=sum(p["new_band"] == 0 for _, p in offers),
                                gain=sum(p["old_band"]-p["new_band"] for _, p in offers)))
            if compare_choices:
                samples[-1]["choices"] = fallback_choices(by_peer)
                row = dict(seconds=samples[-1]["seconds"], target=target, regions=regions,
                           views=snapshot(by_peer, regions))
                with saved.open("a") as out:
                    print(json.dumps(row), file=out)
                samples[-1]["swaps"] = swaps["compare"](row["views"], regions, target)
            previous = pairs
    return samples


def trial(args, mode, home, output, folder, regions):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    url = f"ws://127.0.0.1:{port}/reception"
    counts = home / "counts"
    server = load["local_reception"].start_reception(port, counts)
    sntp = load["SntpServer"]()
    settings = home / "session-load.config"
    env = dict(os.environ, BA_CLI_HOME=str(home), BA_DEFAULT_SETTINGS=str(settings),
               BA_TEST_LOOPBACK_ICE="1", BA_LOCAL_IP="127.0.0.1")
    wait = f"{args.wait}s"

    def cli(*command):
        done = subprocess.run([load["BEAMAUDIO"], *command], env=env, text=True,
                              capture_output=True, timeout=args.wait + 90)
        if done.returncode:
            print(done.stderr[:300], flush=True)
            if "--until" not in command:
                raise RuntimeError(f"{command[0]} failed")
        return json.loads(done.stdout)

    try:
        load["write_local_settings"](settings, sntp.port, True, mode != "control")
        formation = mode in ("formation", "one_nearby")
        places = 1 if mode == "one_nearby" else args.target
        if mode in ("tman", "recommend") or formation:
            roles = ('neighbourhoods => #{<<"roles">> => [#{<<"name">> => <<"responsive">>,'
                     '<<"count">> => TARGET,<<"prefer">> => [<<"reliability">>,<<"responsiveness">>]}]}')
            if formation:
                roles = roles.replace('<<"roles">>', '<<"formation_only">> => true,<<"roles">>')
            if mode == "recommend":
                roles = roles.replace('<<"roles">>', '<<"recommend">> => true,<<"roles">>')
            settings.write_text(settings.read_text().replace("spare_exchange => true", roles.replace("TARGET", str(places))))
        settings.write_text(settings.read_text().replace("neighbour_target => 4", f"neighbour_target => {args.target}"))
        if regions:
            prepare_locations(home, folder, regions, settings, formation, args.observe)
        before = reception_counts(counts)
        monitor = cli("monitor", "--createsession", "--reception", url, "--timeout", wait)["device"]
        survivors = [monitor] + [f"device-{n}" for n in range(1, args.keep)]

        def ranking(name):
            view = cli("neighbours", "--devicename", name)
            assert view["exchange"] == (mode != "control" and not formation)
            assert bool(view["preferences"]) == (mode in ("tman", "recommend") or formation)
            assert view["preferences"].get("formation_only", False) == formation
            assert view["preferences"].get("recommend", False) == (mode == "recommend")
            if regions and formation:
                assert view["preferences"]["roles"][0]["count"] == places
                assert len(view["preferences"]["proximity"]) == len(regions) - 1
            return view["ranking"]

        def counters(names=survivors):
            with ThreadPoolExecutor(4) as pool:
                totals = {}
                for stats in pool.map(ranking, names):
                    for key, value in stats.items():
                        totals[key] = totals.get(key, 0) + value
                return totals

        previous = {}
        phases = [("join", args.total), ("warm", args.total),
                             *[("shrink", args.keep), ("regrow", args.total)] * args.cycles]
        for phase, total in phases[:1] if args.formation else phases:
            if phase == "shrink":
                prior = counters()
                before = reception_counts(counts)
            start, start_ms = time.monotonic(), int(time.time() * 1000)
            if phase == "warm":
                time.sleep(args.warm)
            else:
                cli("devices", str(total - 1), "--beamvm", "shared", "--reception", url,
                    "--timeout", wait, "--yes")
            changed = time.monotonic()
            report = cli("monitor", "--output", "graph", "--until", "settled",
                         "--expect", str(total), "--wait", wait)
            end = time.monotonic()
            after = reception_counts(counts)
            graph = report["graph"]["devices"]
            row = dict(mode=mode, phase=phase, expected=total,
                       reports=len(graph), settled=report["satisfied"], rounds=report["rounds"],
                       change_s=round(changed-start, 3), check_s=round(end-changed, 3),
                       elapsed_s=round(end-start, 3),
                       **timings(report["graph"], start_ms),
                       **{k: after[k]-before[k] for k in after})
            if phase == "shrink":
                row["prior"] = prior
                row["ranking"] = {k: v - prior.get(k, 0) for k, v in counters().items()}
            if args.formation and row["settled"]:
                if args.observe:
                    row["observations"] = observe_locations(home, regions, args.choices, args.target,
                                                            output.with_name("snapshots.jsonl"))
                else:
                    row["ranking"] = counters([f"device-{n}" for n in range(1, total)])
                if regions:
                    row["locality"] = locality(report["graph"], regions)
            if len(graph) == total:
                row.update(traffic(graph, previous))
            if not row["settled"]:
                row["failed"] = [c["name"] for c in report["checks"] if not c["passed"]]
                views = own_views(home)
                time.sleep(20)
                later = own_views(home)
                row["groups"] = [len(g) for g in groups(later)]
                (output.parent / f"failed-{phase}.json").write_text(json.dumps(
                    dict(row=row, groups=groups(later), views=views, later=later, report=report)))
            print(json.dumps(row), flush=True)
            with output.open("a") as out:
                print(json.dumps(row), file=out)
            if not row["settled"]:
                return False
            before, previous = after, graph
        return True
    finally:
        try:
            # Stop the numbered Devices gracefully before killing the Monitor.
            subprocess.run([load["BEAMAUDIO"], "devices", "0", "--yes", "--timeout", wait],
                           env=env, capture_output=True, timeout=args.wait + 90)
            cleanup = subprocess.run([load["BEAMAUDIO"], "kill", "device", "--all", "--yes"],
                                     env=env, capture_output=True, text=True, timeout=180)
            if cleanup.returncode:
                raise RuntimeError(f"Cleanup failed: {cleanup.stderr[:300]}")
        finally:
            sntp.close()
            server.terminate()
            server.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--total", type=int, default=100)
    parser.add_argument("--keep", type=int, default=10)
    parser.add_argument("--warm", type=int, default=30)
    parser.add_argument("--wait", type=int, default=120)
    parser.add_argument("--target", type=int, default=4, help="neighbours each Device looks for (the apps use 7)")
    parser.add_argument("--cycles", type=int, default=1, help="shrink and regrow this many times")
    parser.add_argument("--only", choices=["control", "spares", "tman", "recommend"], help="resume one arm of a comparison")
    parser.add_argument("--rounds", type=int, default=1, help="rotate the modes each round")
    parser.add_argument("--formation", action="store_true", help="compare initial join only, control and ranked")
    parser.add_argument("--proximity", action="store_true", help="compare formation with five simulated regions")
    parser.add_argument("--choices", action="store_true", help="compare up to three mutual choices offline (requires NetworkX)")
    parser.add_argument("--observe", action="store_true", help="sample local proximity proposals for one minute after ordinary join")
    parser.add_argument("--reverse", action="store_true")
    args = parser.parse_args()
    if args.choices:
        import networkx  # Verify the optional analysis dependency before launching Devices.
        args.observe = True
    if args.observe:
        args.proximity = True
    if args.proximity:
        if not 11 <= args.total <= 66:
            parser.error("proximity requires 11–66 Devices including the Monitor")
        args.formation = True
    if not (args.rounds >= 1 and 1 <= args.target <= 8 and 5 <= args.keep < args.total <= 4096 and 1 <= args.wait <= 600 and args.warm >= 0):
        parser.error("require rounds >= 1, target 1–8, 5 <= keep < total <= 4096, positive wait up to 600 and nonnegative warm")
    folder = ROOT / "builds/test-artifacts"
    folder.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="neighbour-comparison-", dir=folder)) / "results.jsonl"
    print(output, flush=True)
    ok = True
    modes = [args.only] if args.only else ["control", "spares", "tman", "recommend"]
    if args.formation:
        modes = ["control", "formation"]
        if args.proximity:
            modes.append("one_nearby")
    if args.observe:
        modes = ["control"]
    if args.reverse:
        modes.reverse()
    for _ in range(args.rounds):
        with tempfile.TemporaryDirectory(dir=ROOT / "builds/intermediates") as folder:
            regions = locations(Path(folder), args.total) if args.proximity else None
            for mode in modes:
                with tempfile.TemporaryDirectory(dir=ROOT / "builds/intermediates") as home:
                    ok = trial(args, mode, Path(home), output, Path(folder), regions) and ok
        modes = modes[1:] + modes[:1]
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
