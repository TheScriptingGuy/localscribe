#!/usr/bin/env python3
"""Runs diarize_cli on WAV files and compares everything it can dump with the
onnxruntime reference written by reference.py (same --out directory).

    python -P tool/diarization/reference.py --seg seg.onnx --emb emb.onnx --out ref --wav a.wav b.wav
    python -P tool/diarization/convert_to_gguf.py --seg seg.onnx --emb emb.onnx --out-dir gguf
    python -P tool/diarization/parity.py --cli build/diarize_cli --ref ref --gguf gguf \
        --wav a.wav b.wav --type f32

Per file it reports the segmentation log-prob error (max abs diff, correlation,
argmax agreement), the fbank error, and the embedding error (max abs diff and
the worst cosine similarity), plus the native run times.
"""
import argparse
import os
import re
import subprocess
import sys
import tempfile

import numpy as np


def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("failed: %s\n%s%s" % (" ".join(cmd), r.stdout, r.stderr))
    return r.stdout


def diff(x, y):
    x, y = x.astype(np.float64), y.astype(np.float64)
    d = np.abs(x - y)
    corr = np.corrcoef(x.ravel(), y.ravel())[0, 1] if x.std() > 0 and y.std() > 0 else float("nan")
    return d.max(), corr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True, help="path to diarize_cli")
    ap.add_argument("--ref", required=True, help="reference.py output directory")
    ap.add_argument("--gguf", required=True, help="directory with the converted models")
    ap.add_argument("--wav", nargs="+", required=True)
    ap.add_argument("--type", default="f32", choices=("f32", "f16"))
    ap.add_argument("--threads", default="4")
    a = ap.parse_args()
    seg = os.path.join(a.gguf, "pyannote-segmentation-3.0-%s.gguf" % a.type)
    emb = os.path.join(a.gguf, "wespeaker-resnet34-lm-%s.gguf" % a.type)
    tmp = tempfile.mkdtemp(prefix="diar_parity_")
    print("model type %s, %s threads" % (a.type, a.threads))
    for wav in a.wav:
        name = os.path.splitext(os.path.basename(wav))[0]
        ref = lambda ext: os.path.join(a.ref, name + ext)
        out = lambda ext: os.path.join(tmp, name + ext)
        print("== %s" % name)
        o = run([a.cli, "seg", "--model", seg, "--wav", wav, "--out", out(".seg.npy"), "--threads", a.threads])
        m = re.search(r"run ([0-9.]+) s", o)
        n, y = np.load(out(".seg.npy")), np.load(ref(".seg_frames.npy"))
        mx, corr = diff(n, y)
        agree = (n.argmax(-1) == y.argmax(-1)).mean() * 100
        print("  segmentation  max|diff| %.2e  corr %.8f  argmax agreement %.4f%%  (native %s s)" % (mx, corr, agree, m.group(1)))
        run([a.cli, "fbank", "--wav", wav, "--out", out(".fbank.npy")])
        mx, corr = diff(np.load(out(".fbank.npy")), np.load(ref(".fbank_full.npy")))
        print("  fbank         max|diff| %.2e  corr %.8f" % (mx, corr))
        if os.path.exists(ref(".embeddings.npy")):
            o = run([a.cli, "emb", "--model", emb, "--wav", wav, "--pairs", ref(".pairs.txt"),
                     "--out", out(".emb.npy"), "--threads", a.threads])
            m = re.search(r"network ([0-9.]+) s", o)
            n, y = np.load(out(".emb.npy")), np.load(ref(".embeddings.npy"))
            mx, _ = diff(n, y)
            cos = (n * y).sum(1) / (np.linalg.norm(n, axis=1) * np.linalg.norm(y, axis=1))
            print("  embeddings    max|diff| %.2e  cosine min %.6f mean %.6f  (%d vectors, native network %s s)" % (
                mx, cos.min(), cos.mean(), len(n), m.group(1)))


if __name__ == "__main__":
    main()
