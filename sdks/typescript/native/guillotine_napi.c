/*
 * Zero-node-gyp Node-API (N-API v8) wrapper over Guillotine's C ABI (guillotine.h).
 * Built directly by `zig build napi` into a standalone `guillotine.node` dynamic addon
 * loadable from Node.js (>=20), Bun (>=1.1), and Deno without Python or node-gyp.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "guillotine.h"
#include "node_api_subset.h"

_Static_assert(sizeof(BlockInfoFFI) == 104, "BlockInfoFFI ABI size mismatch");
_Static_assert(sizeof(CallParams) == 136, "CallParams ABI size mismatch");
_Static_assert(sizeof(TxParamsFFI) == 232, "TxParamsFFI ABI size mismatch");
_Static_assert(sizeof(GuillotineExecutionOptions) == 24, "GuillotineExecutionOptions ABI size mismatch");
_Static_assert(sizeof(GuillotineJitStats) == 32, "GuillotineJitStats ABI size mismatch");
_Static_assert(sizeof(GuillotineBlockTx) == 288, "GuillotineBlockTx ABI size mismatch");

static void throw_type_error_if_none(napi_env env, const char* code, const char* msg) {
  bool pending = false;
  if (napi_is_exception_pending(env, &pending) == napi_ok && pending) return;
  napi_throw_type_error(env, code, msg);
}

static bool get_bytes(napi_env env, napi_value val, const uint8_t** ptr_out, size_t* len_out) {
  bool is_ta = false;
  if (napi_is_typedarray(env, val, &is_ta) == napi_ok && is_ta) {
    napi_typedarray_type ta_type;
    size_t length = 0;
    void* data = NULL;
    if (napi_get_typedarray_info(env, val, &ta_type, &length, &data, NULL, NULL) != napi_ok) {
      return false;
    }
    if (ta_type != napi_uint8_array && ta_type != napi_uint8_clamped_array) {
      return false;
    }
    *ptr_out = (const uint8_t*)data;
    *len_out = length;
    return true;
  }
  bool is_buf = false;
  if (napi_is_buffer(env, val, &is_buf) == napi_ok && is_buf) {
    void* data = NULL;
    size_t length = 0;
    if (napi_get_buffer_info(env, val, &data, &length) != napi_ok) return false;
    *ptr_out = (const uint8_t*)data;
    *len_out = length;
    return true;
  }
  return false;
}

static bool get_bytes_or_throw(napi_env env, napi_value val, const uint8_t** ptr_out, size_t* len_out) {
  if (!get_bytes(env, val, ptr_out, len_out)) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "Expected Uint8Array or Buffer");
    return false;
  }
  return true;
}

static bool get_fixed_bytes(napi_env env, napi_value val, uint8_t* dst, size_t expected) {
  const uint8_t* src = NULL;
  size_t len = 0;
  if (!get_bytes(env, val, &src, &len) || len != expected) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "Expected Uint8Array with exact byte length");
    return false;
  }
  memcpy(dst, src, expected);
  return true;
}

static bool get_u8(napi_env env, napi_value val, uint8_t* out, const char* err_msg) {
  double d = 0.0;
  if (napi_get_value_double(env, val, &d) != napi_ok) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", err_msg);
    return false;
  }
  if (!(d >= 0.0 && d <= 255.0) || (double)(uint8_t)d != d) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", err_msg);
    return false;
  }
  *out = (uint8_t)d;
  return true;
}

static bool get_u64(napi_env env, napi_value val, uint64_t* out) {
  napi_valuetype t;
  if (napi_typeof(env, val, &t) != napi_ok) return false;
  if (t == napi_bigint) {
    bool lossless = false;
    if (napi_get_value_bigint_uint64(env, val, out, &lossless) != napi_ok || !lossless) {
      throw_type_error_if_none(env, "ERR_INVALID_ARG", "BigInt out of uint64 range");
      return false;
    }
    return true;
  }
  if (t == napi_number) {
    double d = 0.0;
    if (napi_get_value_double(env, val, &d) != napi_ok) return false;
    if (!(d >= 0.0 && d <= 4294967295.0) || (double)(uint32_t)d != d) {
      throw_type_error_if_none(env, "ERR_INVALID_ARG", "Number out of uint32 range");
      return false;
    }
    *out = (uint64_t)(uint32_t)d;
    return true;
  }
  throw_type_error_if_none(env, "ERR_INVALID_ARG", "Expected BigInt or uint32");
  return false;
}

static bool get_handle(napi_env env, napi_value val, EvmHandle** out) {
  uint64_t token = 0;
  if (!get_u64(env, val, &token)) return false;
  *out = (EvmHandle*)(uintptr_t)token;
  return true;
}

static bool read_le_u64(const uint8_t* p, uint64_t* out) {
  uint64_t v = 0;
  for (int i = 7; i >= 0; i--) {
    v = (v << 8) | (uint64_t)p[i];
  }
  *out = v;
  return true;
}

static bool unpack_block_info(napi_env env, napi_value val, BlockInfoFFI* out) {
  const uint8_t* buf = NULL;
  size_t len = 0;
  if (!get_bytes(env, val, &buf, &len) || len < 104) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "Expected 104-byte BlockInfoFFI buffer");
    return false;
  }
  memset(out, 0, sizeof(*out));
  read_le_u64(buf + 0, &out->number);
  read_le_u64(buf + 8, &out->timestamp);
  read_le_u64(buf + 16, &out->gas_limit);
  memcpy(out->coinbase, buf + 24, 20);
  read_le_u64(buf + 48, &out->base_fee);
  read_le_u64(buf + 56, &out->chain_id);
  read_le_u64(buf + 64, &out->difficulty);
  memcpy(out->prev_randao, buf + 72, 32);
  return true;
}

static napi_value js_null(napi_env env) {
  napi_value n = NULL;
  if (napi_get_null(env, &n) != napi_ok) return NULL;
  return n;
}

static napi_value make_buffer(napi_env env, const uint8_t* data, size_t len) {
  napi_value buf = NULL;
  void* dst = NULL;
  if (napi_create_buffer_copy(env, len, len > 0 ? (const void*)data : (const void*)"", &dst, &buf) != napi_ok) {
    return NULL;
  }
  return buf;
}

static bool set_prop(napi_env env, napi_value obj, const char* name, napi_value val) {
  return val != NULL && napi_set_named_property(env, obj, name, val) == napi_ok;
}

static bool set_elem(napi_env env, napi_value arr, uint32_t idx, napi_value val) {
  return val != NULL && napi_set_element(env, arr, idx, val) == napi_ok;
}

static napi_value convert_logs(napi_env env, const LogEntry* logs, size_t logs_len) {
  napi_value v_logs = NULL;
  if (napi_create_array_with_length(env, logs_len, &v_logs) != napi_ok) return NULL;
  for (size_t i = 0; i < logs_len; i++) {
    napi_value log_obj = NULL;
    if (napi_create_object(env, &log_obj) != napi_ok) return NULL;
    if (!set_prop(env, log_obj, "address", make_buffer(env, logs[i].address, 20))) return NULL;
    napi_value v_topics = NULL;
    if (napi_create_array_with_length(env, logs[i].topics_len, &v_topics) != napi_ok) return NULL;
    for (size_t t = 0; t < logs[i].topics_len; t++) {
      if (!set_elem(env, v_topics, (uint32_t)t, make_buffer(env, logs[i].topics[t], 32))) return NULL;
    }
    if (!set_prop(env, log_obj, "topics", v_topics)) return NULL;
    if (!set_prop(env, log_obj, "data", make_buffer(env, logs[i].data, logs[i].data_len))) return NULL;
    if (!set_elem(env, v_logs, (uint32_t)i, log_obj)) return NULL;
  }
  return v_logs;
}

static napi_value convert_result(napi_env env, const EvmResult* r) {
  napi_value obj = NULL;
  if (napi_create_object(env, &obj) != napi_ok) return NULL;

  napi_value v_success = NULL, v_gas = NULL;
  if (napi_get_boolean(env, r->success, &v_success) != napi_ok) return NULL;
  if (napi_create_bigint_uint64(env, r->gas_left, &v_gas) != napi_ok) return NULL;
  if (!set_prop(env, obj, "success", v_success)) return NULL;
  if (!set_prop(env, obj, "gasLeft", v_gas)) return NULL;
  if (!set_prop(env, obj, "output", make_buffer(env, r->output, r->output_len))) return NULL;

  napi_value v_err = NULL;
  if (!r->success && r->error_message != NULL && r->error_message[0] != '\0') {
    if (napi_create_string_utf8(env, r->error_message, NAPI_AUTO_LENGTH, &v_err) != napi_ok) return NULL;
  } else {
    v_err = js_null(env);
  }
  if (!set_prop(env, obj, "errorMessage", v_err)) return NULL;
  if (!set_prop(env, obj, "logs", convert_logs(env, r->logs, r->logs_len))) return NULL;

  napi_value v_sd = NULL;
  if (napi_create_array_with_length(env, r->selfdestructs_len, &v_sd) != napi_ok) return NULL;
  for (size_t i = 0; i < r->selfdestructs_len; i++) {
    napi_value sd_obj = NULL;
    if (napi_create_object(env, &sd_obj) != napi_ok) return NULL;
    if (!set_prop(env, sd_obj, "contract", make_buffer(env, r->selfdestructs[i].contract, 20))) return NULL;
    if (!set_prop(env, sd_obj, "beneficiary", make_buffer(env, r->selfdestructs[i].beneficiary, 20))) return NULL;
    if (!set_elem(env, v_sd, (uint32_t)i, sd_obj)) return NULL;
  }
  if (!set_prop(env, obj, "selfdestructs", v_sd)) return NULL;

  napi_value v_addrs = NULL;
  if (napi_create_array_with_length(env, r->accessed_addresses_len, &v_addrs) != napi_ok) return NULL;
  for (size_t i = 0; i < r->accessed_addresses_len; i++) {
    if (!set_elem(env, v_addrs, (uint32_t)i, make_buffer(env, r->accessed_addresses[i], 20))) return NULL;
  }
  if (!set_prop(env, obj, "accessedAddresses", v_addrs)) return NULL;

  napi_value v_storage = NULL;
  if (napi_create_array_with_length(env, r->accessed_storage_len, &v_storage) != napi_ok) return NULL;
  for (size_t i = 0; i < r->accessed_storage_len; i++) {
    napi_value st_obj = NULL;
    if (napi_create_object(env, &st_obj) != napi_ok) return NULL;
    if (!set_prop(env, st_obj, "address", make_buffer(env, r->accessed_storage[i].address, 20))) return NULL;
    if (!set_prop(env, st_obj, "slot", make_buffer(env, r->accessed_storage[i].slot, 32))) return NULL;
    if (!set_elem(env, v_storage, (uint32_t)i, st_obj)) return NULL;
  }
  if (!set_prop(env, obj, "accessedStorage", v_storage)) return NULL;

  napi_value v_created = r->has_created_address ? make_buffer(env, r->created_address, 20) : js_null(env);
  if (!set_prop(env, obj, "createdAddress", v_created)) return NULL;

  napi_value v_trace = NULL;
  if (r->trace_json_len > 0 && r->trace_json != NULL) {
    if (napi_create_string_utf8(env, (const char*)r->trace_json, r->trace_json_len, &v_trace) != napi_ok) return NULL;
  } else {
    v_trace = js_null(env);
  }
  if (!set_prop(env, obj, "traceJson", v_trace)) return NULL;
  return obj;
}

static napi_value js_init(napi_env env, napi_callback_info info) {
  (void)info;
  guillotine_init();
  napi_value undef = NULL;
  if (napi_get_undefined(env, &undef) != napi_ok) return NULL;
  return undef;
}

static napi_value js_get_last_error(napi_env env, napi_callback_info info) {
  (void)info;
  const char* msg = guillotine_get_last_error();
  napi_value out = NULL;
  if (napi_create_string_utf8(env, msg ? msg : "", NAPI_AUTO_LENGTH, &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_create_evm(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc < 2) {
    throw_type_error_if_none(env, "ERR_ARGS", "createEvm(blockInfoBuf, configByte[, hardforkId]) requires 2+ args");
    return NULL;
  }
  BlockInfoFFI blk;
  if (!unpack_block_info(env, argv[0], &blk)) return NULL;
  uint8_t config_byte = 0;
  if (!get_u8(env, argv[1], &config_byte, "configByte must be an integer in 0..255")) return NULL;

  bool has_fork = false;
  uint8_t fork_id = 0;
  if (argc >= 3) {
    napi_valuetype t;
    if (napi_typeof(env, argv[2], &t) != napi_ok) return NULL;
    if (t != napi_undefined && t != napi_null) {
      if (t != napi_number || !get_u8(env, argv[2], &fork_id, "hardforkId must be an integer in 0..255")) {
        throw_type_error_if_none(env, "ERR_INVALID_ARG", "hardforkId must be an integer in 0..255");
        return NULL;
      }
      has_fork = true;
    }
  }
  EvmHandle* h = has_fork
    ? guillotine_evm_create_with_fork(&blk, fork_id)
    : guillotine_evm_create_with_config(&blk, config_byte);
  if (h == NULL) return js_null(env);
  napi_value out = NULL;
  if (napi_create_bigint_uint64(env, (uint64_t)(uintptr_t)h, &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_destroy_evm(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc >= 1) {
    EvmHandle* h = NULL;
    if (!get_handle(env, argv[0], &h)) return NULL;
    guillotine_evm_destroy(h);
  }
  napi_value undef = NULL;
  if (napi_get_undefined(env, &undef) != napi_ok) return NULL;
  return undef;
}

static napi_value js_set_block_info(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  BlockInfoFFI blk;
  if (argc < 2) {
    throw_type_error_if_none(env, "ERR_ARGS", "setBlockInfo requires 2 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !unpack_block_info(env, argv[1], &blk)) return NULL;
  napi_value out = NULL;
  if (napi_get_boolean(env, guillotine_set_block_info(h, &blk), &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_set_balance(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20], bal[32];
  if (argc < 3) {
    throw_type_error_if_none(env, "ERR_ARGS", "setBalance requires 3 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20) ||
      !get_fixed_bytes(env, argv[2], bal, 32)) return NULL;
  napi_value out = NULL;
  if (napi_get_boolean(env, guillotine_set_balance(h, addr, bal), &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_set_nonce(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20];
  uint64_t nonce = 0;
  if (argc < 3) {
    throw_type_error_if_none(env, "ERR_ARGS", "setNonce requires 3 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20) ||
      !get_u64(env, argv[2], &nonce)) return NULL;
  napi_value out = NULL;
  if (napi_get_boolean(env, guillotine_set_nonce(h, addr, nonce), &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_get_nonce(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20];
  if (argc < 2) {
    throw_type_error_if_none(env, "ERR_ARGS", "getNonce requires 2 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20)) return NULL;
  uint64_t nonce = 0;
  if (!guillotine_get_nonce(h, addr, &nonce)) return js_null(env);
  napi_value out = NULL;
  if (napi_create_bigint_uint64(env, nonce, &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_set_code(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20];
  const uint8_t* code = NULL;
  size_t code_len = 0;
  if (argc < 3) {
    throw_type_error_if_none(env, "ERR_ARGS", "setCode requires 3 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20) ||
      !get_bytes_or_throw(env, argv[2], &code, &code_len)) return NULL;
  napi_value out = NULL;
  if (napi_get_boolean(env, guillotine_set_code(h, addr, code_len > 0 ? code : NULL, code_len), &out) != napi_ok) {
    return NULL;
  }
  return out;
}

static napi_value js_set_storage(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20], key[32], val[32];
  if (argc < 4) {
    throw_type_error_if_none(env, "ERR_ARGS", "setStorage requires 4 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20) ||
      !get_fixed_bytes(env, argv[2], key, 32) || !get_fixed_bytes(env, argv[3], val, 32)) return NULL;
  napi_value out = NULL;
  if (napi_get_boolean(env, guillotine_set_storage(h, addr, key, val), &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_get_balance(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20], bal[32];
  if (argc < 2) {
    throw_type_error_if_none(env, "ERR_ARGS", "getBalance requires 2 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20)) return NULL;
  if (!guillotine_get_balance(h, addr, bal)) return js_null(env);
  return make_buffer(env, bal, 32);
}

static napi_value js_get_storage(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20], key[32], val[32];
  if (argc < 3) {
    throw_type_error_if_none(env, "ERR_ARGS", "getStorage requires 3 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20) ||
      !get_fixed_bytes(env, argv[2], key, 32)) return NULL;
  if (!guillotine_get_storage(h, addr, key, val)) return js_null(env);
  return make_buffer(env, val, 32);
}

static napi_value js_get_code(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  uint8_t addr[20];
  if (argc < 2) {
    throw_type_error_if_none(env, "ERR_ARGS", "getCode requires 2 arguments");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h) || !get_fixed_bytes(env, argv[1], addr, 20)) return NULL;
  uint8_t* code = NULL;
  size_t len = 0;
  if (!guillotine_get_code(h, addr, &code, &len)) return js_null(env);
  napi_value out = make_buffer(env, code, len);
  if (len > 0) guillotine_free_code(code, len);
  return out;
}

static napi_value run_call_impl(napi_env env, napi_callback_info info, bool is_simulate) {
  size_t argc = 8;
  napi_value argv[8];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc < 8) {
    throw_type_error_if_none(env, "ERR_ARGS", "call/simulate requires 8 arguments");
    return NULL;
  }
  EvmHandle* h = NULL;
  CallParams p;
  memset(&p, 0, sizeof(p));
  const uint8_t* input = NULL;
  size_t input_len = 0;
  uint8_t call_type = 0;
  if (!get_handle(env, argv[0], &h) ||
      !get_fixed_bytes(env, argv[1], p.caller, 20) ||
      !get_fixed_bytes(env, argv[2], p.to, 20) ||
      !get_fixed_bytes(env, argv[3], p.value, 32) ||
      !get_bytes_or_throw(env, argv[4], &input, &input_len) ||
      !get_u64(env, argv[5], &p.gas) ||
      !get_u8(env, argv[6], &call_type, "callType must be an integer in 0..255") ||
      !get_fixed_bytes(env, argv[7], p.salt, 32)) {
    return NULL;
  }
  p.input = input_len > 0 ? input : NULL;
  p.input_len = input_len;
  p.call_type = call_type;

  EvmResult* r = is_simulate ? guillotine_simulate(h, &p) : guillotine_call(h, &p);
  if (r == NULL) return js_null(env);
  napi_value js_res = convert_result(env, r);
  guillotine_free_result(r);
  return js_res;
}

static napi_value js_call(napi_env env, napi_callback_info info) {
  return run_call_impl(env, info, false);
}

static napi_value js_simulate(napi_env env, napi_callback_info info) {
  return run_call_impl(env, info, true);
}

static napi_value js_execute_tx(napi_env env, napi_callback_info info) {
  size_t argc = 14;
  napi_value argv[14];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc < 12) {
    throw_type_error_if_none(env, "ERR_ARGS", "executeTx requires 12 arguments");
    return NULL;
  }
  EvmHandle* h = NULL;
  TxParamsFFI tx;
  memset(&tx, 0, sizeof(tx));
  uint8_t tx_type = 0;
  if (!get_handle(env, argv[0], &h) ||
      !get_u8(env, argv[1], &tx_type, "txType must be between 0 and 4") ||
      !get_fixed_bytes(env, argv[2], tx.from, 20)) {
    return NULL;
  }
  if (tx_type > 4) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "txType must be between 0 and 4");
    return NULL;
  }
  tx.tx_type = tx_type;

  napi_valuetype to_t;
  if (napi_typeof(env, argv[3], &to_t) != napi_ok) return NULL;
  if (to_t != napi_null && to_t != napi_undefined) {
    if (!get_fixed_bytes(env, argv[3], tx.to, 20)) return NULL;
    tx.has_to = true;
  }
  napi_valuetype nonce_t;
  if (napi_typeof(env, argv[4], &nonce_t) != napi_ok) return NULL;
  if (nonce_t != napi_null && nonce_t != napi_undefined) {
    if (!get_u64(env, argv[4], &tx.nonce)) return NULL;
    tx.has_nonce = true;
  }
  if (!get_u64(env, argv[5], &tx.gas_limit) ||
      !get_fixed_bytes(env, argv[6], tx.value, 32) ||
      !get_fixed_bytes(env, argv[7], tx.gas_price, 32)) {
    return NULL;
  }
  napi_valuetype mf_t;
  if (napi_typeof(env, argv[8], &mf_t) != napi_ok) return NULL;
  if (mf_t != napi_null && mf_t != napi_undefined) {
    if (!get_fixed_bytes(env, argv[8], tx.max_fee_per_gas, 32)) return NULL;
    tx.has_max_fee = true;
  }
  const uint8_t* input = NULL;
  size_t input_len = 0;
  if (!get_fixed_bytes(env, argv[9], tx.max_priority_fee_per_gas, 32) ||
      !get_bytes_or_throw(env, argv[10], &input, &input_len)) {
    return NULL;
  }
  if (napi_get_value_bool(env, argv[11], &tx.disable_balance_check) != napi_ok) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "disableBalanceCheck must be a boolean");
    return NULL;
  }
  tx.input = input_len > 0 ? input : NULL;
  tx.input_len = input_len;

  GuillotineChainTxMeta meta;
  GuillotineChainTxMeta *metadata = NULL;
  if (argc > 12) {
    napi_valuetype type;
    if (napi_typeof(env, argv[12], &type) != napi_ok) return NULL;
    if (type != napi_undefined && type != napi_null) {
      if (!get_fixed_bytes(env, argv[12], (uint8_t*)&meta, sizeof(meta))) return NULL;
      meta.tx_envelope = NULL;
      meta.tx_envelope_len = 0;
      if (argc > 13) {
        napi_valuetype envelope_type;
        if (napi_typeof(env, argv[13], &envelope_type) != napi_ok) return NULL;
        if (envelope_type != napi_undefined && envelope_type != napi_null &&
            !get_bytes_or_throw(env, argv[13], &meta.tx_envelope, &meta.tx_envelope_len)) return NULL;
      }
      metadata = &meta;
    }
  }
  EvmResult* r = metadata ? guillotine_execute_chain_tx(h, &tx, metadata) : guillotine_execute_tx(h, &tx);
  if (r == NULL) return js_null(env);
  napi_value js_res = convert_result(env, r);
  guillotine_free_result(r);
  return js_res;
}

/* The JS side packs GuillotineExecutionOptions in its native little-endian layout. */
static napi_value js_default_execution_options(napi_env env, napi_callback_info info) {
  (void)info;
  GuillotineExecutionOptions options;
  memset(&options, 0, sizeof(options));
  guillotine_execution_options_default(&options);
  return make_buffer(env, (const uint8_t*)&options, sizeof(options));
}

