// pyannote segmentation 3.0 in ggml: SincNet + 4x BiLSTM + linear head.
//
// Network structure and the graph building blocks are adapted from
// lhpqaq/pyannote.cpp (MIT, Copyright (c) 2023-2024 The ggml authors, see
// LICENSE.pyannote.cpp); the GGUF layout is documented in
// tool/diarization/convert_to_gguf.py.
#pragma once
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace lsd {

struct SegConfig {
  int sample_rate = 16000;
  int window_size = 160000;  // samples per window (10 s)
  int num_frames = 589;      // output frames per window
  int num_classes = 7;       // powerset classes
  int num_speakers = 3;
  int powerset_max_classes = 2;
  int receptive_field_size = 991;
  int receptive_field_shift = 270;
};

class SegModel {
 public:
  SegModel();
  ~SegModel();
  SegModel(const SegModel &) = delete;
  SegModel &operator=(const SegModel &) = delete;

  bool load(const std::string &gguf_path, int n_threads, std::string &err);
  const SegConfig &config() const;

  // `windows` holds n_windows contiguous windows of config().window_size
  // samples. `out` receives n_windows * num_frames * num_classes log
  // probabilities (log-softmax over the classes), window-major then frame.
  // At most max_batch() windows are processed per graph run; more are looped.
  bool run(const float *windows, int n_windows, float *out, std::string &err);

  // Debugging aid: after run(), debug_output() holds the activation after
  // stage `stage` (1 wav-norm, 2 first conv + abs, 3 pool, 4 first block,
  // 5, 6 SincNet blocks, 7..10 LSTM layers; 0 = off) of the last batch.
  void set_debug_stage(int stage);
  const std::vector<float> &debug_output(std::vector<int64_t> *shape = nullptr) const;

  void set_batch(int b);
  int max_batch() const;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace lsd
