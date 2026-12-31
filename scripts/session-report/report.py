#!/usr/bin/env python3
"""Collect a live Session's measurements and show them as a self-contained HTML report.

  beamaudio report --last 15m
  beamaudio report --from 22:50 --to 22:57 --devicename Kitchen --open
  beamaudio report --ui          keep collecting; reload the page for newer readings
  beamaudio report --summary     print a few kB of JSON instead, for an AI or a script

Reads only: `beamaudio graph` and `beamaudio inspect joins|streams|levels`.
"""
import argparse, heapq, json, os, random, re, signal, subprocess, sys, tempfile, threading, time, webbrowser
from bisect import bisect_left, bisect_right
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit
from pathlib import Path

HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1]


MAX_DEVICE_READS = 3
STOP = threading.Event()
ABORT_SECONDS = 30  # to stop reads and save after Ctrl-C, before quitting anyway


def cli(*args, limit=120):
    """Return complete output lines even when cancellation or a deadline cuts a read short."""
    if STOP.is_set():
        return "", "cancelled"
    launcher = CORE / "scripts/cli" / ("beamaudio.cmd" if os.name == "nt" else "beamaudio")
    options = {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP} if os.name == "nt" else {"start_new_session": True}
    run = subprocess.Popen([launcher, *map(str, args)], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, **options)
    deadline, error = time.monotonic() + limit, None
    try:
        while not STOP.is_set() and time.monotonic() < deadline:
            try:
                out, err = run.communicate(timeout=min(0.2, max(0.001, deadline - time.monotonic())))
                return out, None if run.returncode == 0 else (err or out).strip()[:300] or "failed"
            except subprocess.TimeoutExpired:
                pass
        error = "cancelled" if STOP.is_set() else "timed out"
    finally:
        if error or run.poll() is None:
            if os.name == "nt":
                subprocess.run(["taskkill", "/PID", str(run.pid), "/T", "/F"],
                               capture_output=True, timeout=5)
            else:
                try:
                    os.killpg(run.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        out, _ = run.communicate()
    return out.rpartition("\n")[0], error


def interrupt(*_):
    """The first Ctrl-C says so and limits the wait; more of them change nothing."""
    if STOP.is_set():
        return
    STOP.set()

    def give_up():
        print("Gave up waiting. The report may be incomplete.", file=sys.stderr, flush=True)
        os._exit(130)
    print(f"Aborting, please wait: at most {ABORT_SECONDS} s.", file=sys.stderr, flush=True)
    timer = threading.Timer(ABORT_SECONDS, give_up)
    timer.daemon = True
    timer.start()
    raise KeyboardInterrupt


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


# What places its sound in time, once a second.
SYNC = ("correction_ms", "sync_error_ms", "sender_clock_ms", "sender_rtt_ms")


def duration(text):
    match = re.fullmatch(r"(\d+)([smh])", text)
    if not match:
        raise argparse.ArgumentTypeError("use for example 90s, 15m or 2h")
    return int(match[1]) * {"s": 1, "m": 60, "h": 3600}[match[2]]


def level_row(sample):
    """One reading as the columns listed in template.html (CURVES)."""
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
    values += [sample.get("sync", {}).get(k) for k in SYNC]
    return [sample["at_ms"]] + [v if v is None else round(v, 1) for v in values]


# A playback row still grows for up to a minute, so the newest rows are read again.
OVERLAP_MS = 120_000
GRAPHS = {"joins": "join_graph", "streams": "decision_graph"}


# Match the meter's display floor. Quiet signals above it are still signals.
SILENCE_DB = -96
EVIDENCE_MAX_AGE_MS = 12500


def playback_evidence(levels, decisions, end, errors, answered=False):
    """Classify sampled signal evidence, never claim that a person heard sound."""
    windows = sorted((o["playback"] for o in decisions if o.get("action") == "playback"),
                     key=lambda p: p["from_ms"])
    active, counts, states, index = [], {"healthy": 0, "fault": 0}, {}, 0
    last = {"state": "unknown", "reason": "no_level_data", "at_ms": None}
    for row in levels:
        at, peak = row[0], row[1]
        while index < len(windows) and windows[index]["from_ms"] <= at:
            p = windows[index]
            status = p.get("status", "unknown")
            category = "healthy" if status == "continuous" and p.get("packets", 0) > 0 else \
                       "fault" if status not in ("continuous", "unknown") else None
            if category:
                heapq.heappush(active, (p["to_ms"], index, category))
                counts[category] += 1
            index += 1
        while active and active[0][0] < at:
            _, _, category = heapq.heappop(active)
            counts[category] -= 1
        state, reason = "unknown", "speaker_level_unavailable"
        if counts["fault"]:
            state, reason = "playback_fault", "native_playback_fault"
        elif not counts["healthy"]:
            reason = "no_matching_playback_data"
        elif peak is not None:
            if row[9] == 0:
                state, reason = "muted", "output_volume_zero"
            elif peak <= SILENCE_DB:
                state, reason = "silence_measured", "speaker_meter_at_floor"
            else:
                state, reason = "signal_measured", "speaker_meter_above_floor"
        states[state] = states.get(state, 0) + 1
        last = {"state": state, "reason": reason, "at_ms": at}
    if last["at_ms"] is not None and end - last["at_ms"] > EVIDENCE_MAX_AGE_MS:
        last = {**last, "state": "unknown", "reason": "stale_level_data"}
    if any(kind in errors for kind in ("levels", "streams")):
        last = {**last, "state": "unknown", "reason": "latest_read_failed"}
    elif answered and last["reason"] in ("no_level_data", "stale_level_data"):
        # A Device records levels only around trouble. One that answered, with no
        # playback fault since its last row, knows of none.
        since = levels[-1][0] if levels else 0
        if not any(p["to_ms"] > since and p.get("status") not in ("continuous", "unknown") for p in windows):
            last = {**last, "state": "ok", "reason": "no_trouble_recorded"}
    return {"at_range_end": last, "sample_counts": states,
            "silence_floor_db": SILENCE_DB, "max_age_ms": EVIDENCE_MAX_AGE_MS}


class Device:
    """What one Device has told so far. Each read asks only for what is new."""

    def __init__(self, device, session, start):
        self.id, self.session, self.start = device, session, start
        self.events = {"joins": {}, "streams": {}}
        # Earlier joins too: they tell the join times and the neighbour count when the range opens.
        self.since = {"joins": 0, "streams": max(0, start - OVERLAP_MS)}
        self.levels, self.outputs, self.level_from = [], {}, start
        self.level_rows = {}
        self.errors, self.rolled = {kind: "not read yet" for kind in ("joins", "streams", "levels")}, set()
        self.busy, self.retry_at = False, 0
        self.reads = {}
        self.next_read, self.failures, self.read_metrics = {}, {}, {}
        self.interval = 10
        self.continuity = {}
        self.join_cursor = None
        self.stream_batch = None  # (exclusive before sequence, newest sequence, newest timestamp)

    def read(self, via, end, limit=120, *, live=False, history=False):
        """Return what was read; the caller adds it, so a page never shows half of it."""
        since, found = dict(self.since), {}
        sample = live and not history
        quick = live and not self.reads
        if sample:
            # One current page per kind. Do not schedule a join-history catch-up.
            self.next_read["joins"] = float("inf")
            since["streams"] = max(0, end - 60000)
        kinds = ("streams", "levels") if sample else ("levels",) if quick else ("levels", "streams", "joins")
        for kind in kinds:
            if STOP.is_set() or self.next_read.get(kind, 0) > time.monotonic():
                continue
            began = time.monotonic()
            # Alternate a fresh page with bounded catch-up work. A preview never
            # advances the historical cursor across the intervening gap.
            last = self.reads.get(kind, {}).get("collection", {})
            preview = sample or quick or live and not last.get("preview") and (
                kind == "levels" and self.level_from < end - 8000 or
                kind == "streams" and self.stream_batch is not None and last.get("resumed"))
            if kind == "levels":
                # Older Devices can overflow a reply when asked for 48 rich rows.
                first = max(0, end - 60000) if sample else end - 8000 if preview else self.level_from
                until = min(end, first + 180000) if live else end
                extra = ["--from-ms", first, "--to-ms", max(first, until)]
            else:
                extra = ["--since-ms", since[kind]]
            if live and kind != "joins":
                if kind == "streams" and self.stream_batch and not preview:
                    extra += ["--before-seq", self.stream_batch[0]]
                extra += ["--max-pages", 1 if preview or kind not in self.reads else 4]
            if kind == "joins" and self.join_cursor:
                extra = ["--after-seq", self.join_cursor["after_seq"],
                         "--history-id", self.join_cursor["history_id"]]
            out, error = cli("inspect", kind, "--devicename", via, "--deviceid", self.id, *extra, limit=limit)
            try:
                got = pages(out)
            except ValueError:
                got, error = [], error or "unreadable output"
            # Events arrive newest first and may stop, with more left, once they are old enough.
            more = bool(got and got[-1].get("more") and
                        (kind == "levels" or kind == "joins" and self.join_cursor or not self.reached(got, kind)))
            pending = live and history and kind != "joins" and (preview or more or kind == "levels" and until < end)
            if not error and (not got or more and not (pending or sample)):
                error = "incomplete export"
            self.read_metrics[kind] = {"duration_ms": round((time.monotonic() - began) * 1000),
                                       "preview": preview, "sample": sample, "backfill_pending": pending,
                                       "resumed": "--before-seq" in extra,
                                       "bytes": len(out.encode("utf-8")),
                                       "queue_ms": getattr(self, "queue_ms", 0)}
            if sample and kind == "streams":
                self.read_metrics[kind]["sample_from_ms"] = since[kind]
            found[kind] = got, error
        return found

    def reached(self, got, kind):
        return any(o["at_ms"] < self.since[kind] for page in got for o in page[GRAPHS[kind]]["observations"])

    def check_continuity(self, kind, got, error, at, pending=False):
        """Use generation IDs and retained rows, never sampling cadence, as evidence."""
        state = self.continuity.setdefault(kind, {"history_id": None, "last_seq": None,
                                                  "issues": [], "issues_omitted": 0})

        def note(reason, **details):
            issue = {"reason": reason, **details}
            if any({k: v for k, v in old.items() if k != "detected_at_ms"} == issue
                   for old in state["issues"]):
                return
            if len(state["issues"]) < 100:
                state["issues"].append({"detected_at_ms": at, **issue})
            else:
                state["issues_omitted"] += 1

        ids = list(dict.fromkeys(p["history_id"] for p in got if p.get("history_id")))
        reset = bool(ids and state["history_id"] and ids[0] != state["history_id"])
        if reset:
            note("history_reset", previous_history_id=state["history_id"], history_id=ids[0])
            state["last_seq"] = None
        if len(ids) > 1:
            note("mixed_history_ids", history_ids=ids)
            error = error or "history changed during export"
        if ids:
            state["history_id"] = ids[-1]
        if reset or len(ids) > 1:
            # Re-read the requested report range even if the restarted clock moved back.
            if kind == "levels":
                self.level_from = self.start
            else:
                self.since[kind] = 0 if kind == "joins" else max(0, self.start - OVERLAP_MS)
        if kind == "levels":
            for page in got:
                if page.get("truncated"):
                    note("retention_gap", history_id=page.get("history_id"),
                         from_ms=page.get("from_ms", self.level_from),
                         oldest_ms=page.get("oldest_ms"), dropped=page.get("dropped"))
        elif not error and not pending and len(ids) == 1:
            history = ids[0]
            rows = [o for p in got for o in p[GRAPHS[kind]]["observations"]]
            seqs = {o["seq"] for o in rows}
            if kind == "streams" and seqs:
                # Include earlier partial downloads, which may have filled the gap.
                known = {seq for (h, seq) in self.events[kind] if h == history} | seqs
                if self.stream_batch:
                    seqs.add(self.stream_batch[1])
                first = state["last_seq"] if state["last_seq"] is not None else min(seqs)
                last = max(seqs)
                points = sorted(n for n in known if first <= n <= last)
                if first not in points:
                    points.insert(0, first)
                for left, right in zip(points, points[1:]):
                    if right > left + 1:
                        note("sequence_gap", history_id=history, first_seq=left + 1, last_seq=right - 1)
            incremental = kind == "joins" and any(p.get("after_seq", 0) > 0 for p in got)
            if incremental and any(p.get("retention_boundary") for p in got):
                note("retention_boundary", history_id=history,
                     after_seq=self.join_cursor["after_seq"] if self.join_cursor else None,
                     oldest_received_seq=min(seqs) if seqs else None)
            if not incremental and any(p.get("rolled") or p.get("dropped") for p in got):
                old = {seq for (h, seq) in self.events[kind] if h == history}
                if not old or (seqs and not old.intersection(seqs)):
                    note("retention_boundary", history_id=history,
                         oldest_received_seq=min(seqs) if seqs else None)
            if seqs:
                state["last_seq"] = max(state["last_seq"] or 0, max(seqs))
        return reset or len(ids) > 1, error

    def add(self, found):
        for kind, (got, error) in found.items():
            again = self.errors.get(kind) != "not read yet"
            previous = self.reads.get(kind, {})
            at = int(time.time() * 1000)
            # Keep unrelated Session replies out of both data and continuity state.
            got = [p for p in got if p.get("session", self.session) == self.session]
            if not got and not error:
                error = "no pages for this Session"
            requested = self.level_from if kind == "levels" else \
                        dict(self.join_cursor) if kind == "joins" and self.join_cursor else self.since[kind]
            metrics = self.read_metrics.pop(kind, {})
            if metrics.get("sample"):
                self.errors.pop("joins", None)
                if kind == "streams":
                    requested = max(0, metrics["sample_from_ms"])
            preview = metrics.get("preview")
            if preview and kind == "levels" and got:
                requested = got[0].get("from_ms", requested)
            if kind == "streams" and self.stream_batch and not preview:
                requested = {"before_seq": self.stream_batch[0], "since_ms": requested}
            pending = metrics.get("backfill_pending") and not error
            reset, error = self.check_continuity(kind, got, error, at, pending or metrics.get("sample"))
            self.reads[kind] = {
                "attempted_at_ms": at,
                "succeeded_at_ms": previous.get("succeeded_at_ms") if error else at,
                "error": error,
                # Preserve page boundaries and cursors without duplicating observations.
                "pages": [{k: v for k, v in page.items()
                           if k not in ("samples", "outputs", "join_graph", "decision_graph")}
                          for page in got],
                "requested_cursor": requested,
            }
            if not error:
                self.reads[kind]["last_success_pages"] = self.reads[kind]["pages"]
            else:
                self.reads[kind]["last_success_pages"] = previous.get("last_success_pages", [])
            self.reads[kind]["collection"] = metrics
            self.failures[kind] = self.failures.get(kind, 0) + 1 if error else 0
            delay = min(120, 15 * 2 ** min(self.failures[kind] - 1, 3)) if error else \
                    max(self.interval, 60 if kind == "joins" else 0,
                        min(120, 2 * metrics.get("duration_ms", 0) / 1000))
            delay *= random.uniform(1, 1.2)
            if error:
                delay = min(120, delay)
            self.next_read[kind] = time.monotonic() + delay
            self.reads[kind]["next_read_in_ms"] = round(delay * 1000)
            self.errors.pop(kind, None)
            if error:
                self.errors[kind] = error
            # After the first read only a gap between two reads is a loss: the rest is already here.
            incremental = kind == "joins" and any(p.get("after_seq", 0) > 0 for p in got)
            if incremental and any(p.get("retention_boundary") for p in got):
                self.rolled.add(kind)
            if not incremental and any(p.get("rolled") or p.get("truncated") or p.get("dropped") for p in got) and (
                    not again or (any(p.get("truncated") for p in got) if kind == "levels" else not self.reached(got, kind))):
                self.rolled.add(kind)
            if kind == "levels":
                for page in got:
                    if page["session"] != self.session:
                        continue
                    # Which output played, one entry for each change; pages repeat the one in force.
                    self.outputs.update({o["at_ms"]: o for o in page.get("outputs", [])})
                    self.level_rows.update({(page.get("history_id"), sample["at_ms"]): level_row(sample)
                                            for sample in page["samples"]})
                self.levels = sorted(self.level_rows.values(), key=lambda row: row[0])
                received = [s["at_ms"] for p in got for s in p["samples"]]
                if not reset and not preview:
                    if received:
                        self.level_from = max(self.level_from, max(received) + 1)
                    if got and not error and not got[-1].get("more") and "to_ms" in got[-1]:
                        self.level_from = max(self.level_from, got[-1]["to_ms"] + 1)
            else:
                rows = {(page["history_id"], o["seq"]): o for page in got for o in page[GRAPHS[kind]]["observations"]}
                self.events[kind].update({key: o for key, o in rows.items() if o["session"] == self.session})
                if kind == "joins":
                    if reset:
                        self.join_cursor = None
                    elif not error and got and all("after_seq" in p for p in got):
                        self.join_cursor = {"history_id": got[0]["history_id"],
                                            "after_seq": max([p["after_seq"] for p in got] +
                                                             [seq for _, seq in rows])}
                if kind == "streams" and reset:
                    self.stream_batch = None
                if kind == "streams" and not rows and not error and not preview:
                    self.stream_batch = None
                if reset or preview or not rows:
                    continue
                newest = max(o["at_ms"] for o in rows.values())
                if kind == "streams":
                    seqs = [seq for _, seq in rows]
                    _, high, newest = self.stream_batch or (None, max(seqs), newest)
                    if pending or error:
                        self.stream_batch = min(seqs), high, newest
                        continue
                    self.stream_batch = None
                if not error:
                    self.since[kind] = max(self.since[kind], newest - OVERLAP_MS)
        self.retry_at = min(self.next_read.get(k, 0) for k in ("joins", "streams", "levels"))

    def view(self, start, end):
        def ordered(kind):
            return sorted((o for o in self.events[kind].values() if o["at_ms"] <= end), key=lambda o: (o["at_ms"], o["seq"]))
        at = [row[0] for row in self.levels]
        view = {"id": self.id, "continuity": self.continuity, "reads": dict(self.reads), "errors": dict(self.errors), "rolled": sorted(self.rolled), "joins": ordered("joins"),
                # Playback rows cover a time of their own.
                "decisions": [o for o in ordered("streams") if max(o["at_ms"], o["playback"].get("to_ms", 0)) >= start],
                "levels": self.levels[bisect_left(at, start):bisect_right(at, end)],
                "outputs": [self.outputs[at] for at in sorted(self.outputs)]}
        answered = all(self.reads.get(kind, {}).get("succeeded_at_ms") for kind in ("levels", "streams"))
        view["playback_evidence"] = playback_evidence(view["levels"], view["decisions"], end, self.errors, answered)
        return view


def groups(links):
    """Sets of Devices connected directly or through one another, largest first."""
    both = {i: set() for i in links}
    for i, peers in links.items():
        for peer in peers:
            both.setdefault(peer, set()).add(i)
            both[i].add(peer)
    found, left = [], set(both)
    while left:
        group, todo = set(), [left.pop()]
        while todo:
            i = todo.pop()
            if i not in group:
                group.add(i)
                todo.extend(both[i])
        left -= group
        found.append(sorted(group))
    return sorted(found, key=len, reverse=True)


class Collection:
    """Every Device seen in one Session, and what each has told."""

    def __init__(self, via, start):
        self.via, self.start, self.end = via, start, start
        self.session, self.graph, self.devices, self.names, self.trouble = None, {}, {}, {}, None
        self.graph_received_at_ms = None
        self.last_seen = {}  # when each Device last answered a graph

    def look(self):
        """Find the Session's Devices and their current status. Returns an error, or None."""
        via = self.via or local_device()
        if not via:
            return "No running local Device is in a Session. Start one, or supply --devicename."
        out, error = cli("graph", "--devicename", via, "--wait", 6, limit=15)
        if error:
            return f"Could not collect the Session graph: {error}"
        graph = json.loads(out)
        session = graph["session"]
        session = session.get("id") if isinstance(session, dict) else session
        if self.session and session != self.session:
            return f"{via} is now in another Session."
        self.session, self.graph, self.origin = session, graph, via
        self.graph_received_at_ms = int(time.time() * 1000)
        self.last_seen.update(dict.fromkeys(graph["devices"], self.graph_received_at_ms))
        # A Device that missed the graph is still asked for its own history.
        for i in sorted(set(graph["devices"]) | set(graph["names"]) | set(graph["coverage"]["missing"])):
            self.names[i] = graph["names"].get(i) or graph["devices"].get(i, {}).get("name") or self.names.get(i) or i[:8]
            if i not in self.devices:
                self.devices[i] = Device(i, session, self.start)
        return None

    def data(self, start=None):
        """What the page shows, from start (default: everything) to the newest finished read."""
        devices = []
        for i, device in sorted(self.devices.items()):
            report = self.graph["devices"].get(i)
            audio = (report or {}).get("audio") or {}
            now = report and {"neighbours": len(report.get("neighbours", [])), "links": report.get("neighbours", []), "speakers": audio.get("speakers"),
                              "on_air": audio.get("on_air"), "build": (report.get("build") or {}).get("version")}
            devices.append({**device.view(start or self.start, self.end), "name": self.names[i], "now": now,
                            "gossip_scheduling": (report or {}).get("gossip_scheduling"),
                            "gossip_synchronization": (report or {}).get("gossip_synchronization")})
        links = {i: r.get("neighbours", []) for i, r in self.graph["devices"].items()}
        return {"session": self.session, "from": start or self.start, "to": self.end,
                "collected": int(time.time() * 1000), "devices": devices,
                "gossip_kinds": self.graph.get("stats", {}).get("gossip_kinds", {}),
                "coverage": {"expected_devices": None, "discovered_devices": len(self.devices),
                             "graph_received_at_ms": self.graph_received_at_ms,
                             "graph_error": self.trouble,
                             "gone": {i: at for i, at in self.last_seen.items() if i not in self.graph["devices"]},
                             "groups": groups(links),
                             "graph": self.graph.get("coverage", {})}}


def page(data):
    text = json.dumps(data, separators=(",", ":"))
    return (HERE / "template.html").read_text(encoding="utf-8").replace("/*DATA*/null", text.replace("</", "<\\/"))


def save(data, folder):
    folder.mkdir(parents=True, exist_ok=True)
    stem = folder / datetime.fromtimestamp(data["to"] / 1000).strftime("session-%Y%m%d-%H%M%S")
    stem.with_suffix(".json").write_text(json.dumps(data, separators=(",", ":")), encoding="utf-8")
    stem.with_suffix(".html").write_text(page(data), encoding="utf-8")
    print(stem.with_suffix(".html"), flush=True)
    return stem.with_suffix(".html")


def serve(found, port, lock):
    """The page for this computer's own browser, made anew for each load."""
    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            url = urlsplit(self.path)
            # A name other than this computer's own means another site is asking.
            if url.path != "/" or self.headers.get("Host", "").rpartition(":")[0] not in ("127.0.0.1", "localhost"):
                return self.send_error(404)
            try:
                last = duration(parse_qs(url.query)["last"][0]) * 1000
            except (KeyError, argparse.ArgumentTypeError):
                last = None
            with lock:
                data = found.data(last and max(found.start, found.end - last))
                data["live"] = {"trouble": found.trouble}
                body = page(data).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = os.name != "nt"

    try:
        server = Server(("127.0.0.1", port), Page)
    except OSError:
        server = Server(("127.0.0.1", 0), Page)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_port}/"


