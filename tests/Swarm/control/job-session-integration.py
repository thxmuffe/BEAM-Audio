"""A job Session: invited, joined, ended, and lapsed when its asker dies.

Silent Devices in one VM with a local Reception. Run after rebar3 compile.
"""
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Apps/control"))
from cli_session import cli_session

# What a product sets: task "open" is admitted by every member, "closed" by none.
TASK = b"""-module(opentask).
-export([admit/2]).
admit(Task,_Asker) -> Task=:=<<"open">>.
"""


def product():
    """Erlang flags that give every Device's VM that setting."""
    root = Path(tempfile.mkdtemp(prefix="ba-opentask-"))
    (root / "opentask.erl").write_bytes(TASK)
    subprocess.run(["erlc", "-o", str(root), str(root / "opentask.erl")], check=True)
    (root / "tasks.config").write_text('[{ba_device,[{job_tasks,#{<<"open">> => opentask,<<"closed">> => opentask}}]}].')
    return f"-pa {root} -config {root / 'tasks'}"


def main():
    with cli_session("jobs", beamvm="shared", ERL_FLAGS=product()) as cli:
        names = ["asker", "a", "b", "c", "d"]
        cli.create(names[0])
        for name in names[1:]:
            cli.join(name)
        ids = {name: cli.api(name, "snapshot")["device"] for name in names}
        cli.wait("the asker never got neighbours", 30,
                 lambda: cli.api("asker", "snapshot")["connected_neighbours"], lambda n: len(n) == 4)
        refused = cli.api("a", "start_job", workers=2)
        assert refused["error"], "a Device without grant started a job"
        assert cli.api("a", "start_job", workers=2, task="graph")["error"], "graph collection is not open"

        def jobs(name):
            return cli.call(name, "jobs")

        def tabs(name):
            return len(cli.api(name, "snapshot")["sessions"])

        def members(started):
            return [n for n in names[1:] if ids[n] in started["invited"]]

        def folders(job):
            return list(Path(cli.home).rglob(job))

        def formed(started):
            begun = time.monotonic()
            workers = members(started)
            cli.wait("the workers never all linked", 30, lambda: [jobs(n) for n in workers + ["asker"]],
                     lambda seen: all(len(j) == 1 and j[0]["job"] == started["job"] and j[0]["linked"] == 3 for j in seen))
            print("formed after %.1f s" % (time.monotonic() - begun))
            # A job is listed nowhere a person looks.
            for name in workers + ["asker"]:
                snapshot = cli.api(name, "snapshot")
                assert len(snapshot["sessions"]) == 1 and len(snapshot["contacts"]["sessions"]) == 1, name + " shows the job"
            return workers

        def gone(workers, seconds):
            begun = time.monotonic()
            cli.wait("the job stayed", seconds, lambda: [(jobs(n), tabs(n)) for n in workers],
                     lambda seen: all(j == [] and t == 1 for j, t in seen))
            print("gone after %.1f s" % (time.monotonic() - begun))
            for name in workers:
                assert len(cli.api(name, "snapshot")["connected_neighbours"]) == 4, name + " lost the parent Session"
                assert len(cli.api(name, "snapshot")["contacts"]["sessions"]) == 1, name + " saved the job"

        started = cli.call("asker", "start_job", workers=3, task="graph", settings={"interval_ms": 5000})
        assert len(started["invited"]) == 3
        workers = formed(started)
        # A member learns what for from the job itself, and who else is in it.
        cli.wait("the objective or the members never arrived", 30, lambda: [jobs(n)[0] for n in workers + ["asker"]],
                 lambda seen: all(j["task"] == "graph" and j["members"] == 4 for j in seen))
        # The workers watch the parent's five Devices between them; the asker fetches when it wants.
        def graphs(limit=50):
            return cli.call("asker", "job_graphs", job=started["job"], limit=limit)
        got = cli.wait("the graphs never came", 40, graphs, lambda r: len(r["graphs"]) == 5)
        assert {g["id"] for g in got["graphs"]} == set(ids.values()) and got["answered"] == got["workers"] == 3
        assert all(g["snapshot"]["device"] == g["id"] for g in got["graphs"])
        assert len(graphs(2)["graphs"]) == 2, "the fetch took more than asked for"
        # A system link is not for people: an uninvited Device cannot paste it.
        [outsider]=[n for n in names[1:] if n not in workers]
        link=cli.api("asker", "invitation", session=started["job"])["result"]
        reply=cli.api(outsider, "join_session", invitation=link)
        assert reply["error"] and jobs(outsider) == [], "a pasted system link was accepted"
        assert len(cli.api(outsider, "snapshot")["sessions"]) == 1
        # Beats keep it past one lease.
        time.sleep(35)
        assert all(jobs(n) for n in workers), "the lease lapsed while the asker renewed it"
        assert cli.api("asker", "end_job", job="0" * 32)["error"]
        cli.call("asker", "end_job", job=started["job"])
        assert folders(started["job"]), "the job kept no folder to check"
        gone(workers, 15)
        cli.wait("the asker kept the job", 10, lambda: (jobs("asker"), tabs("asker")), lambda s: s == ([], 1))
        cli.wait("files were left", 15, lambda: folders(started["job"]), lambda f: f == [])

        # An open task needs no grant; each member decides for itself.
        closed = cli.call("a", "start_job", workers=3, task="closed")
        time.sleep(8)
        assert cli.call("a", "jobs")[0]["members"] == 1 and all(jobs(n) == [] for n in names if n != "a"), "joined a refused task"
        cli.call("a", "end_job", job=closed["job"])
        opened = cli.call("a", "start_job", workers=3, task="open")
        cli.wait("an open task was never joined", 30, lambda: cli.call("a", "jobs"),
                 lambda j: len(j) == 1 and j[0]["members"] == 4 and j[0]["linked"] == 3)
        # Its lease holds too, and ending it is the same.
        time.sleep(35)
        assert cli.call("a", "jobs")[0]["members"] == 4, "the open job lapsed"
        cli.call("a", "end_job", job=opened["job"])
        cli.wait("the open job stayed", 15, lambda: [jobs(n) for n in names], lambda s: all(j == [] for j in s))
        print("open task joined without grant")

        second = cli.call("asker", "start_job", workers=3)
        workers = formed(second)
        # A worker that restarts returns to its job.
        cli.run("kill", "device", "--devicename", workers[0])
        cli.run("new", "device", "--devicename", workers[0], "--reception", cli.url, "--timeout", "60s")
        cli.wait("the restarted worker did not return", 40, lambda: jobs(workers[0]),
                 lambda j: len(j) == 1 and j[0]["linked"] == 3)
        print("returned")
        cli.run("kill", "device", "--devicename", "asker")
        begun = time.monotonic()
        cli.wait("the lease never lapsed", 60, lambda: [jobs(n) for n in workers], lambda s: all(j == [] for j in s))
        print("lapsed after %.1f s" % (time.monotonic() - begun))
        # The killed asker keeps its folder until it starts again.
        cli.run("new", "device", "--devicename", "asker", "--reception", cli.url, "--timeout", "60s")
        cli.wait("files were left", 20, lambda: folders(second["job"]), lambda f: f == [])
        print("PASS: job Sessions form, end and lapse")


if __name__ == "__main__":
    main()