static napi_value js_jit_supported(napi_env env, napi_callback_info info) {
  (void)info;
  napi_value out = NULL;
  if (napi_get_boolean(env, guillotine_jit_supported(), &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_create_evm_with_options(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc < 2) {
    throw_type_error_if_none(env, "ERR_ARGS", "createEvmWithOptions(blockInfoBuf, optionsBuf) requires 2 args");
    return NULL;
  }
  BlockInfoFFI blk;
  if (!unpack_block_info(env, argv[0], &blk)) return NULL;
  GuillotineExecutionOptions options;
  if (!get_fixed_bytes(env, argv[1], (uint8_t*)&options, sizeof(options))) return NULL;
  EvmHandle* h = guillotine_evm_create_with_options(&blk, &options);
  if (h == NULL) return js_null(env);
  napi_value out = NULL;
  if (napi_create_bigint_uint64(env, (uint64_t)(uintptr_t)h, &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_create_evm_for_chain(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value argv[3];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc < 3) {
    throw_type_error_if_none(env, "ERR_ARGS", "createEvmForChain requires block, chain, options");
    return NULL;
  }
  BlockInfoFFI block;
  uint64_t chain;
  GuillotineExecutionOptions options;
  if (!unpack_block_info(env, argv[0], &block) || !get_u64(env, argv[1], &chain) ||
      !get_fixed_bytes(env, argv[2], (uint8_t*)&options, sizeof(options))) return NULL;
  EvmHandle *handle = guillotine_evm_create_for_chain(&block, chain, &options);
  if (!handle) return js_null(env);
  napi_value out;
  if (napi_create_bigint_uint64(env, (uint64_t)(uintptr_t)handle, &out) != napi_ok) return NULL;
  return out;
}

_Static_assert(sizeof(GuillotineChainTxMeta) == 280, "Chain metadata ABI size mismatch");
_Static_assert(offsetof(GuillotineChainTxMeta, operator_fee_constant) == 192, "Chain operator offset mismatch");

static napi_value js_get_execution_options(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  if (argc < 1) {
    throw_type_error_if_none(env, "ERR_ARGS", "getExecutionOptions requires 1 argument");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h)) return NULL;
  GuillotineExecutionOptions options;
  memset(&options, 0, sizeof(options));
  options.struct_size = (uint32_t)sizeof(options);
  if (!guillotine_get_execution_options(h, &options)) return js_null(env);
  return make_buffer(env, (const uint8_t*)&options, sizeof(options));
}

static napi_value js_get_jit_stats(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  EvmHandle* h = NULL;
  if (argc < 1) {
    throw_type_error_if_none(env, "ERR_ARGS", "getJitStats requires 1 argument");
    return NULL;
  }
  if (!get_handle(env, argv[0], &h)) return NULL;
  GuillotineJitStats stats;
  memset(&stats, 0, sizeof(stats));
  if (!guillotine_get_jit_stats(h, &stats)) return js_null(env);
  return make_buffer(env, (const uint8_t*)&stats, sizeof(stats));
}

static napi_value convert_block_result(napi_env env, const GuillotineBlockResult* r) {
  napi_value obj = NULL;
  if (napi_create_object(env, &obj) != napi_ok) return NULL;
  napi_value v_results = NULL;
  if (napi_create_array_with_length(env, r->results_len, &v_results) != napi_ok) return NULL;
  for (size_t i = 0; i < r->results_len; i++) {
    const GuillotineBlockTxResult* tx = &r->results[i];
    napi_value tx_obj = NULL, v_success = NULL, v_used = NULL, v_left = NULL;
    if (napi_create_object(env, &tx_obj) != napi_ok) return NULL;
    if (napi_get_boolean(env, tx->success, &v_success) != napi_ok) return NULL;
    if (napi_create_bigint_uint64(env, tx->gas_used, &v_used) != napi_ok) return NULL;
    if (napi_create_bigint_uint64(env, tx->gas_left, &v_left) != napi_ok) return NULL;
    if (!set_prop(env, tx_obj, "success", v_success)) return NULL;
    if (!set_prop(env, tx_obj, "gasUsed", v_used)) return NULL;
    if (!set_prop(env, tx_obj, "gasLeft", v_left)) return NULL;
    if (!set_prop(env, tx_obj, "output", make_buffer(env, tx->output, tx->output_len))) return NULL;
    if (!set_prop(env, tx_obj, "logs", convert_logs(env, tx->logs, tx->logs_len))) return NULL;
    napi_value v_created = tx->has_created_address ? make_buffer(env, tx->created_address, 20) : js_null(env);
    if (!set_prop(env, tx_obj, "createdAddress", v_created)) return NULL;
    if (!set_elem(env, v_results, (uint32_t)i, tx_obj)) return NULL;
  }
  napi_value v_gas = NULL, v_threads = NULL, v_exec = NULL, v_reexec = NULL, v_valid = NULL;
  if (napi_create_bigint_uint64(env, r->gas_used, &v_gas) != napi_ok) return NULL;
  if (napi_create_uint32(env, r->threads, &v_threads) != napi_ok) return NULL;
  if (napi_create_bigint_uint64(env, r->executions, &v_exec) != napi_ok) return NULL;
  if (napi_create_bigint_uint64(env, r->reexecutions, &v_reexec) != napi_ok) return NULL;
  if (napi_create_bigint_uint64(env, r->validations, &v_valid) != napi_ok) return NULL;
  if (!set_prop(env, obj, "results", v_results)) return NULL;
  if (!set_prop(env, obj, "gasUsed", v_gas)) return NULL;
  if (!set_prop(env, obj, "threads", v_threads)) return NULL;
  if (!set_prop(env, obj, "executions", v_exec)) return NULL;
  if (!set_prop(env, obj, "reexecutions", v_reexec)) return NULL;
  if (!set_prop(env, obj, "validations", v_valid)) return NULL;
  return obj;
}

/* Point every transaction at its input bytes. Throws and returns false when
 * `inputs` is not an array of `count` Uint8Arrays. */
static bool attach_block_inputs(napi_env env, napi_value inputs, GuillotineBlockTx* txs, uint32_t count) {
  for (uint32_t i = 0; i < count; i++) {
    napi_value v_input = NULL;
    const uint8_t* input = NULL;
    size_t input_len = 0;
    if (napi_get_element(env, inputs, i, &v_input) != napi_ok || !get_bytes(env, v_input, &input, &input_len)) {
      throw_type_error_if_none(env, "ERR_INVALID_ARG", "inputs must be an array of Uint8Array");
      return false;
    }
    txs[i].params.input = input_len > 0 ? input : NULL;
    txs[i].params.input_len = input_len;
    /* Pointers cannot cross from JS: this binding carries no per-transaction lists. */
    txs[i].access_list = NULL;
    txs[i].access_list_len = 0;
    txs[i].blob_hashes = NULL;
    txs[i].blob_hashes_len = 0;
    txs[i].max_fee_per_blob_gas = NULL;
    txs[i].authorizations = NULL;
    txs[i].authorizations_len = 0;
  }
  return true;
}

/* executeBlockParallel(handle, records, inputs, threads). `records` holds one
 * native-layout GuillotineBlockTx per transaction with every pointer field zero;
 * `inputs[i]` is the calldata or init code of transaction i. JS runs one thread and
 * the call is synchronous, so the input buffers stay in place for its duration. */
static napi_value js_execute_block_parallel(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4];
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc < 4) {
    throw_type_error_if_none(env, "ERR_ARGS", "executeBlockParallel requires 4 arguments");
    return NULL;
  }
  EvmHandle* h = NULL;
  const uint8_t* records = NULL;
  size_t records_len = 0;
  uint32_t count = 0, threads = 0;
  if (!get_handle(env, argv[0], &h) || !get_bytes(env, argv[1], &records, &records_len) ||
      napi_get_array_length(env, argv[2], &count) != napi_ok ||
      napi_get_value_uint32(env, argv[3], &threads) != napi_ok) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "executeBlockParallel(handle, Uint8Array, Uint8Array[], uint32)");
    return NULL;
  }
  if (records_len != (size_t)count * sizeof(GuillotineBlockTx)) {
    throw_type_error_if_none(env, "ERR_INVALID_ARG", "records must hold one GuillotineBlockTx per input");
    return NULL;
  }
  /* malloc aligns for GuillotineBlockTx; a JS buffer may start at any byte. */
  GuillotineBlockTx* txs = NULL;
  if (count > 0) {
    txs = (GuillotineBlockTx*)malloc(records_len);
    if (txs == NULL) {
      napi_throw_error(env, "ERR_MEMORY", "Failed to allocate the block transaction array");
      return NULL;
    }
    memcpy(txs, records, records_len);
  }
  napi_value js_res = NULL;
  if (attach_block_inputs(env, argv[2], txs, count)) {
    GuillotineBlockResult* r = guillotine_execute_block_parallel(h, txs, count, threads);
    if (r == NULL) {
      js_res = js_null(env);
    } else {
      js_res = convert_block_result(env, r);
      guillotine_free_block_result(r);
    }
  }
  free(txs);
  return js_res;
}


