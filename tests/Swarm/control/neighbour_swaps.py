"""Offline replay of X-BOT-style neighbour swaps on local snapshots. Changes no links.

The initiator i trades neighbour o for candidate c. A candidate with room just
accepts, leaving o with one link fewer. A full candidate gives up its most
distant neighbour d, and d links to o. The `four` option always involves d,
so that everyone keeps their number of links. See https://asc.di.fct.unl.pt/~jleitao/pdf/X-BOT.pdf

A snapshot maps each located Device to its active and eligible peers, outside
link, contacts, three ranked choices, free slots and load.
"""
import argparse
import itertools
import json
from pathlib import Path
import random


def distance(a, b):
    """Bands apart on the fixture's ring of five regions."""
    return min(abs(a-b), 5-abs(a-b))


class Replay:
    def __init__(self, views, regions, target, *, reciprocal=False, spare=False, unbiased=0,
                 four=False, refusal=0, seed=0, protected=()):
        self.views, self.regions, self.target = views, regions, target
        self.reciprocal, self.spare, self.unbiased = reciprocal, spare, unbiased
        self.four = four
        self.refusal, self.random = refusal, random.Random(seed)
        self.order = list(views)
        self.active = {p: set(v["active"]) for p, v in views.items()}
        self.start = {p: len(a) for p, a in self.active.items()}
        self.blocked = {p: views.keys() - set(v["eligible"]) - self.active[p] - {p} for p, v in views.items()}
        # Outside links and, once audio reports them, links in use.
        self.protected = {frozenset(e) for e in protected}
        self.protected |= {frozenset((p, v["outside"])) for p, v in views.items() if v["outside"]}

    def cost(self, a, b):
        return distance(self.regions[a], self.regions[b])

    def neighbours(self, p):
        """Located, mutually admitted neighbours in numbered order."""
        return [q for q in self.order if q in self.active[p] and p in self.active.get(q, ())]

    def removable(self, p):
        """Most distant first. Keep the unbiased most distant ones, as X-BOT does."""
        worst = sorted(self.neighbours(p), key=lambda q: -self.cost(p, q))[self.unbiased:]
        return [q for q in worst if frozenset((p, q)) not in self.protected]

    def room(self, p):
        """One extra place during a setup, when spare is allowed."""
        return self.views[p]["slots"] - (len(self.active[p]) - self.start[p]) > 0

    def linkable(self, a, b):
        return (a != b and b not in self.active[a] and a not in self.active[b]
                and b not in self.blocked[a] and a not in self.blocked[b])

    def willing(self, peers):
        return all(self.random.random() >= self.refusal for _ in peers)

    def swap(self, i, o, c, taken):
        """The links to add and remove, or None."""
        if not self.linkable(i, c) or not (self.spare or self.room(i)):
            return None
        if self.room(c) and not self.four:
            if self.reciprocal and len(self.active[o]) <= self.target:
                return None
            return ([(i, c)], [(i, o)]) if self.willing([c]) else None
        # X-BOT asks one d, the candidate's most distant removable neighbour.
        d = next((q for q in self.removable(c) if q not in (i, o)), None)
        if d is None or d in taken or self.views[d]["busy"] or not self.linkable(d, o):
            return None
        if self.cost(d, o) >= self.cost(d, c):
            return None
        if self.reciprocal and (self.cost(c, i) > self.cost(c, d) or self.cost(o, d) > self.cost(o, i)):
            return None
        if not self.spare and not all(map(self.room, (c, d, o))):  # i was checked above
            return None
        return ([(i, c), (d, o)], [(i, o), (c, d)]) if self.willing([c, d, o]) else None

    def move(self, i, candidates, taken):
        if i in taken or self.views[i]["busy"] or len(self.active[i]) < self.target:
            return None
        for o in self.removable(i):
            if o in taken or self.views[o]["busy"]:
                continue
            for c in candidates:
                if c in taken or self.views[c]["busy"] or self.cost(i, c) >= self.cost(i, o):
                    continue
                if found := self.swap(i, o, c, taken):
                    return found
        return None

    def pair(self, i, candidates, taken):
        """The baseline: a new link with room at both ends, strictly better for both."""
        def better(p, q):
            return any(self.cost(p, q) < self.cost(p, r) for r in self.neighbours(p)
                       if r != self.views[p]["outside"])
        if i in taken or self.views[i]["busy"] or not self.room(i):
            return None
        for c in candidates:
            if (c not in taken and not self.views[c]["busy"] and self.linkable(i, c)
                    and self.room(c) and better(i, c) and better(c, i)):
                return [(i, c)], []
        return None

    def apply(self, add, remove):
        for a, b in remove:
            self.active[a].discard(b)
            self.active[b].discard(a)
        for a, b in add:
            self.active[a].add(b)
            self.active[b].add(a)

    def components(self):
        left, sizes = set(self.order), []
        while left:
            group, todo = set(), {left.pop()}
            while todo:
                p = todo.pop()
                group.add(p)
                todo |= set(self.neighbours(p)) - group
            left -= group
            sizes.append(len(group))
        return sorted(sizes, reverse=True)

    def hops(self):
        """Mean and longest shortest path between connected located Devices."""
        links = {p: self.neighbours(p) for p in self.order}
        lengths = []
        for source in self.order:
            seen, frontier, depth = {source}, [source], 0
            while frontier:
                depth += 1
                frontier = list({q for p in frontier for q in links[p]} - seen)
                seen.update(frontier)
                lengths += [depth] * len(frontier)
        return round(sum(lengths) / max(1, len(lengths)), 3), max(lengths, default=0)

    def shape(self):
        edges = [(a, b) for a, b in itertools.combinations(self.order, 2)
                 if a in self.active[b] and b in self.active[a]]
        costs = [self.cost(*e) for e in edges]
        return dict(links=len(edges), local=costs.count(0), far=costs.count(2), bands=sum(costs),
                    with_local=sum(any(self.cost(p, q) == 0 for q in self.neighbours(p)) for p in self.order),
                    components=self.components(), hops=self.hops())

    def run(self, step, settle):
        """One round uses each Device once and only its three ranked choices.
        Settling repeats, over all contacts, until nobody has a move left."""
        taken, involved, worse = set(), set(), set()
        operations = two_party = split = 0
        parts = len(self.components())
        changed = True
        while changed:
            changed = False
            for i in self.order:
                view = self.views[i]
                candidates = (sorted(view["contacts"], key=lambda c: self.cost(i, c))
                              if settle else view["choices"])
                if not (found := step(i, candidates, set() if settle else taken)):
                    continue
                add, remove = found
                before = {p: len(self.active[p]) for edge in add + remove for p in edge}
                self.apply(add, remove)
                for p, degree in before.items():
                    gained = [self.cost(*e) for e in add if p in e]
                    lost = [self.cost(*e) for e in remove if p in e]
                    if len(self.active[p]) < degree or gained and lost and max(gained) > min(lost):
                        worse.add(p)
                operations += 1
                two_party += bool(remove) and len(add) == 1
                now = len(self.components())
                split += now > parts
                parts = now
                involved |= before.keys()
                taken |= before.keys()
                changed = settle
        below = sum(len(self.active[p]) < min(self.target, self.start[p]) for p in self.order)
        return dict(operations=operations, two_party=two_party, devices=len(involved),
                    worse=len(worse), below_target=below, splits=split, **self.shape())


ARMS = {
    "pairs": dict(),
    "xbot_strict": dict(),
    "xbot": dict(spare=True),
    "four_strict": dict(four=True),
    "four": dict(four=True, spare=True),
    "four_reciprocal": dict(four=True, spare=True, reciprocal=True),
    "four_unbiased": dict(four=True, spare=True, reciprocal=True, unbiased=1),
    "four_refusals": dict(four=True, spare=True, reciprocal=True, refusal=.25),
}


def compare(views, regions, target):
    result = dict(before=Replay(views, regions, target).shape())
    for name, options in ARMS.items():
        result[name] = {}
        for mode, settle in (("round", False), ("settled", True)):
            replay = Replay(views, regions, target, **options)
            result[name][mode] = replay.run(replay.pair if name == "pairs" else replay.move, settle)
    return result


def main():
    parser = argparse.ArgumentParser(description="Replay saved snapshots again, without a Session.")
    parser.add_argument("snapshots", type=Path, help="snapshots.jsonl beside a --choices run's results")
    for line in parser.parse_args().snapshots.read_text().splitlines():
        row = json.loads(line)
        print(json.dumps(dict(seconds=row["seconds"], **compare(row["views"], row["regions"], row["target"]))))


if __name__ == "__main__":
    main()
