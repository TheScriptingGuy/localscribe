// Minimal .npy (v1.0) writer for float32 arrays, used by diarize_cli to dump
// intermediate results that the Python reference tooling compares against.
#pragma once
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

namespace lsd {

inline bool write_npy_f32(const std::string &path, const float *data,
                          const std::vector<int64_t> &shape) {
  FILE *f = fopen(path.c_str(), "wb");
  if (!f) return false;
  std::string dims;
  for (size_t i = 0; i < shape.size(); ++i) {
    dims += std::to_string(shape[i]);
    if (shape.size() == 1 || i + 1 < shape.size()) dims += ",";
    if (i + 1 < shape.size()) dims += " ";
  }
  std::string hdr = "{'descr': '<f4', 'fortran_order': False, 'shape': (" + dims + "), }";
  // magic(6)+version(2)+len(2) = 10 bytes; total must be a multiple of 64
  size_t total = 10 + hdr.size() + 1;
  size_t pad = (64 - total % 64) % 64;
  hdr.append(pad, ' ');
  hdr.push_back('\n');
  const unsigned char magic[] = {0x93, 'N', 'U', 'M', 'P', 'Y', 1, 0};
  fwrite(magic, 1, sizeof magic, f);
  uint16_t len = (uint16_t)hdr.size();
  fwrite(&len, 2, 1, f);
  fwrite(hdr.data(), 1, hdr.size(), f);
  int64_t n = 1;
  for (auto s : shape) n *= s;
  fwrite(data, sizeof(float), (size_t)n, f);
  fclose(f);
  return true;
}

}  // namespace lsd
