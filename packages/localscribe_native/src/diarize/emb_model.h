// WeSpeaker ResNet34-LM speaker embedding network in ggml.
//
// Graph structure after lhpqaq/pyannote.cpp (MIT, Copyright (c) 2023-2024 The
// ggml authors, see LICENSE.pyannote.cpp); GGUF layout documented in
// tool/diarization/convert_to_gguf.py.
#pragma once
#include <memory>
#include <string>
#include <vector>

namespace lsd {

class EmbModel {
 public:
  EmbModel();
  ~EmbModel();
  EmbModel(const EmbModel &) = delete;
  EmbModel &operator=(const EmbModel &) = delete;

  bool load(const std::string &gguf_path, int n_threads, std::string &err);

  // Fused direct 3x3 kernel (default) or ggml im2col + matmul (for comparison).
  void set_direct_conv(bool on);

  int dim() const;      // 256
  int n_mels() const;   // 80
  int sample_rate() const;
  float fbank_sample_scale() const;  // the model wants int16-range samples

  // fbank: row-major (n_frames, n_mels) log-mel features. `out` receives dim()
  // floats: the raw embedding (not length-normalised). Fewer than 9 frames
  // give NaN, like the ONNX model.
  // `worker` selects an execution context (see set_workers); calls with
  // different workers may run concurrently from different threads.
  bool compute(const float *fbank, int n_frames, float *out, std::string &err, int worker = 0);

  // n_workers independent contexts, each running its graph on
  // threads_per_worker threads. Fewer big graphs in parallel (n_workers > 1,
  // 1 thread each) scale better than one graph on many threads. Call before
  // the first compute; each worker holds its own compute buffer.
  void set_workers(int n_workers, int threads_per_worker);
  int n_workers() const;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace lsd
