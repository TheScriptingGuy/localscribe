import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:localscribe_native/localscribe_native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../ai/ai_types.dart';
import '../transcription/transcriber.dart';
import 'diarizer.dart';

/// Speaker recognition on the phone with LocalScribe's own ggml engine (the
/// same pyannote segmentation + WeSpeaker embeddings sherpa-onnx runs, in
/// liblocalscribe_native.so): MediaCodec decode, then one native call that
/// segments, embeds, clusters and returns the turns. Audio never leaves the
/// device. Unlike sherpa-onnx it can be cancelled while it runs.
class GgmlDiarizer implements Diarizer {
  final File segmentationModel;
  final File embeddingModel;

  GgmlDiarizer({required this.segmentationModel, required this.embeddingModel});

  @override
  String get name => 'ggml';

  @override
  Future<List<SpeakerTurn>> diarize(
    File audio, {
    int numSpeakers = 0,
    void Function(double progress)? onProgress,
    CancelSignal? cancel,
  }) async {
    if (!await audio.exists()) {
      throw AiException('Audio file not found: ${audio.path}');
    }
    final tmp = await getTemporaryDirectory();
    final pcm = p.join(
        tmp.path, 'speakers-${DateTime.now().microsecondsSinceEpoch}.pcm');
    final job = NativeJob();
    cancel?.onCancel(job.cancel);
    final timer = onProgress == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 400),
            (_) => onProgress(job.progress));
    final watch = Stopwatch()..start();
    try {
      final result = await _runInIsolate(
        segmentationModel.path,
        embeddingModel.path,
        audio.path,
        pcm,
        numSpeakers,
        min(4, Platform.numberOfProcessors),
        job.address,
      );
      if (cancel?.isCancelled ?? false) {
        throw AiException('Cancelled', cancelled: true);
      }
      final rows = result.turns;
      // ignore: avoid_print
      print('[speakers] ggml: ${rows.length} turns in '
          '${(watch.elapsedMilliseconds / 1000).toStringAsFixed(2)} s '
          '(decode ${result.decodeSeconds.toStringAsFixed(2)} s, '
          '${result.samples / 16000} s of audio)');
      // ignore: avoid_print
      print('[speakers] ggml turns: ${_describe(rows)}');
      return [for (final r in rows) SpeakerTurn(r[0], r[1], 'v${r[2].toInt()}')];
    } on WhisperException catch (e) {
      throw AiException(e.cancelled ? 'Cancelled' : e.message,
          cancelled: e.cancelled);
    } finally {
      timer?.cancel();
      job.free();
      final f = File(pcm);
      if (await f.exists()) await f.delete();
    }
  }
}

class _Result {
  final List<List<double>> turns;
  final int samples;
  final double decodeSeconds;
  _Result(this.turns, this.samples, this.decodeSeconds);
}

// Top-level so the isolate closure captures only sendable values.
Future<_Result> _runInIsolate(String seg, String emb, String audio, String pcm,
        int numSpeakers, int threads, int job) =>
    Isolate.run(
        () => _diarizeSync(seg, emb, audio, pcm, numSpeakers, threads, job));

/// Runs in a background isolate.
_Result _diarizeSync(String seg, String emb, String audio, String pcm,
    int numSpeakers, int threads, int job) {
  // Progress: decode 0-0.1 (native), then the engine reports 0.12-1.0.
  final decode = Stopwatch()..start();
  final samples = LocalScribeNative.decodeToPcmSync(
      audioPath: audio, pcmPath: pcm, jobAddress: job);
  decode.stop();
  if (NativeJob.isCancelled(job)) throw WhisperException('cancelled');
  if (samples < 16000) return _Result(const [], samples, 0);
  final turns = LocalScribeNative.diarizeSync(
    segmentationModel: seg,
    embeddingModel: emb,
    pcmPath: pcm,
    numSpeakers: numSpeakers,
    threads: threads,
    jobAddress: job,
  );
  return _Result(turns, samples, decode.elapsedMilliseconds / 1000);
}

/// "start-end:speaker ..." for the logs (compare engines).
String _describe(List<List<double>> rows) => [
      for (final r in rows)
        '${r[0].toStringAsFixed(2)}-${r[1].toStringAsFixed(2)}:${r[2].toInt()}'
    ].join(' ');
