import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as calendar_api;
import 'package:googleapis/tasks/v1.dart' as google_tasks;
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/database/database_helper.dart';
import 'package:notario/core/repositories/task_firestore_repository.dart';
import 'package:notario/core/services/auth_service.dart';
import 'package:notario/core/services/google_calendar_service.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/core/services/progress_backup_service.dart';
import 'package:notario/core/services/sync_service.dart';
import 'package:notario/features/notes/data/repositories/note_repository.dart';
import 'package:notario/features/notes/domain/entities/note.dart';
import 'package:notario/features/progress/data/progress_repository.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_notification_channel.dart';

class _FirebaseAuth implements FirebaseAuth {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Firestore implements FirebaseFirestore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Tasks extends TaskRepository {
  final pending = <Task>[];
  final imported = <List<Task>>[];
  List<Task> changed = [];
  @override
  Future<ImportResult> upsertImportedAll(List<Task> tasks) async {
    if (tasks.isNotEmpty) imported.add(tasks);
    return ImportResult(changed: changed);
  }

  @override
  Future<Map<String, String>> findMissingImported(String userId,
          {required String remoteType,
          required DateTime from,
          required DateTime to,
          required Set<String> present}) async =>
      {};

  final running = <({Task task, int elapsedSeconds})>[];
  @override
  Future<List<({Task task, int elapsedSeconds})>> getRunningFocus(
          [String? userId]) async =>
      running;
  @override
  Future<void> rollUnscheduledGoogleTasksToToday(String userId) async {}
  @override
  Future<List<Task>> getFutureActive(String userId,
          {Duration overdue = Duration.zero}) async =>
      pending;
  @override
  Future<List<Task>> getPendingSync(String userId) async {
    onPendingSync?.call();
    return onPendingSync == null ? pending : [];
  }

  void Function()? onPendingSync;
  Completer<void>? deletesGate;
  @override
  Future<List<Map<String, dynamic>>> getPendingCalendarDeletes(
          String userId) async {
    await deletesGate?.future;
    return [];
  }
  @override
  Future<void> acknowledgeSync(Task original, Task synced,
      {required bool fullySynced}) async {}
}

class _Calendar extends GoogleCalendarService {
  _Calendar({required super.authService, required super.preferences});
  final reminders = <int>[];
  final ranges = <(DateTime, DateTime)>[];
  final changesAsked = <DateTime?>[];
  Completer<void>? gate;
  final events = <calendar_api.Event>[];
  bool connected = true;
  bool failing = false;

  @override
  Future<GoogleEvents> getEventsForRange(
      DateTime startInclusive, DateTime endExclusive,
      {DateTime? updatedSince}) async {
    ranges.add((startInclusive, endExclusive));
    changesAsked.add(updatedSince);
    await gate?.future;
    if (failing) throw StateError('offline');
    return GoogleEvents(events, complete: true);
  }

  @override
  Future<List<google_tasks.Task>> getTasksForRange(
          DateTime startInclusive, DateTime endExclusive) async =>
      [];


  @override
  Future<bool> get isConnected async => connected;
  @override
  Future<calendar_api.Event?> createEventFromTask({
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) async {
    reminders.add(reminderMinutes);
    return calendar_api.Event()..id = 'event';
  }

  @override
  Future<calendar_api.Event?> updateEventFromTask({
    required String eventId,
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) async {
    reminders.add(reminderMinutes);
    return calendar_api.Event()..id = eventId;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeNotificationChannel channel;
  late Database database;
  late NoteRepository notes;
  late _Tasks tasks;
  late _Calendar calendar;
  late SyncService sync;
  late SyncService Function() newSync;

  setUp(() async {
    sqfliteFfiInit();
    AppTimeZone.initialize();
    channel = FakeNotificationChannel()..install();
    database = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        singleInstance: false,
        onCreate: (db, _) => db.execute('''
          CREATE TABLE notes (
            id TEXT PRIMARY KEY, user_id TEXT NOT NULL, titulo TEXT NOT NULL,
            conteudo TEXT NOT NULL, data_lembrete TEXT,
            notificacao_enviada INTEGER DEFAULT 0,
            criado_em TEXT NOT NULL, atualizado_em TEXT NOT NULL)
        '''),
      ),
    );
    final helper = DatabaseHelper.forTesting(database);
    notes = NoteRepository(databaseHelper: helper);
    tasks = _Tasks();
    SharedPreferences.setMockInitialValues({});
    final auth = AuthService(auth: _FirebaseAuth());
    calendar = _Calendar(
      authService: auth,
      preferences: await SharedPreferences.getInstance(),
    );
    newSync = () => SyncService(
      localRepository: tasks,
      firestoreRepository: TaskFirestoreRepository(firestore: _Firestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: helper),
        authService: auth,
      ),
      noteRepository: notes,
    );
    sync = newSync();
  });

