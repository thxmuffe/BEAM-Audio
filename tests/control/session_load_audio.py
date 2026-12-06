"""Capture and check one on-air window in the Session load regression."""
import asyncio
from collections import Counter, defaultdict, deque
import json
import secrets
import time
from console_output import result_label

UPSTREAM_LIMIT = 2
MONITOR_MAX_MS = 10000
MONITOR_DEADLINE_S = 12
LISTENED_MS = 1000         # consecutive audio that counts as having listened
RETRY_REQUEST_SHARE = .01  # packet re-requests per received packet


async def device_command(peer, method, **values):
    reply = await peer.ask("api", request={"method": method, **values})
    if "error" not in reply or reply["error"] is not None:
        raise RuntimeError(f"{method} failed on {peer.id}: {reply}")
    return reply


async def probe(peer, op, **values):
    reply = await peer.ask(op, **values)
    if not reply.get("ok"):
        raise RuntimeError(f"{op} failed on {peer.id}: {reply}")
    return reply.get("value")


async def audio_control(peer, enabled):
    request_id = secrets.token_hex(16)
    reply = await device_command(peer, "audio_control", control="broadcast", enabled=enabled, request_id=request_id)
    if reply.get("result") != {"control": "broadcast", "desired": enabled, "request_id": request_id, "state": "pending"}:
        raise RuntimeError(f"Audio control did not acknowledge a pending request: {reply}")
    return request_id


