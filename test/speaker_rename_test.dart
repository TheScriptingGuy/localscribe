import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/models/recording.dart';
import 'package:localscribe/services/ai/ai_types.dart';
import 'package:localscribe/services/export/markdown_blocks.dart';
import 'package:localscribe/services/export/transcript_export.dart';

Recording make() => Recording(
      id: '1',
      title: 'Call',
      createdAt: DateTime(2026, 11, 13, 20, 7),
      audioFile: 'audio.m4a',
      durationMs: 23000,
      transcript: const TranscriptResult(
        text: 'Hello. Hi! How are you? Fine.',
        language: 'en',
        segments: [
          TranscriptSegment(start: 0, end: 2, text: 'Hello.', speaker: 'S1'),
          TranscriptSegment(start: 2, end: 4, text: 'Hi!', speaker: 'S2'),
          TranscriptSegment(
              start: 4, end: 6, text: 'How are you?', speaker: 'S1'),
          TranscriptSegment(start: 6, end: 8, text: 'Fine.', speaker: 'S2'),
        ],
      ),
    );

Recording roundTrip(Recording r) => Recording.fromJson(
    jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>);

void main() {
  const all = TranscriptExportOptions();

  group('Recording.setSpeakerName', () {
    test('names every segment of that speaker', () {
      final r = make()..setSpeakerName('S1', 'Anna');
      expect(r.speakerName('S1'), 'Anna');
      expect(r.speakerName('S2'), 'Speaker 2');
      final names = [
        for (final s in r.transcript!.segments) r.speakerName(s.speaker!)
      ];
      expect(names, ['Anna', 'Speaker 2', 'Anna', 'Speaker 2']);
    });

    test('trims, and blank or default names clear the mapping', () {
      final r = make()..setSpeakerName('S1', '  Anna  ');
      expect(r.speakerNames['S1'], 'Anna');
      r.setSpeakerName('S1', '   ');
      expect(r.speakerNames, isEmpty);
      r.setSpeakerName('S1', 'Anna');
      r.setSpeakerName('S1', 'Speaker 1');
      expect(r.speakerNames, isEmpty);
    });

    test('the same name on two speakers merges them', () {
      final r = make()
        ..setSpeakerName('S1', 'Anna')
        ..setSpeakerName('S2', 'Anna');
      expect(transcriptToTxt(r, all), contains('Anna: Hello. Hi! How are you? Fine.'));
    });
  });

  group('persistence', () {
    test('the mapping survives a JSON round trip (restart)', () {
      final r = make()
        ..setSpeakerName('S1', 'Anna')
        ..setSpeakerName('S2', 'Ben');
      final back = roundTrip(r);
      expect(back.speakerNames, {'S1': 'Anna', 'S2': 'Ben'});
      expect(back.speakerName('S1'), 'Anna');
    });

    test('an empty mapping is not written, and old files load without one',
        () {
      final r = make();
      expect(r.toJson().containsKey('speakerNames'), isFalse);
      expect(roundTrip(r).speakerNames, isEmpty);
    });

    test('names with non-ASCII characters survive', () {
      final r = make()..setSpeakerName('S1', 'Zoë 😀');
      expect(roundTrip(r).speakerName('S1'), 'Zoë 😀');
    });
  });

  group('exports use the names', () {
    test('txt, srt, markdown blocks and the AI transcript', () {
      final r = roundTrip(make()
        ..setSpeakerName('S1', 'Anna')
        ..setSpeakerName('S2', 'Ben'));
      final txt = transcriptToTxt(r, all);
      expect(txt, contains('Anna: Hello.'));
      expect(txt, contains('Ben: Hi!'));
      expect(txt, isNot(contains('Speaker 1')));

      final srt = transcriptToSrt(r, all);
      expect(srt, contains('Anna: Hello.'));
      expect(srt, contains('Ben: Fine.'));

      final md = [
        for (final b in transcriptBlocks(r, all))
          if (b is MdParagraph) b.spans.map((s) => s.text).join()
      ];
      expect(md, contains('[00:00] Anna: Hello.'));
      expect(md, contains('[00:02] Ben: Hi!'));
      expect(exportParagraphs(r).map((p) => p.speaker).toSet(),
          {'Anna', 'Ben'});

      expect(r.transcriptForAi, startsWith('Anna: Hello.'));
      expect(r.transcriptForAi, contains('Ben: Hi!'));
    });

    test('unnamed speakers keep the default label', () {
      final r = make()..setSpeakerName('S1', 'Anna');
      final txt = transcriptToTxt(r, all);
      expect(txt, contains('Anna: Hello.'));
      expect(txt, contains('Speaker 2: Hi!'));
    });
  });
}