  tearDown(() async {
    await database.close();
    channel.uninstall();
  });

  Note note(String id, {DateTime? reminder, String userId = 'user-1'}) => Note(
        id: id,
        userId: userId,
        titulo: id,
        conteudo: id,
        lembrete: reminder,
        criadoEm: DateTime.utc(2026, 12, 1),
        atualizadoEm: DateTime.utc(2026, 12, 1),
      );

  Task task({int minutesBefore = 30, String? eventId}) {
    final start = AppTimeZone.now().add(const Duration(hours: 2));
    return Task(
      id: 't1',
      userId: 'user-1',
      googleEventId: eventId,
      titulo: 'Rever contrato',
      dataInicio: start,
      dataFim: start.add(const Duration(minutes: 30)),
      duracaoMinutos: 30,
      prioridade: Prioridade.alta,
      avisoAntesMinutos: minutesBefore,
      criadoEm: start,
      atualizadoEm: start,
      syncStatus: SyncStatus.pending,
    );
  }

  test('restores future tasks and only future notes of this user', () async {
    final now = DateTime.now();
    tasks.pending.add(task());
    await notes
        .create(note('future', reminder: now.add(const Duration(hours: 1))));
    await notes.create(
        note('past', reminder: now.subtract(const Duration(hours: 1))));
    await notes.create(note('none'));
    await notes.create(note('foreign',
        reminder: now.add(const Duration(hours: 1)), userId: 'user-2'));

    await sync.restoreLocalNotifications('user-1');

    expect(channel.payloads, ['note:future', 'task:t1', 'task_start:t1']);
  });

  test('notes with old and new date formats stay in creation order', () async {
    await notes.create(note('utc')); // 2026-12-01T00:00Z
    await database.insert('notes', {
      ...note('older').toMap(),
      'criado_em': '2026-12-01T00:30:00.000', // 23:30Z on the day before
    });
    expect((await notes.getByUserId('user-1')).map((n) => n.id),
        ['utc', 'older']);
  });

  test('Google receives the reminder chosen for the task', () async {
    tasks.pending.add(task(minutesBefore: 30));
    await sync.syncUser('user-1');
    tasks.pending
      ..clear()
      ..add(task(minutesBefore: 5, eventId: 'event'));
    await sync.syncUser('user-1');
    expect(calendar.reminders, [30, 5]);
  });

  test('a year of imported events leaves room for new work', () async {
    final service = NotificationService();
    channel.alarmLimit = 20;
    Task yearly(int i, String origin) {
      final start = AppTimeZone.now().add(Duration(days: 1 + i * 20));
      return task(minutesBefore: 10).copyWith(
        id: 'g$i',
        dataInicio: start,
        remoteType: origin,
      );
    }

    // What earlier versions left behind: every imported event scheduled.
    for (var i = 0; i < 10; i++) {
      await service.scheduleTaskNotifications(yearly(i, 'local'));
    }
    expect(channel.scheduled, hasLength(20));
    expect(await service.scheduleTaskNotifications(task()),
        ReminderOutcome.failed);

    tasks.pending
        .addAll([for (var i = 0; i < 10; i++) yearly(i, 'google_calendar')]);
    await sync.restoreLocalNotifications('user-1');
    expect(channel.payloads,
        ['task:g0', 'task:g1', 'task_start:g0', 'task_start:g1']);

    // Work created in the app is always announced, however far ahead.
    final far = task(minutesBefore: 10).copyWith(
        dataInicio: AppTimeZone.now().add(const Duration(days: 200)));
    expect(await service.scheduleTaskNotifications(far),
        ReminderOutcome.scheduled);
  });

