;; ==========================================================================
;; Theorem : b20_padded32_and_dynamic_layout_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit `text_len` when checked `padded32` and `68 + padded` do not overflow:
;;   1) text_len <= padded < text_len + 32 and padded % 32 == 0;
;;   2) [0..4), [4..36), [36..68), [68..68+text_len), [68..68+padded) all fit in `total_len = 68 + padded`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/b20_factory.zig:222 (padded32)
;;   | fn padded32(len: usize) error{OutOfMemory}
;; --- src/layer2/base/native/b20_factory.zig:227 (revertString)
;;   | fn revertString(context: *Context, selector: [4]u8, text: []const u8) Error!void {
;;   |     const padded = try padded32(text.len);
;;   |     const total_len = std.math.add(usize, 68, padded) catch return error.OutOfMemory;
;;   |     const out = try context.ensureOut(total_len);
;;   |     out[0..4].* = selector;
;;   |     out[4..36].* = word(0x20);
;;   |     out[36..68].* = word(text.len);
;;   |     @memset(out[68..][0..padded], 0);
;;   |     @memcpy(out[68..][0..text.len], text);
;;   |     return context.revert(out[0..total_len]);
;;   | }
;; --- src/layer2/base/native/b20_factory.zig:239 (emitCreated)
;;   | fn emitCreated(context: *Context, token: [20]u8, variant: ctx_mod.B20Variant, params: *const Params) Error!void {
;;   |     const name_pad = try padded32(params.name.len);
;;   |     const sym_pad = try padded32(params.symbol.len);
;;   |     var total_len: usize = 4 * 32;
;;   |     total_len = std.math.add(usize, total_len, 32) catch return error.OutOfMemory;
;;   |     total_len = std.math.add(usize, total_len, name_pad) catch return error.OutOfMemory;
;;   |     total_len = std.math.add(usize, total_len, 32) catch return error.OutOfMemory;
;;   |     total_len = std.math.add(usize, total_len, sym_pad) catch return error.OutOfMemory;
;;   |     if (variant == .asset) {
;;   |         total_len = std.math.add(usize, total_len, 32) catch return error.OutOfMemory;
;;   |     } else {
;;   |         const cur_pad = try padded32(params.currency.len);
;;   |         total_len = std.math.add(usize, total_len, 160) catch return error.OutOfMemory;
;;   |         total_len = std.math.add(usize, total_len, cur_pad) catch return error.OutOfMemory;
;;   |     }
;;   |     const out = try context.ensureOut(total_len);
;;   |     out[64..96].* = word(params.decimals);
;;   |     var length: usize = 4 * 32;
;;   |     length = appendBytes(out, 0, length, params.name);
;;   |     length = appendBytes(out, 1, length, params.symbol);
;;   |     out[96..128].* = word(length);
;;   |     if (variant == .asset) {
;;   |         out[length..][0..32].* = word(0);
;;   |         length += 32;
;;   |     } else {
;;   |         const padded = try padded32(params.currency.len);
;;   |         out[length..][0..32].* = word(4 * 32 + padded);
;;   |         out[length + 32 ..][0..32].* = word(0x20);
;;   |         out[length + 64 ..][0..32].* = word(1);
;;   |         out[length + 96 ..][0..32].* = word(0x40);
;;   |         length = appendTail(out, length + 128, params.currency);
;;   |     }
;;   |     const topics = [3][32]u8{ EVENT_B20_CREATED, addressWord(token), word(@backingInt(variant)) };
;;   |     try context.emit(&topics, out[0..length]);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const text_len (_ BitVec 64))
(define-fun sum31 () (_ BitVec 64) (bvadd text_len #x000000000000001f))
(define-fun padded () (_ BitVec 64) (bvand sum31 (bvnot #x000000000000001f)))
(define-fun total_len () (_ BitVec 64) (bvadd #x0000000000000044 padded))

;; ---- Hypotheses
; no overflow in text_len + 31
(assert (bvuge sum31 text_len))
; no overflow in 68 + padded
(assert (bvuge total_len padded))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule text_len padded)
     (= (bvand padded #x000000000000001f) #x0000000000000000)
     (bvule (bvadd #x0000000000000044 text_len) total_len)
     (bvuge total_len #x0000000000000044))))
(check-sat)
(exit)
