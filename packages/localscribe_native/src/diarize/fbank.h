// Kaldi-compatible log-mel filterbank features, as the WeSpeaker embedding
// model expects them.
//
// Reimplements what sherpa-onnx gets from kaldi-native-fbank for this model
// (povey window, snip_edges = false with reflected edges, 25 ms / 10 ms,
// pre-emphasis 0.97, DC removal, FFT padded to 512, power spectrum, 80 mel
// bins from 20 Hz to Nyquist - 400 Hz, natural log, no dither, no energy
// column). The algorithm is Kaldi's (Apache-2.0); the structure of this file
// follows lhpqaq/pyannote.cpp's common_audio.cpp (MIT, Copyright (c) 2023-2024
// The ggml authors, see LICENSE.pyannote.cpp).
#pragma once
#include <vector>

namespace lsd {

struct FbankOptions {
  int sample_rate = 16000;
  int num_bins = 80;
  float frame_shift_ms = 10.f;
  float frame_length_ms = 25.f;
  float preemph = 0.97f;
  float low_freq = 20.f;
  float high_freq = -400.f;  // <= 0: offset from Nyquist
  float sample_scale = 32768.f;  // input is [-1, 1]; the model was trained on int16 range
};

class Fbank {
 public:
  explicit Fbank(const FbankOptions &opts = FbankOptions());

  // Number of frames for n samples (snip_edges = false: (n + shift/2) / shift).
  int num_frames(long n_samples) const;

  // Computes all frames at once; `out` is resized to num_frames * num_bins
  // (row-major, one row per frame).
  void compute(const float *samples, long n_samples, std::vector<float> &out) const;

  int num_bins() const { return opts_.num_bins; }

 private:
  FbankOptions opts_;
  int frame_len_, frame_shift_, fft_size_;
  std::vector<double> window_;                 // povey
  std::vector<std::vector<float>> mel_w_;      // [bin] -> weights over fft bins [first_, first_+size)
  std::vector<int> mel_first_;
  std::vector<double> cos_, sin_;              // FFT twiddles
  std::vector<int> bitrev_;

  void fft(std::vector<double> &re, std::vector<double> &im) const;
};

}  // namespace lsd
