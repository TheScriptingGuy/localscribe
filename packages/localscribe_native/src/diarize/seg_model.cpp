// See seg_model.h. Portions adapted from lhpqaq/pyannote.cpp (MIT, Copyright
// (c) 2023-2024 The ggml authors; licence text in LICENSE.pyannote.cpp).
#include "seg_model.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>

#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"
#include "ggml.h"
#include "ggml_util.h"
#include "gguf_weights.h"

namespace lsd {

namespace {

constexpr int kHidden = 128;
constexpr int kLayers = 4;
constexpr float kLeaky = 0.01f;
constexpr float kNormEps = 1e-5f;

// One direction of one LSTM layer, as f32 for the recurrence kernel.
struct LstmDir {
  std::vector<float> w_hh;  // [4H][H], gate rows in i, f, g, o order
  std::vector<float> bias;  // [4H] = b_ih + b_hh
};

struct LstmLayer {
  ggml_tensor *w_ih[2] = {nullptr, nullptr};  // ggml ne [in, 4H], fwd / rev
  LstmDir dir[2];
};

// exp() for the LSTM gates: Cody-Waite range reduction plus a degree-6
// polynomial, about 1e-7 relative error. Unlike libm's expf it vectorises,
// and the LSTM activations (5 per hidden unit per step) otherwise dominate.
inline float fast_expf(float x) {
  x = x > 88.f ? 88.f : (x < -87.f ? -87.f : x);
  const float t = x * 1.44269504088896341f;
  const float fi = (float)(int)(t + (t >= 0.f ? 0.5f : -0.5f));
  const float f = x - fi * 0.693359375f + fi * 2.12194440e-4f;
  float p = 1.0f / 720.f;
  p = p * f + 1.0f / 120.f;
  p = p * f + 1.0f / 24.f;
  p = p * f + 1.0f / 6.f;
  p = p * f + 0.5f;
  p = p * f + 1.0f;
  p = p * f + 1.0f;
  const int32_t bits = ((int32_t)fi + 127) << 23;
  float scale;
  std::memcpy(&scale, &bits, sizeof scale);
  return p * scale;
}
inline float sigmoidf(float x) { return 1.0f / (1.0f + fast_expf(-x)); }
inline float tanhf_fast(float x) { return 1.0f - 2.0f / (fast_expf(2.0f * x) + 1.0f); }

// Dot products of four weight rows with one 128-long vector. Doing four rows
// at once gives the vectoriser four independent accumulators, which hides the
// FMA latency (one row at a time is latency bound); the simd pragma lets it
// vectorise the reductions without -ffast-math.
inline void dot128x4(const float *w, const float *h, float *out) {
  const float *w0 = w, *w1 = w + kHidden, *w2 = w + 2 * kHidden, *w3 = w + 3 * kHidden;
  float s0 = 0.f, s1 = 0.f, s2 = 0.f, s3 = 0.f;
#pragma omp simd reduction(+ : s0, s1, s2, s3)
  for (int i = 0; i < kHidden; ++i) {
    const float x = h[i];
    s0 += w0[i] * x;
    s1 += w1[i] * x;
    s2 += w2[i] * x;
    s3 += w3[i] * x;
  }
  out[0] = s0;
  out[1] = s1;
  out[2] = s2;
  out[3] = s3;
}

// Recurrence of a bidirectional LSTM layer; the input projections W_ih x have
// already been computed by ggml_mul_mat for all frames and windows at once.
//   src[0], src[1]: gate pre-activations [4H, T, B] for the forward / reverse
//   direction (W_ih x, without bias); dst: [2H, T, B] (forward half first).
// Each (window, direction) sequence is independent, so threads take them in
// turn. userdata: LstmLayer*.
void lstm_op(ggml_tensor *dst, int ith, int nth, void *userdata) {
  const LstmLayer *layer = static_cast<const LstmLayer *>(userdata);
  const int T = (int)dst->ne[1];
  const int B = (int)dst->ne[2];
  const int H = kHidden;
  std::vector<float> h(H), c(H), g(4 * H);
  for (int s = ith; s < 2 * B; s += nth) {
    const int d = s & 1;
    const int b = s >> 1;
    const ggml_tensor *gx = dst->src[d];
    const LstmDir &w = layer->dir[d];
    std::fill(h.begin(), h.end(), 0.f);
    std::fill(c.begin(), c.end(), 0.f);
    for (int step = 0; step < T; ++step) {
      const int t = d == 0 ? step : T - 1 - step;
      const float *in = (const float *)((const char *)gx->data + (size_t)b * gx->nb[2] + (size_t)t * gx->nb[1]);
      for (int r = 0; r < 4 * H; r += 4) {
        float d[4];
        dot128x4(&w.w_hh[(size_t)r * H], h.data(), d);
        for (int q = 0; q < 4; ++q) g[r + q] = in[r + q] + w.bias[r + q] + d[q];
      }
      float *out = (float *)((char *)dst->data + (size_t)b * dst->nb[2] + (size_t)t * dst->nb[1]) + d * H;
#pragma omp simd
      for (int j = 0; j < H; ++j) {
        const float i_ = sigmoidf(g[j]);
        const float f_ = sigmoidf(g[H + j]);
        const float g_ = tanhf_fast(g[2 * H + j]);
        const float o_ = sigmoidf(g[3 * H + j]);
        const float cj = f_ * c[j] + i_ * g_;
        c[j] = cj;
        const float hj = o_ * tanhf_fast(cj);
        h[j] = hj;
        out[j] = hj;
      }
    }
  }
}

}  // namespace

struct SegModel::Impl {
  SegConfig cfg;
  ggml_backend_t backend = nullptr;
  GgufWeights w;
  ggml_gallocr_t galloc = nullptr;
  int batch = 4;
  int n_threads = 4;
  // Debugging: copy the output of intermediate stage `debug_stage` (1-based, in
  // graph order) to debug_out instead of leaving it to the next stage.
  int debug_stage = 0;
  std::vector<float> debug_out;
  std::vector<int64_t> debug_shape;

