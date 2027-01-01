// Best improvement inside today's stack: the same c-kzg library behind Node-API,
// with every call run on the libuv thread pool against one shared KZGSettings.
//
// c-kzg takes `const KZGSettings *` and keeps no global state, so concurrent
// calls may share one loaded setup. There is no cryptography in this file.
#include "ckzg.h"

#include <cstring>
#include <functional>
#include <memory>
#include <napi.h>
#include <string>
#include <utility>
#include <vector>

namespace {

struct Setup {
    KZGSettings settings{};
    bool loaded = false;
    ~Setup() {
        if (loaded) free_trusted_setup(&settings);
    }
};

struct AddonData {
    std::shared_ptr<Setup> setup;
};

const char *code_name(C_KZG_RET code) {
    switch (code) {
    case C_KZG_OK:
        return "C_KZG_OK";
    case C_KZG_BADARGS:
        return "C_KZG_BADARGS";
    case C_KZG_ERROR:
        return "C_KZG_ERROR";
    case C_KZG_MALLOC:
        return "C_KZG_MALLOC";
    }
    return "UNKNOWN";
}

using Bytes = std::vector<uint8_t>;
using Work = std::function<C_KZG_RET(const KZGSettings *)>;
using Finish = std::function<Napi::Value(Napi::Env)>;

class Job : public Napi::AsyncWorker {
  public:
    Job(Napi::Env env, std::shared_ptr<Setup> setup, std::string label, Work work, Finish finish)
        : Napi::AsyncWorker(env), deferred_(Napi::Promise::Deferred::New(env)), setup_(std::move(setup)),
          label_(std::move(label)), work_(std::move(work)), finish_(std::move(finish)) {}

    Napi::Promise Start() {
        Napi::Promise promise = deferred_.Promise();
        Queue();
        return promise;
    }

  protected:
    void Execute() override {
        C_KZG_RET code = work_(&setup_->settings);
        if (code != C_KZG_OK) SetError(label_ + ": " + code_name(code));
    }
    void OnOK() override {
        Napi::HandleScope scope(Env());
        deferred_.Resolve(finish_(Env()));
    }
    void OnError(const Napi::Error &error) override { deferred_.Reject(error.Value()); }

  private:
    Napi::Promise::Deferred deferred_;
    std::shared_ptr<Setup> setup_;
    std::string label_;
    Work work_;
    Finish finish_;
};

Napi::Value run(const Napi::CallbackInfo &info, const char *label, Work work, Finish finish) {
    AddonData *data = info.Env().GetInstanceData<AddonData>();
    if (!data->setup) {
        throw Napi::Error::New(
            info.Env(), "Must run loadTrustedSetup before running any other c-kzg functions"
        );
    }
    return (new Job(info.Env(), data->setup, label, std::move(work), std::move(finish)))->Start();
}

// Inputs are copied, so the caller may reuse its buffers while the job runs.
Bytes copy_bytes(const Napi::Value &value, size_t length, const char *name) {
    if (!value.IsTypedArray() || value.As<Napi::TypedArray>().TypedArrayType() != napi_uint8_array) {
        throw Napi::TypeError::New(value.Env(), std::string("Expected ") + name + " to be a Uint8Array");
    }
    auto array = value.As<Napi::Uint8Array>();
    if (array.ByteLength() != length) {
        throw Napi::TypeError::New(
            value.Env(), std::string("Expected ") + name + " to be " + std::to_string(length) + " bytes"
        );
    }
    return Bytes(array.Data(), array.Data() + length);
}

Bytes copy_list(const Napi::Value &value, size_t length, const char *name) {
    if (!value.IsArray()) {
        throw Napi::TypeError::New(value.Env(), std::string("Expected ") + name + " to be an array");
    }
    auto array = value.As<Napi::Array>();
    Bytes out;
    out.reserve(array.Length() * length);
    for (uint32_t i = 0; i < array.Length(); i++) {
        Napi::HandleScope scope(value.Env());
        Bytes item = copy_bytes(array.Get(i), length, name);
        out.insert(out.end(), item.begin(), item.end());
    }
    return out;
}

std::vector<uint64_t> copy_indices(const Napi::Value &value) {
    if (!value.IsArray()) throw Napi::TypeError::New(value.Env(), "Expected cellIndices to be an array");
    auto array = value.As<Napi::Array>();
    std::vector<uint64_t> out(array.Length());
    for (uint32_t i = 0; i < array.Length(); i++) {
        Napi::HandleScope scope(value.Env());
        Napi::Value item = array.Get(i);
        double number = item.IsNumber() ? item.As<Napi::Number>().DoubleValue() : -1;
        if (!(number >= 0 && number <= 9007199254740991.0) || number != static_cast<double>(static_cast<uint64_t>(number))) {
            throw Napi::TypeError::New(value.Env(), "Expected each cell index to be a non-negative integer");
        }
        out[i] = static_cast<uint64_t>(number);
    }
    return out;
}

template <typename T> const T *view(const Bytes &bytes) { return reinterpret_cast<const T *>(bytes.data()); }
template <typename T> T *view(Bytes &bytes) { return reinterpret_cast<T *>(bytes.data()); }

Napi::Value slices(Napi::Env env, const Bytes &flat, size_t size) {
    size_t count = flat.size() / size;
    Napi::Array out = Napi::Array::New(env, count);
    for (size_t i = 0; i < count; i++) {
        Napi::HandleScope scope(env);
        out.Set(static_cast<uint32_t>(i), Napi::Buffer<uint8_t>::Copy(env, flat.data() + i * size, size));
    }
    return out;
}

// Loading validates 8,192 curve points, which takes seconds, so it runs off the
// JavaScript thread as well.
class LoadJob : public Napi::AsyncWorker {
  public:
    LoadJob(Napi::Env env, std::string path, uint64_t precompute)
        : Napi::AsyncWorker(env), deferred_(Napi::Promise::Deferred::New(env)), path_(std::move(path)),
          precompute_(precompute) {}

