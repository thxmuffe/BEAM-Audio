import unittest

from neighbour_swaps import Replay

# i and d live in one region, o and c in another. The links i-o and c-d cross.
REGIONS = dict(i=0, d=2, o=2, c=0)


def views(slots=0, outside=None):
    links = dict(i="o", o="i", c="d", d="c")
    return {p: dict(active=[links[p]], eligible=[q for q in REGIONS if q not in (p, links[p])],
                    outside=outside if p == "i" else None, contacts=["c"] if p == "i" else [],
                    choices=["c"] if p == "i" else [], slots=slots, busy=False) for p in REGIONS}


def run(snapshot, **options):
    replay = Replay(snapshot, REGIONS, 1, **options)
    result = replay.run(replay.move, False)
    return replay, result


class SwapTests(unittest.TestCase):
    def test_full_devices_trade_two_links_and_keep_their_degree(self):
        replay, result = run(views(), spare=True, reciprocal=True)
        self.assertEqual({p: replay.neighbours(p) for p in REGIONS},
                         dict(i=["c"], c=["i"], d=["o"], o=["d"]))
        self.assertEqual((result["operations"], result["local"], result["worse"]), (1, 2, 0))

    def test_setup_needs_a_free_place_without_a_spare_one(self):
        self.assertEqual(run(views())[1]["operations"], 0)

    def test_outside_link_of_either_end_stays(self):
        snapshot = views(outside="o")
        self.assertEqual(run(snapshot, spare=True)[1]["operations"], 0)
        snapshot = views()
        snapshot["d"]["outside"] = "c"
        self.assertEqual(run(snapshot, spare=True)[1]["operations"], 0)

    def test_refusal_keeps_every_original_link(self):
        replay, result = run(views(), spare=True, refusal=1)
        self.assertEqual((result["operations"], replay.neighbours("i")), (0, ["o"]))

    def test_a_candidate_with_room_displaces_the_old_neighbour(self):
        result = run(views(slots=1))[1]
        self.assertEqual((result["two_party"], result["below_target"], result["worse"]), (1, 1, 1))
        self.assertEqual(run(views(slots=1), reciprocal=True)[1]["operations"], 0)

    def test_four_party_swap_keeps_degree_even_when_the_candidate_has_room(self):
        replay, result = run(views(slots=1), four=True)
        self.assertEqual((result["two_party"], result["below_target"], result["worse"]), (0, 0, 0))
        self.assertEqual(replay.neighbours("o"), ["d"])


if __name__ == "__main__":
    unittest.main()