  ggml_tensor *norm_w = nullptr, *norm_b = nullptr;
  ggml_tensor *sinc[3] = {}, *sinc_b[3] = {};
  ggml_tensor *in_w[3] = {}, *in_b[3] = {};  // instance norm affine
  LstmLayer lstm[kLayers];
  ggml_tensor *lin_w[3] = {}, *lin_b[3] = {};  // linear.0, linear.1, classifier

  ~Impl() {
    if (galloc) ggml_gallocr_free(galloc);
    if (backend) ggml_backend_free(backend);
  }

  // Copies a (possibly f16) tensor to f32 memory.
  static void read_f32(const ggml_tensor *t, float *dst) {
    const int64_t n = ggml_nelements(t);
    if (t->type == GGML_TYPE_F32) {
      ggml_backend_tensor_get(t, dst, 0, n * sizeof(float));
    } else {
      std::vector<ggml_fp16_t> tmp(n);
      ggml_backend_tensor_get(t, tmp.data(), 0, n * sizeof(ggml_fp16_t));
      ggml_fp16_to_fp32_row(tmp.data(), dst, n);
    }
  }

  bool load_tensors(std::string &err) {
    norm_w = w.need("sincnet.wav_norm.weight", err);
    norm_b = w.need("sincnet.wav_norm.bias", err);
    sinc[0] = w.need("sincnet.conv.0.weight", err);
    for (int i = 1; i < 3; ++i) {
      sinc[i] = w.need("sincnet.conv." + std::to_string(i) + ".weight", err);
      sinc_b[i] = w.need("sincnet.conv." + std::to_string(i) + ".bias", err);
    }
    for (int i = 0; i < 3; ++i) {
      in_w[i] = w.need("sincnet.norm." + std::to_string(i) + ".weight", err);
      in_b[i] = w.need("sincnet.norm." + std::to_string(i) + ".bias", err);
    }
    static const char *dirs[2] = {"fwd", "rev"};
    for (int l = 0; l < kLayers; ++l) {
      for (int d = 0; d < 2; ++d) {
        const std::string p = "lstm." + std::to_string(l) + "." + dirs[d];
        lstm[l].w_ih[d] = w.need(p + ".w_ih", err);
        ggml_tensor *hh = w.need(p + ".w_hh", err);
        ggml_tensor *bi = w.need(p + ".bias", err);
        if (!err.empty()) return false;
        if (hh->ne[0] != kHidden || hh->ne[1] != 4 * kHidden || bi->ne[0] != 4 * kHidden) {
          err = "unexpected LSTM tensor shape in " + p;
          return false;
        }
        lstm[l].dir[d].w_hh.resize((size_t)4 * kHidden * kHidden);
        lstm[l].dir[d].bias.resize(4 * kHidden);
        read_f32(hh, lstm[l].dir[d].w_hh.data());
        read_f32(bi, lstm[l].dir[d].bias.data());
      }
    }
    static const char *lin[3] = {"linear.0", "linear.1", "classifier"};
    for (int i = 0; i < 3; ++i) {
      lin_w[i] = w.need(std::string(lin[i]) + ".weight", err);
      lin_b[i] = w.need(std::string(lin[i]) + ".bias", err);
    }
    return err.empty();
  }