    Napi::Promise Start() {
        Napi::Promise promise = deferred_.Promise();
        Queue();
        return promise;
    }

  protected:
    void Execute() override {
        FILE *file = fopen(path_.c_str(), "r");
        if (file == nullptr) return SetError("Error opening trusted setup file: " + path_);
        C_KZG_RET code = load_trusted_setup_file(&setup_->settings, file, precompute_);
        fclose(file);
        if (code != C_KZG_OK) return SetError(std::string("Error loading trusted setup file: ") + code_name(code));
        setup_->loaded = true;
    }
    void OnOK() override {
        Napi::HandleScope scope(Env());
        Env().GetInstanceData<AddonData>()->setup = setup_;
        deferred_.Resolve(Env().Undefined());
    }
    void OnError(const Napi::Error &error) override { deferred_.Reject(error.Value()); }

  private:
    Napi::Promise::Deferred deferred_;
    std::shared_ptr<Setup> setup_ = std::make_shared<Setup>();
    std::string path_;
    uint64_t precompute_;
};

Napi::Value LoadTrustedSetup(const Napi::CallbackInfo &info) {
    if (info.Env().GetInstanceData<AddonData>()->setup) {
        throw Napi::Error::New(info.Env(), "Error trusted setup is already loaded");
    }
    if (!info[0].IsNumber() || !info[1].IsString()) {
        throw Napi::TypeError::New(info.Env(), "Expected a precompute number and a file path");
    }
    int64_t precompute = info[0].As<Napi::Number>().Int64Value();
    return (new LoadJob(info.Env(), info[1].As<Napi::String>().Utf8Value(), precompute))->Start();
}

Napi::Value BlobToKzgCommitment(const Napi::CallbackInfo &info) {
    auto blob = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_BLOB, "blob"));
    auto out = std::make_shared<Bytes>(BYTES_PER_COMMITMENT);
    return run(
        info,
        "Failed to convert blob to commitment",
        [=](const KZGSettings *s) { return blob_to_kzg_commitment(view<KZGCommitment>(*out), view<Blob>(*blob), s); },
        [=](Napi::Env env) { return Napi::Buffer<uint8_t>::Copy(env, out->data(), out->size()); }
    );
}

Napi::Value ComputeKzgProof(const Napi::CallbackInfo &info) {
    auto blob = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_BLOB, "blob"));
    auto z = std::make_shared<Bytes>(copy_bytes(info[1], BYTES_PER_FIELD_ELEMENT, "zBytes"));
    auto proof = std::make_shared<Bytes>(BYTES_PER_PROOF);
    auto y = std::make_shared<Bytes>(BYTES_PER_FIELD_ELEMENT);
    return run(
        info,
        "Failed to compute proof",
        [=](const KZGSettings *s) {
            return compute_kzg_proof(view<KZGProof>(*proof), view<Bytes32>(*y), view<Blob>(*blob), view<Bytes32>(*z), s);
        },
        [=](Napi::Env env) {
            Napi::Array out = Napi::Array::New(env, 2);
            out.Set(0u, Napi::Buffer<uint8_t>::Copy(env, proof->data(), proof->size()));
            out.Set(1u, Napi::Buffer<uint8_t>::Copy(env, y->data(), y->size()));
            return out;
        }
    );
}

