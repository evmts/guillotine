"""The engine of DESIGN.md on the model of lane.py: rounds, settle passes, merges, refusal,
the coinbase split and the commit. `sequential` is the specification it is compared with."""

from lane import ACCOUNTS, ADD, C, INVALID, OBS, SIZE, UNSUPPORTED, WRITE, Plain, run_lane

FEE = 1


def sequential(programs, base):
    """One by one in block order, with a fee credit after every executed transaction. Returns
    ("refused", index) at the first unsupported transaction."""
    view = Plain(base)
    receipts = []
    for index, program in enumerate(programs):
        before = view.mark()
        receipt = program(view)
        if receipt[0] == UNSUPPORTED:
            return "refused", index
        if receipt[0] == INVALID:
            view.revert(before)
        else:
            view.state[C] += FEE
        receipts.append(receipt)
    return "committed", tuple(receipts), tuple(view.state)


def settle(records, loc, bugs=frozenset()):
    """The mark and check passes of settle.metal at one location. `records` lists (group, flags)
    in the order in which the device happens to run them. Returns the reported pairs."""
    pairs = []
    writer = seen = credit = None
    for group, flags in records:
        if flags & WRITE:
            if writer is not None:
                pairs.append((group, writer))
            writer = group
        if flags & OBS and seen is None:
            seen = group
        if flags & ADD and credit is None:
            credit = group
    account = loc in ACCOUNTS
    for group, flags in records:
        if flags & OBS and not flags & WRITE and writer is not None:
            pairs.append((group, writer))
        if account and "ignore_credits" not in bugs:
            if flags & OBS and credit is not None:
                pairs.append((group, credit))
            if flags & ADD and seen is not None:
                pairs.append((group, seen))
    return pairs


class Engine:
    def __init__(self, bugs=frozenset()):
        self.bugs = frozenset(bugs)
        self.lanes = {}
        self.rounds = 0  # failing rounds of the last part

    def lane(self, names, programs, base):
        """Lanes depend only on their members and the base state, so each one runs once."""
        key = (names, base)
        hit = self.lanes.get(key)
        if hit is None:
            hit = self.lanes[key] = run_lane(programs, base, self.bugs)
        return hit

    def clean(self, batch, groups, base):
        """Runs rounds until no records conflict. Returns the groups with their lanes."""
        names, programs = batch
        live = [(g, self.lane(tuple(names[i] for i in g), [programs[i] for i in g], base)) for g in groups]
        fresh = set(range(len(live)))
        limit = len(live)
        self.rounds = 0
        while True:
            if "refuse_clean_group" in self.bugs:
                refused = self.early_refusal(live)
                if refused is not None:
                    return live, refused
            root = list(range(len(live)))
            if not self.join(live, root, fresh):
                return live, None
            self.rounds += 1
            assert self.rounds < limit, "a failing round merged nothing"
            merged = {}
            for k in range(len(live)):
                merged.setdefault(find(root, k), []).append(k)
            after, fresh = [], set()
            for parts in merged.values():
                if len(parts) == 1:
                    after.append(live[parts[0]])
                    continue
                members = [i for k in parts for i in live[k][0]]
                if "append_members" not in self.bugs:
                    members.sort()
                fresh.add(len(after))
                after.append((tuple(members), self.lane(tuple(names[i] for i in members),
                                                        [programs[i] for i in members], base)))
            live = after

    def join(self, live, root, fresh):
        """Settle passes over all locations. True when some pair was reported."""
        found = False
        for loc in range(SIZE):
            records = [(k, lane[0][loc][0]) for k, (_, lane) in enumerate(live) if lane[0][loc][0]]
            if "check_new_only" in self.bugs:
                records = [r for r in records if r[0] in fresh]
            if len(records) < 2:
                continue
            for a, b in settle(records, loc, self.bugs):
                if a != b:
                    found = True
                    root[find(root, a)] = find(root, b)
        return found

    def early_refusal(self, live):
        """The first version of rule 7: refuse as soon as the unsupported group is clean."""
        root = list(range(len(live)))
        self.join(live, root, set(root))
        for k, (members, lane) in enumerate(live):
            if lane[2] is not None and sum(find(root, j) == find(root, k) for j in range(len(live))) == 1:
                return members[lane[2]]
        return None

    def execute(self, batch, groups, base):
        """Runs a batch with the given first grouping."""
        state, receipts = base, {}
        while groups:
            live, refused = self.clean(batch, groups, state)
            if refused is not None:
                return "refused", refused
            stops = [members[lane[2]] for members, lane in live if lane[2] is not None]
            marks = [i for members, lane in live for i, m in zip(members, lane[3]) if m]
            if "ignore_coinbase" in self.bugs:
                marks = []
            stop, split = min(stops, default=None), min(marks, default=None)
            if stop is not None and (split is None or stop <= split):
                return "refused", stop
            if split is None:
                state = self.commit(live, state, receipts)
                break
            # Rule 5: the part before the split commits, the marked transaction runs alone on the
            # state with all earlier fees, the rest runs in parallel again.
            before = cut(groups_of(live), lambda i: i < split)
            if before:
                live, _ = self.clean(batch, before, state)
                assert self.rounds == 0, "the part before a split conflicts"
                state = self.commit(live, state, receipts)
            result = sequential([batch[1][split]], state)
            if result[0] == "refused":
                return "refused", split
            receipts[split], state = result[1][0], result[2]
            groups = cut(groups, lambda i: i > split)
        return "committed", tuple(receipts[i] for i in sorted(receipts)), state

    def commit(self, live, base, receipts):
        state = list(base)
        for members, (records, lane_receipts, _, _) in live:
            for loc, (flags, value) in enumerate(records):
                if flags & WRITE:
                    state[loc] = value
                elif flags & ADD:
                    state[loc] += value
            for index, receipt in zip(members, lane_receipts):
                receipts[index] = receipt
                if receipt[0] != INVALID:
                    state[C] += FEE
        return tuple(state)


def groups_of(live):
    return [members for members, _ in live]


def cut(groups, keep):
    parts = [tuple(i for i in g if keep(i)) for g in groups]
    return [g for g in parts if g]


def find(root, k):
    while root[k] != k:
        root[k] = root[root[k]]
        k = root[k]
    return k


def groupings(count):
    """All partitions of 0 .. count - 1 into groups that keep the block order."""
    def grow(index, groups):
        if index == count:
            yield [tuple(g) for g in groups]
            return
        for g in groups:
            g.append(index)
            yield from grow(index + 1, groups)
            g.pop()
        groups.append([index])
        yield from grow(index + 1, groups)
        groups.pop()
    yield from grow(0, [])
