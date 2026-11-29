// See pipeline.h. Port of sherpa-onnx's offline-speaker-diarization-pyannote-impl.h
// (Apache-2.0, Copyright (c) 2024 Xiaomi Corporation). Arithmetic types (float
// versus int, where a conversion truncates) are kept as in the original so the
// frame and sample indexes come out identical.
#include "pipeline.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <map>
#include <mutex>
#include <numeric>
#include <thread>

#include "ahc.h"
#include "emb_model.h"
#include "fbank.h"
#include "seg_model.h"

namespace lsd {

namespace {

using Labels = std::vector<uint8_t>;  // [frames][speakers], row-major, 0/1

struct Pair {
  int chunk, speaker;
  std::vector<std::pair<int32_t, int32_t>> samples;  // [start, end) sample ranges
};

// Powerset class -> speaker set, as pyannote's Powerset (max 2 speakers).
std::vector<uint8_t> powerset_mapping(const SegConfig &c) {
  const int ns = c.num_speakers;
  std::vector<uint8_t> m((size_t)c.num_classes * ns, 0);
  int k = 1;
  for (int j = 0; j < ns; ++j, ++k) m[(size_t)k * ns + j] = 1;
  if (c.powerset_max_classes >= 2) {
    for (int j = 0; j < ns; ++j) {
      for (int q = j + 1; q < ns; ++q, ++k) {
        m[(size_t)k * ns + j] = 1;
        m[(size_t)k * ns + q] = 1;
      }
    }
  }
  return m;
}

struct Geometry {
  int window_size, window_shift, rf_size, rf_shift, num_speakers, sample_rate;
  int num_frames_total(int num_chunks) const {
    return (window_size + (num_chunks - 1) * window_shift) / rf_shift + 1;
  }
  // first output frame of chunk i
  int chunk_start_frame(int i) const {
    return (int32_t)((float)i * window_shift / rf_shift + 0.5);
  }
};

std::vector<int32_t> speakers_per_frame(const std::vector<Labels> &labels, const Geometry &g) {
  const int nc = (int)labels.size();
  const int nf = g.num_frames_total(nc);
  std::vector<float> count(nf, 0.f), weight(nf, 0.f);
  const int ns = g.num_speakers;
  for (int i = 0; i < nc; ++i) {
    const int start = g.chunk_start_frame(i);
    const int rows = (int)(labels[i].size() / ns);
    for (int r = 0; r < rows; ++r) {
      float s = 0.f;
      for (int k = 0; k < ns; ++k) s += labels[i][(size_t)r * ns + k];
      count[start + r] += s;
      weight[start + r] += 1.f;
    }
  }
  std::vector<int32_t> out(nf);
  for (int f = 0; f < nf; ++f) out[f] = (int32_t)(count[f] / (weight[f] + 1e-12f) + 0.5f);
  return out;
}

// For each chunk and speaker with at least 10 frames of single-speaker speech,
// the sample ranges of that speech.
std::vector<Pair> chunk_speaker_pairs(const std::vector<Labels> &labels, const Geometry &g) {
  std::vector<Pair> out;
  const int ns = g.num_speakers;
  for (int ci = 0; ci < (int)labels.size(); ++ci) {
    const Labels &lab = labels[ci];
    const int nf = (int)(lab.size() / ns);
    const int32_t offset = ci * g.window_shift;
    // overlap frames (two or more speakers) are excluded
    std::vector<uint8_t> keep(nf);
    for (int r = 0; r < nf; ++r) {
      int s = 0;
      for (int k = 0; k < ns; ++k) s += lab[(size_t)r * ns + k];
      keep[r] = s < 2;
    }
    for (int sp = 0; sp < ns; ++sp) {
      int total = 0;
      for (int r = 0; r < nf; ++r) total += keep[r] ? lab[(size_t)r * ns + sp] : 0;
      if (total < 10) continue;
      Pair p{ci, sp, {}};
      bool active = false;
      int start_index = 0;
      for (int k = 0; k != nf; ++k) {
        const bool on = keep[k] && lab[(size_t)k * ns + sp] != 0;
        if (on) {
          if (!active) {
            active = true;
            start_index = k;
          }
        } else if (active) {
          active = false;
          const int32_t s = (int32_t)((float)start_index / nf * g.window_size + offset);
          const int32_t e = (int32_t)((float)k / nf * g.window_size + offset);
          p.samples.emplace_back(s, e);
        }
      }
      if (active) {
        const int32_t s = (int32_t)((float)start_index / nf * g.window_size + offset);
        const int32_t e = (int32_t)((float)(nf - 1) / nf * g.window_size + offset);
        p.samples.emplace_back(s, e);
      }
      out.push_back(std::move(p));
    }
  }
  return out;
}

struct Seg {
  float start, end;
};

// Merges segments of one speaker whose gap is at most `gap` (sherpa's
// OfflineSpeakerDiarizationSegment::Merge applied until nothing changes).
void merge_segments(std::vector<Seg> &segs, float gap) {
  bool changed = true;
  while (changed) {
    changed = false;
    for (int i = 0; i < (int)segs.size() - 1; ++i) {
      const Seg a = segs[i], b = segs[i + 1];
      if (a.end < b.start && a.end + gap >= b.start) {
        segs[i] = {a.start, b.end};
      } else if (b.end < a.start && b.end + gap >= a.start) {
        segs[i] = {b.start, a.end};
      } else {
        continue;
      }
      segs.erase(segs.begin() + i + 1);
      changed = true;
      break;
    }
  }
}

// final: [frames][speakers] 0/1
void compute_result(const std::vector<uint8_t> &final_labels, int num_frames, int num_speakers,
                    const Geometry &g, const DiarizeParams &p, std::vector<Turn> &turns) {
  const float scale = (float)g.rf_shift / g.sample_rate;
  const float offset = 0.5 * g.rf_size / g.sample_rate;
  for (int s = 0; s < num_speakers; ++s) {
    auto at = [&](int f) { return final_labels[(size_t)f * num_speakers + s]; };
    std::vector<Seg> segs;
    if (num_frames <= 0) continue;
    bool active = at(0) > 0;
    int start_index = active ? 0 : -1;
    for (int f = 1; f != num_frames; ++f) {
      if (active) {
        if (at(f) == 0) {
          segs.push_back({start_index * scale + offset, f * scale + offset});
          active = false;
        }
      } else if (at(f) == 1) {
        active = true;
        start_index = f;
      }
    }
    if (active) segs.push_back({start_index * scale + offset, (num_frames - 1) * scale + offset});
    merge_segments(segs, p.min_duration_off);
    for (const Seg &sg : segs) {
      if (sg.end - sg.start > p.min_duration_on) turns.push_back({sg.start, sg.end, s});
    }
  }
  std::sort(turns.begin(), turns.end(), [](const Turn &a, const Turn &b) {
    return a.start < b.start || (a.start == b.start && a.speaker < b.speaker);
  });
}

}  // namespace

struct Diarizer::Impl {
  SegModel seg;
  EmbModel emb;
  int n_threads = 4;
  DiarizeStats stats;
};

Diarizer::Diarizer() : impl_(new Impl) {}
Diarizer::~Diarizer() = default;

bool Diarizer::load(const std::string &seg_path, const std::string &emb_path, int n_threads, std::string &err) {
  impl_->n_threads = std::max(1, n_threads);
  return impl_->seg.load(seg_path, n_threads, err) && impl_->emb.load(emb_path, n_threads, err);
}

const DiarizeStats &Diarizer::stats() const { return impl_->stats; }

namespace {
double seconds_since(std::chrono::steady_clock::time_point t) {
  return std::chrono::duration<double>(std::chrono::steady_clock::now() - t).count();
}
}  // namespace

bool Diarizer::run(const float *audio, long n, const DiarizeParams &p, const Callbacks &cb,
                   std::vector<Turn> &turns, std::string &err) {
  turns.clear();
  impl_->stats = DiarizeStats();
  if (n <= 0) return true;
  SegModel &seg = impl_->seg;
  EmbModel &emb = impl_->emb;
  const SegConfig &sc = seg.config();
  Geometry g;
  g.window_size = sc.window_size;
  g.rf_size = sc.receptive_field_size;
  g.rf_shift = sc.receptive_field_shift;
  g.num_speakers = sc.num_speakers;
  g.sample_rate = sc.sample_rate;
  double ws = (double)p.window_shift_ratio * sc.window_size;
  g.window_shift = (std::isnan(ws) || ws < 1) ? 1 : (ws > sc.window_size ? sc.window_size : (int)ws);

  auto cancelled = [&] { return cb.cancelled && cb.cancelled(); };
  auto progress = [&](float f) {
    if (cb.progress) cb.progress(f);
  };
  constexpr float kSegShare = 0.15f;

  // ---- 1. segmentation -------------------------------------------------
  auto t_seg = std::chrono::steady_clock::now();
  std::vector<long> starts;
  if (n <= sc.window_size) {
    starts.push_back(0);
  } else {
    const long full = (n - sc.window_size) / g.window_shift + 1;
    const bool has_last = ((n - sc.window_size) % g.window_shift) > 0;
    for (long i = 0; i < full + (has_last ? 1 : 0); ++i) starts.push_back(i * g.window_shift);
  }
  const int num_chunks = (int)starts.size();
  const std::vector<uint8_t> mapping = powerset_mapping(sc);
  std::vector<Labels> labels(num_chunks);
  {
    const int B = std::max(1, p.seg_batch);
    std::vector<float> windows((size_t)B * sc.window_size);
    std::vector<float> out((size_t)B * sc.num_frames * sc.num_classes);
    for (int i = 0; i < num_chunks; i += B) {
      if (cancelled()) {
        err = "cancelled";
        return false;
      }
      const int b = std::min(B, num_chunks - i);
      std::fill(windows.begin(), windows.begin() + (size_t)b * sc.window_size, 0.f);
      for (int k = 0; k < b; ++k) {
        const long len = std::min<long>(sc.window_size, n - starts[i + k]);
        if (len > 0) std::memcpy(&windows[(size_t)k * sc.window_size], audio + starts[i + k], (size_t)len * sizeof(float));
      }
      if (!seg.run(windows.data(), b, out.data(), err)) return false;
      for (int k = 0; k < b; ++k) {
        Labels &lab = labels[i + k];
        lab.resize((size_t)sc.num_frames * g.num_speakers);
        for (int f = 0; f < sc.num_frames; ++f) {
          const float *row = &out[((size_t)k * sc.num_frames + f) * sc.num_classes];
          int best = 0;
          for (int c = 1; c < sc.num_classes; ++c) {
            if (row[c] > row[best]) best = c;
          }
          std::memcpy(&lab[(size_t)f * g.num_speakers], &mapping[(size_t)best * g.num_speakers], g.num_speakers);
        }
      }
      progress(kSegShare * (float)(i + b) / num_chunks);
    }
  }

  impl_->stats.windows = num_chunks;
  impl_->stats.segmentation_s = seconds_since(t_seg);

  // ---- one window: no clustering (sherpa's HandleOneChunkSpecialCase) -----
  if (num_chunks == 1) {
    const Labels &lab = labels[0];
    int frames = (int)(lab.size() / g.num_speakers);
    if ((n - sc.window_size) % g.window_shift > 0) frames = std::min<int>(n / g.rf_shift, frames);
    // (for n <= window_size the original compares against a negative remainder)
    compute_result(lab, frames, g.num_speakers, g, p, turns);
    progress(1.f);
    return true;
  }

  // ---- 2. speakers per frame, (window, speaker) sample sets -----------------
  const std::vector<int32_t> spf = speakers_per_frame(labels, g);
  if (*std::max_element(spf.begin(), spf.end()) == 0) {
    progress(1.f);
    return true;  // no speech
  }
  std::vector<Pair> pairs = chunk_speaker_pairs(labels, g);

  // ---- 3. embeddings -----------------------------------------------------------
  // Several independent embedding graphs run at once (one thread each) rather
  // than one graph on many threads: it scales better and is easy to cancel.
  auto t_emb = std::chrono::steady_clock::now();
  FbankOptions fo;
  fo.sample_scale = emb.fbank_sample_scale();
  const Fbank fbank(fo);
  const int dim = emb.dim();
  const int n_pairs = (int)pairs.size();
  int n_workers = p.emb_workers > 0 ? p.emb_workers : impl_->n_threads;
  n_workers = std::max(1, std::min(n_workers, n_pairs));
  emb.set_workers(n_workers, n_workers == 1 ? impl_->n_threads : 1);
  std::vector<float> all_embs((size_t)n_pairs * dim);
  std::atomic<int> next{0}, done{0};
  std::atomic<bool> stop{false};
  std::mutex err_mu;
  std::string first_err;
  auto work = [&](int worker) {
    std::vector<float> samples, feats;
    while (!stop.load()) {
      const int k = next.fetch_add(1);
      if (k >= n_pairs) break;
      if (cancelled()) {
        stop = true;
        break;
      }
      samples.clear();
      for (const auto &r : pairs[k].samples) {
        const long end = std::min<long>(r.second, n);
        if (end > r.first) samples.insert(samples.end(), audio + r.first, audio + end);
      }
      fbank.compute(samples.data(), (long)samples.size(), feats);
      std::string e;
      if (!emb.compute(feats.data(), fbank.num_frames((long)samples.size()), &all_embs[(size_t)k * dim], e, worker)) {
        std::lock_guard<std::mutex> lock(err_mu);
        if (first_err.empty()) first_err = e;
        stop = true;
        break;
      }
      progress(kSegShare + (1.f - kSegShare) * (float)(done.fetch_add(1) + 1) / n_pairs);
    }
  };
  if (n_workers == 1) {
    work(0);
  } else {
    std::vector<std::thread> threads;
    for (int w = 0; w < n_workers; ++w) threads.emplace_back(work, w);
    for (std::thread &t : threads) t.join();
  }
  if (!first_err.empty()) {
    err = first_err;
    return false;
  }
  if (cancelled()) {
    err = "cancelled";
    return false;
  }
  impl_->stats.embeddings = n_pairs;
  impl_->stats.embeddings_s = seconds_since(t_emb);
  std::vector<float> embs;  // valid embeddings only (sherpa drops NaN ones)
  std::vector<int> valid;   // indexes into pairs
  for (int k = 0; k < n_pairs; ++k) {
    const float *row = &all_embs[(size_t)k * dim];
    bool nan = false;
    for (int q = 0; q < dim; ++q) nan |= std::isnan(row[q]);
    if (nan) continue;
    embs.insert(embs.end(), row, row + dim);
    valid.push_back(k);
  }
  if (valid.empty()) return true;  // sherpa: "No speakers found"

  // ---- 4. clustering, relabel, per-frame speakers -------------------------------
  auto t_cl = std::chrono::steady_clock::now();
  const std::vector<int> cl = cluster_complete_linkage(embs.data(), (int)valid.size(), dim, p.num_speakers, p.threshold);
  const int max_cluster = *std::max_element(cl.begin(), cl.end());
  const int K = max_cluster + 1;
  std::map<std::pair<int, int>, int> pair_to_cluster;
  for (size_t i = 0; i < valid.size(); ++i) {
    pair_to_cluster[{pairs[valid[i]].chunk, pairs[valid[i]].speaker}] = cl[i];
  }
  const int nf = g.num_frames_total(num_chunks);
  std::vector<int32_t> count((size_t)nf * K, 0);
  for (int ci = 0; ci < num_chunks; ++ci) {
    const int start = g.chunk_start_frame(ci);
    const int rows = (int)(labels[ci].size() / g.num_speakers);
    for (int sp = 0; sp < g.num_speakers; ++sp) {
      auto it = pair_to_cluster.find({ci, sp});
      if (it == pair_to_cluster.end() || it->second < 0 || it->second >= K) continue;
      for (int r = 0; r < rows; ++r) {
        if (labels[ci][(size_t)r * g.num_speakers + sp] == 1) count[(size_t)(start + r) * K + it->second] += 1;
      }
    }
  }
  int out_frames = nf;
  if ((n - sc.window_size) % g.window_shift > 0) {
    int last = (int)(n / g.rf_shift);
    if (last >= nf) last = nf - 1;
    out_frames = last + 1;
  }
  std::vector<uint8_t> final_labels((size_t)out_frames * K, 0);
  std::vector<int> order(K);
  for (int f = 0; f < out_frames; ++f) {
    const int k = std::max(0, std::min<int>(K, spf[f]));
    if (spf[f] == 0) continue;
    std::iota(order.begin(), order.end(), 0);
    const int32_t *row = &count[(size_t)f * K];
    std::stable_sort(order.begin(), order.end(), [&](int a, int b) { return row[a] > row[b]; });
    for (int q = 0; q < k; ++q) final_labels[(size_t)f * K + order[q]] = 1;
  }
  compute_result(final_labels, out_frames, K, g, p, turns);
  impl_->stats.clustering_s = seconds_since(t_cl);
  progress(1.f);
  return true;
}

}  // namespace lsd
