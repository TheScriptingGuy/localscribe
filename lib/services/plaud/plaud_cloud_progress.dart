import 'plaud_cloud_api.dart';

/// One cloud recording that could not be brought in, and why (already worded
/// for people).
class PlaudCloudFailure {
  final PlaudCloudRecording recording;
  final String message;
  const PlaudCloudFailure(this.recording, this.message);

  /// What to call the file in a list: its name, else its id.
  String get label =>
      recording.filename.trim().isEmpty ? recording.id : recording.filename;
}

enum PlaudCloudPhase { listing, downloading, finished }

/// Where a Plaud cloud sync is: looking for new recordings, downloading
/// "3 of 12", or finished with a summary and the files that failed (so a
/// Retry can run just those). Plain state, so the screen and the tests share
/// the wording.
class PlaudCloudProgress {
  /// True for a run that only retries earlier failures.
  final bool retry;

  PlaudCloudProgress({this.retry = false});

  PlaudCloudPhase phase = PlaudCloudPhase.listing;

  /// Recordings this run has to bring in.
  int total = 0;

  /// Recordings saved so far.
  int saved = 0;

  final List<PlaudCloudFailure> failures = [];

  /// The recording being downloaded now.
  PlaudCloudRecording? current;

  bool get running => phase != PlaudCloudPhase.finished;
  bool get finished => phase == PlaudCloudPhase.finished;

  /// Recordings done with, saved or failed.
  int get processed => saved + failures.length;

  /// 0..1 over the recordings, or null (indeterminate) while the list is
  /// still being fetched.
  double? get fraction => switch (phase) {
        PlaudCloudPhase.listing => null,
        PlaudCloudPhase.downloading =>
          total == 0 ? null : (processed / total).clamp(0.0, 1.0).toDouble(),
        PlaudCloudPhase.finished => 1.0,
      };

  /// The recordings to try again: the failed ones.
  List<PlaudCloudRecording> get retryList =>
      [for (final f in failures) f.recording];

  /// The list is in: [count] recordings are new.
  void start(int count) {
    total = count;
    phase = count == 0 ? PlaudCloudPhase.finished : PlaudCloudPhase.downloading;
  }

  void begin(PlaudCloudRecording r) => current = r;

  void succeeded() {
    saved++;
    current = null;
  }

  void failed(PlaudCloudRecording r, String message) {
    failures.add(PlaudCloudFailure(r, message));
    current = null;
  }

  /// A failure that makes the rest pointless (the sign-in ran out): marks
  /// [rest], the recordings not tried yet, failed too so Retry covers them.
  void failedAll(Iterable<PlaudCloudRecording> rest, String message) {
    for (final r in rest) {
      failed(r, message);
    }
  }

  void finish() {
    phase = PlaudCloudPhase.finished;
    current = null;
  }

  /// The headline: "Downloading 3 of 12…", or the result once finished.
  String get text {
    switch (phase) {
      case PlaudCloudPhase.listing:
        return retry
            ? 'Retrying…'
            : 'Looking for new recordings…';
      case PlaudCloudPhase.downloading:
        final n = (processed + 1).clamp(1, total);
        return '${retry ? 'Retrying' : 'Downloading'} $n of $total…';
      case PlaudCloudPhase.finished:
        return summary;
    }
  }

  /// "Nothing new", "Synced 12 recordings" or "Synced 9 of 12 · 3 failed".
  String get summary {
    if (total == 0) return 'Nothing new';
    if (failures.isEmpty) {
      return 'Synced $saved ${saved == 1 ? 'recording' : 'recordings'}';
    }
    return 'Synced $saved of $total · ${failures.length} failed';
  }
}