_Static_assert(sizeof(GuillotineChainInfo) == 96, "GuillotineChainInfo ABI size mismatch");

static napi_value js_get_chain_id(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1], out;
  EvmHandle* handle;
  uint64_t id;
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc != 1) {
    throw_type_error_if_none(env, "ERR_ARGS", "getChainId requires a handle");
    return NULL;
  }
  if (!get_handle(env, argv[0], &handle)) return NULL;
  if (!guillotine_get_chain_id(handle, &id)) return js_null(env);
  if (napi_create_bigint_uint64(env, id, &out) != napi_ok) return NULL;
  return out;
}

static napi_value js_chain_count(napi_env env, napi_callback_info info) {
  (void)info;
  napi_value out;
  if (napi_create_bigint_uint64(env, (uint64_t)guillotine_chain_count(), &out) != napi_ok) return NULL;
  return out;
}

static napi_value chain_info_query(napi_env env, napi_callback_info info, bool indexed) {
  size_t argc = 1;
  napi_value argv[1];
  uint64_t id;
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc != 1) {
    throw_type_error_if_none(env, "ERR_ARGS", "chain info requires an ID or index");
    return NULL;
  }
  if (!get_u64(env, argv[0], &id)) return NULL;
  GuillotineChainInfo out;
  bool ok = indexed ? guillotine_chain_info_at((size_t)id, &out) : guillotine_chain_info(id, &out);
  return ok ? make_buffer(env, (const uint8_t*)&out, sizeof(out)) : js_null(env);
}

