import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/database/database_helper.dart';
import 'package:notario/core/repositories/task_firestore_repository.dart';
import 'package:notario/core/services/auth_service.dart';
import 'package:notario/core/services/google_calendar_service.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/core/services/progress_backup_service.dart';
import 'package:notario/core/services/sync_service.dart';
import 'package:notario/features/progress/data/progress_repository.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:googleapis/calendar/v3.dart' as calendar_api;
import 'package:googleapis/tasks/v1.dart' as tasks_api;

class _FakeFirebaseAuth implements FirebaseAuth {
  @override
  User? get currentUser => null;

  @override
  Stream<User?> authStateChanges() => Stream<User?>.value(null);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFirebaseFirestore implements FirebaseFirestore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCalendarService extends GoogleCalendarService {
  _FakeCalendarService(
      {required super.authService, required super.preferences});

  bool connected = true;
  Object? deleteError;
  Object? createError;
  Object? updateError;
  final deletedEventIds = <String>[];
  int createCalls = 0;
  int updateCalls = 0;
  final remoteTasks = <tasks_api.Task>[];
  final completedTaskIds = <String>[];

  @override
  Future<bool> get isConnected async => connected;

  @override
  Future<GoogleEvents> getEventsForRange(
          DateTime startInclusive, DateTime endExclusive,
      {DateTime? updatedSince}) async =>
      const GoogleEvents([], complete: true);

  @override
  Future<List<tasks_api.Task>> getTasksForRange(
          DateTime startInclusive, DateTime endExclusive) async =>
      remoteTasks;

  @override
  Future<void> setGoogleTaskDone(String taskId,
      {required bool done, required DateTime changedAt}) async {
    if (done) completedTaskIds.add(taskId);
  }

  @override
  Future<void> deleteEvent(String eventId) async {
    final error = deleteError;
    if (error != null) throw error;
    deletedEventIds.add(eventId);
  }

  @override
  Future<calendar_api.Event?> createEventFromTask({
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) async {
    createCalls++;
    final error = createError;
    if (error != null) throw error;
    return calendar_api.Event()..id = 'created-google-event';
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
    updateCalls++;
    final error = updateError;
    if (error != null) throw error;
    return calendar_api.Event()..id = eventId;
  }
}

extension on TaskRepository {
  Future<Task> upsertImported(Task task) async {
    await upsertImportedAll([task]);
    return (await getByUserId(task.userId)).singleWhere((saved) =>
        saved.googleEventId == task.googleEventId &&
        saved.remoteType == task.remoteType);
  }
}

void main() {
  late Database database;
  late DatabaseHelper databaseHelper;
  late TaskRepository repository;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    AppTimeZone.initialize();
  });

