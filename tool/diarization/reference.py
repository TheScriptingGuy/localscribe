#!/usr/bin/env python3
"""Reference outputs for the ggml diarizer: the app's current ONNX pipeline.

Runs the two models LocalScribe downloads today
  * pyannote segmentation 3.0   (pyannote-segmentation-3.0.onnx)
  * WeSpeaker ResNet34-LM       (wespeaker_en_voxceleb_resnet34_LM.onnx)
through onnxruntime, re-implementing sherpa-onnx 2.0.1's
`OfflineSpeakerDiarizationPyannoteImpl` step by step so that every
intermediate result can be dumped for comparison with the native engine:

  <out>/<name>.seg_frames.npy   (n_chunks, 589, 7) float32  log-softmax output
  <out>/<name>.seg_input.json   chunking parameters (window, shift, n_samples)
  <out>/<name>.embeddings.npy   (n_pairs, 256) float32       raw (not normalised)
  <out>/<name>.pairs.json       [(chunk, speaker, [[start, end], ...]), ...]
  <out>/<name>.pairs.txt        the same, one pair per line, for diarize_cli emb
  <out>/<name>.fbank_full.npy   (frames, 80) float32          Kaldi fbank of the
                                                              whole file, x32768
  <out>/<name>.turns.json       final speaker turns [[start, end, speaker], ...]
  <out>/<name>.sherpa_turns.json  real sherpa-onnx output (if the pip package
                                  is installed), for ground truth
  <out>/<name>.timing.json      wall-clock seconds per stage

Parameters are the ones lib/services/diarization/local_diarizer.dart uses:
clustering threshold 0.5 (or a fixed number of speakers), min_duration_on 0.3,
min_duration_off 0.5, window shift ratio 0.1 (sherpa default).

Dependencies: numpy, scipy, soundfile, onnxruntime, kaldi-native-fbank and,
optionally, sherpa-onnx==2.0.1. `pip install --user ...` is enough. Note that
`python -I` ignores user-site packages, so run it as

    python -P tool/diarization/reference.py --seg seg.onnx --emb emb.onnx \
        --wav recording.wav --out outdir

(-P keeps the current directory off sys.path; use -I inside a venv.)

The pipeline follows sherpa-onnx (Apache-2.0, Copyright 2024 Xiaomi
Corporation), offline-speaker-diarization-pyannote-impl.h and fast-clustering.cc.
"""
import argparse
import json
import math
import os
import time

import numpy as np
import onnxruntime as ort
import soundfile as sf

SAMPLE_RATE = 16000
THRESHOLD = 0.5
MIN_DURATION_ON = 0.3
MIN_DURATION_OFF = 0.5
WINDOW_SHIFT_RATIO = 0.1


# --------------------------------------------------------------------------
# audio
# --------------------------------------------------------------------------
def load_wav(path):
    """Mono float32 in [-1, 1] at 16 kHz (resampled if necessary)."""
    x, sr = sf.read(path, dtype="float32", always_2d=True)
    x = x.mean(axis=1)
    if sr != SAMPLE_RATE:
        from scipy.signal import resample_poly
        from math import gcd
        g = gcd(sr, SAMPLE_RATE)
        x = resample_poly(x, SAMPLE_RATE // g, sr // g).astype(np.float32)
    return np.ascontiguousarray(x, dtype=np.float32)


# --------------------------------------------------------------------------
# segmentation
# --------------------------------------------------------------------------
class Segmentation:
    def __init__(self, path, threads):
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        self.sess = ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])
        m = self.sess.get_modelmeta().custom_metadata_map
        self.window_size = int(m["window_size"])
        self.receptive_field_size = int(m["receptive_field_size"])
        self.receptive_field_shift = int(m["receptive_field_shift"])
        self.num_speakers = int(m["num_speakers"])
        self.powerset_max_classes = int(m["powerset_max_classes"])
        self.num_classes = int(m["num_classes"])
        self.window_shift = min(self.window_size, max(1, int(WINDOW_SHIFT_RATIO * self.window_size)))
        self.input_name = self.sess.get_inputs()[0].name

    def chunk(self, p):
        return self.sess.run(None, {self.input_name: p.reshape(1, 1, -1)})[0][0]

    def run(self, audio):
        """List of (frames, 7) log-probs; chunking exactly as sherpa does."""
        n, ws, sh = len(audio), self.window_size, self.window_shift
        if n <= ws:
            buf = np.zeros(ws, np.float32)
            buf[:n] = audio
            return [self.chunk(buf)]
        num_chunks = (n - ws) // sh + 1
        has_last = (n - ws) % sh > 0
        out = [self.chunk(audio[i * sh:i * sh + ws]) for i in range(num_chunks)]
        if has_last:
            buf = np.zeros(ws, np.float32)
            p = num_chunks * sh
            buf[:n - p] = audio[p:]
            out.append(self.chunk(buf))
        return out

    def powerset_mapping(self):
        ns = self.num_speakers
        mp = np.zeros((self.num_classes, ns), np.int32)
        k = 1
        for j in range(ns):
            mp[k, j] = 1
            k += 1
        if self.powerset_max_classes >= 2:
            for j in range(ns):
                for m in range(j + 1, ns):
                    mp[k, j] = 1
                    mp[k, m] = 1
                    k += 1
        return mp