Napi::Value ComputeBlobKzgProof(const Napi::CallbackInfo &info) {
    auto blob = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_BLOB, "blob"));
    auto commitment = std::make_shared<Bytes>(copy_bytes(info[1], BYTES_PER_COMMITMENT, "commitmentBytes"));
    auto out = std::make_shared<Bytes>(BYTES_PER_PROOF);
    return run(
        info,
        "Error in computeBlobKzgProof",
        [=](const KZGSettings *s) {
            return compute_blob_kzg_proof(view<KZGProof>(*out), view<Blob>(*blob), view<Bytes48>(*commitment), s);
        },
        [=](Napi::Env env) { return Napi::Buffer<uint8_t>::Copy(env, out->data(), out->size()); }
    );
}

Finish boolean(std::shared_ptr<bool> ok) {
    return [=](Napi::Env env) { return Napi::Boolean::New(env, *ok); };
}

Napi::Value VerifyKzgProof(const Napi::CallbackInfo &info) {
    auto commitment = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_COMMITMENT, "commitmentBytes"));
    auto z = std::make_shared<Bytes>(copy_bytes(info[1], BYTES_PER_FIELD_ELEMENT, "zBytes"));
    auto y = std::make_shared<Bytes>(copy_bytes(info[2], BYTES_PER_FIELD_ELEMENT, "yBytes"));
    auto proof = std::make_shared<Bytes>(copy_bytes(info[3], BYTES_PER_PROOF, "proofBytes"));
    auto ok = std::make_shared<bool>(false);
    return run(
        info,
        "Failed to verify KZG proof",
        [=](const KZGSettings *s) {
            return verify_kzg_proof(
                ok.get(), view<Bytes48>(*commitment), view<Bytes32>(*z), view<Bytes32>(*y), view<Bytes48>(*proof), s
            );
        },
        boolean(ok)
    );
}

Napi::Value VerifyBlobKzgProof(const Napi::CallbackInfo &info) {
    auto blob = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_BLOB, "blob"));
    auto commitment = std::make_shared<Bytes>(copy_bytes(info[1], BYTES_PER_COMMITMENT, "commitmentBytes"));
    auto proof = std::make_shared<Bytes>(copy_bytes(info[2], BYTES_PER_PROOF, "proofBytes"));
    auto ok = std::make_shared<bool>(false);
    return run(
        info,
        "Error in verifyBlobKzgProof",
        [=](const KZGSettings *s) {
            return verify_blob_kzg_proof(ok.get(), view<Blob>(*blob), view<Bytes48>(*commitment), view<Bytes48>(*proof), s);
        },
        boolean(ok)
    );
}

void require_equal(const Napi::CallbackInfo &info, std::initializer_list<size_t> counts) {
    for (size_t count : counts) {
        if (count != *counts.begin()) {
            throw Napi::TypeError::New(info.Env(), "Expected all input arrays to have the same length");
        }
    }
}

Napi::Value VerifyBlobKzgProofBatch(const Napi::CallbackInfo &info) {
    auto blobs = std::make_shared<Bytes>(copy_list(info[0], BYTES_PER_BLOB, "blob"));
    auto commitments = std::make_shared<Bytes>(copy_list(info[1], BYTES_PER_COMMITMENT, "commitmentBytes"));
    auto proofs = std::make_shared<Bytes>(copy_list(info[2], BYTES_PER_PROOF, "proofBytes"));
    size_t count = blobs->size() / BYTES_PER_BLOB;
    require_equal(info, {count, commitments->size() / BYTES_PER_COMMITMENT, proofs->size() / BYTES_PER_PROOF});
    auto ok = std::make_shared<bool>(false);
    return run(
        info,
        "Error in verifyBlobKzgProofBatch",
        [=](const KZGSettings *s) {
            return verify_blob_kzg_proof_batch(
                ok.get(), view<Blob>(*blobs), view<Bytes48>(*commitments), view<Bytes48>(*proofs), count, s
            );
        },
        boolean(ok)
    );
}

Napi::Value ComputeCells(const Napi::CallbackInfo &info) {
    auto blob = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_BLOB, "blob"));
    auto cells = std::make_shared<Bytes>(CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
    return run(
        info,
        "Error in computeCells",
        [=](const KZGSettings *s) { return compute_cells_and_kzg_proofs(view<Cell>(*cells), nullptr, view<Blob>(*blob), s); },
        [=](Napi::Env env) { return slices(env, *cells, BYTES_PER_CELL); }
    );
}

