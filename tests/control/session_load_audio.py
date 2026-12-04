"""Capture and check one on-air window in the 16-Device Session regression."""
import asyncio
from collections import Counter, defaultdict
import json
import time

UPSTREAM_LIMIT = 2


async def device_command(peer, method, **values):
    reply = await peer.ask("api", request={"method": method, **values})
    if "error" not in reply or reply["error"] is not None:
        raise RuntimeError(f"{method} failed on {peer.id}: {reply}")


async def probe(peer, op, **values):
    reply = await peer.ask(op, **values)
    if not reply.get("ok"):
        raise RuntimeError(f"{op} failed on {peer.id}: {reply}")


async def exercise(peers, publisher, seconds, output):
    await asyncio.gather(*(device_command(p, "policy", key="speaker", value="always")
                           for p in peers if p is not publisher))
    graph = dict(zip((p.id for p in peers), await asyncio.gather(
        *(p.ask("load_neighbours") for p in peers))))
    initial = {device: sorted(view["neighbours"]) for device, view in graph.items()}
    print(f"Recording {seconds:g}s of on-air activity in {output}", flush=True)
    await asyncio.gather(*(probe(p, "load_audio_record", path=str(output / f"{p.id}.jsonl")) for p in peers))
    began = time.time_ns() // 1000
    deadline = time.monotonic() + seconds
    try:
        await device_command(publisher, "capability", capability="broadcast", enabled=True)
        while time.monotonic() < deadline:
            await asyncio.gather(*(probe(p, "load_audio_sample") for p in peers))
            await asyncio.sleep(min(1, max(0, deadline - time.monotonic())))
        snapshots = dict(zip((p.id for p in peers), await asyncio.gather(
            *(p.ask("load_audio_connections") for p in peers))))
    finally:
        # Stop collecting before telling the source to go off air so teardown
        # cannot inflate the in-window churn counts.
        await asyncio.gather(*(probe(p, "load_audio_stop") for p in peers))
        await device_command(publisher, "capability", capability="broadcast", enabled=False)
    cutoff = began + int(seconds * 1_000_000)
    rows = {}
    for peer in peers:
        with (output / f"{peer.id}.jsonl").open(encoding="utf-8") as trace:
            events = [json.loads(line) for line in trace]
        rows[peer.id] = summarize(
            sorted((e for e in events if began <= e["at_us"] < cutoff), key=lambda e: e["at_us"]),
            initial[peer.id], peer is publisher)
    connections = map_connections(snapshots, publisher.id, rows, output)
    result = {"publisher": publisher.id, "started_us": began, "seconds": seconds, **connections,
              "devices": rows, "failures": {p: r["failures"] for p, r in rows.items() if r["failures"]}}
    (output / "summary.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    listeners = [row for device, row in rows.items() if device != publisher.id]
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
            "stream_deleted", "stream_held", "stream_resumed")},
        **connections, "failed_devices": len(result["failures"]), "audio_report": str(output / "summary.json"),
    }), flush=True)
    return not result["failures"]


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
    seek_times = []
    final_neighbours = set(neighbours)
    confirmed = set()
    initial_standbys = set()
    receiver_starts = set()
    open_workers = set()
    peak_receivers = 0
    packet_max = callbacks = sent = 0
    peak_db = -120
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
                seek_times.append(event["at_us"])
            if kind == "gossip_received" and topic == "feed" and isinstance(value, dict) and value.get("status") == "confirmed":
                confirmed.add(event["author"])
            if topic == "stream" and isinstance(value, dict) and "ssrc" in value:
                if kind == "gossip_received" and "attempt" in value:
                    promised[event["author"]].add(value["attempt"])
                elif kind == "gossip_sent":
                    offered[event["subject"]].add(value["attempt"])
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
        elif kind == "sample":
            status = event["status"] or {}
            packet_max = max(packet_max, sum(s["packets"] for s in status.get("speakers", [])))
            callbacks = max(callbacks, status.get("callbacks", 0))
            sent = max(sent, sum(s["sent"] for s in status.get("captures", [])))
            peak_db = max(peak_db, (event["levels"] or {}).get("speaker", {}).get("peak_db", -120))
    rendered = callbacks > 0 and peak_db > -90
    heard = packet_max > 0 or any(e["event"] == "audio_fresh" and e["fresh"] for e in events)
    speaker_open = counts["speaker_open"] > 0
    repeated = sorted(p for p, attempts in listen.items() if len(attempts) > 1)
    seek_gap = min((b - a for a, b in zip(seek_times, seek_times[1:])), default=None)
    failures = []
    if is_publisher and not sent:
        failures.append("publisher sent no audio packets")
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
        if not heard:
            failures.append("no accepted audio")
        if not rendered:
            failures.append("no tone measured at the native output")
    if peak_receivers > UPSTREAM_LIMIT:
        failures.append(f"{peak_receivers} receiver workers exceeded the upstream limit")
    # The scheduler uses millisecond monotonic timestamps. The trace logs
    # microseconds and can see the fractional millisecond at either end.
    if seek_gap is not None and seek_gap < 499_000:
        failures.append(f"seek requests only {seek_gap / 1000:g} ms apart")
    return {
        "speaker_open": speaker_open, "audio_received": heard, "rendered_tone": rendered,
        "peak_db": peak_db, "max_buffered_packets": packet_max, "max_output_callbacks": callbacks,
        "max_sent_packets": sent, "duplicates": sum(duplicate_batches.values()) + sum(dropped.values()),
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
        "closed_provider_connections": [
            {"listener": provider_connections[c][0], "attempt": provider_connections[c][1],
             "conn": c, "audio_sent": record["audio_sent"], "audio_send_errors": record["audio_send_errors"]}
            for c, record in closed_connections.items() if c in provider_connections
        ],
        "failures": failures,
    }


