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
#include "conv3x3.h"
#include "ggml_util.h"
#include "gguf_weights.h"

namespace lsd {

namespace {

struct Conv {
  ggml_tensor *w = nullptr, *b = nullptr;
  PackedConv3x3 packed;  // 3x3 stride-1 convolutions only (direct kernel)
};

struct Block {
  Conv conv1, conv2, shortcut;  // shortcut.w == nullptr when the block has none
  int stride = 1;
};

}  // namespace

struct EmbModel::Impl {
  // A worker is one independent execution context (backend, compute buffer,
  // custom-op storage). The weights are shared and read-only, so several
  // workers can embed different segments at the same time.
  struct Worker {
    ggml_backend_t backend = nullptr;
    ggml_gallocr_t galloc = nullptr;
    Conv3x3Arena arena;
    ~Worker() {
      if (galloc) ggml_gallocr_free(galloc);
      if (backend) ggml_backend_free(backend);
    }
  };
  std::vector<std::unique_ptr<Worker>> workers;
  GgufWeights w;
  int n_threads = 1;  // threads inside one graph computation
  int dim = 256, n_mels = 80, sample_rate = 16000;
  float stats_eps = 1e-8f;
  float sample_scale = 32768.f;
  Conv stem;
  std::vector<Block> blocks;
  ggml_tensor *seg_w = nullptr, *seg_b = nullptr, *mean_vec = nullptr;
  bool direct = true;  // fused direct 3x3 kernel instead of im2col + matmul
  Conv3x3Arena arena;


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
    if (!err.empty()) return false;
    pack(stem);
    for (Block &b : blocks) {
      if (b.stride == 1) pack(b.conv1);
      pack(b.conv2);
    }
    return true;
  }

  static void pack(Conv &c) { pack_conv3x3(c.w, c.packed); }

  ggml_tensor *conv(ggml_context *ctx, const Conv &c, ggml_tensor *x, int stride, int pad) {
    return add_bias2d(ctx, conv2d(ctx, c.w, x, stride, pad), c.b);
  }

  bool compute(Worker &wk, const float *fbank, int T, float *out, std::string &err) {
    ggml_backend_t backend = wk.backend;
    Conv3x3Arena &arena = wk.arena;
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

    arena.clear();
    const bool use_direct = direct;
    x = use_direct ? conv3x3_fused(ctx, arena, &stem.packed, x, stem.b, nullptr, true)
          : ggml_relu(ctx, conv(ctx, stem, x, 1, 1));
    for (const Block &b : blocks) {
      ggml_tensor *res = x;
      ggml_tensor *y;
      if (b.stride == 1 && use_direct) {
        y = conv3x3_fused(ctx, arena, &b.conv1.packed, x, b.conv1.b, nullptr, true);
      } else {
        y = ggml_relu(ctx, conv(ctx, b.conv1, x, b.stride, 1));
      }
      if (b.shortcut.w) res = conv(ctx, b.shortcut, x, b.stride, 0);
      if (use_direct) {
        x = conv3x3_fused(ctx, arena, &b.conv2.packed, y, b.conv2.b, res, true);
      } else {
        y = conv(ctx, b.conv2, y, 1, 1);
        x = ggml_relu(ctx, ggml_add(ctx, y, res));
      }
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

    if (!wk.galloc) wk.galloc = ggml_gallocr_new(ggml_backend_get_default_buffer_type(backend));
    if (!ggml_gallocr_alloc_graph(wk.galloc, gf)) {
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

void EmbModel::set_direct_conv(bool on) { impl_->direct = on; }

int EmbModel::dim() const { return impl_->dim; }
int EmbModel::n_mels() const { return impl_->n_mels; }
int EmbModel::sample_rate() const { return impl_->sample_rate; }
float EmbModel::fbank_sample_scale() const { return impl_->sample_scale; }

bool EmbModel::load(const std::string &path, int n_threads, std::string &err) {
  Impl &m = *impl_;
  m.n_threads = std::max(1, n_threads);
  set_workers(1, m.n_threads);
  if (!m.workers[0]->backend) {
    err = "cannot init the ggml CPU backend";
    return false;
  }
  if (!m.w.load(path, "wespeaker-resnet34", m.workers[0]->backend, err)) return false;
  m.dim = (int)m.w.u32("wespeaker.embedding_dim", m.dim);
  m.n_mels = (int)m.w.u32("wespeaker.n_mels", m.n_mels);
  m.sample_rate = (int)m.w.u32("wespeaker.sample_rate", m.sample_rate);
  m.stats_eps = m.w.f32("wespeaker.stats_eps", m.stats_eps);
  m.sample_scale = m.w.f32("wespeaker.fbank.sample_scale", m.sample_scale);
  return m.load_tensors(err);
}

void EmbModel::set_workers(int n_workers, int threads_per_worker) {
  Impl &m = *impl_;
  n_workers = std::max(1, n_workers);
  m.n_threads = std::max(1, threads_per_worker);
  while ((int)m.workers.size() > n_workers) m.workers.pop_back();
  while ((int)m.workers.size() < n_workers) {
    m.workers.emplace_back(new Impl::Worker);
    m.workers.back()->backend = ggml_backend_cpu_init();
  }
}

int EmbModel::n_workers() const { return (int)impl_->workers.size(); }

bool EmbModel::compute(const float *fbank, int n_frames, float *out, std::string &err, int worker) {
  if (worker < 0 || worker >= (int)impl_->workers.size()) {
    err = "no such embedding worker";
    return false;
  }
  return impl_->compute(*impl_->workers[worker], fbank, n_frames, out, err);
}

}  // namespace lsd
