import '../models/recording.dart';
import 'format.dart';

/// Pure list logic for the library screen: day grouping and the source /
/// recorder filter. Kept free of widgets so it can be unit-tested.

/// One day's worth of items under a header such as "Today".
class DayGroup<T> {
  final DateTime day; // local midnight
  final String label;
  final List<T> items;
  DayGroup(this.day, this.label, this.items);
}

/// Splits [items] (already in display order, newest first) into runs that share
/// a local calendar day. Order is kept, so a list that is not sorted by date
/// simply gets a header per run rather than losing items.
List<DayGroup<T>> groupByDay<T>(
  Iterable<T> items,
  DateTime Function(T) timeOf, {
  DateTime? now,
}) {
  now ??= DateTime.now();
  final groups = <DayGroup<T>>[];
  for (final item in items) {
    final t = timeOf(item).toLocal();
    final day = DateTime(t.year, t.month, t.day);
    if (groups.isEmpty || groups.last.day != day) {
      groups.add(DayGroup<T>(day, formatDayHeader(day, now: now), []));
    }
    groups.last.items.add(item);
  }
  return groups;
}

/// Which recordings the library shows, besides the text search.
class LibraryFilter {
  /// Null = everything.
  final RecordingSource? source;

  /// With [source] plaud: only this recorder's recordings.
  final String? serial;

  /// With [source] plaud: only recordings that carry no recorder serial (made
  /// before serials were tracked, or the cloud did not report one).
  final bool unknownRecorder;

  const LibraryFilter._(this.source, this.serial, this.unknownRecorder);
  const LibraryFilter.all() : this._(null, null, false);
  const LibraryFilter.phone() : this._(RecordingSource.mic, null, false);
  const LibraryFilter.imported() : this._(RecordingSource.import, null, false);
  const LibraryFilter.plaud() : this._(RecordingSource.plaud, null, false);
  const LibraryFilter.recorder(String serial)
      : this._(RecordingSource.plaud, serial, false);
  const LibraryFilter.unknownPlaud()
      : this._(RecordingSource.plaud, null, true);

  bool matches(Recording r) {
    if (source == null) return true;
    if (r.source != source) return false;
    if (serial != null) return r.plaudSerial == serial;
    if (unknownRecorder) return _serialOf(r) == null;
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is LibraryFilter &&
      other.source == source &&
      other.serial == serial &&
      other.unknownRecorder == unknownRecorder;

  @override
  int get hashCode => Object.hash(source, serial, unknownRecorder);
}

String? _serialOf(Recording r) {
  final s = r.plaudSerial;
  return s == null || s.isEmpty ? null : s;
}

/// The Plaud recorders that have recordings in [all], in order of first
/// appearance (newest recording first when [all] is the library order).
List<String> plaudRecorders(Iterable<Recording> all) {
  final seen = <String>{};
  for (final r in all) {
    if (r.source != RecordingSource.plaud) continue;
    final s = _serialOf(r);
    if (s != null) seen.add(s);
  }
  return seen.toList();
}

/// The filters to offer for [all]. Recorder chips appear only with 2 or more
/// recorders; with one (or none) a plain "Plaud" chip does the job.
List<({LibraryFilter filter, String label})> libraryFilters(
  Iterable<Recording> all, {
  String Function(String serial)? recorderLabel,
}) {
  final recorders = plaudRecorders(all);
  final hasPlaud = all.any((r) => r.source == RecordingSource.plaud);
  return [
    (filter: const LibraryFilter.all(), label: 'All'),
    (filter: const LibraryFilter.phone(), label: 'Phone'),
    (filter: const LibraryFilter.imported(), label: 'Imported'),
    if (recorders.length >= 2) ...[
      for (final s in recorders)
        (
          filter: LibraryFilter.recorder(s),
          label: recorderLabel?.call(s) ?? defaultRecorderLabel(s)
        ),
      if (all.any((r) =>
          r.source == RecordingSource.plaud && _serialOf(r) == null))
        (filter: const LibraryFilter.unknownPlaud(), label: 'Other Plaud'),
    ] else if (hasPlaud)
      (filter: const LibraryFilter.plaud(), label: 'Plaud'),
  ];
}

/// "Plaud ·4821": the last four characters tell recorders apart.
String defaultRecorderLabel(String serial, {String name = 'Plaud'}) {
  final tail = serial.length > 4 ? serial.substring(serial.length - 4) : serial;
  return '$name ·$tail';
}
