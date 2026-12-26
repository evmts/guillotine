"""A tiny state, small transactions, and two ways to run them.

`Plain` is the oracle: one transaction after the other on the real state, a rollback restores a
copy. `Lane` follows shaders/state.h: an overlay over an immutable base state with observed
flags, sticky written flags, blind credits and a journal. Both offer the same five operations, so
one program runs on both.

Locations 0 and 1 are storage slots (0 means the key is absent), 2 is the balance of an ordinary
account, 3 is the balance of the coinbase.
"""

A, B, X, C = 0, 1, 2, 3
SIZE = 4
ACCOUNTS = (X, C)

OK, REVERT, INVALID, UNSUPPORTED = "ok", "revert", "invalid", "unsupported"

# Flags of an Access record.
OBS, WRITE, ADD = 1, 2, 4


class Plain:
    """Sequential execution on the real state."""

    def __init__(self, state):
        self.state = list(state)

    def get(self, loc):
        return self.state[loc]

    def put(self, loc, value):
        self.state[loc] = value

    def pay(self, loc, amount):
        self.state[loc] += amount

    def mark(self):
        return list(self.state)

    def revert(self, mark):
        self.state = mark


class Lane:
    """The overlay of one group. `bugs` switches single rules off, see check.py."""

    def __init__(self, base, bugs=frozenset()):
        self.base = base
        self.bugs = bugs
        # Observed locations hold a value, the others the sum of their blind credits.
        self.value = [0] * SIZE
        self.start = [0] * SIZE  # the same at the start of the current transaction
        self.flags = [0] * SIZE
        self.journal = []
        self.tx_seen = set()  # locations that the current transaction observed

    def observe(self, loc):
        self.tx_seen.add(loc)
        if self.flags[loc] & OBS:
            return
        if self.start[loc] and "merge_forgets" not in self.bugs:
            self.flags[loc] |= WRITE  # an earlier transaction credited this account
        self.flags[loc] |= OBS
        self.journal.append(("seen", loc, 0))
        self.value[loc] += self.base[loc]
        self.start[loc] += self.base[loc]

    def get(self, loc):
        self.observe(loc)
        return self.value[loc]

    def put(self, loc, value):
        self.observe(loc)
        self.journal.append(("set", loc, self.value[loc]))
        self.value[loc] = value

    def pay(self, loc, amount):
        if "restore_sum" in self.bugs:
            self.journal.append(("set", loc, self.value[loc]))
        else:
            self.journal.append(("add", loc, amount))
        self.value[loc] += amount

    def mark(self):
        return len(self.journal)

    def revert(self, mark):
        while len(self.journal) > mark:
            what, loc, word = self.journal.pop()
            if what == "set":
                self.value[loc] = word
            elif what == "add":
                self.value[loc] -= word
            elif "revert_unsees" in self.bugs:
                self.flags[loc] &= ~OBS
                self.value[loc] -= self.base[loc]
                self.start[loc] -= self.base[loc]

    def begin(self):
        self.journal.clear()
        self.tx_seen = set()
        self.start = list(self.value)

    def end(self):
        """Written flags are decided once per transaction, against its own start."""
        if "final_value" in self.bugs:
            return
        for loc in range(SIZE):
            if self.flags[loc] & OBS and self.value[loc] != self.start[loc]:
                self.flags[loc] |= WRITE

    def records(self):
        """One (flags, value) per location, (0, 0) where the group left no record."""
        out = []
        for loc in range(SIZE):
            flags, value = self.flags[loc], self.value[loc]
            if not flags & OBS:
                out.append((ADD, value) if value else (0, 0))
                continue
            if "final_value" in self.bugs and value != self.base[loc]:
                flags |= WRITE
            out.append((flags, value))
        return tuple(out)


def run_lane(programs, base, bugs=frozenset()):
    """Runs a group. Returns its records, the receipts, the position of an unsupported
    transaction (None without one) and per transaction whether it observed the coinbase."""
    lane = Lane(base, bugs)
    receipts, coinbase, stop = [], [], None
    for at, program in enumerate(programs):
        lane.begin()
        receipt = program(lane)
        receipts.append(receipt)
        coinbase.append(C in lane.tx_seen)
        if receipt[0] == UNSUPPORTED:
            lane.revert(0)
            stop = at
            break
        lane.end()
    return lane.records(), tuple(receipts), stop, tuple(coinbase)


# ------------------------------------------------------------------------------- programs
def read(loc):
    return lambda v: (OK, v.get(loc))


def write(loc, value):
    """SSTORE: the gas depends on the old value."""
    def run(v):
        old = v.get(loc)
        v.put(loc, value)
        return OK, old == value
    return run