  setUp(() async {
    database = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE tasks (
              id TEXT PRIMARY KEY,
              user_id TEXT NOT NULL,
              google_event_id TEXT,
              titulo TEXT NOT NULL,
              descricao TEXT,
              data_inicio TEXT NOT NULL,
              data_fim TEXT NOT NULL,
              duracao_minutos INTEGER NOT NULL,
              prioridade TEXT NOT NULL,
              aviso_antes_minutos INTEGER DEFAULT 10,
              aviso_depois_minutos INTEGER DEFAULT 5,
              estado TEXT DEFAULT 'pendente',
              tempo_real_minutos INTEGER,
              is_negotiable INTEGER DEFAULT 1,
              safety_margin_minutes INTEGER DEFAULT 0,
              sincronizado INTEGER DEFAULT 0,
              versao INTEGER DEFAULT 1,
              criado_em TEXT NOT NULL,
              atualizado_em TEXT NOT NULL,
              concluido_em TEXT,
              deadline TEXT,
              sync_status TEXT DEFAULT 'synced',
              remote_type TEXT DEFAULT 'local'
            )
          ''');
          await db.execute('''
            CREATE UNIQUE INDEX idx_tasks_remote_event
            ON tasks(user_id, remote_type, google_event_id)
          ''');
          await db.execute('''
            CREATE TABLE focus_sessions (
              task_id TEXT PRIMARY KEY,
              elapsed_seconds INTEGER NOT NULL DEFAULT 0,
              running_since_utc TEXT,
              updated_at_utc TEXT NOT NULL
            )
          ''');
          await db.execute('''
            CREATE TABLE progress_events (
              operation_id TEXT PRIMARY KEY,
              user_id TEXT NOT NULL,
              completed_at TEXT NOT NULL,
              actual_minutes INTEGER NOT NULL,
              kind TEXT NOT NULL DEFAULT 'completed',
              sync_status TEXT NOT NULL DEFAULT 'pending',
              attempts INTEGER NOT NULL DEFAULT 0,
              created_at TEXT NOT NULL
            )
          ''');
          await db.execute('''
            CREATE TABLE sync_queue (
              id TEXT PRIMARY KEY,
              user_id TEXT NOT NULL,
              entidade_tipo TEXT NOT NULL,
              entidade_id TEXT NOT NULL,
              operacao TEXT NOT NULL,
              payload TEXT NOT NULL,
              processado INTEGER DEFAULT 0,
              tentativas INTEGER DEFAULT 0,
              erro TEXT,
              criado_em TEXT NOT NULL
            )
          ''');
        },
      ),
    );
    databaseHelper = DatabaseHelper.forTesting(database);
    repository = TaskRepository(databaseHelper: databaseHelper);
  });

  tearDown(() async {
    await databaseHelper.close();
  });

  Task makeTask({
    required String id,
    String? googleId,
    String remoteType = 'local',
    EstadoTarefa status = EstadoTarefa.pendente,
    int duration = 60,
    int? actualMinutes,
    DateTime? start,
  }) {
    final now = AppTimeZone.now().toUtc();
    final starts = start ?? AppTimeZone.at(DateTime(2026, 11, 17), 9, 0);
    return Task(
      id: id,
      userId: 'user-1',
      googleEventId: googleId,
      titulo: id,
      dataInicio: starts,
      dataFim: starts.add(Duration(minutes: duration)),
      duracaoMinutos: duration,
      prioridade: Prioridade.media,
      criadoEm: now,
      atualizadoEm: now,
      estado: status,
      tempoRealMinutos: actualMinutes,
      remoteType: remoteType,
    );
  }

  test('remote acknowledgement preserves a newer local edit', () async {
    await repository.create(makeTask(id: 'concurrent-edit'));
    final snapshot = (await repository.getById('concurrent-edit'))!;
    // Set a distinct persisted timestamp deterministically.
    await database.update('tasks', {
      'titulo': 'New local title',
      'atualizado_em': snapshot.atualizadoEm
          .add(const Duration(seconds: 1)).toUtc().toIso8601String(),
    }, where: 'id = ?', whereArgs: [snapshot.id]);

    await repository.acknowledgeSync(
      snapshot,
      snapshot.copyWith(
          googleEventId: 'remote-id', googleCalendarSynced: true),
      fullySynced: true,
    );
    final saved = (await repository.getById(snapshot.id))!;
    expect(saved.titulo, 'New local title');
    expect(saved.googleEventId, 'remote-id');
    expect(saved.syncStatus, SyncStatus.pending);
  });

  test('concurrent sync requests share one job and release it on completion',
      () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    );
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );
    await repository.create(makeTask(id: 'first'));
    final first = sync.syncUser('user-1');
    final duplicate = sync.syncUser('user-1');
    expect(identical(first, duplicate), isTrue);
    await first.timeout(const Duration(seconds: 5));
    expect(calendar.createCalls, 1);
    await repository.create(makeTask(id: 'second'));
    await sync.syncUser('user-1').timeout(const Duration(seconds: 5));
    expect(calendar.createCalls, 2);
  });

  test('imported Google rows are upserted once by source ID', () async {
    final event = makeTask(
      id: 'generated-1',
      googleId: 'google-event-1',
      remoteType: 'google_calendar',
    );

    final first = await repository.upsertImported(event);
    final refreshed = await repository.upsertImported(
      event.copyWith(id: 'generated-2', titulo: 'Updated title'),
    );
    final rows = await database.query('tasks');

    expect(rows, hasLength(1));
    expect(refreshed.id, first.id);
    expect(refreshed.titulo, 'Updated title');
    expect(refreshed.syncStatus, SyncStatus.synced);
  });

  test('an undated Google Task is cached today with a one-hour duration',
      () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    )..remoteTasks.add(tasks_api.Task()
      ..id = 'google-task-undated'
      ..title = 'Inbox task');
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );

    await sync.importGoogleDay('user-1', AppTimeZone.now());

    final tasks = await repository.getByDate('user-1', AppTimeZone.now());
    final imported = tasks
        .singleWhere((task) => task.googleEventId == 'google-task-undated');
    expect(imported.remoteType, 'google_task');
    expect(imported.duracaoMinutos, 60);
    expect(imported.dataFim.difference(imported.dataInicio),
        const Duration(hours: 1));
  });

  test('an undated pending Google Task remains visible today offline',
      () async {
    final yesterday = AppTimeZone.now().subtract(const Duration(days: 1));
    await repository.upsertImported(makeTask(
      id: 'old-undated-task',
      googleId: 'google-task-old',
      remoteType: 'google_task',
      start: AppTimeZone.at(yesterday, 9, 0),
    ));

    final tasks = await repository.getByDate('user-1', AppTimeZone.now());

    expect(
        tasks.map((task) => task.googleEventId), contains('google-task-old'));
    expect(
      AppTimeZone.inAppZone(tasks.single.dataInicio).day,
      AppTimeZone.now().day,
    );
  });

  test('completing an imported Google Task updates Google on sync', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    );
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );
    final task = await repository.upsertImported(makeTask(
      id: 'google-task-local-row',
      googleId: 'google-task-complete',
      remoteType: 'google_task',
    ));

    await repository.completeTask(task.id, 12);
    await sync.syncUser('user-1');

    expect(calendar.completedTaskIds, ['google-task-complete']);
    expect((await repository.getById(task.id))?.syncStatus, SyncStatus.synced);
  });

  test('new work is committed to SQLite as pending before any sync attempt',
      () async {
    final task = makeTask(id: 'offline-create');

    final saved = await repository.create(task);
    final cached = await repository.getById(task.id);

    expect(saved.syncStatus, SyncStatus.pending);
    expect(cached?.titulo, task.titulo);
    expect(cached?.syncStatus, SyncStatus.pending);
  });

  test('deleting a locally-created Google event queues an offline tombstone',
      () async {
    await repository.create(makeTask(
      id: 'local-with-event',
      googleId: 'google-event-id',
    ));

    await repository.delete('local-with-event');

    expect(await repository.getById('local-with-event'), isNull);
    final queued = await database.query('sync_queue');
    expect(queued, hasLength(1));
    expect(queued.single['processado'], 0);
    expect(jsonDecode(queued.single['payload']! as String),
        {'googleEventId': 'google-event-id'});
  });

  test('deleting an imported Google event never queues remote deletion',
      () async {
    await repository.create(makeTask(
      id: 'imported-event',
      googleId: 'google-event-id',
      remoteType: 'google_calendar',
    ));

    await repository.delete('imported-event');

    expect(await database.query('sync_queue'), isEmpty);
  });

  test('queued Google deletion is retried and cleared after success', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    );
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );
    await repository.create(makeTask(
      id: 'pending-delete',
      googleId: 'google-event-retry',
    ));
    await repository.delete('pending-delete');

    await sync.syncUser('user-1');

    expect(calendar.deletedEventIds, ['google-event-retry']);
    expect(await repository.getPendingCalendarDeletes('user-1'), isEmpty);
    final queued = await database.query('sync_queue');
    expect(queued.single['processado'], 1);
  });

  test('failed Google deletion stays queued with retry attention', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    )..deleteError =
        const GoogleCalendarException(GoogleCalendarFailure.remote, 'offline');
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );
    await repository.create(makeTask(
      id: 'failed-delete',
      googleId: 'google-event-fail',
    ));
    await repository.delete('failed-delete');

    await sync.syncUser('user-1');

    final pending = await repository.getPendingCalendarDeletes('user-1');
    expect(pending, hasLength(1));
    final queued = await database.query('sync_queue');
    expect(queued.single['tentativas'], 1);
    expect(queued.single['erro'], contains('offline'));
    expect(calendar.deletedEventIds, isEmpty);
  });

  test('failed Calendar create keeps the task local and pending', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    )..createError = const GoogleCalendarException(
        GoogleCalendarFailure.remote, 'create failed');
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );
    await repository.create(makeTask(id: 'failed-create'));

    await sync.syncUser('user-1');

    final saved = await repository.getById('failed-create');
    expect(calendar.createCalls, 1);
    expect(saved, isNotNull);
    expect(saved?.syncStatus, SyncStatus.pending);
    expect(saved?.googleEventId, isNull);
  });

  test('failed Calendar update preserves its event ID and pending state',
      () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final auth = AuthService(auth: _FakeFirebaseAuth());
    final calendar = _FakeCalendarService(
      authService: auth,
      preferences: preferences,
    )..updateError = const GoogleCalendarException(
        GoogleCalendarFailure.remote, 'update failed');
    final sync = SyncService(
      localRepository: repository,
      firestoreRepository:
          TaskFirestoreRepository(firestore: _FakeFirebaseFirestore()),
      calendarService: calendar,
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(databaseHelper: databaseHelper),
        authService: auth,
      ),
    );
    await repository.create(makeTask(
      id: 'failed-update',
      googleId: 'existing-google-event',
    ));

    await sync.syncUser('user-1');

    final saved = await repository.getById('failed-update');
    expect(calendar.updateCalls, 1);
    expect(saved, isNotNull);
    expect(saved?.syncStatus, SyncStatus.pending);
    expect(saved?.googleEventId, 'existing-google-event');
  });

  test('focus elapsed time survives pause and resume from SQLite', () async {
    await repository.create(makeTask(id: 'focus'));

    expect(await repository.startFocusSession('focus'), 0);
    await repository.pauseFocusSession('focus', 125);
    expect(await repository.startFocusSession('focus'), 125);
  });

  test('completion stores actual time and returns unused capacity', () async {
    final start = AppTimeZone.at(DateTime(2026, 11, 17), 9, 0);
    await repository.create(makeTask(
      id: 'completed',
      status: EstadoTarefa.concluida,
      duration: 120,
      actualMinutes: 30,
      start: start,
    ));
    await repository.create(makeTask(
      id: 'pending',
      duration: 60,
      start: start.add(const Duration(hours: 2)),
    ));

    final capacity = await repository.validateDay(
      data: start,
      duracaoMinutos: 700,
      prioridade: Prioridade.media.name,
      userId: 'user-1',
    );

    expect(capacity['tempoLivreMinutos'], 750);
    expect(capacity['viavel'], true);

    await repository.completeTask('pending', 25);
    final completed = await repository.getById('pending');
    expect(completed?.estado, EstadoTarefa.concluida);
    expect(completed?.tempoRealMinutos, 25);
    expect(await database.query('progress_events'), hasLength(1));
  });

  test('a finished task cannot be started again from an old copy', () async {
    await repository.create(makeTask(id: 'finished'));
    await repository.startTask('finished');
    await repository.completeTask('finished', 10);
    await expectLater(repository.startTask('finished'), throwsStateError);
    expect((await repository.getById('finished'))!.isConcluida, isTrue);
  });

  test('running focus sessions can be listed and paused', () async {
    await repository.create(makeTask(id: 'running'));
    await repository.create(makeTask(id: 'paused'));
    await repository.startFocusSession('running');
    await repository.pauseFocusSession('paused', 90);

    final running = await repository.getRunningFocus('user-1');
    expect(running.single.task.id, 'running');
    expect(await repository.getRunningFocus('someone-else'), isEmpty);

    await repository.pauseRunningFocus();
    expect(await repository.getRunningFocus(), isEmpty);
    expect(await repository.startFocusSession('paused'), 90);
  });

  test('importing reports and writes only what is new or different', () async {
    Task event(String id, {String title = 'Reunião'}) => makeTask(
          id: 'row-$id-$title',
          googleId: id,
          remoteType: 'google_calendar',
        ).copyWith(titulo: title);

    final first =
        (await repository.upsertImportedAll([event('a'), event('b')])).changed;
    expect(first.map((t) => t.googleEventId), ['a', 'b']);
    final kept = await repository.getById(first.first.id);

    final second = (await repository
            .upsertImportedAll([event('a'), event('b', title: 'Nova hora')]))
        .changed;
    expect(second.single.id, first.last.id);
    expect(second.single.titulo, 'Nova hora');
    expect((await repository.getById(first.first.id))!.atualizadoEm,
        kept!.atualizadoEm);
    expect(await repository.getByUserId('user-1'), hasLength(2));
  });

  test('the same event seen in two calendars is stored once', () async {
    final event =
        makeTask(id: 'x', googleId: 'shared', remoteType: 'google_calendar');
    await repository.upsertImportedAll([event, event.copyWith(id: 'y')]);
    expect(await repository.getByUserId('user-1'), hasLength(1));
  });

  test('importing an unchanged event keeps its completion', () async {
    final event =
        makeTask(id: 'x', googleId: 'done', remoteType: 'google_calendar');
    final saved = await repository.upsertImported(event);
    await repository.completeTask(saved.id, 15);
    await repository.markAsSynced(saved.id);
    expect((await repository.upsertImportedAll([event])).changed, isEmpty);
    expect((await repository.getById(saved.id))!.isConcluida, isTrue);
  });

  test('guidance reads today and open deadlines, not the whole history',
      () async {
    final now = AppTimeZone.now();
    final past = now.subtract(const Duration(days: 40));
    Task at(String id, DateTime start,
            {DateTime? deadline,
            EstadoTarefa status = EstadoTarefa.pendente,
            String remoteType = 'local'}) =>
        makeTask(
                id: id,
                start: start,
                status: status,
                remoteType: remoteType,
                googleId: remoteType == 'local' ? null : id)
            .copyWith(deadline: deadline);
    for (final task in [
      at('today', now),
      at('overdue', past, deadline: past),
      at('old', past),
      at('old-done', past, deadline: past, status: EstadoTarefa.concluida),
      at('event', past, deadline: past, remoteType: 'google_calendar'),
    ]) {
      await repository.create(task);
    }
    final found = await repository.getGuidanceTasks('user-1', now);
    expect(found.map((t) => t.id).toSet(), {'today', 'overdue'});
    expect(await repository.getGuidanceTasks('user-2', now), isEmpty);
  });

  test('reading a day goes straight to it through the index', () async {
    await DatabaseHelper.ensureIndexes(database);
    await DatabaseHelper.ensureIndexes(database); // Runs at every opening.
    final plan = await database.rawQuery(
      'EXPLAIN QUERY PLAN SELECT * FROM tasks '
      'WHERE user_id = ? AND data_inicio >= ? AND data_inicio < ? '
      'ORDER BY data_inicio ASC',
      ['user-1', '2026-12-27', '2026-12-28'],
    );
    final detail = plan.map((row) => row['detail']).join(' ');
    expect(detail, contains('idx_tasks_user_inicio'));
    expect(detail, isNot(contains('TEMP B-TREE')));
  });
}