  // Instance norm over the time axis (ne[0]) per channel, then affine.
  ggml_tensor *inorm(ggml_context *ctx, ggml_tensor *x, int i) {
    x = ggml_norm(ctx, x, kNormEps);
    x = ggml_mul(ctx, x, ggml_reshape_2d(ctx, in_w[i], 1, in_w[i]->ne[0]));
    return ggml_add(ctx, x, ggml_reshape_2d(ctx, in_b[i], 1, in_b[i]->ne[0]));
  }

  bool run_batch(const float *windows, int B, float *out, std::string &err) {
    std::vector<ggml_tensor *> taps;
    const int W = cfg.window_size;
    const size_t mem = ggml_tensor_overhead() * 1024 + ggml_graph_overhead_custom(1024, false) + (1 << 16);
    ggml_init_params ip = {mem, nullptr, /*no_alloc=*/true};
    ggml_context *ctx = ggml_init(ip);
    ggml_cgraph *gf = ggml_new_graph_custom(ctx, 1024, false);

    ggml_tensor *input = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, W, 1, B);
    ggml_set_input(input);
    ggml_tensor *x = ggml_norm(ctx, input, kNormEps);  // wav_norm1d (instance norm, scalar affine)
    x = ggml_add(ctx, ggml_mul(ctx, x, norm_w), norm_b);
    auto tap = [&](ggml_tensor *t) {
      if (debug_stage) taps.push_back(t);
      return t;
    };
    tap(x);

    // SincNet
    x = tap(ggml_abs(ctx, conv1d(ctx, sinc[0], x, 10)));
    x = tap(ggml_pool_1d(ctx, x, GGML_OP_POOL_MAX, 3, 3, 0));
    x = tap(ggml_leaky_relu(ctx, inorm(ctx, x, 0), kLeaky, false));
    for (int i = 1; i < 3; ++i) {
      x = add_bias1d(ctx, conv1d(ctx, sinc[i], x, 1), sinc_b[i]);
      x = ggml_pool_1d(ctx, x, GGML_OP_POOL_MAX, 3, 3, 0);
      x = tap(ggml_leaky_relu(ctx, inorm(ctx, x, i), kLeaky, false));
    }
    // [T, C, B] -> [C, T, B]
    x = ggml_cont(ctx, ggml_permute(ctx, x, 1, 0, 2, 3));
    const int T = (int)x->ne[1];

    for (int l = 0; l < kLayers; ++l) {
      ggml_tensor *gx0 = ggml_mul_mat(ctx, lstm[l].w_ih[0], x);  // [4H, T, B]
      ggml_tensor *gx1 = ggml_mul_mat(ctx, lstm[l].w_ih[1], x);
      ggml_tensor *args[2] = {gx0, gx1};
      x = ggml_custom_4d(ctx, GGML_TYPE_F32, 2 * kHidden, T, B, 1, args, 2, lstm_op,
                         GGML_N_TASKS_MAX, &lstm[l]);
      tap(x);
    }
    for (int i = 0; i < 3; ++i) {
      x = ggml_add(ctx, ggml_mul_mat(ctx, lin_w[i], x), lin_b[i]);
      if (i < 2) x = ggml_leaky_relu(ctx, x, kLeaky, false);
    }
    ggml_set_output(x);  // logits [7, T, B]
    ggml_build_forward_expand(gf, x);
    if (debug_stage) {
      for (ggml_tensor *t : taps) {
        ggml_set_output(t);
        ggml_build_forward_expand(gf, t);
      }
    }

