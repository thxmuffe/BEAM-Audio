"""A job Session: invited, joined, ended, and lapsed when its asker dies.

Silent Devices in one VM with a local Reception. Run after rebar3 compile.
"""
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Apps/control"))
from cli_session import cli_session


def main():
    with cli_session("jobs", beamvm="shared") as cli:
        names = ["asker", "a", "b", "c", "d"]
        cli.create(names[0])
        for name in names[1:]:
            cli.join(name)
        ids = {name: cli.api(name, "snapshot")["device"] for name in names}
        cli.wait("the asker never got neighbours", 30,
                 lambda: cli.api("asker", "snapshot")["connected_neighbours"], lambda n: len(n) == 4)
        refused = cli.api("a", "start_job", workers=2)
        assert refused["error"], "a Device without grant started a job"

        def jobs(name):
            return cli.call(name, "jobs")

        def tabs(name):
            return len(cli.api(name, "snapshot")["sessions"])

        def members(started):
            return [n for n in names[1:] if ids[n] in started["invited"]]

        def formed(started):
            begun = time.monotonic()
            workers = members(started)
            cli.wait("the workers never all linked", 30, lambda: [jobs(n) for n in workers + ["asker"]],
                     lambda seen: all(len(j) == 1 and j[0]["job"] == started["job"] and j[0]["linked"] == 3 for j in seen))
            print("formed after %.1f s" % (time.monotonic() - begun))
            return workers

        def gone(workers, seconds):
            begun = time.monotonic()
            cli.wait("the job stayed", seconds, lambda: [(jobs(n), tabs(n)) for n in workers],
                     lambda seen: all(j == [] and t == 1 for j, t in seen))
            print("gone after %.1f s" % (time.monotonic() - begun))
            for name in workers:
                assert len(cli.api(name, "snapshot")["connected_neighbours"]) == 4, name + " lost the parent Session"
                assert len(cli.api(name, "snapshot")["contacts"]["sessions"]) == 1, name + " saved the job"

        started = cli.call("asker", "start_job", workers=3)
        assert len(started["invited"]) == 3
        workers = formed(started)
        # Beats keep it past one lease.
        time.sleep(35)
        assert all(jobs(n) for n in workers), "the lease lapsed while the asker renewed it"
        assert cli.api("asker", "end_job", job="0" * 32)["error"]
        cli.call("asker", "end_job", job=started["job"])
        gone(workers, 15)
        cli.wait("the asker kept the job", 10, lambda: (jobs("asker"), tabs("asker")), lambda s: s == ([], 1))

        workers = formed(cli.call("asker", "start_job", workers=3))
        cli.run("kill", "device", "--devicename", "asker")
        begun = time.monotonic()
        cli.wait("the lease never lapsed", 60, lambda: [jobs(n) for n in workers], lambda s: all(j == [] for j in s))
        print("lapsed after %.1f s" % (time.monotonic() - begun))
        print("PASS: job Sessions form, end and lapse")


if __name__ == "__main__":
    main()
