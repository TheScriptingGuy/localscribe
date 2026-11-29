// See conv3x3.h.
#include "conv3x3.h"

#include <algorithm>
#include <cstring>
#include <deque>

#include "ggml-backend.h"

namespace lsd {

namespace {

constexpr int TO = 4;   // output channels per tile
constexpr int TW = 16;  // output columns per tile
constexpr int ICB = 32; // input channels per pass

#if defined(__GNUC__) || defined(__clang__)
#define LSD_RESTRICT __restrict
#else
#error "conv3x3.cpp needs GCC/Clang vector extensions"
#endif

// 16 floats; the compiler lowers it to 2 AVX2, 4 NEON or 4 SSE registers. The
// auto-vectoriser would not keep the 4x16 accumulator tile in registers.
typedef float v16 __attribute__((vector_size(64), aligned(4)));

void conv3x3_op(ggml_tensor *dst, int ith, int nth, void *userdata) {
  const Conv3x3Op *op = static_cast<const Conv3x3Op *>(userdata);
  const PackedConv3x3 &pc = *op->p;
  const ggml_tensor *xt = dst->src[0];
  const float *LSD_RESTRICT xin = (const float *)xt->data;
  const float *LSD_RESTRICT bias = (const float *)dst->src[1]->data;
  const float *LSD_RESTRICT res = dst->src[2] ? (const float *)dst->src[2]->data : nullptr;
  float *LSD_RESTRICT out = (float *)dst->data;
  const int W = (int)xt->ne[0], H = (int)xt->ne[1], IC = pc.ic, OC = pc.oc;
  const int n_ob = OC / TO;
  const int n_xt = (W + TW - 1) / TW;
  const int items = H * n_xt;

  // Work item = one output row segment (y, 16 columns) for ALL output
  // channels. The input slice it needs (32 channels x 3 rows x 18 columns,
  // zero padded at the borders once) stays in L1 while every 4-channel block
  // of weights streams past it; the accumulator tile lives in `tile`.
  alignas(64) float tile[256 * TW];
  alignas(64) float rows[ICB][3][TW + 2];
  for (int item = ith; item < items; item += nth) {
    const int y = item / n_xt, x0 = (item % n_xt) * TW;
    for (int oc = 0; oc < OC; ++oc) {
      for (int j = 0; j < TW; ++j) tile[oc * TW + j] = bias[oc];
    }
    for (int ic0 = 0; ic0 < IC; ic0 += ICB) {
      const int nic = std::min(ICB, IC - ic0);
      for (int i = 0; i < nic; ++i) {
        for (int ky = 0; ky < 3; ++ky) {
          float *dstrow = rows[i][ky];
          const int yy = y + ky - 1;
          if (yy < 0 || yy >= H) {
            for (int j = 0; j < TW + 2; ++j) dstrow[j] = 0.f;
            continue;
          }
          const float *row = xin + ((size_t)(ic0 + i) * H + yy) * W;
          const int xs = x0 - 1;
          if (xs >= 0 && xs + TW + 2 <= W) {
            std::memcpy(dstrow, row + xs, (TW + 2) * sizeof(float));
          } else {
            for (int j = 0; j < TW + 2; ++j) dstrow[j] = (xs + j >= 0 && xs + j < W) ? row[xs + j] : 0.f;
          }
        }
      }
      for (int ob = 0; ob < n_ob; ++ob) {
        v16 a0, a1, a2, a3;
        std::memcpy(&a0, &tile[(ob * TO + 0) * TW], sizeof a0);
        std::memcpy(&a1, &tile[(ob * TO + 1) * TW], sizeof a1);
        std::memcpy(&a2, &tile[(ob * TO + 2) * TW], sizeof a2);
        std::memcpy(&a3, &tile[(ob * TO + 3) * TW], sizeof a3);
        const float *LSD_RESTRICT wp = &pc.w[((size_t)ob * IC + ic0) * 9 * TO];
        for (int i = 0; i < nic; ++i) {
          for (int ky = 0; ky < 3; ++ky) {
            const float *r = rows[i][ky];
            for (int kx = 0; kx < 3; ++kx) {
              v16 s;
              std::memcpy(&s, r + kx, sizeof s);
              a0 += wp[0] * s;
              a1 += wp[1] * s;
              a2 += wp[2] * s;
              a3 += wp[3] * s;
              wp += TO;
            }
          }
        }
        std::memcpy(&tile[(ob * TO + 0) * TW], &a0, sizeof a0);
        std::memcpy(&tile[(ob * TO + 1) * TW], &a1, sizeof a1);
        std::memcpy(&tile[(ob * TO + 2) * TW], &a2, sizeof a2);
        std::memcpy(&tile[(ob * TO + 3) * TW], &a3, sizeof a3);
      }
    }
    const int n = std::min(TW, W - x0);
    for (int oc = 0; oc < OC; ++oc) {
      const size_t base = ((size_t)oc * H + y) * W + x0;
      for (int j = 0; j < n; ++j) {
        float v = tile[oc * TW + j];
        if (res) v += res[base + j];
        if (op->relu && v < 0.f) v = 0.f;
        out[base + j] = v;
      }
    }
  }
}

}  // namespace

bool pack_conv3x3(const ggml_tensor *w, PackedConv3x3 &out) {
  if (w->ne[0] != 3 || w->ne[1] != 3 || w->ne[3] % TO != 0) return false;
  const int IC = (int)w->ne[2], OC = (int)w->ne[3];
  const size_t n = (size_t)9 * IC * OC;
  std::vector<float> raw(n);
  if (w->type == GGML_TYPE_F32) {
    ggml_backend_tensor_get(w, raw.data(), 0, n * sizeof(float));
  } else if (w->type == GGML_TYPE_F16) {
    std::vector<ggml_fp16_t> tmp(n);
    ggml_backend_tensor_get(w, tmp.data(), 0, n * sizeof(ggml_fp16_t));
    ggml_fp16_to_fp32_row(tmp.data(), raw.data(), (int64_t)n);
  } else {
    return false;
  }
  out.ic = IC;
  out.oc = OC;
  out.w.assign(n, 0.f);
  for (int oc = 0; oc < OC; ++oc) {
    const int ob = oc / TO, o = oc % TO;
    for (int ic = 0; ic < IC; ++ic) {
      for (int k = 0; k < 9; ++k) {  // ky * 3 + kx
        out.w[(((size_t)ob * IC + ic) * 9 + k) * TO + o] = raw[((size_t)oc * IC + ic) * 9 + k];
      }
    }
  }
  return true;
}

ggml_tensor *conv3x3_fused(ggml_context *ctx, Conv3x3Arena &arena, const PackedConv3x3 *packed, ggml_tensor *x,
                           ggml_tensor *bias, ggml_tensor *residual, bool relu) {
  arena.push_back({packed, relu});
  ggml_tensor *args[3] = {x, bias, residual};
  return ggml_custom_4d(ctx, GGML_TYPE_F32, x->ne[0], x->ne[1], packed->oc, 1, args, residual ? 3 : 2,
                        conv3x3_op, GGML_N_TASKS_MAX, &arena.back());
}

}  // namespace lsd
