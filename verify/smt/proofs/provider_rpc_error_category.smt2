;; ==========================================================================
;; Theorem : provider_rpc_error_category
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Every signed i32 RPC error code selects exactly its specified public category.
;; Notes   :
;;   The model translates the pinned switch into a three-bit category index.
;;   The request warning must format only that category. The model assumes a decoded
;;   i32 and does not model HTTP framing, JSON decoding or the host log sink.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/provider/provider.zig:466 (rpcErrorCategory)
;;   | fn rpcErrorCategory(code: i32) RpcErrorCategory {
;;   |     return switch (code) {
;;   |         -32700 => .parse_error,
;;   |         -32600 => .invalid_request,
;;   |         -32601 => .method_not_found,
;;   |         -32602 => .invalid_params,
;;   |         -32603 => .internal_error,
;;   |         -32099...-32000 => .server_error,
;;   |         else => .other,
;;   |     };
;;   | }
;; --- src/provider/provider.zig:64 (request)
;;   |     pub fn request(self: *Provider, method: []const u8, params: ?std.json.Value) ProviderError![]const u8 {
;;   |         if (method.len == 0) return ProviderError.InvalidResponse;
;;   | 
;;   |         const payload = JsonRpcRequest{
;;   |             .jsonrpc = "2.0",
;;   |             .method = method,
;;   |             .params = params,
;;   |             .id = 1,
;;   |         };
;;   | 
;;   |         const body = try std.json.Stringify.valueAlloc(self.allocator, payload, .{});
;;   |         defer self.allocator.free(body);
;;   | 
;;   |         var response_body = BoundedAllocatingWriter.init(self.allocator, max_response_bytes);
;;   |         defer response_body.deinit();
;;   | 
;;   |         const status = http_simple.post(&self.client, self.url, body, &response_body.writer, .{
;;   |             .headers = .{ .content_type = .{ .override = "application/json" } },
;;   |             .extra_headers = &.{.{ .name = "Accept", .value = "application/json" }},
;;   |         }) catch |err| {
;;   |             if (response_body.oom) return error.OutOfMemory;
;;   |             if (response_body.exceeded) return error.InvalidResponse;
;;   |             return switch (err) {
;;   |                 error.OutOfMemory => error.OutOfMemory,
;;   |                 else => {
;;   |                     std.log.debug("JSON-RPC transport error: {t}", .{err});
;;   |                     return error.JsonRpcError;
;;   |                 },
;;   |             };
;;   |         };
;;   |         response_body.writer.flush() catch {
;;   |             return if (response_body.oom) error.OutOfMemory else error.InvalidResponse;
;;   |         };
;;   |         if (status.class() != .success) return error.InvalidResponse;
;;   |         const responseBody = response_body.written();
;;   |         if (responseBody.len > max_response_bytes) return error.InvalidResponse;
;;   | 
;;   |         // Nodes add members, such as the `data` of a revert error, that this client does not read.
;;   |         const parsed = std.json.parseFromSlice(JsonRpcResponse, self.allocator, responseBody, .{
;;   |             .ignore_unknown_fields = true,
;;   |         }) catch |err| {
;;   |             return switch (err) {
;;   |                 error.OutOfMemory => error.OutOfMemory,
;;   |                 else => error.InvalidResponse,
;;   |             };
;;   |         };
;;   |         defer parsed.deinit();
;;   | 
;;   |         if (parsed.value.@"error") |err| {
;;   |             // Nodes can echo request data in messages and supply arbitrary error codes.
;;   |             std.log.warn("JSON-RPC error category={t}", .{rpcErrorCategory(err.code)});
;;   |             return error.JsonRpcError;
;;   |         }
;;   | 
;;   |         if (parsed.value.result) |result| {
;;   |             // The result as JSON text, exactly as a caller would read it off the wire.
;;   |             return try std.json.Stringify.valueAlloc(self.allocator, result, .{});
;;   |         }
;;   | 
;;   |         return error.NoResult;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const code (_ BitVec 32))
(define-fun category () (_ BitVec 3) (ite (= code #xffff8044) #b000 (ite (= code #xffff80a8) #b001 (ite (= code #xffff80a7) #b010 (ite (= code #xffff80a6) #b011 (ite (= code #xffff80a5) #b100 (ite (and (bvsge code #xffff829d) (bvsle code #xffff8300)) #b101 #b110)))))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= (= category #b000) (= code #xffff8044))
    (= (= category #b001) (= code #xffff80a8))
    (= (= category #b010) (= code #xffff80a7))
    (= (= category #b011) (= code #xffff80a6))
    (= (= category #b100) (= code #xffff80a5))
    (= (= category #b101) (bvult (bvsub code #xffff829d) #x00000064))
    (= (= category #b110) (not (or (= code #xffff8044) (= code #xffff80a8) (= code #xffff80a7) (= code #xffff80a6) (= code #xffff80a5) (bvult (bvsub code #xffff829d) #x00000064)))))))
(check-sat)
(exit)
