// Loads a GGUF file into one ggml backend buffer (CPU) and gives access to its
// tensors by name and to its key/value metadata.
//
// Structure follows how whisper.cpp loads its models (no_alloc context +
// backend buffer + tensor-by-tensor read). The file layout the models use is
// documented in tool/diarization/convert_to_gguf.py.
#pragma once
#include <map>
#include <string>

#include "ggml-backend.h"
#include "ggml.h"
#include "gguf.h"

namespace lsd {

class GgufWeights {
 public:
  GgufWeights() = default;
  ~GgufWeights();
  GgufWeights(const GgufWeights &) = delete;
  GgufWeights &operator=(const GgufWeights &) = delete;

  // Returns false (and fills `err`) on any failure. `expected_arch` is checked
  // against general.architecture.
  bool load(const std::string &path, const std::string &expected_arch,
            ggml_backend_t backend, std::string &err);

  // Tensor by name; null when missing.
  ggml_tensor *find(const std::string &name) const;
  // Tensor by name, recording an error when missing.
  ggml_tensor *need(const std::string &name, std::string &err) const;

  uint32_t u32(const char *key, uint32_t def = 0) const;
  float f32(const char *key, float def = 0.f) const;
  std::string str(const char *key, const std::string &def = "") const;
  bool has(const char *key) const;
  std::vector<uint32_t> u32_array(const char *key) const;

 private:
  gguf_context *gguf_ = nullptr;
  ggml_context *ctx_ = nullptr;
  ggml_backend_buffer_t buf_ = nullptr;
  std::map<std::string, ggml_tensor *> tensors_;
};

}  // namespace lsd