Finish cells_and_proofs(std::shared_ptr<Bytes> cells, std::shared_ptr<Bytes> proofs) {
    return [=](Napi::Env env) {
        Napi::Array out = Napi::Array::New(env, 2);
        out.Set(0u, slices(env, *cells, BYTES_PER_CELL));
        out.Set(1u, slices(env, *proofs, BYTES_PER_PROOF));
        return out;
    };
}

Napi::Value ComputeCellsAndKzgProofs(const Napi::CallbackInfo &info) {
    auto blob = std::make_shared<Bytes>(copy_bytes(info[0], BYTES_PER_BLOB, "blob"));
    auto cells = std::make_shared<Bytes>(CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
    auto proofs = std::make_shared<Bytes>(CELLS_PER_EXT_BLOB * BYTES_PER_PROOF);
    return run(
        info,
        "Error in computeCellsAndKzgProofs",
        [=](const KZGSettings *s) {
            return compute_cells_and_kzg_proofs(view<Cell>(*cells), view<KZGProof>(*proofs), view<Blob>(*blob), s);
        },
        cells_and_proofs(cells, proofs)
    );
}

Napi::Value RecoverCellsAndKzgProofs(const Napi::CallbackInfo &info) {
    auto indices = std::make_shared<std::vector<uint64_t>>(copy_indices(info[0]));
    auto partial = std::make_shared<Bytes>(copy_list(info[1], BYTES_PER_CELL, "cell"));
    require_equal(info, {indices->size(), partial->size() / BYTES_PER_CELL});
    auto cells = std::make_shared<Bytes>(CELLS_PER_EXT_BLOB * BYTES_PER_CELL);
    auto proofs = std::make_shared<Bytes>(CELLS_PER_EXT_BLOB * BYTES_PER_PROOF);
    return run(
        info,
        "Error in recoverCellsAndKzgProofs",
        [=](const KZGSettings *s) {
            return recover_cells_and_kzg_proofs(
                view<Cell>(*cells), view<KZGProof>(*proofs), indices->data(), view<Cell>(*partial), indices->size(), s
            );
        },
        cells_and_proofs(cells, proofs)
    );
}

Napi::Value VerifyCellKzgProofBatch(const Napi::CallbackInfo &info) {
    auto commitments = std::make_shared<Bytes>(copy_list(info[0], BYTES_PER_COMMITMENT, "commitmentBytes"));
    auto indices = std::make_shared<std::vector<uint64_t>>(copy_indices(info[1]));
    auto cells = std::make_shared<Bytes>(copy_list(info[2], BYTES_PER_CELL, "cell"));
    auto proofs = std::make_shared<Bytes>(copy_list(info[3], BYTES_PER_PROOF, "proofBytes"));
    size_t count = indices->size();
    require_equal(
        info,
        {count, commitments->size() / BYTES_PER_COMMITMENT, cells->size() / BYTES_PER_CELL, proofs->size() / BYTES_PER_PROOF}
    );
    auto ok = std::make_shared<bool>(false);
    return run(
        info,
        "Error in verifyCellKzgProofBatch",
        [=](const KZGSettings *s) {
            return verify_cell_kzg_proof_batch(
                ok.get(), view<Bytes48>(*commitments), indices->data(), view<Cell>(*cells), view<Bytes48>(*proofs), count, s
            );
        },
        boolean(ok)
    );
}

Napi::Object Init(Napi::Env env, Napi::Object exports) {
    env.SetInstanceData(new AddonData());
    exports["loadTrustedSetup"] = Napi::Function::New(env, LoadTrustedSetup);
    exports["blobToKzgCommitment"] = Napi::Function::New(env, BlobToKzgCommitment);
    exports["computeKzgProof"] = Napi::Function::New(env, ComputeKzgProof);
    exports["computeBlobKzgProof"] = Napi::Function::New(env, ComputeBlobKzgProof);
    exports["verifyKzgProof"] = Napi::Function::New(env, VerifyKzgProof);
    exports["verifyBlobKzgProof"] = Napi::Function::New(env, VerifyBlobKzgProof);
    exports["verifyBlobKzgProofBatch"] = Napi::Function::New(env, VerifyBlobKzgProofBatch);
    exports["computeCells"] = Napi::Function::New(env, ComputeCells);
    exports["computeCellsAndKzgProofs"] = Napi::Function::New(env, ComputeCellsAndKzgProofs);
    exports["recoverCellsAndKzgProofs"] = Napi::Function::New(env, RecoverCellsAndKzgProofs);
    exports["verifyCellKzgProofBatch"] = Napi::Function::New(env, VerifyCellKzgProofBatch);
    return exports;
}

} // namespace

NODE_API_MODULE(ckzg_async, Init)
