import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as calendar_api;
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
  final running = <({Task task, int elapsedSeconds})>[];
  @override
  Future<List<({Task task, int elapsedSeconds})>> getRunningFocus(
          [String? userId]) async =>
      running;
  @override
  Future<void> rollUnscheduledGoogleTasksToToday(String userId) async {}
  @override
  Future<List<Task>> getFutureActive(String userId) async => pending;
  @override
  Future<List<Task>> getPendingSync(String userId) async => pending;
  @override
  Future<List<Map<String, dynamic>>> getPendingCalendarDeletes(
          String userId) async =>
      [];
  @override
  Future<void> acknowledgeSync(Task original, Task synced,
      {required bool fullySynced}) async {}
}

class _Calendar extends GoogleCalendarService {
  _Calendar({required super.authService, required super.preferences});
  final reminders = <int>[];

  @override
  Future<bool> get isConnected async => true;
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
    sync = SyncService(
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
}
