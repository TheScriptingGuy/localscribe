import 'package:flutter_test/flutter_test.dart';
import 'package:localscribe/services/plaud/plaud_cloud_api.dart';
import 'package:localscribe/services/plaud/plaud_cloud_progress.dart';

PlaudCloudRecording _rec(String id, {String name = ''}) =>
    PlaudCloudRecording(id: id, filename: name);

void main() {
  group('PlaudCloudProgress', () {
    test('starts indeterminate while the list is fetched', () {
      final p = PlaudCloudProgress();
      expect(p.running, isTrue);
      expect(p.fraction, isNull);
      expect(p.text, 'Looking for new recordings…');
    });

    test('counts "3 of 12" with the recording being downloaded', () {
      final p = PlaudCloudProgress()..start(12);
      expect(p.text, 'Downloading 1 of 12…');
      expect(p.fraction, 0);
      p
        ..begin(_rec('a'))
        ..succeeded()
        ..begin(_rec('b'))
        ..failed(_rec('b'), 'x');
      expect(p.processed, 2);
      expect(p.text, 'Downloading 3 of 12…');
      expect(p.fraction, closeTo(2 / 12, 1e-9));
    });

    test('nothing new finishes at once', () {
      final p = PlaudCloudProgress()..start(0);
      expect(p.finished, isTrue);
      expect(p.running, isFalse);
      expect(p.text, 'Nothing new');
    });

    test('a clean run says how many were synced', () {
      final p = PlaudCloudProgress()..start(2);
      for (final id in ['a', 'b']) {
        p
          ..begin(_rec(id))
          ..succeeded();
      }
      p.finish();
      expect(p.text, 'Synced 2 recordings');
      expect(p.fraction, 1.0);
      final one = PlaudCloudProgress()
        ..start(1)
        ..succeeded()
        ..finish();
      expect(one.text, 'Synced 1 recording');
    });

    test('failures are listed and can be retried', () {
      final p = PlaudCloudProgress()..start(3);
      p
        ..succeeded()
        ..failed(_rec('b', name: 'Meeting.opus'), 'Plaud is having trouble.')
        ..failed(_rec('c'), 'Timed out')
        ..finish();
      expect(p.text, 'Synced 1 of 3 · 2 failed');
      expect(p.failures.first.label, 'Meeting.opus');
      expect(p.failures.last.label, 'c');
      expect(p.retryList.map((r) => r.id), ['b', 'c']);
    });

    test('an expired sign-in fails the rest so Retry covers them', () {
      final all = [_rec('a'), _rec('b'), _rec('c')];
      final p = PlaudCloudProgress()..start(3);
      p.succeeded();
      p.failedAll(all.skip(1), 'Sign in again.');
      p.finish();
      expect(p.retryList.map((r) => r.id), ['b', 'c']);
      expect(p.text, 'Synced 1 of 3 · 2 failed');
    });

    test('a retry run words itself as a retry', () {
      final p = PlaudCloudProgress(retry: true);
      expect(p.text, 'Retrying…');
      p.start(2);
      expect(p.text, 'Retrying 1 of 2…');
    });
  });
}
