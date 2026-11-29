// Small ggml graph helpers shared by the segmentation and embedding networks.
//
// Adapted from lhpqaq/pyannote.cpp (MIT, Copyright (c) 2023-2024 The ggml
// authors, see LICENSE.pyannote.cpp): the conv-as-im2col-plus-matmul pattern
// is ggml's own (ggml_conv_1d / ggml_conv_2d). The helpers here differ in one
// way: with f32 weights the im2col buffer stays f32. ggml_conv_1d/2d always
// round it to f16, which costs about 1e-3 of accuracy and shows up in the
// parity tests against onnxruntime.
#pragma once
#include "ggml.h"

namespace lsd {

// x: [L, IC, N], w: [K, IC, OC] -> [OL, OC, N]; no padding, dilation 1.
inline ggml_tensor *conv1d(ggml_context *ctx, ggml_tensor *w, ggml_tensor *x, int stride) {
  const ggml_type t = w->type == GGML_TYPE_F16 ? GGML_TYPE_F16 : GGML_TYPE_F32;
  ggml_tensor *col = ggml_im2col(ctx, w, x, stride, 0, 0, 0, 1, 0, false, t);  // [IC*K, OL, N]
  ggml_tensor *r = ggml_mul_mat(
      ctx, ggml_reshape_2d(ctx, col, col->ne[0], col->ne[1] * col->ne[2]),
      ggml_reshape_2d(ctx, w, w->ne[0] * w->ne[1], w->ne[2]));  // [OL*N, OC]
  if (col->ne[2] == 1) return ggml_reshape_3d(ctx, r, col->ne[1], w->ne[2], 1);
  // [OL, N, OC] -> [OL, OC, N] (ggml_conv_1d itself only handles N == 1)
  r = ggml_reshape_3d(ctx, r, col->ne[1], col->ne[2], w->ne[2]);
  return ggml_cont(ctx, ggml_permute(ctx, r, 0, 2, 1, 3));
}

// x: [W, H, IC, N], w: [KW, KH, IC, OC] -> [OW, OH, OC, N]; square stride and
// padding, dilation 1.
inline ggml_tensor *conv2d(ggml_context *ctx, ggml_tensor *w, ggml_tensor *x, int stride, int pad) {
  const ggml_type t = w->type == GGML_TYPE_F16 ? GGML_TYPE_F16 : GGML_TYPE_F32;
  ggml_tensor *col = ggml_im2col(ctx, w, x, stride, stride, pad, pad, 1, 1, true, t);  // [IC*KH*KW, OW, OH, N]
  ggml_tensor *r = ggml_mul_mat(
      ctx, ggml_reshape_2d(ctx, col, col->ne[0], col->ne[3] * col->ne[2] * col->ne[1]),
      ggml_reshape_2d(ctx, w, w->ne[0] * w->ne[1] * w->ne[2], w->ne[3]));  // [N*OH*OW, OC]
  r = ggml_reshape_4d(ctx, r, col->ne[1], col->ne[2], col->ne[3], w->ne[3]);  // [OW, OH, N, OC]
  return ggml_cont(ctx, ggml_permute(ctx, r, 0, 1, 3, 2));                    // [OW, OH, OC, N]
}

// Per-channel bias b[OC] added to a conv result: [OL, OC, N] (1-D) ...
inline ggml_tensor *add_bias1d(ggml_context *ctx, ggml_tensor *x, ggml_tensor *b) {
  return ggml_add(ctx, x, ggml_reshape_2d(ctx, b, 1, b->ne[0]));
}
// ... or [OW, OH, OC, N] (2-D).
inline ggml_tensor *add_bias2d(ggml_context *ctx, ggml_tensor *x, ggml_tensor *b) {
  return ggml_add(ctx, x, ggml_reshape_4d(ctx, b, 1, 1, b->ne[0], 1));
}

}  // namespace lsd