    if (!galloc) galloc = ggml_gallocr_new(ggml_backend_get_default_buffer_type(backend));
    if (!ggml_gallocr_alloc_graph(galloc, gf)) {
      ggml_free(ctx);
      err = "cannot allocate the segmentation compute buffer";
      return false;
    }
    ggml_backend_tensor_set(input, windows, 0, (size_t)W * B * sizeof(float));
    ggml_backend_cpu_set_n_threads(backend, n_threads);
    if (ggml_backend_graph_compute(backend, gf) != GGML_STATUS_SUCCESS) {
      ggml_free(ctx);
      err = "segmentation graph failed";
      return false;
    }
    if (debug_stage && debug_stage <= (int)taps.size()) {
      ggml_tensor *t = taps[debug_stage - 1];
      debug_out.resize(ggml_nelements(t));
      ggml_backend_tensor_get(t, debug_out.data(), 0, ggml_nbytes(t));
      debug_shape.assign(t->ne, t->ne + 4);
    }
    const int C = cfg.num_classes;
    if (x->ne[0] != C || x->ne[1] != cfg.num_frames) {
      err = "unexpected segmentation output shape";
      ggml_free(ctx);
      return false;
    }
    ggml_backend_tensor_get(x, out, 0, (size_t)C * T * B * sizeof(float));
    ggml_free(ctx);
    // log-softmax over the classes
    for (int64_t r = 0; r < (int64_t)T * B; ++r) {
      float *p = out + r * C;
      float m = p[0];
      for (int k = 1; k < C; ++k) m = std::max(m, p[k]);
      double s = 0;
      for (int k = 0; k < C; ++k) s += std::exp((double)p[k] - m);
      const float lse = m + (float)std::log(s);
      for (int k = 0; k < C; ++k) p[k] -= lse;
    }
    return true;
  }
};

SegModel::SegModel() : impl_(new Impl) {}
SegModel::~SegModel() = default;

const SegConfig &SegModel::config() const { return impl_->cfg; }
void SegModel::set_debug_stage(int stage) { impl_->debug_stage = stage; }
const std::vector<float> &SegModel::debug_output(std::vector<int64_t> *shape) const {
  if (shape) *shape = impl_->debug_shape;
  return impl_->debug_out;
}
void SegModel::set_batch(int b) { impl_->batch = std::max(1, b); }
int SegModel::max_batch() const { return impl_->batch; }

bool SegModel::load(const std::string &path, int n_threads, std::string &err) {
  Impl &m = *impl_;
  m.n_threads = std::max(1, n_threads);
  m.backend = ggml_backend_cpu_init();
  if (!m.backend) {
    err = "cannot init the ggml CPU backend";
    return false;
  }
  if (!m.w.load(path, "pyannote-segmentation", m.backend, err)) return false;
  SegConfig &c = m.cfg;
  c.sample_rate = (int)m.w.u32("pyannote.sample_rate", c.sample_rate);
  c.window_size = (int)m.w.u32("pyannote.window_size", c.window_size);
  c.num_frames = (int)m.w.u32("pyannote.num_frames", c.num_frames);
  c.num_classes = (int)m.w.u32("pyannote.num_classes", c.num_classes);
  c.num_speakers = (int)m.w.u32("pyannote.num_speakers", c.num_speakers);
  c.powerset_max_classes = (int)m.w.u32("pyannote.powerset_max_classes", c.powerset_max_classes);
  c.receptive_field_size = (int)m.w.u32("pyannote.receptive_field_size", c.receptive_field_size);
  c.receptive_field_shift = (int)m.w.u32("pyannote.receptive_field_shift", c.receptive_field_shift);
  return m.load_tensors(err);
}

bool SegModel::run(const float *windows, int n_windows, float *out, std::string &err) {
  Impl &m = *impl_;
  const size_t in_stride = (size_t)m.cfg.window_size;
  const size_t out_stride = (size_t)m.cfg.num_frames * m.cfg.num_classes;
  for (int i = 0; i < n_windows; i += m.batch) {
    const int b = std::min(m.batch, n_windows - i);
    if (!m.run_batch(windows + i * in_stride, b, out + i * out_stride, err)) return false;
  }
  return true;
}

}  // namespace lsd