  test('the nearest events are restored even when the limit is full',
      () async {
    channel.alarmLimit = 4;
    final service = NotificationService();
    Task at(String id, int days) => task(minutesBefore: 10).copyWith(
          id: id,
          dataInicio: AppTimeZone.now().add(Duration(days: days)),
          remoteType: 'google_calendar',
        );
    await service
        .scheduleTaskNotifications(at('far1', 90).copyWith(remoteType: 'local'));
    await service
        .scheduleTaskNotifications(at('far2', 95).copyWith(remoteType: 'local'));
    tasks.pending.addAll([at('near', 2), at('far1', 90), at('far2', 95)]);
    await sync.restoreLocalNotifications('user-1');
    expect(channel.payloads, ['task:near', 'task_start:near']);
  });

  test('a focus session still counting gets its timer back', () async {
    tasks.running.add((task: task(), elapsedSeconds: 60));
    await sync.restoreLocalNotifications('user-1');
    expect(channel.focusTimer!['payload'], 'execution:t1');
  });

  group('work done when the app opens', () {
    calendar_api.Event event(int i) {
      final start = DateTime.now().toUtc().add(Duration(days: 1 + i));
      return calendar_api.Event()
        ..id = 'e$i'
        ..summary = 'Evento $i'
        ..start = (calendar_api.EventDateTime()..dateTime = start)
        ..end = (calendar_api.EventDateTime()
          ..dateTime = start.add(const Duration(hours: 1)));
    }

    Future<void> lastRefresh(Duration ago) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('google_cache_refreshed_at_v2_user-1',
          DateTime.now().subtract(ago).millisecondsSinceEpoch);
    }

    int daysFromToday(DateTime moment) =>
        moment.difference(AppTimeZone.dayStart(AppTimeZone.now())).inDays;

    test('reads a year once and then only the days ahead and changes',
        () async {
      expect(await sync.refreshGoogleCache('user-1'), isTrue);
      expect(daysFromToday(calendar.ranges.single.$1), -30);
      expect(daysFromToday(calendar.ranges.single.$2), 366);
      expect(calendar.changesAsked, [null]);

      calendar.ranges.clear();
      calendar.changesAsked.clear();
      await lastRefresh(const Duration(hours: 2));
      expect(await sync.refreshGoogleCache('user-1'), isTrue);
      // Changes first: an event moved out of the days read below would
      // otherwise look deleted.
      expect(daysFromToday(calendar.ranges.first.$2), 366);
      expect(DateTime.now().difference(calendar.changesAsked.first!).inMinutes,
          inInclusiveRange(119, 121));
      expect(daysFromToday(calendar.ranges.last.$1), -7);
      expect(daysFromToday(calendar.ranges.last.$2), 31);
      expect(calendar.changesAsked.last, isNull);
    });

    test('reads everything again after a long absence', () async {
      await lastRefresh(const Duration(days: 25));
      await sync.refreshGoogleCache('user-1');
      expect(calendar.changesAsked, [null]);
      expect(daysFromToday(calendar.ranges.single.$2), 366);
    });

    test('a forced refresh is not swallowed by one already running',
        () async {
      await lastRefresh(const Duration(hours: 2));
      calendar.gate = Completer<void>();
      final normal = sync.refreshGoogleCache('user-1');
      final forced = sync.refreshGoogleCache('user-1', force: true);
      calendar.gate!.complete();
      expect(await normal, isTrue);
      expect(await forced, isTrue);
      expect(calendar.ranges, hasLength(3)); // Two parts, then everything.
    });

    test('work saved during a sync is sent in the same round', () async {
      var rounds = 0;
      final gate = Completer<void>();
      tasks.onPendingSync = () => rounds++;
      tasks.deletesGate = gate;
      final first = sync.syncUser('user-1');
      await pumpEventQueue(); // The round is under way.
      final second = sync.syncUser('user-1');
      gate.complete();
      await Future.wait([first, second]);
      expect(rounds, 2);
    });

    test('a reminder Android is late to deliver is not removed', () async {
      final service = NotificationService();
      final due = AppTimeZone.now().add(const Duration(seconds: 1));
      final late = task(minutesBefore: 0).copyWith(dataInicio: due);
      await service.scheduleTaskNotifications(late);
      await service.scheduleNoteReminder(
          noteId: 'n', title: 'n', content: 'n', reminderTime: due);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await service.restoreReminders(
          tasks: [late], notes: [note('n', reminder: due)]);
      expect(channel.payloads, ['note:n', 'task_start:t1']);
    });

    test('does not import again within half an hour', () async {
      await sync.refreshGoogleCache('user-1');
      expect(await sync.refreshGoogleCache('user-1'), isFalse);
      expect(calendar.ranges, hasLength(1));
      // Another person, or a request made by hand, is never held back.
      expect(await sync.refreshGoogleCache('user-2'), isTrue);
      expect(await sync.refreshGoogleCache('user-1', force: true), isTrue);
      expect(calendar.ranges, hasLength(3));

      await lastRefresh(const Duration(minutes: 31));
      expect(await sync.refreshGoogleCache('user-1'), isTrue);
    });

    test('tries again soon after a failed import', () async {
      calendar.failing = true;
      expect(await sync.refreshGoogleCache('user-1'), isFalse);
      calendar.failing = false;
      expect(await sync.refreshGoogleCache('user-1'), isTrue);
    });

    test('stores everything at once and leaves unchanged reminders alone',
        () async {
      calendar.events.addAll([for (var i = 0; i < 20; i++) event(i)]);
      channel.calls.clear();
      await sync.refreshGoogleCache('user-1');
      expect(tasks.imported.single, hasLength(20));
      expect(channel.calls, isEmpty);

      tasks.changed = [task()];
      await sync.refreshGoogleCache('user-1', force: true);
      expect(channel.payloads, ['task:t1', 'task_start:t1']);
    });

    test('days outside the window are imported once, when opened', () async {
      final now = AppTimeZone.now();
      expect(await sync.importDayIfNeeded('user-1', now), isFalse);
      final far = now.add(const Duration(days: 60));
      expect(await sync.importDayIfNeeded('user-1', far), isTrue);
      expect(await sync.importDayIfNeeded('user-1', far), isFalse);
      expect(calendar.ranges, hasLength(1));

      final other = now.subtract(const Duration(days: 20));
      calendar.failing = true;
      expect(await sync.importDayIfNeeded('user-1', other), isFalse);
      calendar.failing = false;
      expect(await sync.importDayIfNeeded('user-1', other), isTrue);

      calendar.connected = false;
      expect(
          await sync.importDayIfNeeded(
              'user-1', now.add(const Duration(days: 90))),
          isFalse);
    });

    test('restoring reminders asks Android for little', () async {
      // Far imported events must not cost anything when nothing changed.
      tasks.pending.addAll([
        task(minutesBefore: 10),
        for (var i = 0; i < 100; i++)
          task(minutesBefore: 10).copyWith(
            id: 'far$i',
            remoteType: 'google_calendar',
            dataInicio: AppTimeZone.now().add(Duration(days: 40 + i)),
          ),
      ]);
      channel.calls.clear();
      await sync.restoreLocalNotifications('user-1');
      expect(channel.payloads, ['task:t1', 'task_start:t1']);
      expect(channel.calls.length, lessThan(10));
    });

    test('restoring removes reminders nobody needs any more', () async {
      final service = NotificationService();
      await service
          .scheduleTaskNotifications(task(minutesBefore: 10).copyWith(id: 'gone'));
      await service.scheduleWeeklyPlanningReminder(userId: 'user-1');
      await service.scheduleTimerNotifications(
        taskId: 'focus',
        title: 'Foco',
        endTime: DateTime.now().add(const Duration(minutes: 3)),
      );
      await sync.restoreLocalNotifications('user-1');
      expect(channel.payloads, ['timer_end:focus', 'weekly_planning:user-1']);
    });

    testWidgets('periodic sync stops when asked', (tester) async {
      var rounds = 0;
      tasks.onPendingSync = () => rounds++;
      // Built here so that it runs on the test clock.
      final sync = newSync();
      sync.startPeriodicSync('user-1');
      await tester.pump(const Duration(minutes: 5));
      await tester.pump(const Duration(minutes: 5));
      await tester.pump();
      expect(rounds, 3);
      sync.stopPeriodicSync();
      await tester.pump(const Duration(hours: 1));
      expect(rounds, 3);
    });
  });
}
