"""Summarize a silent session-load run without retaining Device identifiers."""
import json
import math
import sys
from collections import Counter
from pathlib import Path


def distribution(values):
    samples = sorted(v for v in values if v is not None)
    if not samples:
        return {"samples": 0}
    return {"samples": len(samples), **{
        f"p{q}": samples[math.ceil(q * len(samples) / 100) - 1] for q in (50, 95, 99)
    }, "max": samples[-1]}


def summarize(path):
    report = json.loads(path.read_text())
    graph = report["graph"]
    expected = graph["coverage"]["expected"]
    rows = graph["join_graph"]["observations"]
    edges = graph["neighbour_graph"]["edges"]
    devices = graph["devices"]
    transports = [d.get("gossip_transport", {}) for d in devices.values()]
    return {
        "satisfied": report["satisfied"], "expected": expected,
        "reporting": len(devices), "join_devices": len({r["device"] for r in rows}),
        "attempts": len(rows), "targets": Counter(r["target"] for r in rows),
        **{k: distribution([row.get(k) for row in rows]) for k in ("half_ms", "full_ms")},
        "neighbours": distribution([len(d["neighbours"]) if "neighbours" in d else None
                                     for d in devices.values()]),
        "edges": len(edges), "mutual": sum(len(e["reported_by"]) == 2 for e in edges),
        "routes": Counter(e.get("route", "unknown") for e in edges),
        **{k: sum(t[k] for t in transports) if len(transports) == expected
           and all(isinstance(t.get(k), int) for t in transports) else None
           for k in ("sent", "received", "sent_bytes", "received_bytes", "send_errors")},
    }


if __name__ == "__main__":
    root = Path(sys.argv[1])
    for phase in ("joined", "settled"):
        path, = root.glob(f"*-graph {phase}.json")
        print(phase, json.dumps(summarize(path)))
