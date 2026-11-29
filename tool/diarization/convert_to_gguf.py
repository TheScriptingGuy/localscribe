#!/usr/bin/env python3
"""Converts the two ONNX models LocalScribe's speaker recognition uses to GGUF,
for the ggml engine in packages/localscribe_native/src/diarize.

  pyannote-segmentation-3.0.onnx   -> pyannote-segmentation-3.0-<type>.gguf
  wespeaker_en_voxceleb_resnet34_LM.onnx -> wespeaker-resnet34-lm-<type>.gguf

Reading the exact ONNX files the app already pins by SHA-256 (see
lib/services/models/speaker_models.dart) avoids the gated pyannote HF repo and
the PyTorch checkpoints that lhpqaq/pyannote.cpp's converters need. In both
files the awkward parts are already materialised: the SincNet band-pass filters
are a plain (80, 1, 251) conv weight, and the BatchNorms of the ResNet are
folded into its convolutions.

Usage (the `onnx`, `gguf` and `numpy` pip packages are needed):

    python -P tool/diarization/convert_to_gguf.py \
        --seg pyannote-segmentation-3.0.onnx \
        --emb wespeaker_en_voxceleb_resnet34_LM.onnx \
        --out-dir out --type both

--type f32|f16|both. f16 stores the large matrices (convolution, linear and
LSTM weights) as half floats. Biases, normalisation parameters, the first
SincNet filter bank and the input normalisation always stay f32.

Based on lhpqaq/pyannote.cpp's convert_pyannote_to_ggml.py and
convert_embedding_to_ggml.py (MIT, Copyright (c) 2023-2024 The ggml authors).

=========================================================================
GGUF layout
=========================================================================
Shapes are listed as numpy shapes (outermost first). ggml's ne[] is the
reverse, so a numpy (out, in) matrix is a ggml tensor with ne = [in, out], which
is what ggml_mul_mat(weight, x) expects. Conv kernels are (out, in, [kh,] k).

--- pyannote-segmentation-3.0  (general.architecture = "pyannote-segmentation")
KV (all required by the engine):
  general.name, general.license ("MIT"), general.file_type (0 = f32, 1 = f16),
  general.source_sha256   SHA-256 of the ONNX file that was converted
  pyannote.sample_rate (16000)   pyannote.window_size (160000 samples = 10 s)
  pyannote.receptive_field_size (991)   pyannote.receptive_field_shift (270)
  pyannote.num_speakers (3)   pyannote.powerset_max_classes (2)
  pyannote.num_classes (7)    pyannote.num_frames (589 frames per window)
  sincnet.kernel_size (251)   sincnet.kernel_padded (256)   sincnet.stride (10)
  sincnet.pool (3)
  sincnet.channels  (u32[3]: 80, 60, 60)
  lstm.layers (4)  lstm.hidden (128)  linear.hidden (128)
Tensors:
  sincnet.wav_norm.weight        (1,)         scale of the input InstanceNorm
  sincnet.wav_norm.bias          (1,)
  sincnet.conv.0.weight          (80, 1, 256) SincNet filters (always f32), the
                                 251 taps followed by 5 zero taps (see below)
  sincnet.conv.1.weight / .bias  (60, 80, 5) / (60,)
  sincnet.conv.2.weight / .bias  (60, 60, 5) / (60,)
  sincnet.norm.{0,1,2}.weight / .bias   (80,) (60,) (60,)  InstanceNorm affine
  lstm.{l}.{fwd,rev}.w_ih        (512, in)    l = 0..3; in = 60 for l = 0, else 256
  lstm.{l}.{fwd,rev}.w_hh        (512, 128)
  lstm.{l}.{fwd,rev}.bias        (512,)       = b_ih + b_hh (always f32)
      Gate order along the 512 rows is the PyTorch one: input, forget, cell
      (g), output. (ONNX stores input, output, forget, cell; the converter
      reorders.) The reverse direction runs the sequence from the end.
  linear.0.weight / .bias        (128, 256) / (128,)
  linear.1.weight / .bias        (128, 128) / (128,)
  classifier.weight / .bias      (7, 128) / (7,)
Forward pass (what the ONNX graph computes, per 10 s window x[160000]):
  x = (x - mean(x)) / sqrt(var(x) + 1e-5) * wav_norm.weight + wav_norm.bias
  x = |conv1d(x, conv.0, stride 10)|; maxpool 3; instance-norm(norm.0); leaky_relu 0.01
  x = conv1d(x, conv.1) ; maxpool 3; instance-norm(norm.1); leaky_relu
  x = conv1d(x, conv.2) ; maxpool 3; instance-norm(norm.2); leaky_relu    -> (60, 589)
  4 x bidirectional LSTM, hidden 128   -> (589, 256)
  leaky_relu(linear.0) ; leaky_relu(linear.1) ; classifier ; log_softmax    -> (589, 7)
  (InstanceNorm normalises each channel over time, eps 1e-5.)

--- wespeaker-resnet34-lm  (general.architecture = "wespeaker-resnet34")
KV:
  general.name, general.license ("CC-BY-4.0"), general.file_type, general.source_sha256
  wespeaker.sample_rate (16000)  wespeaker.n_mels (80)  wespeaker.embedding_dim (256)
  wespeaker.channels  (u32[4]: 32, 64, 128, 256)  wespeaker.blocks (u32[4]: 3, 4, 6, 3)
  wespeaker.stats_eps (1e-8)
  wespeaker.fbank.* : the Kaldi fbank parameters the model needs (povey window,
      snip_edges false, preemphasis 0.97, remove DC, 20 Hz to Nyquist-400, no
      dither, samples scaled by 32768, round to power of two); the audio
      front-end is part of the engine, not of this file.
Tensors (BatchNorm already folded into the convolutions; every conv has a bias):
  resnet.conv1.weight / .bias             (32, 1, 3, 3) / (32,)   stride 1, pad 1
  resnet.layer{L}.{B}.conv1.weight / .bias        L = 1..4, B = 0..blocks-1;
  resnet.layer{L}.{B}.conv2.weight / .bias        3x3, pad 1. conv1 of block 0 of
  resnet.layer{L}.0.shortcut.weight / .bias       layers 2-4 has stride 2, and so
                                                  has its 1x1 shortcut conv.
  seg_1.weight / .bias                    (256, 5120) / (256,)
  mean_vec                                (256,)       subtracted from the output
Forward pass: input fbank (T, 80) is transposed to an image (1, 80 mel, T);
  relu(conv1); layer1..4 (BasicBlock: relu(conv1) -> conv2 + shortcut -> relu);
  -> (256, 10, T/8); statistics pooling over time: mean and unbiased std
  (sqrt(var * n / (n - 1) + 1e-8)), each flattened as channel-major (256 * 10 =
  2560); concatenated (5120); embedding = seg_1(x) - mean_vec. No length
  normalisation here (the clustering normalises).
"""
import argparse
import hashlib
import os
import sys

