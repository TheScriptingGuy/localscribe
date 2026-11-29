#include "gguf_weights.h"

#include <cstdio>
#include <vector>

#include "ggml-alloc.h"

namespace lsd {

GgufWeights::~GgufWeights() {
  if (buf_) ggml_backend_buffer_free(buf_);
  if (ctx_) ggml_free(ctx_);
  if (gguf_) gguf_free(gguf_);
}

bool GgufWeights::load(const std::string &path, const std::string &expected_arch,
                       ggml_backend_t backend, std::string &err) {
  gguf_init_params gp = {/*no_alloc=*/true, /*ctx=*/&ctx_};
  gguf_ = gguf_init_from_file(path.c_str(), gp);
  if (!gguf_) {
    err = "cannot read GGUF file " + path;
    return false;
  }
  const int arch_key = gguf_find_key(gguf_, "general.architecture");
  if (arch_key < 0 || expected_arch != gguf_get_val_str(gguf_, arch_key)) {
    err = "unexpected model architecture in " + path + " (wanted " + expected_arch + ")";
    return false;
  }
  buf_ = ggml_backend_alloc_ctx_tensors(ctx_, backend);
  if (!buf_) {
    err = "cannot allocate weight buffer";
    return false;
  }
  FILE *f = fopen(path.c_str(), "rb");
  if (!f) {
    err = "cannot open " + path;
    return false;
  }
  const size_t data_off = gguf_get_data_offset(gguf_);
  const int64_t n = gguf_get_n_tensors(gguf_);
  std::vector<uint8_t> tmp;
  for (int64_t i = 0; i < n; ++i) {
    const char *name = gguf_get_tensor_name(gguf_, i);
    ggml_tensor *t = ggml_get_tensor(ctx_, name);
    const size_t off = data_off + gguf_get_tensor_offset(gguf_, i);
    const size_t sz = ggml_nbytes(t);
    tmp.resize(sz);
#ifdef _WIN32
    _fseeki64(f, (long long)off, SEEK_SET);
#else
    fseeko(f, (off_t)off, SEEK_SET);
#endif
    if (fread(tmp.data(), 1, sz, f) != sz) {
      fclose(f);
      err = std::string("short read for tensor ") + name;
      return false;
    }
    ggml_backend_tensor_set(t, tmp.data(), 0, sz);
    tensors_[name] = t;
  }
  fclose(f);
  return true;
}

ggml_tensor *GgufWeights::find(const std::string &name) const {
  auto it = tensors_.find(name);
  return it == tensors_.end() ? nullptr : it->second;
}

ggml_tensor *GgufWeights::need(const std::string &name, std::string &err) const {
  ggml_tensor *t = find(name);
  if (!t && err.empty()) err = "missing tensor " + name;
  return t;
}

bool GgufWeights::has(const char *key) const { return gguf_find_key(gguf_, key) >= 0; }

uint32_t GgufWeights::u32(const char *key, uint32_t def) const {
  const int k = gguf_find_key(gguf_, key);
  return k < 0 ? def : gguf_get_val_u32(gguf_, k);
}

float GgufWeights::f32(const char *key, float def) const {
  const int k = gguf_find_key(gguf_, key);
  return k < 0 ? def : gguf_get_val_f32(gguf_, k);
}

std::string GgufWeights::str(const char *key, const std::string &def) const {
  const int k = gguf_find_key(gguf_, key);
  return k < 0 ? def : std::string(gguf_get_val_str(gguf_, k));
}

std::vector<uint32_t> GgufWeights::u32_array(const char *key) const {
  std::vector<uint32_t> out;
  const int k = gguf_find_key(gguf_, key);
  if (k < 0 || gguf_get_kv_type(gguf_, k) != GGUF_TYPE_ARRAY) return out;
  const size_t n = gguf_get_arr_n(gguf_, k);
  const uint32_t *p = (const uint32_t *)gguf_get_arr_data(gguf_, k);
  out.assign(p, p + n);
  return out;
}

}  // namespace lsd
