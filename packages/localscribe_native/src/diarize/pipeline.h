// The speaker-diarization pipeline on the ggml networks: pyannote
// segmentation windows -> powerset to multi-label -> one embedding per
// (window, speaker) from its non-overlapping speech -> agglomerative
// clustering -> per-frame speaker assignment -> turns.
//
// The logic follows sherpa-onnx's OfflineSpeakerDiarizationPyannoteImpl
// (Apache-2.0, Copyright (c) 2024 Xiaomi Corporation), so that results match
// what LocalScribe produced with sherpa-onnx. tool/diarization/reference.py is
// the executable specification.
#pragma once
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace lsd {

struct DiarizeParams {
  int num_speakers = -1;           // > 0: fixed number of speakers
  float threshold = 0.5f;          // clustering threshold (cosine dissimilarity)
  float min_duration_on = 0.3f;    // seconds; shorter turns are dropped
  float min_duration_off = 0.5f;   // seconds; shorter gaps within a speaker are closed
  float window_shift_ratio = 0.1f; // of the 10 s window
  int seg_batch = 4;               // windows per segmentation graph run
  int emb_workers = 0;             // embeddings computed at once; 0 = one per thread
};

struct Turn {
  float start, end;  // seconds
  int speaker;       // 0-based, in order of first appearance of the cluster
};

struct Callbacks {
  // Overall progress 0..1 (segmentation first, then embeddings). May be null.
  // Both callbacks can be called from several threads at once: keep them
  // thread-safe (an atomic store / load is enough).
  std::function<void(float)> progress;
  // Polled between work items; return true to abort. May be null.
  std::function<bool()> cancelled;
};

// Where the time of the last run() went.
struct DiarizeStats {
  double segmentation_s = 0, embeddings_s = 0, clustering_s = 0;
  int windows = 0, embeddings = 0;
};

class Diarizer {
 public:
  Diarizer();
  ~Diarizer();
  Diarizer(const Diarizer &) = delete;
  Diarizer &operator=(const Diarizer &) = delete;

  bool load(const std::string &seg_gguf, const std::string &emb_gguf, int n_threads, std::string &err);

  // 16 kHz mono float samples in [-1, 1]. Turns are sorted by start time, then
  // speaker. On failure returns false with err set; err == "cancelled" when
  // the callbacks asked to stop. Silence yields an empty list.
  const DiarizeStats &stats() const;

  bool run(const float *audio, long n_samples, const DiarizeParams &params, const Callbacks &cb,
           std::vector<Turn> &turns, std::string &err);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace lsd
