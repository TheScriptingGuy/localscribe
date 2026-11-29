// See emb_model.h. Graph structure after lhpqaq/pyannote.cpp (MIT, Copyright (c)
// 2023-2024 The ggml authors; licence text in LICENSE.pyannote.cpp).
#include "emb_model.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"
#include "ggml.h"
#include "ggml_util.h"
#include "gguf_weights.h"

namespace lsd {

namespace {

struct Conv {
  ggml_tensor *w = nullptr, *b = nullptr;
};

struct Block {
  Conv conv1, conv2, shortcut;  // shortcut.w == nullptr when the block has none
  int stride = 1;
};

}  // namespace

struct EmbModel::Impl {
  ggml_backend_t backend = nullptr;
  GgufWeights w;
  ggml_gallocr_t galloc = nullptr;
  int n_threads = 4;
  int dim = 256, n_mels = 80, sample_rate = 16000;
  float stats_eps = 1e-8f;
  float sample_scale = 32768.f;
  Conv stem;
  std::vector<Block> blocks;
  ggml_tensor *seg_w = nullptr, *seg_b = nullptr, *mean_vec = nullptr;

  ~Impl() {
    if (galloc) ggml_gallocr_free(galloc);
    if (backend) ggml_backend_free(backend);
  }

  bool load_tensors(std::string &err) {
    const std::vector<uint32_t> nblocks = w.u32_array("wespeaker.blocks");
    if (nblocks.size() != 4) {
      err = "missing wespeaker.blocks";
      return false;
    }
    stem.w = w.need("resnet.conv1.weight", err);
    stem.b = w.need("resnet.conv1.bias", err);
    for (int l = 0; l < 4; ++l) {
      for (uint32_t b = 0; b < nblocks[l]; ++b) {
        const std::string p = "resnet.layer" + std::to_string(l + 1) + "." + std::to_string(b);
        Block blk;
        blk.conv1 = {w.need(p + ".conv1.weight", err), w.need(p + ".conv1.bias", err)};
        blk.conv2 = {w.need(p + ".conv2.weight", err), w.need(p + ".conv2.bias", err)};
        if (b == 0 && l > 0) {
          blk.stride = 2;
          blk.shortcut = {w.need(p + ".shortcut.weight", err), w.need(p + ".shortcut.bias", err)};
        }
        blocks.push_back(blk);
      }
    }
    seg_w = w.need("seg_1.weight", err);
    seg_b = w.need("seg_1.bias", err);
    mean_vec = w.need("mean_vec", err);
    return err.empty();
  }

  ggml_tensor *conv(ggml_context *ctx, const Conv &c, ggml_tensor *x, int stride, int pad) {
    return add_bias2d(ctx, conv2d(ctx, c.w, x, stride, pad), c.b);
  }

  bool compute(const float *fbank, int T, float *out, std::string &err) {
    if (T < 9) {
      // the time axis shrinks 8x; with one frame left the unbiased variance is
      // 0/0, and the ONNX model returns NaN (sherpa-onnx drops such embeddings)
      std::fill(out, out + dim, std::nanf(""));
      return true;
    }
    const size_t mem = ggml_tensor_overhead() * 1024 + ggml_graph_overhead_custom(1024, false) + (1 << 16);
    ggml_init_params ip = {mem, nullptr, /*no_alloc=*/true};
    ggml_context *ctx = ggml_init(ip);
    ggml_cgraph *gf = ggml_new_graph_custom(ctx, 1024, false);

    // The ONNX model transposes (T, 80) to an image (80 mel rows, T columns).
    // fbank is row-major [T][80] = ggml ne [80, T]; transpose to ne [T, 80].
    ggml_tensor *in = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, n_mels, T);
    ggml_set_input(in);
    ggml_tensor *x = ggml_cont(ctx, ggml_transpose(ctx, in));       // [T, 80]
    x = ggml_reshape_4d(ctx, x, T, n_mels, 1, 1);