static napi_value js_chain_info(napi_env env, napi_callback_info info) {
  return chain_info_query(env, info, false);
}

static napi_value js_chain_info_at(napi_env env, napi_callback_info info) {
  return chain_info_query(env, info, true);
}

static napi_value js_chain_id_from_name(napi_env env, napi_callback_info info) {
  size_t argc = 1, len;
  napi_value argv[1], out;
  const uint8_t* bytes;
  uint64_t id;
  if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok) return NULL;
  if (argc != 1) {
    throw_type_error_if_none(env, "ERR_ARGS", "chainIdFromName requires name bytes");
    return NULL;
  }
  if (!get_bytes_or_throw(env, argv[0], &bytes, &len)) return NULL;
  if (!guillotine_chain_id_from_name((const char*)bytes, len, &id)) return js_null(env);
  if (napi_create_bigint_uint64(env, id, &out) != napi_ok) return NULL;
  return out;
}

NAPI_MODULE_EXPORT napi_value napi_register_module_v1(napi_env env, napi_value exports) {
  static const napi_property_descriptor props[] = {
    {"getChainId", NULL, js_get_chain_id, NULL, NULL, NULL, napi_default, NULL},
    {"chainCount", NULL, js_chain_count, NULL, NULL, NULL, napi_default, NULL},
    {"chainInfo", NULL, js_chain_info, NULL, NULL, NULL, napi_default, NULL},
    {"chainInfoAt", NULL, js_chain_info_at, NULL, NULL, NULL, napi_default, NULL},
    {"chainIdFromName", NULL, js_chain_id_from_name, NULL, NULL, NULL, napi_default, NULL},
    {"init", NULL, js_init, NULL, NULL, NULL, napi_default, NULL},
    {"getLastError", NULL, js_get_last_error, NULL, NULL, NULL, napi_default, NULL},
    {"createEvm", NULL, js_create_evm, NULL, NULL, NULL, napi_default, NULL},
    {"destroyEvm", NULL, js_destroy_evm, NULL, NULL, NULL, napi_default, NULL},
    {"setBlockInfo", NULL, js_set_block_info, NULL, NULL, NULL, napi_default, NULL},
    {"setBalance", NULL, js_set_balance, NULL, NULL, NULL, napi_default, NULL},
    {"setNonce", NULL, js_set_nonce, NULL, NULL, NULL, napi_default, NULL},
    {"getNonce", NULL, js_get_nonce, NULL, NULL, NULL, napi_default, NULL},
    {"setCode", NULL, js_set_code, NULL, NULL, NULL, napi_default, NULL},
    {"setStorage", NULL, js_set_storage, NULL, NULL, NULL, napi_default, NULL},
    {"getBalance", NULL, js_get_balance, NULL, NULL, NULL, napi_default, NULL},
    {"getStorage", NULL, js_get_storage, NULL, NULL, NULL, napi_default, NULL},
    {"getCode", NULL, js_get_code, NULL, NULL, NULL, napi_default, NULL},
    {"call", NULL, js_call, NULL, NULL, NULL, napi_default, NULL},
    {"simulate", NULL, js_simulate, NULL, NULL, NULL, napi_default, NULL},
    {"executeTx", NULL, js_execute_tx, NULL, NULL, NULL, napi_default, NULL},
    {"defaultExecutionOptions", NULL, js_default_execution_options, NULL, NULL, NULL, napi_default, NULL},
    {"jitSupported", NULL, js_jit_supported, NULL, NULL, NULL, napi_default, NULL},
    {"createEvmForChain", NULL, js_create_evm_for_chain, NULL, NULL, NULL, napi_default, NULL},
    {"createEvmWithOptions", NULL, js_create_evm_with_options, NULL, NULL, NULL, napi_default, NULL},
    {"getExecutionOptions", NULL, js_get_execution_options, NULL, NULL, NULL, napi_default, NULL},
    {"getJitStats", NULL, js_get_jit_stats, NULL, NULL, NULL, napi_default, NULL},
    {"executeBlockParallel", NULL, js_execute_block_parallel, NULL, NULL, NULL, napi_default, NULL},
  };
  if (napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props) != napi_ok) {
    return NULL;
  }
  return exports;
}