def start_read(pool, read, devices, origin, now):
    """Called under the collector lock. Never submit work behind occupied workers."""
    # A Device never heard from goes before any that owes only more of its history.
    ready = sorted((d for d in devices if not d.busy and d.retry_at <= now),
                   key=lambda d: (bool(d.reads), d.retry_at))
    if sum(d.busy for d in devices) >= MAX_DEVICE_READS or not ready:
        return False
    device = ready[0]
    device.busy = True
    device.queued_at = time.monotonic()
    pool.submit(read, device, origin, int(time.time() * 1000))
    return True


def live(found, port, every, folder, history=False):
    """Read what is new from every Device until stopped, then save it all."""
    lock, pool, address = threading.Lock(), ThreadPoolExecutor(MAX_DEVICE_READS), None
    next_graph, next_launch = time.monotonic() + max(30, every), 0
    graph_failures = 0

    def read(device, via, end):
        try:
            device.interval = every
            device.queue_ms = round((time.monotonic() - device.queued_at) * 1000)
            got = device.read(via, end, 10, live=True, history=history)
            with lock:
                device.add(got)
                if any(k not in device.errors for k in got):
                    found.end = max(found.end, end)
        except Exception as fault:  # one Device's strange answer must not end its collection unseen
            with lock:
                device.add({k: ([], str(fault)[:300]) for k in ("joins", "streams", "levels")})
            print(f"{found.names[device.id]}: {fault!r}", file=sys.stderr, flush=True)
        finally:
            with lock:
                device.busy = False

    try:
        while True:
            began = time.monotonic()
            # Keep the executor queue empty. At most three Devices and one graph
            # request share this origin, with one new Device started per second.
            with lock:
                devices = list(found.devices.values())
                if began >= next_launch and start_read(pool, read, devices, found.origin, began):
                    next_launch = began + 1
            if not address:
                address = serve(found, port, lock)
                print(f"Collecting from {len(found.devices)} Devices. Reload {address} for newer readings. "
                      "Ctrl-C stops and saves the report.", flush=True)
                webbrowser.open(address)
            if began >= next_graph:
                fresh = Collection(found.via, found.start)
                fresh.session, fresh.devices, fresh.names = found.session, dict(found.devices), dict(found.names)
                fresh.last_seen = dict(found.last_seen)
                trouble = fresh.look()
                with lock:
                    found.trouble = trouble
                    if not trouble:
                        found.graph, found.origin, found.devices, found.names = fresh.graph, fresh.origin, fresh.devices, fresh.names
                        found.graph_received_at_ms = fresh.graph_received_at_ms
                        found.last_seen = fresh.last_seen
                graph_failures = graph_failures + 1 if trouble else 0
                pause = max(30, every, min(120, 30 * 2 ** min(graph_failures, 2)))
                next_graph = time.monotonic() + random.uniform(1, 1.2) * pause
            time.sleep(0.2)
    except KeyboardInterrupt:
        pass
    finally:
        STOP.set()
        pool.shutdown(wait=True, cancel_futures=True)
        with lock:
            if found.end > found.start:
                save(found.data(), folder)


