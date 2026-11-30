import 'dart:io';

import 'package:path/path.dart' as p;

import 'model_manager.dart';

// pyannote segmentation 3.0 and WeSpeaker ResNet34-LM, converted to GGUF (f16)
// by tool/diarization/convert_to_gguf.py and hosted as assets of a GitHub
// release (model files only). They run on the ggml engine in
// liblocalscribe_native.
const _modelsBase = 'https://github.com/TheScriptingGuy/localscribe/releases/'
    'download/models-diarization-v1';

/// pyannote segmentation 3.0 (MIT): finds where speech is and where the voice
/// changes.
const speakerSegmentationModel = DownloadableModel(
  file: 'pyannote-segmentation-3.0-f16.gguf',
  label: 'Speech segmentation',
  note: 'pyannote segmentation 3.0',
  bytes: 3033472,
  sha256: 'b7ecad99fa88d94e8cb931a6c2639d23a07568c23c3ba2b6fe5605544b6f6db0',
  baseUrl: _modelsBase,
);

/// WeSpeaker ResNet34-LM voice embeddings (CC BY 4.0), the same embedding
/// model pyannote's own pipeline uses. Works on voice, not words, so it is
/// language independent.
const speakerEmbeddingModel = DownloadableModel(
  file: 'wespeaker-resnet34-lm-f16.gguf',
  label: 'Voice embeddings',
  note: 'WeSpeaker ResNet34-LM',
  bytes: 13276672,
  sha256: 'bae3a250daa6b7042353db4589183ba645fe2e1411bb6a9603207d6c6afd092b',
  baseUrl: _modelsBase,
);

const speakerModels = [speakerSegmentationModel, speakerEmbeddingModel];

/// Attribution for the speaker recognition models, shown in the licences
/// screen (also in MODELS.md).
const speakerModelAttribution =
    'Speaker recognition models:\n'
    '- pyannote segmentation 3.0, MIT licence, (c) CNRS and Herve Bredin '
    '(https://huggingface.co/pyannote/segmentation-3.0).\n'
    '- WeSpeaker ResNet34-LM (VoxCeleb), CC BY 4.0, (c) the WeSpeaker authors '
    '(https://github.com/wenet-e2e/wespeaker); converted to GGUF '
    'without further changes to the weights.';

class SpeakerModelManager extends ModelManager<DownloadableModel> {
  SpeakerModelManager() : super('speakers', speakerModels);

  /// Files of the former sherpa-onnx engine. Deleted on start so they do not
  /// keep taking up storage.
  static const _legacyFiles = [
    'pyannote-segmentation-3.0.onnx',
    'wespeaker_en_voxceleb_resnet34_LM.onnx',
  ];

  @override
  Future<void> load() async {
    await super.load();
    final dir = fileOf(speakerSegmentationModel).parent.path;
    for (final name in _legacyFiles) {
      for (final suffix in ['', '.part']) {
        final f = File(p.join(dir, '$name$suffix'));
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {
          // Not worth failing start-up over.
        }
      }
    }
  }

  bool get ready => speakerModels.every(isInstalled);

  int get totalBytes => speakerModels.fold(0, (sum, m) => sum + m.bytes);

  bool get downloading => speakerModels
      .any((m) => downloadOf(m) != null && downloadOf(m)!.error == null);

  String? get error {
    for (final m in speakerModels) {
      final e = downloadOf(m)?.error;
      if (e != null) return e;
    }
    return null;
  }

  /// Combined download progress, weighted by file size.
  double get progress {
    var done = 0.0;
    for (final m in speakerModels) {
      done += isInstalled(m) ? m.bytes : (downloadOf(m)?.progress ?? 0) * m.bytes;
    }
    return done / totalBytes;
  }

  Future<void> downloadAll() async {
    for (final m in speakerModels) {
      if (isInstalled(m)) continue;
      await download(m);
      if (!isInstalled(m)) return; // cancelled or failed
    }
  }

  void cancelAll() => speakerModels.forEach(cancel);

  Future<void> deleteAll() async {
    for (final m in speakerModels) {
      await delete(m);
    }
  }
}
