import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/models/recording.dart';
import 'package:localscribe/ui/format.dart';
import 'package:localscribe/ui/library_view.dart';

Recording rec(
  String id,
  DateTime at, {
  RecordingSource source = RecordingSource.mic,
  String? serial,
  String? account,
}) =>
    Recording(
      id: id,
      title: id,
      createdAt: at,
      audioFile: 'audio.m4a',
      source: source,
      plaudSerial: serial,
      plaudAccountId: account,
    );

void main() {
  // Thursday 26 November 2026, 09:30.
  final now = DateTime(2026, 11, 26, 9, 30);

  group('formatDayHeader', () {
    test('Today and Yesterday', () {
      expect(formatDayHeader(DateTime(2026, 11, 26, 0, 0), now: now), 'Today');
      expect(formatDayHeader(DateTime(2026, 11, 26, 9, 29), now: now), 'Today');
      expect(formatDayHeader(DateTime(2026, 11, 25, 23, 59), now: now),
          'Yesterday');
    });

    test('around midnight it compares calendar days, not 24 hour spans', () {
      final justAfter = DateTime(2026, 11, 27, 0, 1);
      // 23:59 the evening before is "Yesterday" two minutes later.
      expect(formatDayHeader(DateTime(2026, 11, 26, 23, 59), now: justAfter),
          'Yesterday');
      // The very start of that day is still "Yesterday", even though it is
      // more than 24 hours ago.
      expect(formatDayHeader(DateTime(2026, 11, 26, 0, 0), now: justAfter),
          'Yesterday');
      // One minute earlier it is the day before.
      expect(formatDayHeader(DateTime(2026, 11, 25, 23, 59), now: justAfter),
          'Wed, Nov 25');
    });

    test('older days in the current year: weekday, month, day', () {
      expect(
          formatDayHeader(DateTime(2026, 11, 19, 12), now: now), 'Thu, Nov 19');
      expect(
          formatDayHeader(DateTime(2026, 1, 1, 0, 0), now: now), 'Thu, Jan 1');
    });

    test('other years carry the year', () {
      expect(formatDayHeader(DateTime(2025, 12, 31, 23, 59), now: now),
          'Wed, Dec 31, 2025');
      // Seen from just after midnight on 1 January.
      final newYear = DateTime(2027, 1, 1, 0, 5);
      expect(formatDayHeader(DateTime(2026, 12, 31, 23, 55), now: newYear),
          'Yesterday');
      expect(formatDayHeader(DateTime(2026, 12, 30, 12), now: newYear),
          'Wed, Dec 30, 2026');
    });

    test('a recording dated in the future shows its date, not Today', () {
      expect(
          formatDayHeader(DateTime(2026, 11, 27, 8), now: now), 'Fri, Nov 27');
    });

    test('a leap day is one day before March 1', () {
      final march1 = DateTime(2028, 3, 1, 8);
      expect(
          formatDayHeader(DateTime(2028, 2, 29, 20), now: march1), 'Yesterday');
    });
  });

  group('groupByDay', () {
    test('one header per day, order kept', () {
      final items = [
        rec('a', DateTime(2026, 11, 26, 9, 0)),
        rec('b', DateTime(2026, 11, 26, 0, 0)),
        rec('c', DateTime(2026, 11, 25, 23, 59)),
        rec('d', DateTime(2026, 11, 19, 10, 0)),
        rec('e', DateTime(2025, 6, 1, 10, 0)),
      ];
      final g = groupByDay(items, (r) => r.createdAt, now: now);
      expect(g.map((e) => e.label).toList(),
          ['Today', 'Yesterday', 'Thu, Nov 19', 'Sun, Jun 1, 2025']);
      expect(g[0].items.map((r) => r.id).toList(), ['a', 'b']);
      expect(g[1].items.map((r) => r.id).toList(), ['c']);
    });

    test('empty input gives no groups', () {
      expect(groupByDay(<Recording>[], (r) => r.createdAt, now: now), isEmpty);
    });

    test('a day split by another day is not merged (no reordering)', () {
      final items = [
        rec('a', DateTime(2026, 11, 26, 9)),
        rec('b', DateTime(2026, 11, 25, 9)),
        rec('c', DateTime(2026, 11, 26, 8)),
      ];
      final g = groupByDay(items, (r) => r.createdAt, now: now);
      expect(g.map((e) => e.items.length).toList(), [1, 1, 1]);
    });

    test('UTC timestamps are grouped by local day', () {
      final utc = DateTime.utc(2026, 11, 26, 9, 0);
      final g = groupByDay([utc], (t) => t, now: utc.toLocal());
      expect(g.single.label, 'Today');
    });
  });

  group('LibraryFilter', () {
    final items = [
      rec('phone', now),
      rec('import', now, source: RecordingSource.import),
      rec('p1', now, source: RecordingSource.plaud, serial: 'AAA1111'),
      rec('p2', now, source: RecordingSource.plaud, serial: 'BBB2222'),
      rec('old', now, source: RecordingSource.plaud), // before serials
      rec('empty', now, source: RecordingSource.plaud, serial: ''),
    ];
    List<String> ids(LibraryFilter f) =>
        items.where(f.matches).map((r) => r.id).toList();

    test('all, phone, imported, plaud', () {
      expect(ids(const LibraryFilter.all()).length, items.length);
      expect(ids(const LibraryFilter.phone()), ['phone']);
      expect(ids(const LibraryFilter.imported()), ['import']);
      expect(ids(const LibraryFilter.plaud()), ['p1', 'p2', 'old', 'empty']);
    });

    test('one recorder', () {
      expect(ids(const LibraryFilter.recorder('AAA1111')), ['p1']);
      expect(ids(const LibraryFilter.recorder('BBB2222')), ['p2']);
    });

    test('recordings without a serial are unknown Plaud, never phone', () {
      expect(ids(const LibraryFilter.unknownPlaud()), ['old', 'empty']);
      expect(ids(const LibraryFilter.phone()), isNot(contains('old')));
    });

    test('value equality', () {
      expect(const LibraryFilter.recorder('x'),
          const LibraryFilter.recorder('x'));
      expect(
          const LibraryFilter.recorder('x') ==
              const LibraryFilter.recorder('y'),
          isFalse);
      expect(const LibraryFilter.plaud() == const LibraryFilter.unknownPlaud(),
          isFalse);
    });
  });

  group('libraryFilters', () {
    List<String> labels(List<Recording> l) =>
        libraryFilters(l).map((f) => f.label).toList();

    test('no Plaud recordings: no Plaud chip', () {
      expect(labels([rec('a', now)]), ['All', 'Phone', 'Imported']);
    });

    test('one recorder: plain Plaud chip, no recorder chips', () {
      expect(
          labels([
            rec('a', now, source: RecordingSource.plaud, serial: 'AAA1111'),
            rec('b', now, source: RecordingSource.plaud, serial: 'AAA1111'),
          ]),
          ['All', 'Phone', 'Imported', 'Plaud']);
    });

    test('two recorders: a chip per recorder in newest-first order', () {
      final l = libraryFilters([
        rec('a', now, source: RecordingSource.plaud, serial: 'BBB2222'),
        rec('b', now, source: RecordingSource.plaud, serial: 'AAA1111'),
        rec('c', now, source: RecordingSource.plaud, serial: 'BBB2222'),
        rec('d', now),
      ]);
      expect(l.map((f) => f.label).toList(),
          ['All', 'Phone', 'Imported', 'Plaud ·2222', 'Plaud ·1111']);
      expect(l[3].filter, const LibraryFilter.recorder('BBB2222'));
    });

    test('two recorders plus legacy recordings add Other Plaud', () {
      expect(
          labels([
            rec('a', now, source: RecordingSource.plaud, serial: 'AAA1111'),
            rec('b', now, source: RecordingSource.plaud, serial: 'BBB2222'),
            rec('c', now, source: RecordingSource.plaud),
          ]).last,
          'Other Plaud');
    });

    test('one recorder plus legacy recordings is still one recorder', () {
      expect(
          labels([
            rec('a', now, source: RecordingSource.plaud, serial: 'AAA1111'),
            rec('c', now, source: RecordingSource.plaud),
          ]),
          ['All', 'Phone', 'Imported', 'Plaud']);
    });

    test('the same recorder under two accounts is one recorder', () {
      expect(
          plaudRecorders([
            rec('a', now,
                source: RecordingSource.plaud, serial: 'A1', account: 'u1'),
            rec('b', now,
                source: RecordingSource.plaud, serial: 'A1', account: 'u2'),
          ]),
          ['A1']);
    });

    test('custom labels are used', () {
      final l = libraryFilters([
        rec('a', now, source: RecordingSource.plaud, serial: 'A1'),
        rec('b', now, source: RecordingSource.plaud, serial: 'B2'),
      ], recorderLabel: (s) => 'Rec $s');
      expect(l.map((f) => f.label), containsAll(['Rec A1', 'Rec B2']));
    });

    test('defaultRecorderLabel keeps the last four characters', () {
      expect(defaultRecorderLabel('88A0123456'), 'Plaud ·3456');
      expect(defaultRecorderLabel('AB'), 'Plaud ·AB');
      expect(defaultRecorderLabel('88A0123456', name: 'Desk'), 'Desk ·3456');
    });
  });
}
