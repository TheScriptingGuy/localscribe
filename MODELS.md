# Models and their licences

LocalScribe downloads its models at runtime; none are part of the app or of
this repository. Every download is pinned by size and SHA-256 in
`lib/services/models/`.

## Speaker recognition

Speaker recognition uses pyannote segmentation 3.0 + WeSpeaker ResNet34-LM,
run with ggml (LocalScribe's own engine, `packages/localscribe_native/src/diarize`).
The two networks are stored as GGUF files, converted from the original ONNX
exports by `tool/diarization/convert_to_gguf.py` (f16 for the large matrices;
the BatchNorm layers of the embedding network are already folded into its
convolutions in the ONNX export). The weights are not retrained or modified.

| Network | What it does | Licence | Source |
|---|---|---|---|
| pyannote segmentation 3.0 | finds speech and speaker changes | MIT, (c) CNRS and Herve Bredin | https://huggingface.co/pyannote/segmentation-3.0 |
| WeSpeaker ResNet34-LM (VoxCeleb) | voice embeddings | **CC BY 4.0**, (c) the WeSpeaker authors | https://github.com/wenet-e2e/wespeaker |

Attribution (CC BY 4.0 requires it): the WeSpeaker ResNet34-LM speaker
embedding model is by the WeSpeaker authors (Wang et al.,
"Wespeaker: A Research and Production oriented Speaker Embedding Learning
Toolkit"), licensed CC BY 4.0
(https://creativecommons.org/licenses/by/4.0/). LocalScribe converted the
model file format (ONNX to GGUF, f16) and made no other change. The same text
is in the app under Options > About and licences.

### Files

| File | Bytes | SHA-256 | Download |
|---|---|---|---|
| `pyannote-segmentation-3.0-f16.gguf` | 3033472 | `b7ecad99fa88d94e8cb931a6c2639d23a07568c23c3ba2b6fe5605544b6f6db0` | release `models-diarization-v1` |
| `wespeaker-resnet34-lm-f16.gguf` | 13276672 | `bae3a250daa6b7042353db4589183ba645fe2e1411bb6a9603207d6c6afd092b` | release `models-diarization-v1` |

To rebuild the GGUF files, convert the ONNX exports they came from (the
pyannote export by the sherpa-onnx project, and the WeSpeaker model from
https://huggingface.co/csukuangfj/speaker-embedding-models):

    python tool/diarization/convert_to_gguf.py --seg pyannote-segmentation-3.0.onnx         --emb wespeaker_en_voxceleb_resnet34_LM.onnx --out-dir out --type f16

Earlier versions used ONNX files with sherpa-onnx; the app deletes those from
its model folder on start.

## Transcription and notes

Whisper models (MIT, OpenAI; ggml conversions by ggml-org) and the optional
on-device note models are listed with their licences on the Models screens
(`whisper_models.dart`, `llm_models.dart`).
