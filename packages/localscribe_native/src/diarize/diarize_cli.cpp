// Desktop test tool for the ggml speaker-recognition engine (milestone 1).
// Not part of the Android library; built only with
// -DLOCALSCRIBE_BUILD_DIARIZE_CLI=ON (see ../CMakeLists.txt).
//
//   diarize_cli seg --model pyannote-segmentation-3.0-f32.gguf --wav a.wav
//                   --out seg_frames.npy [--threads 4] [--batch 4] [--seconds 60]
//
// Cuts the audio into 10 s windows with a 1 s shift exactly like sherpa-onnx
// (the last partial window is zero padded), runs the segmentation network and
// writes the log-probabilities as a float32 array (n_windows, frames, classes)
// that tool/diarization/compare.py checks against the onnxruntime reference.
//
//   diarize_cli fbank --wav a.wav --out fbank.npy
//       Kaldi fbank of the whole file (frames, 80), as reference.py's fbank_full.
//   diarize_cli emb --model wespeaker-resnet34-lm-f32.gguf --wav a.wav
//                   --pairs a.pairs.txt --out embeddings.npy [--threads 4]
//       For each line "chunk speaker start end [start end ...]" (sample ranges,
//       as written by reference.py) concatenates those ranges, computes the
//       fbank and the 256-d embedding, and writes (pairs, 256).
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "emb_model.h"
#include "fbank.h"
#include "npy.h"
#include "pipeline.h"
#include "seg_model.h"
#include "wav.h"

