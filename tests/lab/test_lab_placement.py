"""How Devices are placed on host VMs: filled until a VM is at its memory limit,
then the next VM; emptied from the top. A fake ops stands in for Azure and SSH:
each fake VM can run `capacity` Devices."""
import unittest

import lab_placement as lp


class FakeOps:
    def __init__(self, capacity, connected=3):
        self.capacity, self.target, self.created, self.deleted, self.connected = capacity, {}, 0, [], connected

    def create(self, numbers):
        self.created += 1
        host = lp.Host(f"ba-dev-{self.created}", f"10.0.0.{self.created}")
        self.target[host.name] = set(numbers)
        return host

    def set_target(self, host, numbers):
        self.target[host.name] = set(numbers)

    def status(self, host):
        wanted = sorted(self.target[host.name])
        up, waiting = wanted[:self.capacity], wanted[self.capacity:]
        return {"up": lp.format_numbers(up), "waiting": lp.format_numbers(waiting),
                "memory_percent": 66.0 if waiting else 40.0, "limit_percent": 65.0,
                "devices": {str(n): {"state": "authorized", "connected": self.connected} for n in up}}

    def delete(self, host):
        self.deleted.append(host.name)
        del self.target[host.name]

    def sleep(self, seconds):
        pass


def ranges(hosts):
    return [lp.format_numbers(h.numbers) for h in hosts]


class PlacementTest(unittest.TestCase):
    def test_fills_a_vm_to_its_limit_then_the_next(self):
        ops, hosts = FakeOps(25), []
        lp.set_count(ops, hosts, 60)
        self.assertEqual(ranges(hosts), ["1-25", "26-50", "51-60"])
        self.assertEqual([ops.target[h.name] for h in hosts], [set(h.numbers) for h in hosts])

    def test_the_same_count_changes_nothing(self):
        ops, hosts = FakeOps(25), []
        lp.set_count(ops, hosts, 60)
        lp.set_count(ops, hosts, 60)
        self.assertEqual((ops.created, ops.deleted, ranges(hosts)), (3, [], ["1-25", "26-50", "51-60"]))

    def test_shrinking_empties_the_highest_vms_first(self):
        ops, hosts = FakeOps(25), []
        lp.set_count(ops, hosts, 60)
        lp.set_count(ops, hosts, 30)
        self.assertEqual(ranges(hosts), ["1-25", "26-30"])
        self.assertEqual(ops.deleted, ["ba-dev-3"])
        lp.set_count(ops, hosts, 0)
        self.assertEqual((hosts, ops.deleted), ([], ["ba-dev-3", "ba-dev-2", "ba-dev-1"]))

    def test_a_vm_left_without_devices_is_deleted(self):
        ops, hosts = FakeOps(25), [lp.Host("ba-dev-1", "10.0.0.1")]
        ops.target["ba-dev-1"] = set()
        lp.set_count(ops, hosts, 0)
        self.assertEqual((hosts, ops.deleted), ([], ["ba-dev-1"]))

    def test_growing_uses_the_room_in_the_last_vm_before_a_new_one(self):
        ops, hosts = FakeOps(25), []
        lp.set_count(ops, hosts, 30)
        lp.set_count(ops, hosts, 40)
        self.assertEqual((ops.created, ranges(hosts)), (2, ["1-25", "26-40"]))
        lp.set_count(ops, hosts, 55)
        self.assertEqual((ops.created, ranges(hosts)), (3, ["1-25", "26-50", "51-55"]))

    def test_a_vm_that_cannot_run_even_one_device_is_an_error(self):
        with self.assertRaises(RuntimeError):
            lp.set_count(FakeOps(0), [], 5)

    def test_connection_check_reports_what_is_missing(self):
        ops, hosts = FakeOps(25, connected=3), []
        lp.set_count(ops, hosts, 30)
        self.assertEqual(lp.check_connected(ops, hosts, 30, timeout=0), {})
        ops.connected = 1
        problems = lp.check_connected(ops, hosts, 30, timeout=0)
        self.assertEqual(sorted(problems), list(range(1, 31)))
        self.assertIn("ba-dev-2: state authorized, 1 direct paths", problems[30])


if __name__ == "__main__":
    unittest.main()
