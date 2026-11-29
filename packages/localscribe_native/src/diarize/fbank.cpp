// See fbank.h. Algorithm: Kaldi feature-window / mel-computations (Apache-2.0);
// structure after lhpqaq/pyannote.cpp (MIT, see LICENSE.pyannote.cpp).
#include "fbank.h"

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace lsd {

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr float kLogFloor = 1.1920928955078125e-07f;  // FLT_EPSILON, as Kaldi

inline double mel_scale(double hz) { return 1127.0 * std::log(1.0 + hz / 700.0); }

}  // namespace

Fbank::Fbank(const FbankOptions &o) : opts_(o) {
  frame_len_ = (int)(o.sample_rate * o.frame_length_ms / 1000.f);    // 400
  frame_shift_ = (int)(o.sample_rate * o.frame_shift_ms / 1000.f);   // 160
  fft_size_ = 1;
  while (fft_size_ < frame_len_) fft_size_ <<= 1;                    // 512

  window_.resize(frame_len_);
  for (int i = 0; i < frame_len_; ++i) {
    const double a = 2.0 * kPi / (frame_len_ - 1);
    window_[i] = std::pow(0.5 - 0.5 * std::cos(a * i), 0.85);       // povey
  }

  // Kaldi MelBanks
  const int num_fft_bins = fft_size_ / 2;                            // 256 (no Nyquist bin)
  const double nyquist = 0.5 * o.sample_rate;
  const double low = o.low_freq;
  const double high = o.high_freq > 0 ? o.high_freq : nyquist + o.high_freq;
  const double fft_bin_width = (double)o.sample_rate / fft_size_;
  const double mel_low = mel_scale(low), mel_high = mel_scale(high);
  const double delta = (mel_high - mel_low) / (o.num_bins + 1);
  mel_w_.resize(o.num_bins);
  mel_first_.resize(o.num_bins);
  for (int b = 0; b < o.num_bins; ++b) {
    const double left = mel_low + b * delta, center = mel_low + (b + 1) * delta, right = mel_low + (b + 2) * delta;
    std::vector<float> w(num_fft_bins, 0.f);
    int first = -1, last = -1;
    for (int i = 0; i < num_fft_bins; ++i) {
      const double mel = mel_scale(fft_bin_width * i);
      if (mel > left && mel < right) {
        const double wt = mel <= center ? (mel - left) / (center - left) : (right - mel) / (right - center);
        w[i] = (float)wt;
        if (first < 0) first = i;
        last = i;
      }
    }
    mel_first_[b] = first < 0 ? 0 : first;
    mel_w_[b].assign(w.begin() + mel_first_[b], first < 0 ? w.begin() + mel_first_[b] : w.begin() + last + 1);
  }

  // FFT tables
  cos_.resize(fft_size_ / 2);
  sin_.resize(fft_size_ / 2);
  for (int i = 0; i < fft_size_ / 2; ++i) {
    cos_[i] = std::cos(2.0 * kPi * i / fft_size_);
    sin_[i] = -std::sin(2.0 * kPi * i / fft_size_);
  }
  bitrev_.resize(fft_size_);
  int bits = 0;
  while ((1 << bits) < fft_size_) ++bits;
  for (int i = 0; i < fft_size_; ++i) {
    int r = 0;
    for (int b = 0; b < bits; ++b) r |= ((i >> b) & 1) << (bits - 1 - b);
    bitrev_[i] = r;
  }
}

int Fbank::num_frames(long n) const { return (int)((n + frame_shift_ / 2) / frame_shift_); }

void Fbank::fft(std::vector<double> &re, std::vector<double> &im) const {
  const int n = fft_size_;
  for (int i = 0; i < n; ++i) {
    const int j = bitrev_[i];
    if (j > i) {
      std::swap(re[i], re[j]);
      std::swap(im[i], im[j]);
    }
  }
  for (int len = 2; len <= n; len <<= 1) {
    const int half = len >> 1, step = n / len;
    for (int i = 0; i < n; i += len) {
      for (int k = 0; k < half; ++k) {
        const double wr = cos_[k * step], wi = sin_[k * step];
        const int a = i + k, b = a + half;
        const double tr = re[b] * wr - im[b] * wi;
        const double ti = re[b] * wi + im[b] * wr;
        re[b] = re[a] - tr;
        im[b] = im[a] - ti;
        re[a] += tr;
        im[a] += ti;
      }
    }
  }
}

void Fbank::compute(const float *x, long n, std::vector<float> &out) const {
  const int nf = num_frames(n);
  const int nb = opts_.num_bins;
  out.assign((size_t)std::max(nf, 0) * nb, 0.f);
  std::vector<double> win(frame_len_), re(fft_size_), im(fft_size_), power(fft_size_ / 2 + 1);
  for (int f = 0; f < nf; ++f) {
    const long start = (long)f * frame_shift_ + frame_shift_ / 2 - frame_len_ / 2;
    // window with reflected edges (Kaldi: -1 -> 0, n -> n - 1)
    for (int i = 0; i < frame_len_; ++i) {
      long s = start + i;
      while (s < 0 || s >= n) {
        if (s < 0) s = -s - 1;
        else s = 2 * n - 1 - s;
      }
      win[i] = (double)x[s] * opts_.sample_scale;
    }
    double mean = 0;
    for (int i = 0; i < frame_len_; ++i) mean += win[i];
    mean /= frame_len_;
    for (int i = 0; i < frame_len_; ++i) win[i] -= mean;
    for (int i = frame_len_ - 1; i > 0; --i) win[i] -= opts_.preemph * win[i - 1];
    win[0] -= opts_.preemph * win[0];
    for (int i = 0; i < fft_size_; ++i) {
      re[i] = i < frame_len_ ? win[i] * window_[i] : 0.0;
      im[i] = 0.0;
    }
    fft(re, im);
    for (int i = 0; i <= fft_size_ / 2; ++i) power[i] = re[i] * re[i] + im[i] * im[i];
    for (int b = 0; b < nb; ++b) {
      double e = 0;
      const std::vector<float> &w = mel_w_[b];
      for (size_t k = 0; k < w.size(); ++k) e += (double)w[k] * power[mel_first_[b] + k];
      out[(size_t)f * nb + b] = std::log(std::max((float)e, kLogFloor));
    }
  }
}

}  // namespace lsd