# --------------------------------------------------------------------------
# embedding
# --------------------------------------------------------------------------
def kaldi_fbank(samples):
    """Fbank exactly as sherpa-onnx builds it for the WeSpeaker model
    (kaldi-native-fbank, povey window, snip_edges=False, 80 bins, 20 Hz to
    Nyquist-400, no dither, samples scaled by 32768 because the model has
    normalize_samples=0)."""
    import kaldi_native_fbank as knf
    o = knf.FbankOptions()
    o.frame_opts.dither = 0.0
    o.frame_opts.snip_edges = False
    o.frame_opts.samp_freq = SAMPLE_RATE
    o.frame_opts.frame_shift_ms = 10.0
    o.frame_opts.frame_length_ms = 25.0
    o.frame_opts.remove_dc_offset = True
    o.frame_opts.preemph_coeff = 0.97
    o.frame_opts.window_type = "povey"
    o.frame_opts.round_to_power_of_two = True
    o.mel_opts.num_bins = 80
    o.mel_opts.low_freq = 20.0
    o.mel_opts.high_freq = -400.0
    f = knf.OnlineFbank(o)
    f.accept_waveform(SAMPLE_RATE, (samples * 32768.0).astype(np.float32).tolist())
    f.input_finished()
    n = f.num_frames_ready
    if n == 0:
        return np.zeros((0, 80), np.float32)
    return np.stack([np.asarray(f.get_frame(i), np.float32) for i in range(n)])


class Embedder:
    def __init__(self, path, threads):
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        self.sess = ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])
        self.input_name = self.sess.get_inputs()[0].name

    def embed_feats(self, feats):
        return self.sess.run(None, {self.input_name: feats[None]})[0][0]

    def embed(self, samples):
        return self.embed_feats(kaldi_fbank(samples))


# --------------------------------------------------------------------------
# pipeline (port of offline-speaker-diarization-pyannote-impl.h)
# --------------------------------------------------------------------------
def to_multilabel(seg_out, mapping):
    return mapping[np.argmax(seg_out, axis=1)]


def speakers_per_frame(labels, m):
    nc = len(labels)
    nf = (m.window_size + (nc - 1) * m.window_shift) // m.receptive_field_shift + 1
    count = np.zeros(nf, np.float32)
    weight = np.zeros(nf, np.float32)
    for i, lab in enumerate(labels):
        start = int(np.float32(i) * m.window_shift / m.receptive_field_shift + 0.5)
        count[start:start + len(lab)] += lab.sum(axis=1)
        weight[start:start + len(lab)] += 1
    return ((count / (weight + 1e-12) + 0.5).astype(np.int32))


def exclude_overlap(labels):
    out = []
    for lab in labels:
        new = np.zeros_like(lab)
        keep = lab.sum(axis=1) < 2
        new[keep] = lab[keep]
        out.append(new)
    return out