def flip(loc):
    def run(v):
        v.put(loc, 1 - v.get(loc))
        return (OK,)
    return run


def copy(src, dst):
    def run(v):
        value = v.get(src)
        v.get(dst)
        v.put(dst, value)
        return (OK,)
    return run


def write_if(src, dst):
    def run(v):
        if v.get(src):
            v.put(dst, 1)
        return (OK,)
    return run


def net_zero(loc):
    """Changes a slot and restores it inside one transaction."""
    def run(v):
        old = v.get(loc)
        v.put(loc, 1 - old)
        v.put(loc, old)
        return (OK,)
    return run


def reverted_write(loc):
    def run(v):
        mark = v.mark()
        v.put(loc, 1)
        v.revert(mark)
        return (REVERT,)
    return run


def reverted_read(src, dst):
    """An inner frame reads and writes, fails, and its result still reaches the receipt."""
    def run(v):
        mark = v.mark()
        value = v.get(src)
        v.put(dst, 1)
        v.revert(mark)
        return OK, value
    return run


def write_or_revert(loc, guard):
    def run(v):
        mark = v.mark()
        v.put(loc, 1)
        if v.get(guard):
            v.revert(mark)
            return (REVERT,)
        return (OK,)
    return run


def nonce(loc, expected):
    """Validation of a nonce: a wrong value makes the transaction invalid, it changes nothing."""
    def run(v):
        if v.get(loc) != expected:
            return (INVALID,)
        v.put(loc, 1 - expected)
        return (OK,)
    return run


def unsupported_if(loc, value):
    return lambda v: (UNSUPPORTED,) if v.get(loc) == value else (OK,)


def unsupported_after_write(loc, guard):
    def run(v):
        v.put(loc, 1)
        return (UNSUPPORTED,) if not v.get(guard) else (OK,)
    return run


def pay(loc, amount):
    def run(v):
        v.pay(loc, amount)
        return (OK,)
    return run


def debit(loc, amount):
    def run(v):
        have = v.get(loc)
        if have < amount:
            return (REVERT,)
        v.put(loc, have - amount)
        return (OK,)
    return run


def pay_read(loc):
    def run(v):
        v.pay(loc, 1)
        return OK, v.get(loc)
    return run


def pay_read_revert(loc):
    """The account turns from a blind sum into an observed value inside a frame that fails."""
    def run(v):
        mark = v.mark()
        v.pay(loc, 1)
        value = v.get(loc)
        v.revert(mark)
        return OK, value, v.get(loc)
    return run


def pay_revert(loc):
    def run(v):
        mark = v.mark()
        v.pay(loc, 1)
        v.revert(mark)
        return (REVERT,)
    return run


def pay_debit(loc):
    def run(v):
        v.pay(loc, 1)
        v.put(loc, v.get(loc) - 1)
        return (OK,)
    return run


def pay_if(guard, loc):
    def run(v):
        if v.get(guard):
            v.pay(loc, 1)
        return (OK,)
    return run


def write_if_rich(loc, least, dst):
    def run(v):
        if v.get(loc) >= least:
            v.put(dst, 1)
        return (OK,)
    return run


def drain(loc):
    def run(v):
        value = v.get(loc)
        v.put(loc, 0)
        return OK, value
    return run


PROGRAMS = {
    "a?": read(A), "b?": read(B), "a=1": write(A, 1), "a=0": write(A, 0), "b=1": write(B, 1),
    "b=0": write(B, 0), "a=!a": flip(A), "b=a": copy(A, B), "a=b": copy(B, A),
    "if a b=1": write_if(A, B), "if b a=1": write_if(B, A), "a=1;a=old": net_zero(A),
    "[a=1]revert": reverted_write(A), "[b?;a=1]revert": reverted_read(B, A),
    "a=1|revert if b": write_or_revert(A, B), "nonce a 0": nonce(A, 0), "nonce a 1": nonce(A, 1),
    "unsupported if !b": unsupported_if(B, 0), "unsupported if a": unsupported_if(A, 1),
    "a=1;unsupported if !b": unsupported_after_write(A, B),
    "x+1": pay(X, 1), "x+2": pay(X, 2), "x?": read(X), "x-1": debit(X, 1), "x+1;x?": pay_read(X),
    "[x+1;x?]revert": pay_read_revert(X), "[x+1]revert": pay_revert(X), "x+1;x-1": pay_debit(X),
    "if a x+1": pay_if(A, X), "if x a=1": write_if_rich(X, 1, A), "x=0": drain(X),
    "coinbase?": read(C), "coinbase+1": pay(C, 1), "if coinbase>1 a=1": write_if_rich(C, 2, A),
}
