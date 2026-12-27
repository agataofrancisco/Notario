import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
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
import 'package:notario/features/tasks/presentation/bloc/task_bloc.dart';
import 'package:notario/features/tasks/presentation/widgets/task_list_item.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_google.dart';
import 'support/fake_notification_channel.dart';

class _Firestore implements FirebaseFirestore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Auth implements FirebaseAuth {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const user = 'user-1';
  late FakeNotificationChannel channel;
  late FakeGoogle google;
  late TaskRepository tasks;
  late SyncService sync;
  late Directory folder;

  /// Days are counted from today, so that they stay within the window.
  DateTime day(int offset) => AppTimeZone.dayStart(AppTimeZone.now())
      .add(Duration(days: offset, hours: 12));
  String date(int offset) => day(offset).toIso8601String().substring(0, 10);
  String moment(int offset, int hour) =>
      AppTimeZone.at(day(offset), hour, 0).toUtc().toIso8601String();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    folder = await Directory.systemTemp.createTemp('notario-agenda');
    await databaseFactory.setDatabasesPath(folder.path);
  });
  tearDownAll(() async {
    await DatabaseHelper.instance.close();
    await folder.delete(recursive: true);
  });

  setUp(() async {
    AppTimeZone.initialize();
    final db = await DatabaseHelper.instance.database;
    for (final table in [
      'tasks',
      'focus_sessions',
      'progress_events',
      'sync_queue',
    ]) {
      await db.delete(table);
    }
    channel = FakeNotificationChannel()..install();
    SharedPreferences.setMockInitialValues({});
    google = FakeGoogle();
    tasks = TaskRepository();
    sync = SyncService(
      localRepository: tasks,
      firestoreRepository: TaskFirestoreRepository(firestore: _Firestore()),
      calendarService: await google.connect(),
      notificationService: NotificationService(),
      progressBackupService: ProgressBackupService(
        repository: ProgressRepository(),
        authService: AuthService(auth: _Auth()),
      ),
    );
  });

  tearDown(() => channel.uninstall());

  Future<void> refresh() => sync.refreshGoogleCache(user, force: true);
  Future<void> refreshLater() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
        'google_cache_refreshed_at_v2_$user',
        DateTime.now()
            .subtract(const Duration(hours: 1))
            .millisecondsSinceEpoch);
    await sync.refreshGoogleCache(user);
  }

  Future<List<String>> titles(int offset) async =>
      (await tasks.getByDate(user, day(offset))).map((t) => t.titulo).toList();
  Future<Task> item(String googleId) async => (await tasks.getByUserId(user))
      .singleWhere((task) => task.googleEventId == googleId);

  Task ownTask({String id = 'own', String? eventId}) => Task(
        id: id,
        userId: user,
        googleEventId: eventId,
        titulo: 'Criada na app',
        dataInicio: AppTimeZone.at(day(1), 9, 0),
        dataFim: AppTimeZone.at(day(1), 10, 0),
        duracaoMinutos: 60,
        prioridade: Prioridade.alta,
        avisoAntesMinutos: 30,
        criadoEm: day(0),
        atualizadoEm: day(0),
      );

  group('listing', () {
    test('a day shows its events and its tasks, done or not', () async {
      google.calendars['main']!
          .add(googleEvent('e', moment(1, 9), moment(1, 10), title: 'Reunião'));
      google.taskLists['inbox']!.addAll([
        googleTask('open', due: date(1), title: 'Por fazer'),
        googleTask('done',
            due: date(1), completed: moment(0, 8), title: 'Já feita'),
      ]);
      await refresh();
      expect((await titles(1)).toSet(), {'Reunião', 'Por fazer', 'Já feita'});
      expect((await item('done')).isConcluida, isTrue);
    });

    test('events appear on every day they occupy and no other', () async {
      google.calendars['main']!.addAll([
        googleEvent('days', date(1), date(4), title: 'Viagem'),
        googleEvent('night', moment(1, 22), moment(2, 0), title: 'Jantar'),
        googleEvent('over', moment(1, 22), moment(2, 3), title: 'Turno'),
      ]);
      await refresh();
      expect(await titles(0), isEmpty);
      expect((await titles(1)).toSet(), {'Viagem', 'Jantar', 'Turno'});
      expect((await titles(2)).toSet(), {'Viagem', 'Turno'});
      expect(await titles(3), ['Viagem']);
      expect(await titles(4), isEmpty);

      final trip = await item('days');
      expect(trip.dayOf(day(2)), (day: 2, total: 3));
      final shift = await item('over');
      expect(shift.minutesOn(day(1)), 120);
      expect(shift.minutesOn(day(2)), 180);
      final monday = day(1).subtract(Duration(days: day(1).weekday - 1));
      final week = await tasks.getWeeklyStats(user, monday);
      expect(week['tarefasDefinidas'], lessThanOrEqualTo(3));
    });

    test('problems with one part do not hide the other', () async {
      google.calendars['main']!
          .add(googleEvent('e', moment(1, 9), moment(1, 10), title: 'Reunião'));
      google.taskLists['inbox']!
          .add(googleTask('t', due: date(1), title: 'Tarefa'));
      google.failingCalendars['gone'] = 404;
      await refresh();
      expect((await titles(1)).toSet(), {'Reunião', 'Tarefa'});

      google.tasksFail = true;
      google.calendars['main']!
          .add(googleEvent('e2', moment(2, 9), moment(2, 10), title: 'Outra'));
      expect(await sync.refreshGoogleCache(user, force: true), isFalse);
      expect(await titles(2), ['Outra']);
      expect(sync.lastRefreshError!.failure,
          GoogleCalendarFailure.permissionDenied);
    });

    test('a task created here is not listed twice', () async {
      await tasks.create(ownTask(eventId: 'mine'));
      await tasks.markAsSynced('own');
      google.calendars['main']!.add(googleEvent(
          'mine', moment(1, 15), moment(1, 16),
          title: 'Mudou de hora'));
      // Left behind by an earlier version, already ticked off there.
      final db = await DatabaseHelper.instance.database;
      await db.insert('tasks', {
        ...ownTask(id: 'copy', eventId: 'mine').toMap(),
        'remote_type': 'google_calendar',
        'estado': 'concluida',
        'sync_status': 'synced',
      });
      await refresh();
      final listed = (await tasks.getByDate(user, day(1))).single;
      expect(listed.id, 'own');
      expect(listed.isEvent, isFalse);
      expect(listed.titulo, 'Mudou de hora');
      expect(AppTimeZone.inAppZone(listed.dataInicio).hour, 15);
      expect(listed.avisoAntesMinutos, 30);
      expect(listed.isConcluida, isTrue);
    });
  });

  group('deleted in Google', () {
    setUp(() async {
      google.calendars['main']!.addAll([
        googleEvent('stays', moment(1, 9), moment(1, 10), title: 'Fica'),
        googleEvent('goes', moment(1, 11), moment(1, 12), title: 'Sai'),
      ]);
      google.taskLists['inbox']!
          .add(googleTask('t', due: date(1), title: 'Tarefa'));
      await tasks.create(ownTask(eventId: 'mine'));
      await tasks.markAsSynced('own');
      await refresh();
      google.calendars['main']!.removeLast();
      google.taskLists['inbox']!.clear();
    });

    test('leaves the app with its reminders, own tasks stay', () async {
      final gone = await item('goes');
      expect(channel.payloads, contains('task_start:${gone.id}'));
      await refreshLater();
      expect((await titles(1)).toSet(), {'Fica', 'Criada na app'});
      expect(channel.payloads, isNot(contains('task_start:${gone.id}')));
    });

    test('nothing leaves after an incomplete reading', () async {
      google.failingCalendars['broken'] = 500;
      google.tasksFail = true;
      await refreshLater();
      expect((await titles(1)).toSet(),
          {'Fica', 'Sai', 'Tarefa', 'Criada na app'});

      // The next refresh does not have to wait, nor skips what was missed.
      google.failingCalendars.clear();
      google.tasksFail = false;
      expect(await sync.refreshGoogleCache(user), isTrue);
      expect((await titles(1)).toSet(), {'Fica', 'Criada na app'});
    });

    test('an event that also lives in another calendar stays', () async {
      google.calendars['main']!
          .add(googleEvent('both', moment(60, 9), moment(60, 10), title: 'Dois'));
      google.calendars['work'] = [
        googleEvent('both', moment(60, 9), moment(60, 10), title: 'Dois')
      ];
      await refresh();
      google.calendars['main']!.last = {'id': 'both', 'status': 'cancelled'};
      await refreshLater();
      expect(await titles(60), ['Dois']);
    });

    test('reading one day never removes what only changed day', () async {
      final done = await item('stays');
      await tasks.markDone(done.id);
      google.calendars['main']!
        ..clear()
        ..add(googleEvent('stays', moment(2, 9), moment(2, 10), title: 'Fica'));
      await sync.importGoogleDay(user, day(1));
      expect((await item('stays')).isConcluida, isTrue);
      await refreshLater();
      expect((await item('stays')).isConcluida, isTrue);
      expect(await titles(2), ['Fica']);
    });
  });

  test('changes outside the days read again are still followed', () async {
    google.calendars['main']!.addAll([
      googleEvent('moved', moment(1, 9), moment(1, 10), title: 'Adiado'),
      googleEvent('far', moment(90, 9), moment(90, 10), title: 'Cancelado'),
    ]);
    await refresh();
    google.calendars['main']!
      ..clear()
      ..add(googleEvent('moved', moment(60, 9), moment(60, 10),
          title: 'Adiado', changed: true))
      ..add({'id': 'far', 'status': 'cancelled'});
    await refreshLater();
    expect(await titles(1), isEmpty);
    expect(await titles(60), ['Adiado']);
    expect(await titles(90), isEmpty);
  });

  group('done', () {
    test('tasks go to Google and come back', () async {
      google.taskLists['inbox']!.add(googleTask('t', due: date(1)));
      await refresh();
      final id = (await item('t')).id;

      await tasks.markDone(id);
      await refresh(); // Not sent yet: Google must not undo it.
      expect((await item('t')).isConcluida, isTrue);
      await sync.syncUser(user);
      expect(google.task('t')['status'], 'completed');

      await Future<void>.delayed(const Duration(milliseconds: 5));
      await tasks.reopenTask(id);
      await sync.syncUser(user);
      expect(google.task('t')['status'], 'needsAction');
      await refresh();
      expect((await item('t')).isPendente, isTrue);
    });

    test('what is done or reopened in Google is followed', () async {
      google.taskLists['inbox']!.add(googleTask('t', due: date(1)));
      await refresh();
      final id = (await item('t')).id;
      google.taskLists['inbox']![0] =
          googleTask('t', due: date(1), completed: moment(0, 1));
      await refresh();
      expect((await item('t')).isConcluida, isTrue);
      expect(channel.payloads, isEmpty);

      google.taskLists['inbox']![0] = googleTask('t', due: date(1));
      await refresh();
      final reopened = await item('t');
      expect(reopened.id, id);
      expect(reopened.isPendente, isTrue);
      expect(reopened.concluidoEm, isNull);
    });

    test('other changes here do not reopen what Google completed', () async {
      google.taskLists['inbox']!.add(googleTask('t', due: date(1)));
      await refresh();
      final id = (await item('t')).id;
      google.taskLists['inbox']![0] =
          googleTask('t', due: date(1), completed: moment(-1, 10));
      await tasks.rescheduleTask(id, AppTimeZone.at(day(1), 15, 0));
      await sync.syncUser(user);
      expect(google.writes, isEmpty);
      await refresh();
      expect((await item('t')).isConcluida, isTrue);
    });

    test('a task moved out of the period read is not taken as deleted',
        () async {
      google.taskLists['inbox']!.add(googleTask('t', due: date(1)));
      await refresh();
      google.taskLists['inbox']![0] = googleTask('t', due: date(500));
      await refresh();
      expect((await item('t')).titulo, 'Tarefa');
    });

    test('a skipped undated task stays on its day', () async {
      google.taskLists['inbox']!.add(googleTask('t'));
      await refresh();
      final db = await DatabaseHelper.instance.database;
      final past = AppTimeZone.at(day(-3), 9, 0);
      await db.update('tasks', {
        'data_inicio': past.toUtc().toIso8601String(),
        'estado': 'pulada',
      });
      await refresh();
      final skipped = await item('t');
      expect(skipped.isPulada, isTrue);
      expect(skipped.dataInicio.isAtSameMomentAs(past), isTrue);
    });

    test('events stay done here and nothing is sent', () async {
      google.calendars['main']!
          .add(googleEvent('e', moment(1, 9), moment(1, 10), title: 'Antes'));
      await refresh();
      await tasks.markDone((await item('e')).id);
      expect((await item('e')).syncStatus, SyncStatus.synced);
      google.calendars['main']![0] =
          googleEvent('e', moment(1, 11), moment(1, 12), title: 'Depois');
      await sync.syncUser(user);
      await refresh();
      final event = await item('e');
      expect(event.titulo, 'Depois');
      expect(event.isConcluida, isTrue);
      expect(google.writes, isEmpty);
    });

    test('a time chosen here survives, since Google only knows the date',
        () async {
      google.taskLists['inbox']!.add(googleTask('t', due: date(1)));
      await refresh();
      final id = (await item('t')).id;
      await tasks.rescheduleTask(id, AppTimeZone.at(day(1), 15, 0));
      await sync.syncUser(user);
      await refresh();
      expect(AppTimeZone.inAppZone((await item('t')).dataInicio).hour, 15);
    });

    test('focus time counts and undoing withdraws the progress', () async {
      await tasks.create(ownTask());
      await tasks.pauseFocusSession('own', 61);
      await tasks.markDone('own');
      expect((await tasks.getById('own'))!.tempoRealMinutos, 2);
      expect(await ProgressRepository().pending(user), hasLength(1));
      await tasks.reopenTask('own');
      expect(await ProgressRepository().pending(user), isEmpty);
    });
  });

  testWidgets('the card shows the type and ticks off', (tester) async {
    final asked = <TaskEvent>[];
    final bloc = _RecordingBloc(asked);
    addTearDown(bloc.close);
    Future<void> show(Task task) => tester.pumpWidget(MaterialApp(
          home: BlocProvider<TaskBloc>.value(
            value: bloc,
            child: Scaffold(body: TaskListItem(task: task, day: day(2))),
          ),
        ));

    await show(ownTask());
    expect(find.text('Tarefa'), findsOneWidget);
    await tester.tap(find.byTooltip('Marcar como feito'));
    expect(asked, [const TaskDoneChanged('own', done: true)]);

    asked.clear();
    await show(ownTask().copyWith(
      remoteType: 'google_calendar',
      dataFim: AppTimeZone.at(day(3), 10, 0),
      estado: EstadoTarefa.concluida,
    ));
    expect(find.text('Evento · Dia 2 de 3'), findsOneWidget);
    await tester.tap(find.byTooltip('Voltar a por fazer'));
    expect(asked, [const TaskDoneChanged('own', done: false)]);
  });

  test('the bloc ticks off, undoes and keeps reminders in step', () async {
    await tasks.create(ownTask());
    final bloc =
        TaskBloc(repository: tasks, notificationService: NotificationService());
    addTearDown(bloc.close);
    await NotificationService().scheduleTaskNotifications(ownTask());
    for (final done in [true, false]) {
      final answer = bloc.stream.first;
      bloc.add(TaskDoneChanged('own', done: done));
      expect(await answer, isA<TaskOperationSuccess>());
      expect((await tasks.getById('own'))!.isConcluida, done);
      expect(channel.payloads, done ? isEmpty : hasLength(2));
    }
  });
}

class _RecordingBloc extends TaskBloc {
  _RecordingBloc(this.asked)
      : super(
            repository: TaskRepository(),
            notificationService: NotificationService());
  final List<TaskEvent> asked;

  @override
  void add(TaskEvent event) => asked.add(event);
}