def map_connections(snapshots, publisher, rows, output):
    """Match both live endpoints by Device IDs and the signed media attempt ID."""
    neighbour_links = set()
    neighbour_directions = set()
    media = defaultdict(dict)
    for device, snapshot in snapshots.items():
        if "workers" not in snapshot:
            rows[device]["failures"].append(f"connection snapshot failed: {snapshot}")
            continue
        physical = set(snapshot["direct"])
        neighbour_directions.update((device, peer) for peer in physical)
        neighbour_links.update(tuple(sorted((device, peer))) for peer in physical)
        native = snapshot["native"] or {}
        if "error" in native:
            rows[device]["failures"].append(f"native connection readings failed: {native['error']}")
        counters = {r["conn"]: r for r in native.get("connections", [])}
        for worker in snapshot["workers"]:
            if "error" in worker:
                rows[device]["failures"].append(f"media worker snapshot failed: {worker['error']}")
                continue
            role, peer = worker["role"], worker["peer"]
            provider, listener = (device, peer) if role == "provider" else (peer, device)
            worker["native"] = [counters[c] for c in (worker.get("conn"), worker.get("old_conn")) if c in counters]
            media[provider, listener, worker["attempt"]][role] = worker
    streams = []
    for (provider, listener, attempt), endpoints in sorted(media.items()):
        is_open = all(endpoints.get(role, {}).get("open") and endpoints[role]["connected"]
                      and endpoints[role]["native"] for role in ("provider", "receiver"))
        sends = endpoints.get("provider", {}).get("native", [])
        streams.append({"provider": provider, "listener": listener, "attempt": attempt, "open": is_open,
                        "held": endpoints.get("provider", {}).get("held", False),
                        "audio_sent": sum(c["audio_sent"] for c in sends),
                        "audio_send_errors": sum(c["audio_send_errors"] for c in sends),
                        "provider_endpoint": endpoints.get("provider"),
                        "receiver_endpoint": endpoints.get("receiver")})
    opened = [stream for stream in streams if stream["open"]]
    standbys = {attempt for row in rows.values() for attempt in row["initial_standby_attempts"]}
    resumed = {attempt for row in rows.values() for attempt in row["resumed_attempts"]}
    sent = {(stream["provider"], stream["listener"], stream["attempt"]) for stream in streams if stream["audio_sent"]}
    historical = {(device, c["listener"], c["attempt"]) for device, row in rows.items()
                  for c in row["closed_provider_connections"] if c["audio_sent"]}
    for device, row in rows.items():
        inbound = [s for s in opened if s["listener"] == device]
        active = [s for s in inbound if not s["held"]]
        held = [s for s in inbound if s["held"]]
        row["open_receivers_from"] = sorted(s["provider"] for s in inbound)
        if device != publisher:
            available = set(row["confirmed_feeds"]) & set(snapshots[device].get("neighbours", []))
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
    (output / "connections.json").write_text(json.dumps({
        "devices": snapshots, "neighbour_links": sorted(neighbour_links), "media_streams": streams,
    }, indent=2) + "\n", encoding="utf-8")
    write_graph(output / "neighbours.md", "Live UDP neighbour connections", snapshots, publisher,
                [(a, b, "---" if (b, a) in neighbour_directions else "-->")
                 for a, b in sorted(neighbour_directions)
                 if a < b or (b, a) not in neighbour_directions])
    write_graph(output / "streams.md", "Live media connections (provider to listener)", snapshots, publisher,
                [(s["provider"], s["listener"], "-.->" if s["held"] else "-->") for s in opened])
    return {"neighbour_connections": len(neighbour_links), "neighbour_directions": len(neighbour_directions),
            "open_stream_connections": len(opened), "stream_attempts_in_snapshot": len(streams),
            "connected_standbys": sum(s["held"] for s in opened),
            "streams_with_audio_sent": len(sent), "closed_streams_with_audio_sent": len(historical - sent),
            "mirrors_that_sent_audio": len({provider for provider, _, _ in sent | historical} - {publisher})}


def write_graph(path, title, devices, publisher, edges):
    names = {device: f"D{i}" for i, device in enumerate(devices, 1)}
    lines = [f"# {title}", "", "```mermaid", "graph LR"]
    for device, name in names.items():
        label = f"{name} {device[:8]}" + (" (on air)" if device == publisher else "")
        lines.append(f'  {name}["{label}"]')
    lines.extend(f"  {names[a]} {arrow} {names[b]}" for a, b, arrow in edges if a in names and b in names)
    path.write_text("\n".join([*lines, "```", ""]), encoding="utf-8")
