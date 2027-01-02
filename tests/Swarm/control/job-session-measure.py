"""What one job Session costs in time and in gossip messages.

Silent Devices in one VM, real ICE and gossip, a local Reception. Each Device
records its network sends (measurements, source "network"); a job's cost is what
all of them send while it forms or ends, above the same time with no job. It
counts gossip envelopes, not ICE, Reception or audio traffic. Loopback has no
delay, so real times are longer. Prints one JSON line per job.

    python3 tests/Swarm/control/job-session-measure.py [devices] [workers] [jobs]
"""
import json
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Apps/control"))
from cli_session import cli_session

WINDOW_S = 10


def main(count=21, workers=5, jobs=3):
    names = [f"d{i}" for i in range(count)]
    with cli_session("jobcost", beamvm="shared", runtime="device_default_preset => friendly") as cli:
        cli.create(names[0])
        for name in names[1:]:
            cli.join(name)
        time.sleep(30)  # let neighbour search and greetings settle
        for name in names:
            reply = cli.api(name, "measurements", action="start", sources=["network"], interval_ms=60000)
            assert not reply["error"], reply["error"]

        def now_us():
            return time.time_ns() // 1000

        def linked(name):
            return cli.call(name, "jobs")

        windows, joined, formed, asker = [], [], [], names[0]
        ids = {name: cli.api(name, "snapshot")["device"] for name in names}
        for _ in range(jobs):
            quiet = now_us()
            time.sleep(WINDOW_S)
            begun, start = time.monotonic(), now_us()
            job = cli.call(asker, "start_job", workers=workers)
            members = [n for n in names if ids[n] in job["invited"]] + [asker]
            # A member is in, and could work, from its first neighbour; the rest follow.
            cli.wait("a member never got a neighbour", 30, lambda: [linked(n) for n in members],
                     lambda seen: all(j and j[0]["linked"] > 0 for j in seen))
            joined.append(time.monotonic() - begun)
            cli.wait("the job never formed", 30, lambda: [linked(n) for n in members],
                     lambda seen: all(j and j[0]["linked"] == workers for j in seen))
            formed.append(time.monotonic() - begun)
            time.sleep(max(0, WINDOW_S - formed[-1]))
            end = now_us()
            cli.call(asker, "end_job", job=job["job"])
            cli.wait("the job stayed", 30, lambda: [linked(n) for n in members], lambda seen: not any(seen))
            time.sleep(WINDOW_S)
            windows.append((quiet, start, end))
            time.sleep(40)  # let what the job said in the parent Session age out

        sends = []
        for name in names:
            after = 0
            while True:
                page = cli.call(name, "measurements", action="read", after=after, limit=250)
                sends += [(r["at_us"], r["value"]["bytes"]) for r in page["records"] if r["name"] == "network.send"]
                after = page["next"]
                if page["eof"]:
                    break

        def sent(since):
            rows = [size for at, size in sends if since <= at < since + WINDOW_S * 1_000_000]
            return len(rows), sum(rows)

        for (quiet, start, end), first, seconds in zip(windows, joined, formed):
            base = sent(quiet)
            print(json.dumps({"devices": count, "workers": workers, "joined_s": round(first, 2), "formed_s": round(seconds, 2),
                              "quiet": dict(zip(("messages", "bytes"), base)),
                              **{what: dict(zip(("messages", "bytes"), (a - b for a, b in zip(sent(at), base))))
                                 for what, at in (("joining", start), ("ending", end))}}), flush=True)


if __name__ == "__main__":
    main(*map(int, sys.argv[1:]))
