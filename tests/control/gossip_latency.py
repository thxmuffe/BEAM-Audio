"""Summarise ordinary chat delivery from Inspect-approved local recorders."""
from collections import defaultdict
import json
from math import ceil
from pathlib import Path
from statistics import mean, median
import sys


def summary(data):
    devices = data["events"]
    assert len(devices) == data["devices"]
    senders = {}
    received = defaultdict(dict)
    duplicates = copies = 0
    for device, events in devices.items():
        for key, action, at_us, count in events:
            if action == "published":
                assert key not in senders, ("repeated publication", key)
                senders[key] = (device, at_us)
            elif action == "received":
                assert device not in received[key], ("repeated first receipt", device, key)
                received[key][device] = at_us
            elif action == "duplicate":
                duplicates += count
            if action in ("published", "forwarded", "greeting"):
                copies += count

    assert len(senders) == data["messages"], ("publications", len(senders), data["messages"])
    assert not received.keys() - senders.keys(), "receipt without publication"
    times = defaultdict(list)
    missing = {}
    for key, (sender, start) in senders.items():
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
    return dict(ms=stats, missing=missing, copies=copies, duplicates=duplicates)


def analyse(directory, mode="latency"):
    result = summary(json.loads((directory / (mode + ".json")).read_text()))
    (directory / (mode + "-summary.json")).write_text(json.dumps(result, indent=2))
    print(mode, result["ms"], "missing deliveries:", sum(map(len, result["missing"].values())))
    assert not result["missing"], "Some messages did not reach everyone"


if __name__ == "__main__":
    analyse(Path(sys.argv[1]))
