"""What a second, temporary Session costs among Devices already in one.

Silent Devices in one VM, real ICE and gossip, a local Reception. Prints one
JSON line. Times include the CLI's own delay, printed as poll_s. Loopback has
no network delay, so real times are longer.

    python3 tests/Swarm/control/job-session-measure.py [devices] [workers]
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import random
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Apps/control"))
from cli_session import cli_session


def main(count=55, size=6):
    names = [f"d{i}" for i in range(count)]
    with cli_session("job", beamvm="shared") as cli, ThreadPoolExecutor(8) as pool:
        def each(action, items):
            return list(pool.map(action, items))

        started = time.monotonic()
        cli.create(names[0])
        for name in names[1:]:  # the CLI does not launch Devices into one VM at once
            cli.join(name)
        parent = time.monotonic() - started
        time.sleep(20)  # let neighbour search and greetings settle
        pid = cli.api(names[0], "snapshot")["managed"]["os_pid"]

        def rss():
            return int(subprocess.check_output(["ps", "-o", "rss=", "-p", pid])) / 1024

        def cpu():
            return float(subprocess.check_output(["ps", "-o", "%cpu=", "-p", pid]))

        workers = random.sample(names, size)
        tabs = {}

        def view(name):
            return cli.api(name, "snapshot", **({"session": tabs[name]} if name in tabs else {}))

        before = {"mb": rss(), "cpu": cpu(), "links": [len(view(n)["connected_neighbours"]) for n in workers]}
        t = time.monotonic()
        view(workers[0])
        poll = time.monotonic() - t
        for name in workers:
            tabs[name] = cli.api(name, "new_session")["session_id"]

        def until(done, seconds=60):
            while True:
                views = each(view, workers)
                if all(done(v) for v in views):
                    return time.monotonic() - begun
                assert time.monotonic() - begun < seconds, [len(v["connected_neighbours"]) for v in views]

        def field(reply):
            assert not reply.get("error"), reply["error"]
            return reply

        begun = time.monotonic()
        first = workers[0]
        reply = field(cli.api(first, "create_session", session=tabs[first], name="job", receptions=[cli.url]))
        tabs[first] = reply["session_id"]
        link = field(cli.api(first, "invitation", session=tabs[first]))["result"]
        created = time.monotonic() - begun

        def join(name):
            tabs[name] = field(cli.api(name, "join_session", session=tabs[name], invitation=link))["session_id"]

        each(join, workers[1:])
        asked = time.monotonic() - begun
        linked = until(lambda v: v["connected_neighbours"])
        full = until(lambda v: len(v["connected_neighbours"]) >= size - 1)
        sent = time.monotonic()
        field(cli.api(first, "send", session=tabs[first], text="objective"))
        while not all(any(m.get("text") == "objective" for m in v["messages"]) for v in each(view, workers)):
            assert time.monotonic() - sent < 30, "the line never reached every worker"
        spread = time.monotonic() - sent
        time.sleep(10)
        during = {"mb": rss(), "cpu": cpu()}

        closing = time.monotonic()
        each(lambda n: field(cli.api(n, "close_session", session=tabs[n])), workers)
        closed = time.monotonic() - closing
        tabs.clear()
        time.sleep(20)
        left = [view(n) for n in workers]
        after = {"mb": rss(), "cpu": cpu(), "links": [len(v["connected_neighbours"]) for v in left],
                 "tabs": sorted({len(v["sessions"]) for v in left})}
        print(json.dumps({"devices": count, "workers": size, "parent_s": round(parent, 1), "poll_s": round(poll, 2),
                          "job_s": {"created": round(created, 2), "all_asked": round(asked, 2),
                                    "all_linked": round(linked, 2), "full": round(full, 2),
                                    "line_to_all": round(spread, 2), "closed": round(closed, 2)},
                          "before": before, "during": during, "after": after}), flush=True)


if __name__ == "__main__":
    main(*map(int, sys.argv[1:]))