async def await_audio_control(peer, request_id, enabled, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        frame = await device_command(peer, "snapshot")
        handler = frame.get("handler", {})
        control = handler.get("audio_controls", {}).get("current", {}).get("broadcast", {})
        broadcast = handler.get("audio", {}).get("broadcast", {})
        if control.get("request_id") == request_id:
            if control["state"] == "completed":
                expected = "running" if enabled else "disabled"
                if broadcast.get("state") == expected:
                    return
            elif control["state"] in ("failed", "superseded"):
                raise RuntimeError(f"Audio control did not complete: {control}")
        await asyncio.sleep(.1)
    consent = frame.get("consent", {}).get("broadcast")
    raise RuntimeError(f"Audio control {request_id} did not complete in {timeout:g} seconds: "
                       f"command={control}, broadcast={broadcast}, consent={consent}")


async def check_stream_teardown(peers, timeout):
    deadline = time.monotonic() + timeout
    while True:
        try:
            readings = await asyncio.wait_for(asyncio.gather(
                *(probe(p, "load_audio_streams") for p in peers), return_exceptions=True),
                max(.001, deadline - time.monotonic()))
        except asyncio.TimeoutError:
            return [f"Stream teardown readings did not complete within {timeout:g}s"]
        remaining = {peer.id: str(reading) if isinstance(reading, Exception) else reading
                     for peer, reading in zip(peers, readings)
                     if isinstance(reading, Exception) or reading.get("workers") != 0 or reading.get("connections") != 0}
        if not remaining:
            return []
        if time.monotonic() >= deadline:
            return [f"{len(remaining)} Device(s) still have audio workers, connections or unavailable state after {timeout}s: {remaining}"]
        await asyncio.sleep(min(.5, max(0, deadline - time.monotonic())))


async def exercise(peers, publisher, seconds, output, loss=0, load=None, monitor=None):
    """peers: every Device in the Session. monitor: the audio-less Device that
    follows the Session and merges the graphs (the publisher when not given)."""
    monitor = monitor or publisher
    silent = frozenset({monitor.id} - {publisher.id})  # Plays no audio.
    await asyncio.wait_for(asyncio.gather(*(device_command(p, "policy", key="speaker", value="always")
                           for p in peers if p is not publisher and p.id not in silent)), seconds)
    if monitor is not publisher:
        # The Monitor created the Session; a joined Device goes on air once a grant holder lets it.
        await device_command(monitor, "grant_privilege", device=publisher.id, privilege="on_air")
        end = time.monotonic() + seconds
        while "on_air" not in (await device_command(publisher, "snapshot"))["session"].get("privileges", []):
            if time.monotonic() > end:
                raise RuntimeError(f"{publisher.id[:12]} did not receive the on-air privilege within {seconds:g}s")
            await asyncio.sleep(.1)
    _, initial, failures = await collect_graphs(peers, publisher, None, output, "quiet", False, seconds,
                                                monitor=monitor, silent=silent)
    report_checks("Quiet graph checks", failures)
    if failures:
        return False
    await probe(publisher, "load_network_workers_pause", paused=True)
    try:
        frame = await asyncio.wait_for(device_command(publisher, "snapshot"), seconds)
        if frame["session"]["state"] != "authorized" or not frame["direct"]:
            failures.append("published membership or path state was unavailable while its owner was paused")
    finally:
        await probe(publisher, "load_network_workers_pause", paused=False)
    if failures:
        report_checks("Published state checks", failures)
        return False
    print(f"Recording on-air activity in {output}", flush=True)
    await asyncio.gather(*(probe(p, "load_audio_record", path=str(output / f"{p.id}.jsonl")) for p in peers))
    # The Monitor follows the Session and writes a frame a second.
    follow = output / "monitor-follow.jsonl"
    await probe(monitor, "monitor_follow", path=str(follow))
    off_confirmed = False
    try:
        # Verify that a blocked worker does not block unrelated Device calls.
        await probe(publisher, "load_audio_worker_pause", paused=True)
        try:
            request_id = await asyncio.wait_for(audio_control(publisher, True), seconds)
            frame = await asyncio.wait_for(device_command(publisher, "snapshot"), seconds)
            tracked = frame["handler"]["audio_controls"]["current"]["broadcast"]
            if tracked["state"] != "pending" or tracked["request_id"] != request_id:
                raise RuntimeError(f"Audio control settled while its worker was paused: {tracked}")
            await asyncio.wait_for(device_command(publisher, "send", text="Checking chat while audio waits"), seconds)
        finally:
            await probe(publisher, "load_audio_worker_pause", paused=False)
        await asyncio.wait_for(await_audio_control(publisher, request_id, True, seconds), seconds)
        began = time.time_ns() // 1000
        began_mono = time.monotonic()
        print(f"On air; collecting graphs (maximum {seconds:g}s)", flush=True)
        monitor_start = time.time_ns() // 1000
        if load:
            load.paused = True  # The counter lines carry it.
        try:
            graph, _, on_air_failures = await collect_graphs(peers, publisher, initial, output, "on-air", True,
                                                             seconds, follow, load, monitor, silent)
        finally:
            if load:
                load.paused = False
        monitor_end = time.time_ns() // 1000
        report_checks("On-air graph checks", on_air_failures)
        failures.extend(on_air_failures)
        if on_air_failures:
            return False
        # The tone plays for half the time limit; the other phases keep the whole limit.
        print(f"Playing for {seconds / 2:g}s", flush=True)
        await asyncio.sleep(seconds / 2)
        # Each Device's graph node carries its published audio counters and
        # meters; read them while the tone still plays.
        playing, _, playing_failures = await read_graphs(peers, monitor, output / "connections-playing.json")
        report_checks("Playing graph checks", playing_failures)
        failures.extend(playing_failures)
        if playing_failures:
            return False
        off_started = time.monotonic()
        observed_seconds = off_started - began_mono
        request_id = await asyncio.wait_for(audio_control(publisher, False), seconds)
        remaining = max(.001, seconds-(time.monotonic()-off_started))
        await asyncio.wait_for(await_audio_control(publisher, request_id, False, remaining), remaining)
        off_confirmed = True
        teardown_failures = await check_stream_teardown([p for p in peers if p.id not in silent], timeout=max(.001, seconds-(time.monotonic()-off_started)))
        report_checks("Off-air stream teardown", teardown_failures)
        failures.extend(teardown_failures)
        if teardown_failures:
            return False
        print(f"Collecting off-air graphs (maximum {seconds:g}s)", flush=True)
        _, _, off_air_failures = await collect_graphs(peers, publisher, initial, output, "off-air", False, seconds,
                                                      monitor=monitor, silent=silent)
        report_checks("Off-air graph checks", off_air_failures)
        failures.extend(off_air_failures)
        if off_air_failures:
            return False
    except Exception as error:
        print(f"Audio checks interrupted: {error}", flush=True)
        raise
    finally:
        try:
            if not off_confirmed:
                request_id = await audio_control(publisher, False)
                await await_audio_control(publisher, request_id, False)
        except RuntimeError as error:
            failures.append(f"off-air cleanup failed: {error}")
        finally:
            await asyncio.gather(*(probe(p, "load_audio_stop") for p in peers))
    return analyze_audio(graph, playing, publisher.id, initial, began, observed_seconds, output, failures,
                         (monitor_start, monitor_end), seconds, loss, monitor.id)


async def collect_graphs(peers, publisher, initial, output, phase, on_air, timeout, follow=None, load=None,
                         monitor=None, silent=frozenset()):
    """With follow (the Monitor's frames), wait on the newest frame instead of
    reading every Device. monitor merges the graphs (the publisher when not
    given); silent Devices play no audio."""
    monitor = monitor or publisher
    async def collect():
        started = time.monotonic()
        attempt = 0
        previous = None
        frames = {"file": None, "rest": b"", "latest": None, "count": 0}
        progress = (output / f"progress-{phase}.txt").open("a", encoding="utf-8") if follow else None
        shown = 0
        graph_read.clear()
        # Leave time for the Monitor's independent collection in the same
        # deadline. Keep only the last snapshot for the later assertions.
        reserve = min(1.0, timeout / 4)
        while True:
            attempt += 1
            if follow:
                graph, neighbours, errors = newest_frame_graph(follow, frames), initial, []
            else:
                path = output / f"connections-{phase}-attempt-{attempt}.json"
                graph, neighbours, errors = await read_graphs(peers, monitor, path)
                if previous is not None:
                    previous.unlink()
                previous = path
            expected = neighbours if initial is None else initial
            if follow and frames["count"] != shown:
                # A live counter, one line per Monitor frame with this machine's
                # load beside it, also kept with the run.
                shown = frames["count"]
                line = frame_progress(phase, time.monotonic() - started, graph, expected, publisher.id,
                                      load.text() if load else "", silent)
                if load and (details := load.details()):
                    line += f"\n    {details}"
                print(line, flush=True)
                progress.write(line + "\n")
                progress.flush()
            graph_errors = (check_session_graph(graph, expected, publisher.id, on_air=on_air, silent=silent) if graph
                            else ["the Monitor has written no graph yet"])
            ready = not graph_errors and (not on_air or on_air_connections_ready(graph, expected, publisher.id, silent))
            # Give standby paths time to appear too. Multiple neighbours do
            # not prove multiple providers, so this is not itself an assertion.
            settled = ready and (not on_air or standby_paths_settled(graph, expected, publisher.id, silent))
            if settled or not on_air or time.monotonic() - started >= timeout - reserve:
                if on_air:
                    reads = f"{frames['count']} Monitor frames" if follow else f"{attempt} graph reads"
                    print(f"{phase}: audio paths {'ready' if ready else 'not ready'} after "
                          f"{time.monotonic() - started:.1f}s ({reads})", flush=True)
                errors.extend(graph_errors)
                if on_air and not graph_errors and not ready:
                    errors.append("on-air connections did not begin sending audio before the deadline")
                break
            await asyncio.sleep(min(.2, max(0, timeout - reserve - (time.monotonic() - started))))
        if follow:
            if frames["file"]:
                frames["file"].close()
            progress.close()
            (output / f"connections-{phase}.json").write_text(json.dumps(graph) + "\n", encoding="utf-8")
        else:
            previous.replace(output / f"connections-{phase}.json")
        remaining_ms = int((timeout - (time.monotonic() - started) - min(.25, timeout/10)) * 1000)
        if remaining_ms <= 0:
            errors.append(f"{phase}: no time left to collect the Monitor graph")
        else:
            errors.extend(await check_monitor_graph(monitor, expected, output / f"monitor-{phase}.json",
                                                    on_air=on_air, max_ms=remaining_ms, deadline_s=timeout,
                                                    publisher=publisher.id, silent=silent))
        return graph, neighbours, errors
    try:
        return await asyncio.wait_for(collect(), timeout)
    except asyncio.TimeoutError:
        read = graph_read
        if not read:
            where = "none (waiting on the Monitor's frames)"
        elif read.get("merge_from") is not None:
            where = (f"Devices answered in {read['merge_from']:.1f}s, then the merge waited "
                     f"{time.monotonic() - read['started'] - read['merge_from']:.1f}s")
        else:
            where = (f"{len(read.get('answered', {}))}/{read.get('devices', 0)} Devices answered in "
                     f"{time.monotonic() - read.get('started', time.monotonic()):.1f}s")
        raise RuntimeError(f"{phase}: graph collection exceeded {timeout:g}s; last graph read: {where}") from None


def newest_frame_graph(path, frames):
    """The graph in the newest complete line the Monitor appended to path. The
    file stays open: with a malware scanner checking the Devices' writes, each
    open can wait seconds."""
    if frames.get("file") is None:
        frames["file"] = path.open("rb")
    data = frames["file"].read()
    *lines, frames["rest"] = (frames["rest"] + data).split(b"\n")
    frames["count"] += len(lines)
    frames["latest"] = lines[-1] if lines else frames["latest"]
    return json.loads(frames["latest"]).get("graph") if frames["latest"] else None


def on_air_connections_ready(graph, expected, publisher, silent=frozenset()):
    return audio_counts(graph, expected, publisher, silent)["receiving"] == len(set(expected) - {publisher} - silent)


def audio_counts(graph, expected, publisher, silent=frozenset()):
    """Listeners (every Device but the publisher and silent ones) by their
    active (open, not held) streams: one sending audio is ready."""
    edges, counts = graph["stream_graph"]["edges"], Counter()
    for device in set(expected) - {publisher} - silent:
        active = [edge for edge in edges if edge["listener"] == device and edge["open"] and not edge["held"]]
        counts["receiving" if len(active) == 1 and active[0].get("audio_sent") else
               "no stream" if not active else "two streams" if len(active) > 1 else "no audio yet"] += 1
    return counts


def frame_progress(phase, seconds, graph, expected, publisher, load="", silent=frozenset()):
    """One line for a Monitor frame: reports so far, listeners receiving audio, and the machine's load."""
    tail = f" · {load}" if load else ""
    if not graph:
        return f"{phase} {seconds:5.1f}s: no Monitor graph yet{tail}"
    counts = audio_counts(graph, expected, publisher, silent)
    waiting = ", ".join(f"{counts[k]} {k}" for k in ("no stream", "two streams", "no audio yet") if counts[k])
    return (f"{phase} {seconds:5.1f}s: {graph.get('coverage', {}).get('reported', 0)}/{len(expected)} Devices reported · "
            f"audio to {counts['receiving']}/{len(set(expected) - {publisher} - silent)} listeners" + (f" ({waiting})" if waiting else "") + tail)


def standby_paths_settled(graph, expected, publisher, silent=frozenset()):
    edges = graph["stream_graph"]["edges"]
    for device in set(expected) - {publisher} - silent:
        neighbours = graph["devices"].get(device, {}).get("neighbours", [])
        if len(neighbours) >= UPSTREAM_LIMIT and sum(edge["listener"] == device and edge["open"]
                                                    for edge in edges) < UPSTREAM_LIMIT:
            return False
    return True


def report_checks(label, failures):
    print(f"{result_label(not failures)}: {label}", flush=True)
    for failure in failures:
        print(f"  {result_label(False)}: {failure}", flush=True)


# What the graph read in progress is waiting for, for a timeout to report.
graph_read = {}


async def read_graphs(peers, requester, path):
    started = time.monotonic()
    answered = {}
    graph_read.update(started=started, answered=answered, devices=len(peers), merge_from=None)
    async def read(peer):
        reading = await probe(peer, "local_connection_graph")
        answered[peer.id] = time.monotonic() - started
        return reading
    readings = await asyncio.gather(*(read(p) for p in peers))
    snapshots = []
    neighbours = {}
    failures = []
    for peer, reading in zip(peers, readings):
        snapshot, local = reading["snapshot"], reading["graph"]
        snapshots.append(snapshot)
        neighbours[peer.id] = sorted(snapshot["neighbours"])
        expected = set(snapshot["neighbours"] + snapshot["direct"] + snapshot["relayed"]) - {peer.id}
        nodes = local["neighbour_graph"]["nodes"]
        edges = local["neighbour_graph"]["edges"]
        neighbours_on_graph = {edge["a"] if edge["b"] == peer.id else edge["b"] for edge in edges}
        if (len(nodes) != len(expected) + 1 or set(nodes) != expected | {peer.id}
                or len(edges) != len(expected) or neighbours_on_graph != expected
                or any(peer.id not in (e["a"], e["b"]) for e in edges)):
            failures.append(f"{path.stem}: local graph for {peer.id[:12]} must contain itself and each neighbour once")
        expected_audio = {peer.id, *(e["peer"] for e in snapshot["media"])}
        if local["stream_graph"]["nodes"] != sorted(expected_audio):
            failures.append(f"{path.stem}: local audio graph for {peer.id[:12]} differs from media endpoints")
    snapshots_path = path.with_name(f"{path.stem}-snapshots.json")
    snapshots_path.write_text(json.dumps(snapshots), encoding="utf-8")
    read_s = time.monotonic() - started
    graph_read["merge_from"] = read_s
    merge = await probe(requester, "connection_graph", snapshots_path=str(snapshots_path), path=str(path),
                        sent_us=time.time_ns() // 1000)
    snapshots_path.unlink()
    total_s = time.monotonic() - started
    if total_s > 5:
        slowest = max(answered, key=answered.get)
        print(f"{path.stem}: graph read took {total_s:.1f}s: Device answers {read_s:.1f}s "
              f"(slowest {slowest[:12]} {answered[slowest]:.1f}s), merge on {requester.id[:12]} "
              f"{total_s - read_s:.1f}s (waited {merge['queued_ms']} ms to be read, worked {merge['work_ms']} ms)",
              flush=True)
    return json.loads(path.read_text(encoding="utf-8")), neighbours, failures


async def check_monitor_graph(requester, expected, path, on_air, max_ms=MONITOR_MAX_MS, deadline_s=MONITOR_DEADLINE_S,
                              publisher=None, silent=frozenset()):
    start = time.monotonic()
    await probe(requester, "monitor_connection_graph", path=str(path), t_max_ms=max_ms)
    elapsed = time.monotonic() - start
    frame = json.loads(path.read_text(encoding="utf-8"))
    coverage = frame.get("graph_coverage", {})
    graph = frame.get("graph")
    errors = []
    if (frame.get("graph_scope") != "session" or coverage.get("reported") != len(expected)
            or coverage.get("missing") != []):
        errors.append(f"{path.stem}: incomplete Monitor graph {coverage}; expected {len(expected)} reports")
    if elapsed > deadline_s:
        errors.append(f"{path.stem}: Monitor graph took {elapsed:.2f}s (limit {deadline_s}s)")
    if graph is None:
        errors.append(f"{path.stem}: Monitor returned no graph")
    else:
        errors.extend(f"{path.stem}: {error}" for error in
                      check_session_graph(graph, expected, publisher or requester.id, on_air, silent))
    print(f"{path.stem}: Monitor received {coverage.get('reported', 0)}/{len(expected)} graph reports in {elapsed:.2f}s",
          flush=True)
    return errors


def check_session_graph(graph, expected, publisher, on_air, silent=frozenset()):
    expected_ids = set(expected)
    graph_errors = []
    for label, ids in (("reporting Devices", graph["devices"]), ("neighbour nodes", graph["neighbour_graph"]["nodes"]),
                       ("stream nodes", graph["stream_graph"]["nodes"])):
        if sorted(ids) != sorted(expected_ids):
            graph_errors.append(f"{label}: missing {len(expected_ids - set(ids))}, unexpected or repeated "
                                f"{len(ids) - len(expected_ids & set(ids))}")
    links = [(e["a"], e["b"]) for e in graph["neighbour_graph"]["edges"] if e["route"] == "direct"]
    if reachable(publisher, links + [(b, a) for a, b in links]) != expected_ids:
        graph_errors.append("neighbour graph does not connect every Device via direct gossip links")
    streams = graph["stream_graph"]["edges"]
    if not on_air and streams:
        graph_errors.append("quiet graph already contains stream edges")
    if on_air:
        active = [(e["provider"], e["listener"]) for e in streams if e["open"] and not e["held"]]
        if reachable(publisher, active) != expected_ids - silent:
            graph_errors.append("on-air graph has no open audio path from the publisher to every Device")
    return graph_errors


def reachable(start, links):
    neighbours = defaultdict(set)
    for a, b in links:
        neighbours[a].add(b)
    seen, pending = {start}, [start]
    for node in pending:
        next_nodes = neighbours[node] - seen
        pending.extend(next_nodes)
        seen.update(next_nodes)
    return seen


def analyze_audio(graph, playing, publisher, initial, began, seconds, output, graph_failures, monitor_window, startup_limit,
                  loss=0, monitor=None):
    """monitor: the Device that ran the Monitor; when it is not the publisher it plays no audio."""
    monitor = monitor or publisher
    cutoff = began + int(seconds * 1_000_000)
    rows = {}
    monitor_events = []
    for device, neighbours in initial.items():
        with (output / f"{device}.jsonl").open(encoding="utf-8") as trace:
            events = [json.loads(line) for line in trace]
        monitor_events.extend((device, e) for e in events if monitor_window[0] <= e["at_us"] <= monitor_window[1]
                              and e["event"] in ("gossip_sent", "gossip_received")
                              and e.get("topic", "").startswith(("collect_request:", "collect_answer:")))
        if device == monitor != publisher:
            continue
        rows[device] = summarize(
            sorted((e for e in events if e["at_us"] < cutoff), key=lambda e: e["at_us"]),
            neighbours, device == publisher)
        rows[device].update(graph_audio(playing["devices"].get(device, {}), device == publisher, rows[device]["failures"], loss))
        rows[device]["stream_changes_after_snapshot"] = [
            {"seconds": round((e["at_us"]-graph["devices"][device]["at_us"])/1_000_000, 3),
             "event": e["event"], "peer": e.get("peer"), "attempt": e.get("attempt"), "reason": e.get("reason")}
            for e in events if device in graph["devices"] and
            graph["devices"][device]["at_us"] < e["at_us"] < cutoff and
            e["event"] in ("stream_start", "stream_deleted") and e.get("role") == "receiver"]
    counts = inspect_connections(graph, publisher, rows, output)
    startup, startup_failures = speaker_startup(playing, rows, publisher, startup_limit * 1000)
    progress, progress_failures = monitor_progress(monitor_events, monitor, set(initial))
    graph_failures.extend(progress_failures)
    report_checks("Monitor response transmission and arrival", progress_failures)
    print("Monitor collection progress: " + json.dumps(progress), flush=True)
    result = {"publisher": publisher, "started_us": began, "seconds": seconds, "test_loss_percent": loss, **counts,
              "graph_failures": graph_failures, "monitor_progress": progress,
              "speaker_startup": startup,
              "devices": rows, "failures": {p: r["failures"] for p, r in rows.items() if r["failures"]}}
    (output / "summary.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    listeners = [row for device, row in rows.items() if device != publisher]
    print("\nAudio assertions:", flush=True)
    for label, count in (
        ("Signed listen request", sum(bool(r["listen_by_neighbour"]) for r in listeners)),
        ("Matching delivery promise", sum(bool(r["delivery_promises"]) for r in listeners)),
        ("Speaker opened", sum(r["speaker_open"] for r in listeners)),
        ("Audio received", sum(r["audio_received"] for r in listeners)),
        ("Tone rendered", sum(r["rendered_tone"] for r in listeners)),
        (f"Listened ({LISTENED_MS} ms consecutive audio)", sum(r["longest_run_ms"] >= LISTENED_MS for r in listeners)),
        # With the publisher dropping packets on purpose, every listener must get some back.
        ("Lost packets recovered", sum(r["recovered_packets"] > 0 for r in listeners)) if loss else
        (f"Packet re-requests within {RETRY_REQUEST_SHARE:.0%}",
         sum(r["retry_requests"] <= RETRY_REQUEST_SHARE * r["received_packets"] for r in listeners)),
    ):
        print(f"  {result_label(count == len(listeners))}: {label} {count}/{len(listeners)}", flush=True)
    problems=Counter(failure for row in rows.values() for failure in row["failures"])
    if problems:
        print("  Additional per-device assertion failures:", flush=True)
        for failure,count in sorted(problems.items()):
            print(f"    {result_label(False)}: {failure} ({count} Device{'s' if count != 1 else ''})", flush=True)
            if failure == "no live standby despite two confirmed neighbours":
                for device, row in rows.items():
                    if failure in row["failures"]:
                        inbound = [{"provider": edge["provider"][:12], "open": edge["open"],
                                    "held": edge["held"], "attempt": edge["attempt"]}
                                   for edge in graph["stream_graph"]["edges"] if edge["listener"] == device]
                        print(f"      {device[:12]}: snapshot {json.dumps(inbound)}; "
                              f"later changes {json.dumps(row['stream_changes_after_snapshot'])}", flush=True)
    else:
        print(f"  {result_label(True)}: All remaining per-device assertions", flush=True)
    print("Audio and connection counters:", flush=True)
    print(json.dumps({
        "audio_listeners": len(listeners),
        "listeners_who_requested": sum(bool(r["listen_by_neighbour"]) for r in listeners),
        "listeners_with_delivery_promise": sum(bool(r["delivery_promises"]) for r in listeners),
        "listen_requests": sum(sum(sum(attempts.values()) for attempts in r["listen_by_neighbour"].values())
                               for r in listeners),
        "speakers_with_audio": sum(r["speaker_open"] and r["audio_received"] for r in listeners),
        "speakers_with_rendered_tone": sum(r["rendered_tone"] for r in listeners),
        "timing_gossip": {topic: sum(r["gossip_sent"].get(topic, 0) for r in rows.values())
                          for topic in ("playback", "response", "response_setting")},
        **{key: sum(r[key] for r in rows.values()) for key in
           ("duplicates", "duplicate_observations_dropped", "stream_created", "stream_start_failed",
            "stream_deleted", "stream_held", "stream_resumed", "late_packets", "missing_frames",
            "playback_jumps", "capture_overruns", "retry_requests", "recovered_packets", "standby_recovered",
            "retransmits")},
        **counts, "failed_devices": len(result["failures"]), "graph_failures": len(graph_failures),
        "audio_report": str(output / "summary.json"),
    }), flush=True)
    return not result["failures"] and not graph_failures and not startup_failures


def graph_audio(node, is_publisher, failures, loss=0):
    """Audio counters and meters a Device published in its graph node; loss: the publisher's test drop %."""
    audio = node.get("audio", {})
    speakers, captures = audio.get("speakers", []), audio.get("captures", [])
    peak_db = audio.get("levels", {}).get("speaker", {}).get("peak_db", -120)
    row = {"audio_received": any(s["packets"] for s in speakers),
           "rendered_tone": audio.get("callbacks", 0) > 0 and peak_db > -90, "peak_db": peak_db,
           "max_sent_packets": sum(c["sent"] for c in captures),
           "longest_run_ms": max((s["longest_run_ms"] for s in speakers), default=0),
           **{key: sum(s[field] for s in speakers) for key, field in
              (("received_packets", "packets"), ("late_packets", "late"), ("missing_frames", "missing_frames"),
               ("playback_jumps", "jumps"), ("retry_requests", "retry_requests"), ("recovered_packets", "recovered"),
               ("standby_recovered", "standby_recovered"))},
           "capture_overruns": sum(c["overruns"] for c in captures),
           "retransmits": sum(c["retransmits"] for c in captures)}
    if "audio" not in node:
        failures.append("graph node has no audio counters")
    elif is_publisher and not row["max_sent_packets"]:
        failures.append("publisher sent no audio packets")
    elif not is_publisher and not row["audio_received"]:
        failures.append("no accepted audio")
    elif not is_publisher and not row["rendered_tone"]:
        failures.append("no tone measured at the native output")
    if not is_publisher and row["longest_run_ms"] < LISTENED_MS:
        failures.append(f"no {LISTENED_MS} ms of consecutive audio")
    if loss and not is_publisher and not row["recovered_packets"]:
        failures.append(f"no lost packet recovered with {loss}% test loss")
    elif not loss and row["retry_requests"] > RETRY_REQUEST_SHARE * row["received_packets"]:
        failures.append(f"packet re-requests above {RETRY_REQUEST_SHARE:.0%} of received packets")
    return row


def speaker_startup(graph, devices, publisher, limit_ms):
    """Assert the speaker readiness each Device measured and published in its graph node."""
    times, failures = {}, []
    for device in devices:
        if device == publisher:
            continue
        history = graph["devices"].get(device, {}).get("audio_measurements", {}).get("speaker_start_ms", [])
        times[device] = [entry["value"] for entry in history]
        if not history or max(times[device]) > limit_ms:
            failures.append(device)
    measured = [t for values in times.values() for t in values]
    print(f"{result_label(not failures)}: Speaker startup: {sum(bool(v) for v in times.values())}/{len(times)} "
          f"listeners measured; mean {sum(measured)/len(measured):.0f} ms, max {max(measured)} ms "
          f"(limit {limit_ms:g} ms)" if measured else
          f"{result_label(False)}: Speaker startup: no measurements in the graph", flush=True)
    if failures:
        print("  Missing or slow speaker startup: " + ", ".join(device[:12] for device in failures), flush=True)
    return {"limit_ms": limit_ms, "measurements_ms": times, "failed_devices": failures}, failures


def monitor_progress(events, monitor, expected):
    requests = [e for device,e in events if device == monitor and e["event"] == "gossip_sent"
                and e["topic"].startswith("collect_request:") and e.get("value", {}).get("kind") == "monitor_graph"]
    if len(requests) != 1:
        return {"requests": len(requests)}, [f"Monitor graph request trace: expected one, found {len(requests)}"]
    request=requests[0]
    prefix="collect_answer:" + request["topic"].split(":",1)[1] + ":"
    sent={(e["author"],e["topic"]) for _,e in events if e["event"] == "gossip_sent" and e["topic"].startswith(prefix)}
    received={(e["author"],e["topic"]) for device,e in events if device == monitor
              and e["event"] == "gossip_received" and e["topic"].startswith(prefix)}
    authors={author for author,_ in sent}
    missing_authors=(expected-{monitor})-authors
    missing_blocks=sent-received
    progress={"expected_remote_devices":len(expected)-1,"devices_sent":len(authors),
              "devices_seen":len({author for author,_ in received}),"blocks_sent":len(sent),
              "blocks_seen":len(sent & received),"blocks_missing":len(missing_blocks)}
    failures=[]
    if missing_authors:
        failures.append(f"{len(missing_authors)} Devices did not send a graph response during collection")
    if missing_blocks:
        failures.append(f"{len(missing_blocks)} sent graph blocks were not observed by the Monitor during collection")
    return progress,failures


def summarize(events, neighbours, is_publisher):
    counts = Counter(e["event"] for e in events)
    topics = {"gossip_sent": Counter(), "gossip_received": Counter()}
    listen = defaultdict(Counter)
    promised = defaultdict(set)
    offered = defaultdict(set)
    duplicate_batches = Counter()
    dropped = Counter()
    provider_connections = {}
    closed_connections = {}
    seek_submissions = []
    seek_signatures = []
    queued_seeks = defaultdict(deque)
    handler_start = {}
    queue_delays = []
    handler_times = defaultdict(list)
    final_neighbours = set(neighbours)
    confirmed = set()
    initial_standbys = set()
    receiver_starts = set()
    open_workers = set()
    peak_receivers = 0
    for event in events:
        kind = event["event"]
        if kind in topics:
            topic = event["topic"].split(":", 1)[0]
            topics[kind][topic] += 1
            value = event["value"]
            if kind == "gossip_sent" and topic == "listen" and isinstance(value, dict) and "attempt" in value:
                listen[event["subject"]][value["attempt"]] += 1
                if value.get("held"):
                    initial_standbys.add(value["attempt"])
            if kind == "gossip_sent" and topic == "seek":
                seek_signatures.append(event["at_us"])
            if kind == "gossip_received" and topic == "feed" and isinstance(value, dict) and value.get("status") == "confirmed":
                confirmed.add(event["author"])
            if topic == "stream" and isinstance(value, dict) and "ssrc" in value:
                if kind == "gossip_received" and "attempt" in value:
                    promised[event["author"]].add(value["attempt"])
                elif kind == "gossip_sent":
                    offered[event["subject"]].add(value["attempt"])
        elif kind == "seek_submitted":
            seek_submissions.append(event["at_us"])
            queued_seeks[event["peer"], event["search"]].append(event["at_us"])
        elif kind == "gossip_handler_started":
            handler_start[event["pid"], event["handler"]] = event
            if event["handler"] == "handle_cast":
                queue = queued_seeks[event["peer"], event["search"]]
                if queue:
                    queue_delays.append(event["at_us"] - queue.popleft())
        elif kind == "gossip_handler_finished":
            start = handler_start.pop((event["pid"], event["handler"]), None)
            if start:
                label = start.get("via", "seek")
                handler_times[label].append(event["at_us"] - start["at_us"])
        elif kind == "duplicates":
            duplicate_batches[event["pid"]] += len(event["observations"])
            dropped[event["pid"]] = max(dropped[event["pid"]], event["dropped"])
        elif kind == "neighbours":
            final_neighbours = set(event["peers"])
        elif kind == "stream_start" and event["role"] == "receiver":
            receiver_starts.add(event["pid"])
        elif kind == "stream_created" and event["pid"] in receiver_starts:
            open_workers.add(event["pid"])
            peak_receivers = max(peak_receivers, len(open_workers))
        elif kind == "stream_deleted":
            open_workers.discard(event["pid"])
        elif kind == "provider_connection":
            provider_connections[event["conn"]] = (event["peer"], event["attempt"])
        elif kind == "connection_closed":
            closed_connections[event["conn"]] = event
    speaker_open = counts["speaker_open"] > 0
    repeated = sorted(p for p, attempts in listen.items() if len(attempts) > 1)
    seek_gap = minimum_gap(seek_signatures)
    submission_gap = minimum_gap(seek_submissions)
    failures = []
    if is_publisher and listen:
        failures.append("publisher requested a receiver for its own stream")
    delivery = {p: sorted(attempts & listen[p].keys()) for p, attempts in promised.items()
                if p in listen and attempts & listen[p].keys()}
    if not is_publisher:
        if not listen:
            failures.append("no signed listen request")
        if not delivery:
            failures.append("no signed delivery promise for a listen request")
        if not speaker_open:
            failures.append("speaker never opened")
    if peak_receivers > UPSTREAM_LIMIT:
        failures.append(f"{peak_receivers} receiver workers exceeded the upstream limit")
    if seek_signatures and not seek_submissions:
        failures.append("signed seek requests lack submission timestamps")
    # The scheduler uses millisecond monotonic timestamps. The trace logs
    # microseconds and can see the fractional millisecond at either end.
    if seek_gap is not None and seek_gap < 499_000:
        failures.append(f"gossip signed seek requests only {seek_gap / 1000:g} ms apart")
    if submission_gap is not None and submission_gap < 499_000:
        failures.append(f"discovery submitted seek requests only {submission_gap / 1000:g} ms apart")
    return {
        "speaker_open": speaker_open, "duplicates": sum(duplicate_batches.values()) + sum(dropped.values()),
        "duplicate_observations_dropped": sum(dropped.values()),
        **{key: counts[key] for key in ("stream_created", "stream_start_failed", "stream_deleted", "gossip_rejected")},
        "stream_held": sum(e["event"] == "stream_flow" and e["held"] for e in events),
        "stream_resumed": sum(e["event"] == "stream_flow" and not e["held"] for e in events),
        "resumed_attempts": sorted({e["attempt"] for e in events if e["event"] == "stream_flow" and not e["held"]}),
        **topics, "initial_neighbours": neighbours, "final_neighbours": sorted(final_neighbours),
        "listen_by_neighbour": dict(listen), "repeated_listen": repeated,
        "initial_standby_attempts": sorted(initial_standbys), "confirmed_feeds": sorted(confirmed),
        "peak_receivers": peak_receivers,
        "delivery_promises": delivery,
        "promised_to_deliver": {p: sorted(attempts) for p, attempts in offered.items()},
        "min_seek_gap_ms": None if seek_gap is None else seek_gap / 1000,
        "min_seek_submission_gap_ms": None if submission_gap is None else submission_gap / 1000,
        "gossip_timing": {"seek_queue": timing_sample(queue_delays),
                          **{f"{kind}_handler": timing_sample(times) for kind, times in handler_times.items()}},
        "closed_provider_connections": [
            {"listener": provider_connections[c][0], "attempt": provider_connections[c][1],
             "conn": c, "audio_sent": record["audio_sent"], "audio_send_errors": record["audio_send_errors"]}
            for c, record in closed_connections.items() if c in provider_connections
        ],
        "failures": failures,
    }


def minimum_gap(times):
    return min((b - a for a, b in zip(times, times[1:])), default=None)


def timing_sample(times):
    return {"count": len(times), "max_ms": max(times, default=0) / 1000}


def inspect_connections(graph, publisher, rows, output):
    devices = graph["devices"]
    neighbours = graph["neighbour_graph"]
    direct = [edge for edge in neighbours["edges"] if edge.get("route", "direct") == "direct"]
    streams = graph["stream_graph"]["edges"]
    opened = [stream for stream in streams if stream["open"]]
    standbys = {attempt for row in rows.values() for attempt in row["initial_standby_attempts"]}
    resumed = {attempt for row in rows.values() for attempt in row["resumed_attempts"]}
    sent = {(stream["provider"], stream["listener"], stream["attempt"]) for stream in streams if stream["audio_sent"]}
    historical = {(device, c["listener"], c["attempt"]) for device, row in rows.items()
                  for c in row["closed_provider_connections"] if c["audio_sent"]}
    for device, row in rows.items():
        snapshot = devices.get(device)
        if snapshot is None:
            row["failures"].append("missing connection snapshot")
            continue
        row["failures"].extend(f"connection snapshot: {error}" for error in snapshot["errors"])
        inbound = [s for s in opened if s["listener"] == device]
        active = [s for s in inbound if not s["held"]]
        held = [s for s in inbound if s["held"]]
        row["open_receivers_from"] = sorted(s["provider"] for s in inbound)
        if device != publisher:
            available = set(row["confirmed_feeds"]) & set(snapshot["neighbours"])
            if len(active) != 1 or len(inbound) > UPSTREAM_LIMIT:
                row["failures"].append(f"expected one sending path and at most one standby, found {len(active)} and {len(held)}")
            elif not active[0]["audio_sent"]:
                row["failures"].append("active provider did not send audio")
            if len(available) >= UPSTREAM_LIMIT and not held:
                row["failures"].append("no live standby despite two confirmed neighbours")
            if any(s["audio_sent"] and s["attempt"] in standbys - resumed for s in inbound):
                row["failures"].append("initial standby sent audio before it was resumed")
        unsent = sorted(peer for peer, attempts in row["promised_to_deliver"].items()
                        if set(attempts) - standbys and
                        all((device, peer, attempt) not in sent | historical for attempt in attempts))
        row["promised_destinations_without_audio_sent"] = unsent
        if unsent:
            row["failures"].append(f"promised audio to {len(unsent)} neighbours without a successful native send")
    write_graph(output / "neighbours.md", "Live UDP neighbour connections", neighbours["nodes"], publisher,
                [neighbour_arrow(edge) for edge in direct])
    write_graph(output / "streams.md", "Live media connections (provider to listener)", graph["stream_graph"]["nodes"], publisher,
                [(s["provider"], s["listener"], "-.->" if s["held"] else "-->") for s in opened])
    return {"neighbour_connections": len(direct),
            "neighbour_directions": sum(len(e["reported_by"]) for e in direct),
            "open_stream_connections": len(opened), "stream_attempts_in_snapshot": len(streams),
            "connected_standbys": sum(s["held"] for s in opened),
            "streams_with_audio_sent": len(sent), "closed_streams_with_audio_sent": len(historical - sent),
            "mirrors_that_sent_audio": len({provider for provider, _, _ in sent | historical} - {publisher})}


def neighbour_arrow(edge):
    a, b, reporters = edge["a"], edge["b"], edge["reported_by"]
    if len(reporters) == 2:
        return a, b, "---"
    return (a, b, "-->") if reporters[0] == a else (b, a, "-->")


def write_graph(path, title, devices, publisher, edges):
    names = {device: f"D{i}" for i, device in enumerate(devices, 1)}
    lines = [f"# {title}", "", "```mermaid", "graph LR"]
    for device, name in names.items():
        label = f"{name} {device[:8]}" + (" (on air)" if device == publisher else "")
        lines.append(f'  {name}["{label}"]')
    lines.extend(f"  {names[a]} {arrow} {names[b]}" for a, b, arrow in edges if a in names and b in names)
    path.write_text("\n".join([*lines, "```", ""]), encoding="utf-8")