import numpy as np
import onnx
from onnx import numpy_helper

import gguf

F32, F16 = np.float32, np.float16


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


class Writer:
    def __init__(self, path, arch, fp16):
        self.w = gguf.GGUFWriter(path, arch)
        self.fp16 = fp16
        self.names = []

    def tensor(self, name, arr, matrix=True):
        arr = np.ascontiguousarray(arr)
        if self.fp16 and matrix:
            arr = arr.astype(F16)
        else:
            arr = arr.astype(F32)
        self.names.append((name, arr.shape, arr.dtype))
        self.w.add_tensor(name, arr)

    def finish(self):
        self.w.write_header_to_file()
        self.w.write_kv_data_to_file()
        self.w.write_tensors_to_file()
        self.w.close()


def read_initializers(model):
    return {i.name: numpy_helper.to_array(i) for i in model.graph.initializer}


def meta(model):
    return {p.key: p.value for p in model.metadata_props}


# --------------------------------------------------------------------------
def convert_segmentation(onnx_path, out_path, fp16):
    m = onnx.load(onnx_path)
    md = meta(m)
    init = read_initializers(m)
    g = m.graph
    nodes = {n.name: n for n in g.node}

    def get(name):
        return init[name]

    w = Writer(out_path, "pyannote-segmentation", fp16)
    a = w.w
    a.add_name("pyannote-segmentation-3.0")
    a.add_license("MIT")
    a.add_description("pyannote segmentation 3.0 (SincNet + 4x BiLSTM + linear, powerset output), "
                      "converted from the sherpa-onnx ONNX export")
    a.add_uint32("general.file_type", 1 if fp16 else 0)
    a.add_string("general.source_sha256", sha256(onnx_path))
    a.add_string("general.source_url", "https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0")
    for k in ("sample_rate", "window_size", "receptive_field_size", "receptive_field_shift",
              "num_speakers", "powerset_max_classes", "num_classes"):
        a.add_uint32("pyannote." + k, int(md[k]))

    # --- SincNet -----------------------------------------------------------
    norm0 = nodes["/sincnet/wav_norm1d/InstanceNormalization"]
    w.tensor("sincnet.wav_norm.weight", get(norm0.input[1]).reshape(1), matrix=False)
    w.tensor("sincnet.wav_norm.bias", get(norm0.input[2]).reshape(1), matrix=False)
    # the filter bank is the Concat output stored as an initializer, shared by
    # both branches of an `If` node in this export
    sinc = get("/sincnet/conv1d.0/Concat_2_output_0")
    assert sinc.shape == (80, 1, 251), sinc.shape
    # Zero-pad the 251 taps to 256 at the end. The output is identical (the
    # frame count is unchanged), but a multiple-of-8 reduction length lets
    # ggml's SIMD matmul handle the im2col product, which is 2-4x faster.
    sinc = np.concatenate([sinc, np.zeros((80, 1, 5), sinc.dtype)], axis=2)
    w.tensor("sincnet.conv.0.weight", sinc, matrix=False)
    a.add_uint32("sincnet.kernel_size", 251)
    a.add_uint32("sincnet.kernel_padded", 256)
    a.add_uint32("sincnet.stride", 10)
    a.add_uint32("sincnet.pool", 3)
    a.add_array("sincnet.channels", [80, 60, 60])
    for i in (1, 2):
        w.tensor("sincnet.conv.%d.weight" % i, get("sincnet.conv1d.%d.weight" % i))
        w.tensor("sincnet.conv.%d.bias" % i, get("sincnet.conv1d.%d.bias" % i), matrix=False)
    for i in range(3):
        w.tensor("sincnet.norm.%d.weight" % i, get("sincnet.norm1d.%d.weight" % i), matrix=False)
        w.tensor("sincnet.norm.%d.bias" % i, get("sincnet.norm1d.%d.bias" % i), matrix=False)

    # --- LSTM --------------------------------------------------------------
    hidden = 128
    a.add_uint32("lstm.layers", 4)
    a.add_uint32("lstm.hidden", hidden)

    def reorder(x):
        # ONNX gate order along axis 0 is i, o, f, c; PyTorch's is i, f, g(c), o
        i, o, f, c = np.split(x, 4, axis=0)
        return np.concatenate([i, f, c, o], axis=0)

    lstm_nodes = [nodes["/lstm/LSTM"]] + [nodes["/lstm/LSTM_%d" % i] for i in (1, 2, 3)]
    for l, n in enumerate(lstm_nodes):
        W, R, B = get(n.input[1]), get(n.input[2]), get(n.input[3])  # (2,4H,in) (2,4H,H) (2,8H)
        assert W.shape[1] == 4 * hidden and R.shape == (2, 4 * hidden, hidden) and B.shape == (2, 8 * hidden)
        assert n.input[4] == "" and not [at for at in n.attribute if at.name == "clip"]
        for d, tag in enumerate(("fwd", "rev")):
            bias = B[d, :4 * hidden] + B[d, 4 * hidden:]
            w.tensor("lstm.%d.%s.w_ih" % (l, tag), reorder(W[d]))
            w.tensor("lstm.%d.%s.w_hh" % (l, tag), reorder(R[d]))
            w.tensor("lstm.%d.%s.bias" % (l, tag), reorder(bias), matrix=False)

    # --- head --------------------------------------------------------------
    a.add_uint32("linear.hidden", 128)
    for name, mm, add in (("linear.0", "/linear.0/MatMul", "/linear.0/Add"),
                          ("linear.1", "/linear.1/MatMul", "/linear.1/Add"),
                          ("classifier", "/classifier/MatMul", "/classifier/Add")):
        wt = get(nodes[mm].input[1])                     # (in, out): y = x @ W
        bias = [get(i) for i in nodes[add].input if i in init][0]
        w.tensor(name + ".weight", wt.T)                 # stored (out, in)
        w.tensor(name + ".bias", bias, matrix=False)
    # frames after the three conv/pool stages: 15975 -> 5324 -> 1773 -> 589
    n = (int(md["window_size"]) - 251) // 10 + 1
    n = (n - 3) // 3 + 1
    n = (n - 4 - 3) // 3 + 1
    n = (n - 4 - 3) // 3 + 1
    assert n == 589, n
    a.add_uint32("pyannote.num_frames", n)
    w.finish()
    return w


