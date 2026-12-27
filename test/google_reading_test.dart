import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/google_calendar_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_google.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeGoogle google;
  late GoogleCalendarService service;
  final from = DateTime.utc(2026, 12, 1);
  final to = DateTime.utc(2027, 1, 31);

  setUp(() async {
    AppTimeZone.initialize();
    SharedPreferences.setMockInitialValues({});
    google = FakeGoogle();
    service = await google.connect();
  });

  Future<List<String?>> taskIds() async =>
      (await service.getTasksForRange(from, to)).map((t) => t.id).toList();

  test('tasks done in Google are read too, each once', () async {
    google.taskLists['inbox']!.addAll([
      googleTask('open', due: '2026-12-28'),
      googleTask('done', due: '2026-12-28', completed: '2026-12-27T10:00:00Z'),
      googleTask('undated'),
      googleTask('undated-done', completed: '2026-12-20T10:00:00Z'),
      googleTask('old-done', due: '2024-05-01', completed: '2024-05-01T10:00:00Z'),
    ]);
    expect((await taskIds())..sort(),
        ['done', 'open', 'undated', 'undated-done']);
  });

  test('a failing calendar does not hide the others', () async {
    google.calendars['main']!.add(
        googleEvent('e1', '2026-12-28T09:00:00Z', '2026-12-28T10:00:00Z'));
    expect((await service.getEventsForRange(from, to)).complete, isTrue);

    google.failingCalendars['gone'] = 404;
    final read = await service.getEventsForRange(from, to);
    expect(read.events.map((e) => e.id), ['e1']);
    expect(read.complete, isFalse);
    expect(read.temporaryFailure, isNull); // It will not come back.

    google.failingCalendars['busy'] = 503;
    expect((await service.getEventsForRange(from, to)).temporaryFailure,
        isNotNull);
  });

  test('every page of calendars is read', () async {
    google.calendarsPerPage = 1;
    google.calendars['second'] = [
      googleEvent('e2', '2026-12-28T09:00:00Z', '2026-12-28T10:00:00Z')
    ];
    final read = await service.getEventsForRange(from, to);
    expect(read.events.map((e) => e.id), ['e2']);
  });

  test('an expired authorization is renewed once', () async {
    google.taskLists['inbox']!.add(googleTask('open', due: '2026-12-28'));
    await service.getEventsForRange(from, to);
    google.validToken = 2;
    expect((await service.getEventsForRange(from, to)).complete, isTrue);
    google.validToken = 3;
    expect(await taskIds(), ['open']);
  });

  test('an authorization that cannot be renewed is reported', () async {
    google.validToken = 1000;
    google.refuseRenewal = true;
    await expectLater(
      service.getEventsForRange(from, to),
      throwsA(isA<GoogleCalendarException>().having((e) => e.failure,
          'failure', GoogleCalendarFailure.reauthorizationRequired)),
    );
  });

  group('task state', () {
    final now = DateTime.utc(2026, 12, 28, 12);

    test('is completed and reopened in the list that holds it', () async {
      google.taskLists['work'] = [googleTask('t', due: '2026-12-28')];
      await service.setGoogleTaskDone('t', done: true, changedAt: now);
      expect(google.task('t')['status'], 'completed');
      expect(google.task('t')['due'], isNotNull);

      google.task('t')['completed'] = '2026-12-28T11:00:00Z';
      await service.setGoogleTaskDone('t', done: false, changedAt: now);
      expect(google.task('t')['status'], 'needsAction');
      expect(google.task('t')['completed'], isNull);
    });

    test('is not reopened if Google completed it later', () async {
      google.taskLists['inbox']!.add(googleTask('t',
          due: '2026-12-28', completed: '2026-12-28T12:30:00Z'));
      await service.setGoogleTaskDone('t', done: false, changedAt: now);
      expect(google.writes, isEmpty);
    });

    test('has nothing to change when already equal or deleted', () async {
      google.taskLists['inbox']!.add(googleTask('t', due: '2026-12-28'));
      await service.setGoogleTaskDone('t', done: false, changedAt: now);
      await service.setGoogleTaskDone('gone', done: true, changedAt: now);
      expect(google.writes, isEmpty);
    });
  });
}
