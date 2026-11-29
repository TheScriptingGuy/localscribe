import '../../models/ai_config.dart';
import 'model_manager.dart';

/// pyannote segmentation 3.0 (MIT), exported to ONNX by sherpa-onnx: finds
/// where speech is and where the voice changes.
const speakerSegmentationModel = DownloadableModel(
  file: 'pyannote-segmentation-3.0.onnx',
  label: 'Speech segmentation',
  note: 'pyannote segmentation 3.0',
  bytes: 5992913,
  sha256: '220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079',
  baseUrl: 'https://huggingface.co/csukuangfj/'
      'sherpa-onnx-pyannote-segmentation-3-0/resolve/main',
  remoteFile: 'model.onnx',
);

/// WeSpeaker ResNet34-LM voice embeddings (CC BY 4.0), the same embedding
/// model pyannote's own pipeline uses. Works on voice, not words, so it is
/// language independent.
const speakerEmbeddingModel = DownloadableModel(
  file: 'wespeaker_en_voxceleb_resnet34_LM.onnx',
  label: 'Voice embeddings',
  note: 'WeSpeaker ResNet34-LM',
  bytes: 26530550,
  sha256: 'e9848563da86f263117134dfd7ad63c92355b37de492b55e325400c9d9c39012',
  baseUrl: 'https://huggingface.co/csukuangfj/speaker-embedding-models/'
      'resolve/main',
);

const speakerModels = [speakerSegmentationModel, speakerEmbeddingModel];

// --- ggml engine models ----------------------------------------------------
// The same two networks converted to GGUF (f16) by tool/diarization/
// convert_to_gguf.py, hosted as assets of a GitHub release (model files only).
const _ggmlBase = 'https://github.com/TheScriptingGuy/localscribe/releases/'
    'download/models-diarization-v1';

/// pyannote segmentation 3.0 (MIT) for the ggml engine.
const ggmlSegmentationModel = DownloadableModel(
  file: 'pyannote-segmentation-3.0-f16.gguf',
  label: 'Speech segmentation',
  note: 'pyannote segmentation 3.0 (ggml)',
  bytes: 3033472,
  sha256: 'b7ecad99fa88d94e8cb931a6c2639d23a07568c23c3ba2b6fe5605544b6f6db0',
  baseUrl: _ggmlBase,
);

/// WeSpeaker ResNet34-LM voice embeddings (CC BY 4.0) for the ggml engine.
const ggmlEmbeddingModel = DownloadableModel(
  file: 'wespeaker-resnet34-lm-f16.gguf',
  label: 'Voice embeddings',
  note: 'WeSpeaker ResNet34-LM (ggml)',
  bytes: 13276672,
  sha256: 'bae3a250daa6b7042353db4589183ba645fe2e1411bb6a9603207d6c6afd092b',
  baseUrl: _ggmlBase,
);

const ggmlSpeakerModels = [ggmlSegmentationModel, ggmlEmbeddingModel];

/// Attribution for the speaker recognition models, shown in the licences
/// screen (also in MODELS.md).
const speakerModelAttribution =
    'Speaker recognition models:\n'
    '- pyannote segmentation 3.0, MIT licence, (c) CNRS and Herve Bredin '
    '(https://huggingface.co/pyannote/segmentation-3.0).\n'
    '- WeSpeaker ResNet34-LM (VoxCeleb), CC BY 4.0, (c) the WeSpeaker authors '
    '(https://github.com/wenet-e2e/wespeaker); converted to GGUF and ONNX '
    'without further changes to the weights.';

/// The speaker recognition engine this build actually uses.
SpeakerEngine effectiveSpeakerEngine(SpeakerConfig c,
    {required bool sherpaAvailable}) {
  if (!sherpaAvailable) return SpeakerEngine.ggml;
  return c.engine ?? SpeakerEngine.sherpa;
}

class SpeakerModelManager extends ModelManager<DownloadableModel> {
  SpeakerModelManager()
      : super('speakers', [...speakerModels, ...ggmlSpeakerModels]);

  /// The two models [engine] needs.
  List<DownloadableModel> modelsFor(SpeakerEngine engine) =>
      engine == SpeakerEngine.ggml ? ggmlSpeakerModels : speakerModels;

  bool ready(SpeakerEngine engine) => modelsFor(engine).every(isInstalled);

  int totalBytes(SpeakerEngine engine) =>
      modelsFor(engine).fold(0, (sum, m) => sum + m.bytes);

  bool downloading(SpeakerEngine engine) => modelsFor(engine)
      .any((m) => downloadOf(m) != null && downloadOf(m)!.error == null);

  String? error(SpeakerEngine engine) {
    for (final m in modelsFor(engine)) {
      final e = downloadOf(m)?.error;
      if (e != null) return e;
    }
    return null;
  }

  /// Combined download progress, weighted by file size.
  double progress(SpeakerEngine engine) {
    var done = 0.0;
    for (final m in modelsFor(engine)) {
      done += isInstalled(m) ? m.bytes : (downloadOf(m)?.progress ?? 0) * m.bytes;
    }
    return done / totalBytes(engine);
  }

  Future<void> downloadAll(SpeakerEngine engine) async {
    for (final m in modelsFor(engine)) {
      if (isInstalled(m)) continue;
      await download(m);
      if (!isInstalled(m)) return; // cancelled or failed
    }
  }

  void cancelAll(SpeakerEngine engine) => modelsFor(engine).forEach(cancel);

  Future<void> deleteAll(SpeakerEngine engine) async {
    for (final m in modelsFor(engine)) {
      await delete(m);
    }
  }
}
