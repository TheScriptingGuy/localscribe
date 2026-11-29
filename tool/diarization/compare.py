#!/usr/bin/env python3
"""Compares an array dumped by the native diarize_cli against the onnxruntime
reference written by reference.py: max abs diff, mean abs diff, correlation and
(for embeddings) the per-row cosine similarity.

    python -P tool/diarization/compare.py native.npy reference.npy [--cosine]
"""
import argparse
import sys

import numpy as np


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("native")
    ap.add_argument("reference")
    ap.add_argument("--cosine", action="store_true", help="also report cosine similarity per row (embeddings)")
    ap.add_argument("--argmax", action="store_true", help="also report argmax agreement over the last axis")
    a = ap.parse_args()
    x = np.load(a.native).astype(np.float64)
    y = np.load(a.reference).astype(np.float64)
    if x.shape != y.shape:
        print("shape mismatch: native %s vs reference %s" % (x.shape, y.shape))
        sys.exit(1)
    d = np.abs(x - y)
    xf, yf = x.ravel(), y.ravel()
    corr = np.corrcoef(xf, yf)[0, 1] if xf.std() > 0 and yf.std() > 0 else float("nan")
    print("shape %s  max|diff| %.3e  mean|diff| %.3e  corr %.8f" % (x.shape, d.max(), d.mean(), corr))
    if a.cosine:
        xr, yr = x.reshape(len(x), -1), y.reshape(len(y), -1)
        cos = (xr * yr).sum(1) / (np.linalg.norm(xr, axis=1) * np.linalg.norm(yr, axis=1))
        print("cosine similarity: min %.6f mean %.6f" % (cos.min(), cos.mean()))
    if a.argmax:
        ax, ay = x.argmax(-1), y.argmax(-1)
        print("argmax agreement: %.4f%% (%d of %d frames differ)" % (100 * (ax == ay).mean(), (ax != ay).sum(), ax.size))


if __name__ == "__main__":
    main()
