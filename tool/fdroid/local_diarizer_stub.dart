import 'dart:io';

import '../ai/ai_types.dart';
import '../transcription/transcriber.dart';
import 'diarizer.dart';

/// F-Droid build: the sherpa-onnx engine is left out (it ships prebuilt
/// onnxruntime libraries, and F-Droid only distributes code it builds from
/// source). On-device speaker recognition uses the ggml engine instead
/// (ggml_diarizer.dart, built from source in liblocalscribe_native), which
/// becomes the only and default engine: AiFactory never creates this class
/// when [localDiarizerAvailable] is false.
///
/// tool/fdroid/prepare.sh copies this over lib/services/diarization/
/// local_diarizer.dart; keep the public API (class, constructor, constant)
/// the same as that file.
const bool localDiarizerAvailable = false;

class LocalDiarizer implements Diarizer {
  final File segmentationModel;
  final File embeddingModel;

  LocalDiarizer(
      {required this.segmentationModel, required this.embeddingModel});

  @override
  String get name => 'unavailable';

  @override
  Future<List<SpeakerTurn>> diarize(
    File audio, {
    int numSpeakers = 0,
    void Function(double progress)? onProgress,
    CancelSignal? cancel,
  }) async {
    throw AiException('The sherpa-onnx engine is not part of the F-Droid '
        'build. Speaker recognition uses the ggml engine.');
  }
}