def chunk_speaker_sample_indexes(labels, m):
    pairs, samples = [], []
    for ci, lab in enumerate(exclude_overlap(labels)):
        t = lab.T  # (speakers, frames)
        nf = t.shape[1]
        off = ci * m.window_shift
        for si in range(m.num_speakers):
            d = t[si]
            if d.sum() < 10:
                continue
            segs, active, start = [], False, 0
            for k in range(nf):
                if d[k] != 0:
                    if not active:
                        active, start = True, k
                elif active:
                    active = False
                    segs.append((int(np.float32(start) / nf * m.window_size + off),
                                 int(np.float32(k) / nf * m.window_size + off)))
            if active:
                segs.append((int(np.float32(start) / nf * m.window_size + off),
                             int(np.float32(nf - 1) / nf * m.window_size + off)))
            pairs.append((ci, si))
            samples.append(segs)
    return pairs, samples


def cutree_k(n, merge, nclust):
    """fastcluster's cutree_k (R convention merge matrix, 1-based, <0 = leaf)."""
    labels = np.zeros(n, np.int32)
    if nclust > n or nclust < 2:
        return labels
    last_merge = [0] * n
    for k in range(1, n - nclust + 1):
        m1, m2 = merge[k - 1]
        if m1 < 0 and m2 < 0:
            last_merge[-m1 - 1] = last_merge[-m2 - 1] = k
        elif m1 < 0 or m2 < 0:
            if m1 < 0:
                j, m1 = -m1, m2
            else:
                j = -m2
            for l in range(n):
                if last_merge[l] == m1:
                    last_merge[l] = k
            last_merge[j - 1] = k
        else:
            for l in range(n):
                if last_merge[l] == m1 or last_merge[l] == m2:
                    last_merge[l] = k
    label, z = 0, {}
    for j in range(n):
        if last_merge[j] == 0:
            labels[j] = label
            label += 1
        else:
            if last_merge[j] not in z:
                z[last_merge[j]] = label
                label += 1
            labels[j] = z[last_merge[j]]
    return labels


def scipy_to_r_merge(Z, n):
    """scipy linkage matrix -> R-style merge matrix used by cutree_k."""
    merge = np.zeros((n - 1, 2), np.int64)
    for i, (a, b, _, _) in enumerate(Z):
        a, b = int(a), int(b)
        merge[i, 0] = -(a + 1) if a < n else (a - n + 1)
        merge[i, 1] = -(b + 1) if b < n else (b - n + 1)
    return merge


def cluster(emb, num_clusters=-1, threshold=THRESHOLD):
    """Complete-linkage agglomerative clustering on cosine dissimilarity, cut by
    height (< threshold) or into a fixed number of clusters; as sherpa's
    FastClustering (fastcluster HCLUST_METHOD_COMPLETE + cutree_cdist/_k)."""
    from scipy.cluster.hierarchy import linkage
    n = len(emb)
    if n == 0:
        return np.zeros(0, np.int32)
    if n == 1:
        return np.zeros(1, np.int32)
    e = emb / np.maximum(np.linalg.norm(emb, axis=1, keepdims=True), 1e-30)
    sim = e.astype(np.float64) @ e.astype(np.float64).T
    dis = np.maximum(1.0 - sim, 0.0)
    iu = np.triu_indices(n, 1)
    Z = linkage(dis[iu], method="complete")
    merge = scipy_to_r_merge(Z, n)
    if num_clusters > 0:
        return cutree_k(n, merge, num_clusters)
    k = 0
    while k < n - 1 and Z[k, 2] < threshold:
        k += 1
    return cutree_k(n, merge, n - k)


def relabel(labels, max_cluster, pair_to_cluster):
    out = []
    for ci, lab in enumerate(labels):
        new = np.zeros((lab.shape[0], max_cluster + 1), np.int32)
        t = lab.T
        for si in range(t.shape[0]):
            c = pair_to_cluster.get((ci, si))
            if c is None or c < 0 or c >= new.shape[1]:
                continue
            new[t[si] == 1, c] = 1
        out.append(new)
    return out


