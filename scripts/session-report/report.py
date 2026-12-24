#!/usr/bin/env python3
"""Collect one time range from a live Session and write a self-contained HTML report.

  report.py --last 15m
  report.py --from 22:50 --to 22:57 --devicename Kitchen --open

Reads only: `beamaudio graph` and `beamaudio inspect joins|streams|levels`.
"""
import argparse, json, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1]


def cli(*args):
    """Return (stdout, error). An error is reported, never treated as no events."""
    try:
        run = subprocess.run([CORE / "scripts/cli/beamaudio", *map(str, args)],
                             capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        return "", "timed out"
    return run.stdout, None if run.returncode == 0 else (run.stderr or run.stdout).strip()[:300] or "failed"


def pages(out):
    return [json.loads(line) for line in out.splitlines() if line.strip()]


def clock(text):
    """HH:MM[:SS] is the latest such local time; a full ISO timestamp also works."""
    if "-" in text:
        return datetime.fromisoformat(text)
    now = datetime.now()
    at = datetime.combine(now.date(), datetime.strptime(text, "%H:%M:%S" if text.count(":") == 2 else "%H:%M").time())
    return at if at <= now else at - timedelta(days=1)


# The gossip lanes whose queues a Device records, and the process that works for two of them.
LANES = ("chat", "session", "stream", "graph", "playback", "device", "session_process")

# How busy a Device was, about once a second.
LOAD = ("cpu_pct", "memory_pct", "engine_cpu_pct", "runtime_cpu_pct", "engine_mb", "runtime_mb",
        "audio_in_kbps", "audio_out_kbps", "gossip_in_kbps", "gossip_out_kbps")


def duration(text):
    match = re.fullmatch(r"(\d+)([smh])", text)
    if not match:
        raise argparse.ArgumentTypeError("use for example 90s, 15m or 2h")
    return int(match[1]) * {"s": 1, "m": 60, "h": 3600}[match[2]]


def observations(collected, graph):
    seen = {(page["history_id"], o["seq"]): o for page in collected for o in page[graph]["observations"]}
    return sorted(seen.values(), key=lambda o: (o["at_ms"], o["seq"]))


def collect(device, name, via, session, start, end):
    result = {"id": device, "name": name, "errors": {}, "rolled": [], "joins": [], "decisions": [], "levels": [], "outputs": []}
    kinds = {"joins": [], "streams": [], "levels": ["--from-ms", start, "--to-ms", end]}
    for kind, extra in kinds.items():
        out, error = cli("inspect", kind, "--devicename", via, "--deviceid", device, *extra)
        try:
            got = pages(out)
        except ValueError:
            got, error = [], error or "unreadable output"
        if not error and (not got or got[-1].get("more")):
            error = "incomplete export"
        if error:
            result["errors"][kind] = error
        if any(p.get("rolled") or p.get("truncated") or p.get("dropped") for p in got):
            result["rolled"].append(kind)
        if kind == "joins":
            # Earlier ones too: they tell the join times and the neighbour count when the range opens.
            result["joins"] = [o for o in observations(got, "join_graph") if o["session"] == session and o["at_ms"] <= end]
        elif kind == "streams":
            result["decisions"] = [o for o in observations(got, "decision_graph")
                                   if o["session"] == session and o["at_ms"] <= end
                                   # Playback rows cover a time of their own.
                                   and max(o["at_ms"], o["playback"].get("to_ms", 0)) >= start]
        else:
            # Which output played, one entry for each change; pages repeat the one in force.
            seen = {o["at_ms"]: o for page in got if page["session"] == session for o in page.get("outputs", [])}
            result["outputs"] = [seen[at] for at in sorted(seen)]
            for sample in (s for page in got if page["session"] == session for s in page["samples"]):
                meters, timing = sample["levels"], sample.get("timing", {})
                speaker = meters.get("speaker", {})
                values = [meters.get(m, {}).get("peak_db") for m in ("speaker", "broadcast", "microphone")]
                values += [speaker.get("rms_db")]
                values += [v if v is None else v / 100 for v in (speaker.get("mix_gain_cdb"), speaker.get("limit_cdb"))]
                values += [timing.get("delay_ms"), timing.get("response_ms")]
                # The OS applies its volume after the speaker meter. Unknown decibels (iOS) stay unknown.
                volume, gain, peak = speaker.get("volume_pct"), speaker.get("volume_cdb"), speaker.get("peak_db")
                output = None if gain is None or peak is None else max(-96, peak + gain / 100)
                values += [0, -96] if speaker.get("muted") else [volume, output]
                values += [speaker.get("endpoint_peak_db"), speaker.get("output_ms")]
                # Two columns the page fills itself, then what waits on each lane and the load.
                values += [None, None] + [sample.get("queues", {}).get(lane) for lane in LANES]
                values += [sample.get("machine", {}).get(k) for k in LOAD]
                # Columns as listed in template.html (CURVES).
                result["levels"].append([sample["at_ms"]] + [v if v is None else round(v, 1) for v in values])
    result["levels"].sort(key=lambda row: row[0])
    return result


def local_device():
    """The first running local Device that is in a Session."""
    out, error = cli("--json")
    found = [] if error else [d["name"] for d in json.loads(out) if d.get("running") and d.get("session") == "authorized"]
    if not found:
        sys.exit(error or "No running local Device is in a Session. Start one, or supply --devicename.")
    return found[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--last", type=duration, default=900, help="range ending now (default 15m)")
    parser.add_argument("--from", dest="start", type=clock, help="local HH:MM[:SS] or ISO time")
    parser.add_argument("--to", dest="end", type=clock, help="local HH:MM[:SS] or ISO time (default now)")
    parser.add_argument("--devicename", help="running local Device to collect through (default: the first one in a Session)")
    parser.add_argument("--out", type=Path, default=CORE / "builds/reports")
    parser.add_argument("--open", action="store_true", help="open the report in the browser")
    args = parser.parse_args()
    end = int(args.end.timestamp() * 1000) if args.end else int(time.time() * 1000)
    start = int(args.start.timestamp() * 1000) if args.start else end - args.last * 1000
    if start >= end:
        parser.error("--from must be before --to")

    args.devicename = args.devicename or local_device()
    out, error = cli("graph", "--devicename", args.devicename, "--wait", 6)
    if error:
        sys.exit(f"Could not collect the Session graph: {error}")
    graph = json.loads(out)
    session = graph["session"]
    session = session.get("id") if isinstance(session, dict) else session
    # A Device that missed the graph is still asked for its own history.
    ids = sorted(set(graph["devices"]) | set(graph["names"]) | set(graph["coverage"]["missing"]))
    names = {i: graph["names"].get(i) or graph["devices"].get(i, {}).get("name") or i[:8] for i in ids}
    print(f"Collecting {len(ids)} Devices...", file=sys.stderr)
    with ThreadPoolExecutor(6) as pool:
        devices = list(pool.map(lambda i: collect(i, names[i], args.devicename, session, start, end), ids))
    for device in devices:
        report = graph["devices"].get(device["id"])
        audio = (report or {}).get("audio") or {}
        device["now"] = report and {"neighbours": len(report.get("neighbours", [])), "speakers": audio.get("speakers"),
                                    "on_air": audio.get("on_air"), "build": (report.get("build") or {}).get("version")}
        for kind, message in device["errors"].items():
            print(f"  {device['name']}: {kind}: {message}", file=sys.stderr)

    data = {"session": session, "from": start, "to": end, "collected": int(time.time() * 1000),
            "devices": devices}
    args.out.mkdir(parents=True, exist_ok=True)
    stem = args.out / datetime.fromtimestamp(end / 1000).strftime("session-%Y%m%d-%H%M%S")
    text = json.dumps(data, separators=(",", ":"))
    stem.with_suffix(".json").write_text(text)
    page = (HERE / "template.html").read_text().replace("/*DATA*/null", text.replace("</", "<\\/"))
    stem.with_suffix(".html").write_text(page)
    print(stem.with_suffix(".html"))
    if args.open:
        subprocess.run(["open", stem.with_suffix(".html")])


if __name__ == "__main__":
    main()