# --------------------------------------------------------------------------
def convert_embedding(onnx_path, out_path, fp16):
    m = onnx.load(onnx_path)
    md = meta(m)
    init = read_initializers(m)
    g = m.graph
    convs = [n for n in g.node if n.op_type == "Conv"]
    assert len(convs) == 36, len(convs)
    w = Writer(out_path, "wespeaker-resnet34", fp16)
    a = w.w
    a.add_name("wespeaker-resnet34-lm")
    a.add_license("CC-BY-4.0")
    a.add_description("WeSpeaker ResNet34-LM speaker embeddings (VoxCeleb), BatchNorm folded, "
                      "converted from the sherpa-onnx ONNX export")
    a.add_uint32("general.file_type", 1 if fp16 else 0)
    a.add_string("general.source_sha256", sha256(onnx_path))
    a.add_string("general.source_url", "https://wespeaker-1256283475.cos.ap-shanghai.myqcloud.com/models/voxceleb/voxceleb_resnet34_LM.onnx")
    a.add_uint32("wespeaker.sample_rate", int(md["sample_rate"]))
    a.add_uint32("wespeaker.n_mels", 80)
    a.add_uint32("wespeaker.embedding_dim", int(md["output_dim"]))
    channels, blocks = [32, 64, 128, 256], [3, 4, 6, 3]
    a.add_array("wespeaker.channels", channels)
    a.add_array("wespeaker.blocks", blocks)
    a.add_float32("wespeaker.stats_eps", 1e-8)
    # Kaldi fbank front-end (sherpa-onnx FeatureExtractorConfig defaults)
    a.add_string("wespeaker.fbank.window_type", "povey")
    a.add_bool("wespeaker.fbank.snip_edges", False)
    a.add_float32("wespeaker.fbank.preemph", 0.97)
    a.add_bool("wespeaker.fbank.remove_dc_offset", True)
    a.add_float32("wespeaker.fbank.low_freq", 20.0)
    a.add_float32("wespeaker.fbank.high_freq", -400.0)
    a.add_float32("wespeaker.fbank.sample_scale", 32768.0 if md.get("normalize_samples") == "0" else 1.0)
    a.add_float32("wespeaker.fbank.dither", 0.0)

    def conv(node):
        wt = init[node.input[1]]
        bias = init[node.input[2]]
        return wt, bias, [int(s) for s in next(at for at in node.attribute if at.name == "strides").ints]

    it = iter(convs)
    wt, b, s = conv(next(it))
    assert wt.shape == (32, 1, 3, 3) and s == [1, 1]
    w.tensor("resnet.conv1.weight", wt)
    w.tensor("resnet.conv1.bias", b, matrix=False)
    cin = 32
    for L, (ch, nb) in enumerate(zip(channels, blocks), start=1):
        for B in range(nb):
            stride = 2 if (B == 0 and L > 1) else 1
            for tag in ("conv1", "conv2") + (("shortcut",) if stride == 2 else ()):
                wt, b, s = conv(next(it))
                ic = cin if (tag in ("conv1", "shortcut")) else ch
                k = 1 if tag == "shortcut" else 3
                assert wt.shape == (ch, ic, k, k), (L, B, tag, wt.shape)
                assert s == ([stride, stride] if tag != "conv2" else [1, 1]), (L, B, tag, s)
                name = "resnet.layer%d.%d.%s" % (L, B, tag)
                w.tensor(name + ".weight", wt)
                w.tensor(name + ".bias", b, matrix=False)
            cin = ch
    assert next(it, None) is None
    gemm = [n for n in g.node if n.op_type == "Gemm"][0]
    w.tensor("seg_1.weight", init[gemm.input[1]])        # (256, 5120), transB=1 => already (out, in)
    w.tensor("seg_1.bias", init[gemm.input[2]], matrix=False)
    sub = [n for n in g.node if n.op_type == "Sub" and n.output[0] == "embs"][0]
    w.tensor("mean_vec", init[sub.input[1]], matrix=False)
    w.finish()
    return w


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--seg", required=True)
    ap.add_argument("--emb", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--type", choices=("f32", "f16", "both"), default="both")
    a = ap.parse_args()
    os.makedirs(a.out_dir, exist_ok=True)
    types = ("f32", "f16") if a.type == "both" else (a.type,)
    for t in types:
        for conv_fn, src, stem in ((convert_segmentation, a.seg, "pyannote-segmentation-3.0"),
                                   (convert_embedding, a.emb, "wespeaker-resnet34-lm")):
            out = os.path.join(a.out_dir, "%s-%s.gguf" % (stem, t))
            w = conv_fn(src, out, t == "f16")
            size = os.path.getsize(out)
            print("%-48s %10d bytes  sha256 %s  (%d tensors)" % (os.path.basename(out), size, sha256(out), len(w.names)))


if __name__ == "__main__":
    main()
