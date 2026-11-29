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

  int dim() const;      // 256
  int n_mels() const;   // 80
  int sample_rate() const;
  float fbank_sample_scale() const;  // the model wants int16-range samples

  // fbank: row-major (n_frames, n_mels) log-mel features. `out` receives dim()
  // floats: the raw embedding (not length-normalised). Fewer than 9 frames
  // give NaN, like the ONNX model.
  bool compute(const float *fbank, int n_frames, float *out, std::string &err);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace lsd
