# Third-party notices for src/diarize

Parts of this directory are ported or adapted from other projects. The
original notices are kept here and in the headers of the affected files.

## lhpqaq/pyannote.cpp (MIT)

https://github.com/lhpqaq/pyannote.cpp, commit a199093, Copyright (c) 2023-2024
The ggml authors. Full licence text: `LICENSE.pyannote.cpp`.

Adapted from it: the ggml graph for the pyannote segmentation network
(SincNet convolutions, instance norm, max pooling, BiLSTM, linear head), the
ResNet34 embedding graph and statistics pooling, and the Kaldi-style fbank
front-end. They were reworked: ONNX-derived GGUF layout, batching, an f32
im2col for exact results, a threaded LSTM kernel, no PyTorch dependency.

## k2-fsa/sherpa-onnx (Apache-2.0)

https://github.com/k2-fsa/sherpa-onnx, Copyright (c) 2023-2024 Xiaomi
Corporation. The diarization pipeline logic (window chunking, powerset to
multi-label, speaker counting, clustering cut, segment merging) follows
`offline-speaker-diarization-pyannote-impl.h` and `fast-clustering.cc`, so
that results match what LocalScribe produced with sherpa-onnx.

## pyannote.audio (MIT) and WeSpeaker (Apache-2.0)

The network architectures and weights. The WeSpeaker ResNet34-LM weights are
licensed CC BY 4.0 (attribution is shown in the app's licences screen).
