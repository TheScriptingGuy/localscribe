// Direct 3x3 stride-1 convolution (padding 1) with the bias, an optional
// residual add and an optional ReLU fused in, as a ggml custom op.
//
// ggml's conv_2d is im2col plus a matmul: for the ResNet34 embedding network
// that writes (and re-reads) a 9x larger copy of every activation (about 90 MB
// for a 10 s segment) and then makes separate passes for the bias, the
// residual and the ReLU. This op reads the activation once, keeps a 4 channel
// by 16 column tile of the result in registers and finishes in place, so it is
// both faster and bounded in memory.
#pragma once
#include <deque>
#include <vector>

#include "ggml.h"

namespace lsd {

// Weights repacked as [out/4][in][ky][kx][4] f32 so the four output channels
// of a tile sit next to each other.
struct PackedConv3x3 {
  int ic = 0, oc = 0;
  std::vector<float> w;
};

// Per-graph storage for the custom ops' user data; keep it alive (and do not
// clear it) until the graph has been computed.
struct Conv3x3Op {
  const PackedConv3x3 *p;
  bool relu;
};
using Conv3x3Arena = std::deque<Conv3x3Op>;

// `w`: ggml tensor with ne = [3, 3, IC, OC], f32 or f16, in a backend buffer.
bool pack_conv3x3(const ggml_tensor *w, PackedConv3x3 &out);

// x: [W, H, IC, 1] f32; bias: [OC] f32; residual: null or [W, H, OC, 1].
// Returns [W, H, OC, 1]. `packed` must outlive the graph computation.
ggml_tensor *conv3x3_fused(ggml_context *ctx, Conv3x3Arena &arena, const PackedConv3x3 *packed, ggml_tensor *x,
                           ggml_tensor *bias, ggml_tensor *residual, bool relu);

}  // namespace lsd