def local_device():
    """The first running local Device that is in a Session."""
    out, error = cli("--json")
    found = [] if error else [d["name"] for d in json.loads(out) if d.get("running") and d.get("session") == "authorized"]
    return found[0] if found else None


def summary(via, start, end, device):
    """The Devices summarize themselves (swarm_session_report); the /ai assistant and the MCP server ask for the same."""
    via = via or local_device()
    if not via:
        sys.exit("No running local Device is in a Session. Start one, or supply --devicename.")
    minutes = -(-(end - start) // 60_000)
    if minutes > 120:
        sys.exit("A summary covers at most 2 hours.")
    request = {"method": "session_report", "minutes": minutes, "to_ms": end, "device": device}
    out, error = cli("call", "device", "--devicename", via, "--request", json.dumps(request))
    if error:
        sys.exit(error)
    reply = json.loads(out)
    print(json.dumps(reply.get("result", reply), ensure_ascii=False))


def main():
    STOP.clear()
    for name in ("SIGINT", "SIGTERM", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), interrupt)
    parser = argparse.ArgumentParser(prog="beamaudio report", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--last", type=duration, default=900, help="range ending now (default 15m)")
    parser.add_argument("--from", dest="start", type=clock, help="local HH:MM[:SS] or ISO time")
    parser.add_argument("--to", dest="end", type=clock, help="local HH:MM[:SS] or ISO time (default now)")
    parser.add_argument("--devicename", "--device", help="running local Device to collect through (default: the first one in a Session)")
    parser.add_argument("--out", type=Path, help="Report directory (default: system temporary storage)")
    parser.add_argument("--open", action="store_true", help="open the report in the browser")
    parser.add_argument("--summary", action="store_true", help="print a short JSON summary and save nothing")
    parser.add_argument("--deviceid", default="", metavar="ID", help="with --summary: read only this Device (a unique start of its ID)")
    parser.add_argument("--ui", action="store_true",
                        help="keep collecting and show the page in the browser; reload it for newer readings")
    parser.add_argument("--history", action="store_true", help="with --ui: also collect older levels, streams and joins")
    parser.add_argument("--every", type=duration, default=10, help="with --ui: minimum successful-read interval (default 10s; joins at least 60s)")
    parser.add_argument("--port", type=int, default=8700, help="with --ui: the page's port (default 8700, else any free one)")
    words = sys.argv[1:]
    args = parser.parse_args(words[1:] if words[:1] == ["report"] else words)  # beamaudio.cmd passes the word on
    if args.history and not args.ui:
        parser.error("--history requires --ui")
    if args.every <= 0:
        parser.error("--every must be greater than zero")
    if args.ui and (args.end or args.open):
        parser.error("--ui collects until stopped and opens the page itself: leave out --to and --open")
    if args.summary and (args.ui or args.open) or args.deviceid and not args.summary:
        parser.error("--summary prints instead of --ui and --open; --deviceid goes with --summary")
    end = int(args.end.timestamp() * 1000) if args.end else int(time.time() * 1000)
    start = int(args.start.timestamp() * 1000) if args.start else end - args.last * 1000
    if start >= end:
        parser.error("--from must be before --to")
    if args.summary:
        return summary(args.devicename, start, end, args.deviceid)

    found = Collection(args.devicename, start)
    error = found.look()
    if error:
        sys.exit(error)
    if args.out is None:
        args.out = Path(tempfile.mkdtemp(prefix="beamaudio-report-"))
    if args.ui:
        return live(found, args.port, args.every, args.out, args.history)
    print(f"Collecting {len(found.devices)} Devices...", file=sys.stderr)
    found.end = end
    devices = list(found.devices.values())
    pool = ThreadPoolExecutor(MAX_DEVICE_READS)
    try:
        for device, got in zip(devices, pool.map(lambda d: d.read(found.origin, end), devices)):
            device.add(got)
            for kind, message in device.errors.items():
                print(f"  {found.names[device.id]}: {kind}: {message}", file=sys.stderr)
    finally:
        STOP.set()
        pool.shutdown(wait=True, cancel_futures=True)
    report = save(found.data(), args.out)
    if args.open:
        webbrowser.open(report.as_uri())


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
