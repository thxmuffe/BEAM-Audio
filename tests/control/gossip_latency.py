"""Summarise the per-Device recorder output from gossip-load.py --latency."""
from collections import Counter, defaultdict
import json
from math import ceil
from pathlib import Path
from statistics import mean, median
import sys


def analyse(directory):
    data = json.loads((directory / "latency.json").read_text())
    devices = data["events"]
    assert len(devices) == data["devices"]
    senders = {}
    received = defaultdict(dict)
    copies = Counter()
    duplicates = Counter()
    for device, events in devices.items():
        for key, action, at_us, count in events:
            if action == "published":
                assert key not in senders
                senders[key] = (device, at_us)
            if action == "received":
                assert device not in received[key], (device, key)
                received[key][device] = at_us
            if action in ("published", "forwarded", "greeting"):
                copies[key[0]] += count
            if action == "duplicate":
                duplicates[key[0]] += 1

    assert sorted(k[:4] for k in senders) == [f"{p}{i:03}" for p in "123" for i in range(100)]
    summary = {}
    for p in "123":
        times = defaultdict(list)
        missing = {}
        for key, (sender, start) in senders.items():
            if key[0] != p:
                continue
            assert sender not in received[key]
            absent = set(devices) - {sender} - received[key].keys()
            if absent:
                missing[key] = sorted(absent)
            elapsed = sorted((t - start) / 1000 for t in received[key].values())
            assert not elapsed or elapsed[0] >= 0, "check host time"
            for percent in (50, 95, 100):
                rank = ceil((len(devices) - 1) * percent / 100)
                if len(elapsed) >= rank:
                    times[percent].append(elapsed[rank - 1])

        stats = {}
        for percent, values in times.items():
            stats[percent] = dict(count=len(values), mean=round(mean(values), 3),
                                  median=round(median(values), 3),
                                  p95=sorted(values)[ceil(len(values) * .95) - 1], worst=max(values))
        summary[p] = dict(ms=stats, missing=missing, copies=copies[p], duplicates=duplicates[p])
        print("Priority", p, summary[p], flush=True)
    (directory / "latency-summary.json").write_text(json.dumps(summary, indent=2))
    assert all(not row["missing"] for row in summary.values()), "Some messages did not reach everyone"


if __name__ == "__main__":
    analyse(Path(sys.argv[1]))