def speaker_count(labels, num_samples, m):
    nc = len(labels)
    nf = (m.window_size + (nc - 1) * m.window_shift) // m.receptive_field_shift + 1
    count = np.zeros((nf, labels[0].shape[1]), np.int32)
    for i, lab in enumerate(labels):
        start = int(np.float32(i) * m.window_shift / m.receptive_field_shift + 0.5)
        count[start:start + lab.shape[0]] += lab
    if (num_samples - m.window_size) % m.window_shift > 0:
        last = min(num_samples // m.receptive_field_shift, count.shape[0] - 1)
        return count[:last + 1]
    return count


def finalize_labels(count, spf):
    out = np.zeros_like(count)
    for i in range(count.shape[0]):
        k = int(spf[i])
        if k == 0:
            continue
        # sherpa's TopkIndex: partial sort, descending, stable w.r.t. index
        order = sorted(range(count.shape[1]), key=lambda c: (-count[i, c], c))
        for c in order[:k]:
            out[i, c] = 1
    return out


def merge_segments(segs, gap):
    changed = True
    while changed:
        changed = False
        for i in range(len(segs) - 1):
            a, b = segs[i], segs[i + 1]
            if a[1] < b[0] and a[1] + gap >= b[0]:
                segs[i] = (a[0], b[1])
            elif b[1] < a[0] and b[1] + gap >= a[0]:
                segs[i] = (b[0], a[1])
            else:
                continue
            del segs[i + 1]
            changed = True
            break
    return segs


def compute_result(final, m):
    t = final.T
    ns, nf = t.shape
    scale = np.float32(m.receptive_field_shift) / SAMPLE_RATE
    offset = np.float32(0.5 * m.receptive_field_size / SAMPLE_RATE)
    turns = []
    for s in range(ns):
        segs = []
        active = t[s, 0] > 0
        start = 0 if active else -1
        for f in range(1, nf):
            if active:
                if t[s, f] == 0:
                    segs.append((float(start * scale + offset), float(f * scale + offset)))
                    active = False
            elif t[s, f] == 1:
                active, start = True, f
        if active:
            segs.append((float(start * scale + offset), float((nf - 1) * scale + offset)))
        segs = merge_segments(segs, MIN_DURATION_OFF)
        for a, b in segs:
            if b - a > MIN_DURATION_ON:
                turns.append((a, b, s))
    turns.sort(key=lambda r: (r[0], r[2]))
    return turns


def one_chunk_case(final, n, m):
    # C++ remainder (sherpa): negative for n < window_size, so no trimming then
    if math.fmod(n - m.window_size, m.window_shift) > 0:
        keep = min(n // m.receptive_field_shift, final.shape[0])
        final = final[:keep]
    return compute_result(final, m)


def diarize(audio, seg, emb, num_speakers=-1, dump=None):
    t = {}
    n = len(audio)
    t0 = time.perf_counter()
    seg_out = seg.run(audio)
    t["segmentation"] = time.perf_counter() - t0
    if dump is not None:
        dump["seg_frames"] = np.stack(seg_out).astype(np.float32)
    mapping = seg.powerset_mapping()
    labels = [to_multilabel(s, mapping) for s in seg_out]
    if len(labels) == 1:
        return one_chunk_case(labels[0], n, seg), t
    spf = speakers_per_frame(labels, seg)
    if spf.max() == 0:
        return [], t
    pairs, samples = chunk_speaker_sample_indexes(labels, seg)
    t0 = time.perf_counter()
    embs, valid = [], []
    for k, segs in enumerate(samples):
        chunks = [audio[a:min(b, n)] for a, b in segs if min(b, n) - a > 0]
        e = emb.embed(np.concatenate(chunks)) if chunks else np.full(256, np.nan, np.float32)
        if not np.isnan(e).any():
            embs.append(e)
            valid.append(k)
    t["embedding"] = time.perf_counter() - t0
    embs = np.asarray(embs, np.float32).reshape(-1, 256)
    if dump is not None:
        dump["embeddings"] = embs
        dump["pairs"] = [(int(pairs[k][0]), int(pairs[k][1]), [list(map(int, s)) for s in samples[k]])
                         for k in valid]
    pairs = [pairs[k] for k in valid]
    t0 = time.perf_counter()
    cl = cluster(embs, num_speakers, THRESHOLD)
    t["clustering"] = time.perf_counter() - t0
    if len(cl) == 0:
        return [], t
    mapc = {p: int(c) for p, c in zip(pairs, cl)}
    new = relabel(labels, int(cl.max()), mapc)
    count = speaker_count(new, n, seg)
    final = finalize_labels(count, spf)
    return compute_result(final, seg), t


def sherpa_reference(seg_path, emb_path, audio, num_speakers, threads):
    try:
        import sherpa_onnx as so
    except ImportError:
        return None, None
    cfg = so.OfflineSpeakerDiarizationConfig(
        segmentation=so.OfflineSpeakerSegmentationModelConfig(
            pyannote=so.OfflineSpeakerSegmentationPyannoteModelConfig(model=seg_path),
            num_threads=threads),
        embedding=so.SpeakerEmbeddingExtractorConfig(model=emb_path, num_threads=threads),
        clustering=so.FastClusteringConfig(num_clusters=num_speakers if num_speakers > 0 else -1,
                                           threshold=THRESHOLD),
        min_duration_on=MIN_DURATION_ON,
        min_duration_off=MIN_DURATION_OFF,
    )
    sd = so.OfflineSpeakerDiarization(cfg)
    t0 = time.perf_counter()
    r = sd.process(audio).sort_by_start_time()
    dt = time.perf_counter() - t0
    return [(float(s.start), float(s.end), int(s.speaker)) for s in r], dt


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seg", required=True, help="pyannote-segmentation-3.0.onnx")
    ap.add_argument("--emb", required=True, help="wespeaker_en_voxceleb_resnet34_LM.onnx")
    ap.add_argument("--wav", required=True, nargs="+", help="one or more WAV files")
    ap.add_argument("--out", required=True, help="output directory")
    ap.add_argument("--num-speakers", type=int, default=-1, help="fixed speaker count (default: threshold %.1f)" % THRESHOLD)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--seconds", type=float, default=0, help="only use the first N seconds (0 = all)")
    ap.add_argument("--no-sherpa", action="store_true", help="skip the real sherpa-onnx run")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)

    seg = Segmentation(a.seg, a.threads)
    emb = Embedder(a.emb, a.threads)
    for wav in a.wav:
        name = os.path.splitext(os.path.basename(wav))[0]
        audio = load_wav(wav)
        if a.seconds > 0:
            audio = audio[:int(a.seconds * SAMPLE_RATE)]
            name += "_%ds" % int(a.seconds)
        print("==", name, "%.1f s" % (len(audio) / SAMPLE_RATE))
        dump = {}
        turns, timing = diarize(audio, seg, emb, a.num_speakers, dump)
        timing["total"] = sum(timing.values())
        p = os.path.join(a.out, name)
        if "seg_frames" in dump:
            np.save(p + ".seg_frames.npy", dump["seg_frames"])
        np.save(p + ".audio_f32.npy", audio)
        json.dump({"window_size": seg.window_size, "window_shift": seg.window_shift,
                   "n_samples": len(audio), "receptive_field_size": seg.receptive_field_size,
                   "receptive_field_shift": seg.receptive_field_shift}, open(p + ".seg_input.json", "w"))
        if "embeddings" in dump:
            np.save(p + ".embeddings.npy", dump["embeddings"])
            json.dump(dump["pairs"], open(p + ".pairs.json", "w"))
            with open(p + ".pairs.txt", "w") as f:  # for diarize_cli emb: chunk speaker start end [start end ...]
                for c, s, iv in dump["pairs"]:
                    f.write("%d %d %s\n" % (c, s, " ".join("%d %d" % (a, b) for a, b in iv)))
        np.save(p + ".fbank_full.npy", kaldi_fbank(audio))
        json.dump([list(t) for t in turns], open(p + ".turns.json", "w"), indent=1)
        sh, sh_t = (None, None) if a.no_sherpa else sherpa_reference(a.seg, a.emb, audio, a.num_speakers, a.threads)
        if sh is not None:
            json.dump([list(t) for t in sh], open(p + ".sherpa_turns.json", "w"), indent=1)
            timing["sherpa_total"] = sh_t
        json.dump(timing, open(p + ".timing.json", "w"), indent=1)
        print("  turns: %d, speakers: %d, timing: %s" % (
            len(turns), len({t[2] for t in turns}), {k: round(v, 2) for k, v in timing.items()}))
        if sh is not None:
            print("  sherpa: turns %d, speakers %d; identical to ours: %s" % (
                len(sh), len({t[2] for t in sh}),
                len(sh) == len(turns) and all(abs(x[0] - y[0]) < 1e-3 and abs(x[1] - y[1]) < 1e-3 and x[2] == y[2]
                                              for x, y in zip(sh, turns))))


if __name__ == "__main__":
    main()
