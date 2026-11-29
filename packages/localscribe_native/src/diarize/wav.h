// Tiny WAV reader for the desktop test tool: PCM16/PCM24/PCM32/float32, any
// channel count (mixed to mono), returned as float in [-1, 1]. No resampling:
// the app decodes to 16 kHz mono before it calls the engine.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace lsd {

struct WavData {
  int sample_rate = 0;
  std::vector<float> samples;  // mono
};

inline bool read_wav(const std::string &path, WavData &out, std::string &err) {
  FILE *f = fopen(path.c_str(), "rb");
  if (!f) { err = "cannot open " + path; return false; }
  auto rd = [&](void *p, size_t n) { return fread(p, 1, n, f) == n; };
  char id[4]; uint32_t sz;
  if (!rd(id, 4) || memcmp(id, "RIFF", 4) || !rd(&sz, 4) || !rd(id, 4) || memcmp(id, "WAVE", 4)) {
    fclose(f); err = "not a RIFF/WAVE file"; return false;
  }
  uint16_t fmt = 0, ch = 0, bits = 0; uint32_t sr = 0;
  std::vector<uint8_t> data;
  bool have_data = false;
  while (rd(id, 4) && rd(&sz, 4)) {
    if (!memcmp(id, "fmt ", 4)) {
      std::vector<uint8_t> b(sz);
      if (!rd(b.data(), sz) || sz < 16) { fclose(f); err = "bad fmt chunk"; return false; }
      memcpy(&fmt, &b[0], 2); memcpy(&ch, &b[2], 2); memcpy(&sr, &b[4], 4); memcpy(&bits, &b[14], 2);
      if (fmt == 0xFFFE && sz >= 26) memcpy(&fmt, &b[24], 2);  // WAVE_FORMAT_EXTENSIBLE
    } else if (!memcmp(id, "data", 4)) {
      data.resize(sz);
      size_t got = fread(data.data(), 1, sz, f);
      data.resize(got);
      have_data = true;
      break;
    } else {
      fseek(f, (long)sz + (sz & 1), SEEK_CUR);
    }
  }
  fclose(f);
  if (!have_data || !ch || !bits) { err = "missing fmt/data chunk"; return false; }
  const int bps = bits / 8;
  const size_t frames = data.size() / (size_t)(bps * ch);
  out.sample_rate = (int)sr;
  out.samples.assign(frames, 0.f);
  for (size_t i = 0; i < frames; ++i) {
    double acc = 0;
    for (int c = 0; c < ch; ++c) {
      const uint8_t *p = &data[(i * ch + c) * bps];
      float v;
      if (fmt == 3 && bits == 32) { memcpy(&v, p, 4); }
      else if (fmt == 1 && bits == 16) { int16_t s; memcpy(&s, p, 2); v = s / 32768.f; }
      else if (fmt == 1 && bits == 24) { int32_t s = (p[0] << 8) | (p[1] << 16) | ((int32_t)p[2] << 24); v = (float)(s / 2147483648.0); }
      else if (fmt == 1 && bits == 32) { int32_t s; memcpy(&s, p, 4); v = (float)(s / 2147483648.0); }
      else { err = "unsupported WAV sample format"; return false; }
      acc += v;
    }
    out.samples[i] = (float)(acc / ch);
  }
  return true;
}

}  // namespace lsd
