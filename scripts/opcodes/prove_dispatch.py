"""Dispatch slot reuse, eviction filters and serialized calls on an SDK handle."""

from prove_paths import required
from prove_words import prove, source


def slots(engine):
    ops = source("core/verified_ops.zig")
    required(engine, "pub const word_count = (max_entries + 63) / 64;")
    required(engine, "if (verified_ops.slotBitmapLowest(word)) |bit| return index * 64 + bit;")
    required(ops, "return @as(u64, 1) << @as(u6, @truncate(slot));")
    required(ops, "return word & ~slotBitmapMask(slot);")
    required(ops, "return word | slotBitmapMask(slot);")
    # x occupancy word, y updated slot, z observed slot of the same word.
    # Only the low six bits select a bit in the word.
    prove("dispatch slot update preserves other slots", """
        (let ((before ((_ extract 63 0) x))
              (i ((_ zero_extend 58) ((_ extract 5 0) y)))
              (j ((_ zero_extend 58) ((_ extract 5 0) z))))
          (let ((mask (bvshl (_ bv1 64) i)) (probe (bvshl (_ bv1 64) j)))
            (let ((taken (bvand before (bvnot mask))) (free (bvor before mask)))
              (and (= (bvand taken mask) (_ bv0 64)) (= (bvand free mask) mask)
                   (=> (distinct i j)
                       (and (= (bvand taken probe) (bvand before probe))
                            (= (bvand free probe) (bvand before probe))))))))""")
    # x capacity, y word index and z bit. A nonzero bit allowed by a
    # partial final word cannot point at a non-existent slot.
    required(ops, "if (slot_count <= first) return 0; const in_word = slot_count - first; "
                  "if (in_word >= 64) return ~@as(u64, 0);")
    required(ops, "return (@as(u64, 1) << @as(u6, @intCast(in_word))) - 1;")
    domain = "(and (<= 0 x) (<= x 65535) (<= 0 y) (<= 0 z) (< z 64))"
    prove("dispatch final word coverage", """
        (let ((remaining (- x (* 64 y))))
          (= (< (+ (* 64 y) z) x)
             (and (< y (div (+ x 63) 64)) (> remaining 0)
                  (or (>= remaining 64) (< z remaining)))))""", domain, integer=True)
    prove("dropping partial dispatch word", """
        (=> (< (+ (* 64 y) z) x) (< y (div x 64)))""", domain, negative=True, integer=True)


def pins(engine):
    eviction = engine.split("fn evictOne(self: *DispatchCache)", 1)[1].split("fn freeSlot", 1)[0]
    if eviction.count("if (entry.pins != 0) continue;") != 2:
        raise ValueError("check probe and sweep pin guards")
    required(engine, "if (entry.code_len != code_len) return null; entry.pins += 1;")
    required(engine, "if (std.mem.eql(u8, &entry.hash, &hash) and entry.code_len == code.bytes.len) "
                     "{ entry.pins += 1;")
    required(engine, "defer if (cached) |entry| self.activeDispatch().release(entry);")
    required(engine, "entry.pins -= 1; if (entry.pins == 0 and entry.slot == null)")
    # x pins before entry. y additional child entries acquired, z of
    # these already released. The outer pin survives any valid prefix.
    domain = "(and (<= 0 x) (<= 0 z) (<= z y) (<= (+ x y) 2047))"
    prove("parent remains pinned through every child prefix", """
        (let ((pins (- (+ x 1 y) z)))
          (and (> pins 0) (< pins 4294967296)
               (=> (= y z) (= (- pins 1) x))))""", domain, integer=True)
    prove("releasing the caller pin early", "(> (- (+ x y) z) 0)", domain, negative=True, integer=True)


def calls(api):
    required(api, "found.borrows += 1; break :blk found; }; std.Io.Threaded.mutexLockUncancelable(&box.use);")
    required(api, "std.Io.Threaded.mutexUnlock(&box.use); const last = blk: { lockRegistry();")
    required(api, "box.borrows -= 1; break :blk box.retired and box.borrows == 0;")
    # A committed increment occupies an exclusive call interval. x, y
    # are different positions in that serial order, z the initial counter.
    # Restrict the entire run to nonwrapping increments.
    prove("serialized increments have distinct results", """
        (and (< (+ z x 1) (+ z y 1)) (<= (+ z y 1) (+ z 256)))""",
          f"(and (<= 0 x) (< x y) (< y 256) (<= 0 z) (< (+ z 256) {1<<256}))", integer=True)


if __name__ == "__main__":
    evm = source("evm.zig")
    slots(evm)
    pins(evm)
    calls(source("evm_c_api.zig"))