    x = ggml_relu(ctx, conv(ctx, stem, x, 1, 1));
    for (const Block &b : blocks) {
      ggml_tensor *res = x;
      ggml_tensor *y = ggml_relu(ctx, conv(ctx, b.conv1, x, b.stride, 1));
      y = conv(ctx, b.conv2, y, 1, 1);
      if (b.shortcut.w) res = conv(ctx, b.shortcut, x, b.stride, 0);
      x = ggml_relu(ctx, ggml_add(ctx, y, res));
    }
    // x: [T', F=10, C=256, 1]; statistics pooling over time (ne0)
    const int64_t Tp = x->ne[0];
    ggml_tensor *mean = ggml_mean(ctx, x);                          // [1, F, C, 1]
    ggml_tensor *d = ggml_sub(ctx, x, mean);
    ggml_tensor *var = ggml_mean(ctx, ggml_sqr(ctx, d));
    // unbiased variance, plus eps, as the ONNX graph: var * n / (n - 1) + eps
    var = ggml_scale_bias(ctx, var, (float)Tp / (float)(Tp - 1), stats_eps);
    ggml_tensor *sd = ggml_sqrt(ctx, var);
    const int64_t flat = mean->ne[1] * mean->ne[2];
    ggml_tensor *stats = ggml_concat(ctx, ggml_reshape_1d(ctx, mean, flat), ggml_reshape_1d(ctx, sd, flat), 0);
    ggml_tensor *emb = ggml_sub(ctx, ggml_add(ctx, ggml_mul_mat(ctx, seg_w, stats), seg_b), mean_vec);
    ggml_set_output(emb);
    ggml_build_forward_expand(gf, emb);

    if (!galloc) galloc = ggml_gallocr_new(ggml_backend_get_default_buffer_type(backend));
    if (!ggml_gallocr_alloc_graph(galloc, gf)) {
      ggml_free(ctx);
      err = "cannot allocate the embedding compute buffer";
      return false;
    }
    ggml_backend_tensor_set(in, fbank, 0, (size_t)T * n_mels * sizeof(float));
    ggml_backend_cpu_set_n_threads(backend, n_threads);
    if (ggml_backend_graph_compute(backend, gf) != GGML_STATUS_SUCCESS) {
      ggml_free(ctx);
      err = "embedding graph failed";
      return false;
    }
    ggml_backend_tensor_get(emb, out, 0, (size_t)dim * sizeof(float));
    ggml_free(ctx);
    return true;
  }
};

EmbModel::EmbModel() : impl_(new Impl) {}
EmbModel::~EmbModel() = default;

int EmbModel::dim() const { return impl_->dim; }
int EmbModel::n_mels() const { return impl_->n_mels; }
int EmbModel::sample_rate() const { return impl_->sample_rate; }
float EmbModel::fbank_sample_scale() const { return impl_->sample_scale; }

bool EmbModel::load(const std::string &path, int n_threads, std::string &err) {
  Impl &m = *impl_;
  m.n_threads = std::max(1, n_threads);
  m.backend = ggml_backend_cpu_init();
  if (!m.backend) {
    err = "cannot init the ggml CPU backend";
    return false;
  }
  if (!m.w.load(path, "wespeaker-resnet34", m.backend, err)) return false;
  m.dim = (int)m.w.u32("wespeaker.embedding_dim", m.dim);
  m.n_mels = (int)m.w.u32("wespeaker.n_mels", m.n_mels);
  m.sample_rate = (int)m.w.u32("wespeaker.sample_rate", m.sample_rate);
  m.stats_eps = m.w.f32("wespeaker.stats_eps", m.stats_eps);
  m.sample_scale = m.w.f32("wespeaker.fbank.sample_scale", m.sample_scale);
  return m.load_tensors(err);
}

bool EmbModel::compute(const float *fbank, int n_frames, float *out, std::string &err) {
  return impl_->compute(fbank, n_frames, out, err);
}

}  // namespace lsd