namespace {

struct Args {
  std::string cmd, model, emb_model, wav, out, pairs;
  int num_speakers = -1;
  bool direct_conv = true;
  int emb_workers = 0;
  int threads = 4, batch = 4, debug_stage = 0;
  double seconds = 0;
  double shift_ratio = 0.1;
};

bool parse(int argc, char **argv, Args &a) {
  if (argc < 2) return false;
  a.cmd = argv[1];
  for (int i = 2; i < argc; ++i) {
    const std::string k = argv[i];
    auto val = [&]() -> const char * { return i + 1 < argc ? argv[++i] : ""; };
    if (k == "--model") a.model = val();
    else if (k == "--wav") a.wav = val();
    else if (k == "--out") a.out = val();
    else if (k == "--pairs") a.pairs = val();
    else if (k == "--emb-workers") a.emb_workers = atoi(val());
    else if (k == "--no-direct-conv") a.direct_conv = false;
    else if (k == "--emb-model") a.emb_model = val();
    else if (k == "--num-speakers") a.num_speakers = atoi(val());
    else if (k == "--threads") a.threads = atoi(val());
    else if (k == "--batch") a.batch = atoi(val());
    else if (k == "--seconds") a.seconds = atof(val());
    else if (k == "--debug-stage") a.debug_stage = atoi(val());
    else if (k == "--shift-ratio") a.shift_ratio = atof(val());
    else { fprintf(stderr, "unknown option %s\n", k.c_str()); return false; }
  }
  return true;
}

double now() {
  using namespace std::chrono;
  return duration<double>(steady_clock::now().time_since_epoch()).count();
}

bool load_audio(const Args &a, std::vector<float> &x) {
  lsd::WavData wd;
  std::string err;
  if (!lsd::read_wav(a.wav, wd, err)) { fprintf(stderr, "%s\n", err.c_str()); return false; }
  if (wd.sample_rate != 16000) {
    fprintf(stderr, "%s is %d Hz; this tool needs 16 kHz mono (resample first)\n", a.wav.c_str(), wd.sample_rate);
    return false;
  }
  x = std::move(wd.samples);
  if (a.seconds > 0 && x.size() > (size_t)(a.seconds * 16000)) x.resize((size_t)(a.seconds * 16000));
  return true;
}

int cmd_seg(const Args &a) {
  std::vector<float> audio;
  if (a.model.empty() || a.wav.empty() || !load_audio(a, audio)) return 2;
  lsd::SegModel m;
  std::string err;
  double t0 = now();
  if (!m.load(a.model, a.threads, err)) { fprintf(stderr, "load: %s\n", err.c_str()); return 1; }
  m.set_batch(a.batch);
  m.set_debug_stage(a.debug_stage);
  const double t_load = now() - t0;
  const lsd::SegConfig &c = m.config();
  const long n = (long)audio.size();
  const long ws = c.window_size;
  long shift = (long)(a.shift_ratio * ws);
  if (shift < 1) shift = 1;
  if (shift > ws) shift = ws;

  // windows as sherpa-onnx cuts them
  std::vector<long> starts;
  long n_chunks;
  if (n <= ws) {
    n_chunks = 1;
    starts.push_back(0);
  } else {
    const long full = (n - ws) / shift + 1;
    const bool has_last = ((n - ws) % shift) > 0;
    n_chunks = full + (has_last ? 1 : 0);
    for (long i = 0; i < n_chunks; ++i) starts.push_back(i * shift);
  }
  std::vector<float> windows((size_t)n_chunks * ws, 0.f);
  for (long i = 0; i < n_chunks; ++i) {
    const long len = std::min(ws, n - starts[i]);
    if (len > 0) memcpy(&windows[(size_t)i * ws], &audio[starts[i]], (size_t)len * sizeof(float));
  }
  std::vector<float> out((size_t)n_chunks * c.num_frames * c.num_classes);
  t0 = now();
  if (!m.run(windows.data(), (int)n_chunks, out.data(), err)) { fprintf(stderr, "run: %s\n", err.c_str()); return 1; }
  const double t_run = now() - t0;
  printf("segmentation: %ld windows, load %.3f s, run %.3f s (%d threads, batch %d), %.1f s of audio\n",
         n_chunks, t_load, t_run, a.threads, a.batch, n / 16000.0);
  if (a.debug_stage) {
    std::vector<int64_t> sh;
    const std::vector<float> &d = m.debug_output(&sh);
    printf("debug stage %d: ne = [%lld, %lld, %lld, %lld]\n", a.debug_stage, (long long)sh[0], (long long)sh[1],
           (long long)sh[2], (long long)sh[3]);
    if (!a.out.empty()) lsd::write_npy_f32(a.out, d.data(), {sh[2], sh[1], sh[0]});
    return 0;
  }
  if (!a.out.empty() &&
      !lsd::write_npy_f32(a.out, out.data(), {n_chunks, c.num_frames, c.num_classes})) {
    fprintf(stderr, "cannot write %s\n", a.out.c_str());
    return 1;
  }
  return 0;
}

int cmd_fbank(const Args &a) {
  std::vector<float> audio;
  if (a.wav.empty() || !load_audio(a, audio)) return 2;
  lsd::Fbank fb;
  std::vector<float> f;
  const double t0 = now();
  fb.compute(audio.data(), (long)audio.size(), f);
  printf("fbank: %d frames in %.3f s\n", fb.num_frames((long)audio.size()), now() - t0);
  if (!a.out.empty()) lsd::write_npy_f32(a.out, f.data(), {fb.num_frames((long)audio.size()), fb.num_bins()});
  return 0;
}

int cmd_emb(const Args &a) {
  std::vector<float> audio;
  if (a.model.empty() || a.pairs.empty() || a.wav.empty() || !load_audio(a, audio)) return 2;
  lsd::EmbModel m;
  std::string err;
  if (!m.load(a.model, a.threads, err)) { fprintf(stderr, "load: %s\n", err.c_str()); return 1; }
  m.set_direct_conv(a.direct_conv);
  lsd::FbankOptions fo;
  fo.sample_scale = m.fbank_sample_scale();
  lsd::Fbank fb(fo);
  FILE *pf = fopen(a.pairs.c_str(), "r");
  if (!pf) { fprintf(stderr, "cannot open %s\n", a.pairs.c_str()); return 2; }
  std::vector<float> embs, seg, feats(0);
  long n_pairs = 0;
  char *line = nullptr;
  size_t cap = 0;
  double t_fb = 0, t_net = 0;
  const long n = (long)audio.size();
  while (true) {
    // getline is not in the Windows C runtime; read one line by hand
    std::string l;
    int ch;
    while ((ch = fgetc(pf)) != EOF && ch != '\n') l.push_back((char)ch);
    if (l.empty() && ch == EOF) break;
    if (l.empty()) continue;
    std::vector<long> v;
    const char *p = l.c_str();
    char *end;
    for (long x = strtol(p, &end, 10); end != p; x = strtol(p, &end, 10)) { v.push_back(x); p = end; }
    seg.clear();
    for (size_t i = 2; i + 1 < v.size(); i += 2) {
      const long s = v[i], e = std::min(v[i + 1], n);
      if (e > s) seg.insert(seg.end(), audio.begin() + s, audio.begin() + e);
    }
    double t0 = now();
    fb.compute(seg.data(), (long)seg.size(), feats);
    t_fb += now() - t0;
    t0 = now();
    const size_t at = embs.size();
    embs.resize(at + m.dim());
    if (!m.compute(feats.data(), fb.num_frames((long)seg.size()), &embs[at], err)) { fprintf(stderr, "emb: %s\n", err.c_str()); return 1; }
    t_net += now() - t0;
    ++n_pairs;
  }
  fclose(pf);
  (void)line; (void)cap;
  printf("embeddings: %ld, fbank %.3f s, network %.3f s (%d threads)\n", n_pairs, t_fb, t_net, a.threads);
  if (!a.out.empty()) lsd::write_npy_f32(a.out, embs.data(), {n_pairs, m.dim()});
  return 0;
}

// Full pipeline: writes "start end speaker" per line (seconds) to --out.
int cmd_diarize(const Args &a) {
  std::vector<float> audio;
  if (a.model.empty() || a.emb_model.empty() || a.wav.empty() || !load_audio(a, audio)) return 2;
  lsd::Diarizer d;
  std::string err;
  double t0 = now();
  if (!d.load(a.model, a.emb_model, a.threads, err)) { fprintf(stderr, "load: %s\n", err.c_str()); return 1; }
  lsd::DiarizeParams p;
  p.num_speakers = a.num_speakers;
  p.seg_batch = a.batch;
  p.emb_workers = a.emb_workers;
  lsd::Callbacks cb;
  std::vector<lsd::Turn> turns;
  t0 = now();
  if (!d.run(audio.data(), (long)audio.size(), p, cb, turns, err)) { fprintf(stderr, "run: %s\n", err.c_str()); return 1; }
  const double t = now() - t0;
  int max_spk = -1;
  for (const lsd::Turn &x : turns) max_spk = std::max(max_spk, x.speaker);
  printf("diarize: %zu turns, %d speakers, %.3f s for %.1f s of audio (%d threads)\n", turns.size(), max_spk + 1, t,
         audio.size() / 16000.0, a.threads);
  if (!a.out.empty()) {
    FILE *f = fopen(a.out.c_str(), "w");
    if (!f) return 1;
    for (const lsd::Turn &x : turns) fprintf(f, "%.6f %.6f %d\n", x.start, x.end, x.speaker);
    fclose(f);
  }
  return 0;
}

}  // namespace

int main(int argc, char **argv) {
  Args a;
  if (!parse(argc, argv, a)) {
    fprintf(stderr,
            "usage: diarize_cli seg --model seg.gguf --wav in.wav [--out frames.npy]\n"
            "                       [--threads N] [--batch N] [--seconds S] [--shift-ratio R]\n");
    return 2;
  }
  if (a.cmd == "seg") return cmd_seg(a);
  if (a.cmd == "fbank") return cmd_fbank(a);
  if (a.cmd == "emb") return cmd_emb(a);
  if (a.cmd == "diarize") return cmd_diarize(a);
  fprintf(stderr, "unknown command %s\n", a.cmd.c_str());
  return 2;
}
