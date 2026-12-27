import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/repositories/task_firestore_repository.dart';
import 'package:notario/core/services/auth_service.dart';
import 'package:notario/core/services/google_calendar_service.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/core/services/progress_backup_service.dart';
import 'package:notario/core/services/sync_service.dart';
import 'package:notario/core/services/weekly_notification_service.dart';
import 'package:notario/features/auth/presentation/bloc/auth_bloc.dart';
import 'package:notario/features/auth/presentation/bloc/auth_event.dart';
import 'package:notario/features/auth/presentation/bloc/auth_state.dart';
import 'package:notario/features/dashboard/presentation/screens/dashboard_screen.dart';
import 'package:notario/features/dashboard/presentation/widgets/dashboard_hero.dart';
import 'package:notario/features/dashboard/presentation/widgets/empty_state.dart';
import 'package:notario/features/notes/data/repositories/note_repository.dart';
import 'package:notario/features/notes/domain/entities/note.dart';
import 'package:notario/features/notes/presentation/bloc/note_bloc.dart';
import 'package:notario/features/progress/data/progress_repository.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/task_bloc.dart';
import 'package:notario/features/tasks/presentation/screens/task_list_screen.dart';
import 'package:notario/shared/widgets/app_components.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_notification_channel.dart';

class _User implements User {
  @override
  String get uid => 'user-1';
  @override
  String? get email => 'user@example.com';
  @override
  String? get displayName => 'Test User';
  @override
  String? get photoURL => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FirebaseAuth implements FirebaseAuth {
  @override
  User? get currentUser => _User();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Firestore implements FirebaseFirestore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Tasks extends TaskRepository {
  @override
  Future<Task> create(Task task) async => task;
  @override
  Future<void> skipTask(String id) async {}
  @override
  Future<List<Task>> getByDate(String userId, DateTime date) async {
    await gate?.future;
    return [
      for (final task in tasks)
        if (DateUtils.isSameDay(
            AppTimeZone.inAppZone(task.dataInicio), AppTimeZone.inAppZone(date)))
          task,
    ];
  }

  final tasks = <Task>[];
  Completer<void>? gate;
  int fullReads = 0;
  @override
  Future<List<Task>> getGuidanceTasks(String userId, DateTime now) async =>
      tasks;
  @override
  Future<List<Task>> getByUserId(String userId) async {
    fullReads++;
    await gate?.future;
    return tasks;
  }
  @override
  Future<List<Task>> getByRange(String userId,
          {required DateTime startInclusive,
          required DateTime endExclusive}) async =>
      [];
}

class _Sync extends SyncService {
  _Sync({
    required super.localRepository,
    required super.calendarService,
    required AuthService auth,
  }) : super(
          firestoreRepository: TaskFirestoreRepository(firestore: _Firestore()),
          notificationService: NotificationService(),
          progressBackupService: ProgressBackupService(
              repository: ProgressRepository(), authService: auth),
        );

  final log = <String>[];

  @override
  Future<void> restoreLocalNotifications(String userId) async =>
      log.add('restore');
  @override
  Future<bool> refreshGoogleCache(String userId,
      {bool force = false, bool now = false}) async {
    log.add('refresh');
    return false;
  }

  @override
  void startPeriodicSync(String userId,
          {Duration interval = const Duration(minutes: 5)}) =>
      log.add('start');
  @override
  Future<bool> importDayIfNeeded(String userId, DateTime date) async {
    log.add('day ${date.day}');
    return false;
  }

  @override
  void stopPeriodicSync() => log.add('stop');
  @override
  Future<void> syncUser(String userId) async => log.add('sync');
}

class _Notes extends NoteRepository {
  final notes = <Note>[];
  Completer<void>? gate;
  @override
  Future<List<Note>> getByUserId(String userId) async {
    await gate?.future;
    return notes;
  }
}

typedef _App = ({_Tasks tasks, _Notes notes, _Sync sync, TaskBloc bloc});

void main() {
  // The dashboard also draws its percentage as a circle.
  final spinner = find.descendant(
      of: find.byType(AppDelayedLoading, skipOffstage: false),
      matching: find.byType(CircularProgressIndicator, skipOffstage: false),
      skipOffstage: false);

  Task task(String id, String title, {DateTime? at}) {
    final start = at ?? AppTimeZone.now();
    return Task(
      id: id,
      userId: 'user-1',
      titulo: title,
      dataInicio: start,
      dataFim: start.add(const Duration(minutes: 30)),
      duracaoMinutos: 30,
      prioridade: Prioridade.alta,
      criadoEm: start,
      atualizadoEm: start,
    );
  }

  Future<_App> pumpApp(WidgetTester tester,
      {List<Task> initial = const [],
      Widget home = const DashboardScreen()}) async {
    AppTimeZone.initialize();
    await initializeDateFormatting('pt_PT', null);
    final channel = FakeNotificationChannel()..install();
    addTearDown(channel.uninstall);
    final prefs = await SharedPreferences.getInstance();
    final authService = AuthService(auth: _FirebaseAuth());
    final auth = AuthBloc(authService: authService, prefs: prefs);
    final signedIn = auth.stream.firstWhere((s) => s is AuthAuthenticated);
    auth.add(AuthCheckRequested());
    await signedIn;
    addTearDown(auth.close);

    final tasks = _Tasks()..tasks.addAll(initial);
    final notes = _Notes();
    final noteBloc = NoteBloc(
        repository: notes, notificationService: NotificationService());
    addTearDown(noteBloc.close);
    final calendar =
        GoogleCalendarService(authService: authService, preferences: prefs);
    final sync = _Sync(
        localRepository: tasks, calendarService: calendar, auth: authService);
    final bloc =
        TaskBloc(repository: tasks, notificationService: NotificationService());
    addTearDown(bloc.close);

    await tester.pumpWidget(MultiRepositoryProvider(
      providers: [
        RepositoryProvider<TaskRepository>.value(value: tasks),
        RepositoryProvider<GoogleCalendarService>.value(value: calendar),
        RepositoryProvider<SyncService>.value(value: sync),
        RepositoryProvider.value(value: WeeklyNotificationService()),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider<AuthBloc>.value(value: auth),
          BlocProvider<TaskBloc>.value(value: bloc),
          BlocProvider<NoteBloc>.value(value: noteBloc),
        ],
        child: MaterialApp(home: home),
      ),
    ));
    await tester.pumpAndSettle();
    return (tasks: tasks, notes: notes, sync: sync, bloc: bloc);
  }

  testWidgets('Google work follows the app on and off the screen',
      (tester) async {
    final (tasks: _, notes: _, :sync, :bloc) = await pumpApp(tester);
    expect(sync.log, ['restore', 'start', 'refresh']);

    sync.log.clear();
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    expect(sync.log, ['stop']);

    sync.log.clear();
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    expect(sync.log, ['start', 'refresh']);

    // New work is sent at once instead of waiting for the timer.
    sync.log.clear();
    bloc.add(TaskCreateRequested(task('t1', 'Rever contrato')));
    await tester.pumpAndSettle();
    expect(sync.log, ['sync']);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the day stays on screen while it is read again',
      (tester) async {
    final app = await pumpApp(tester, initial: [task('a', 'Rever contrato')]);
    expect(find.text('Rever contrato', skipOffstage: false), findsOneWidget);
    expect(app.tasks.fullReads, 0);

    app.tasks.gate = Completer<void>();
    app.bloc.add(TaskDayLoadRequested('user-1', AppTimeZone.now()));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Rever contrato', skipOffstage: false), findsOneWidget);
    expect(spinner, findsNothing);

    app.tasks.tasks.add(task('b', 'Ligar ao notário'));
    app.tasks.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Ligar ao notário', skipOffstage: false), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('results of other operations do not empty the day',
      (tester) async {
    final app = await pumpApp(tester, initial: [task('a', 'Rever contrato')]);
    app.tasks.gate = Completer<void>();
    app.bloc.add(const TaskSkipRequested('unknown'));
    app.bloc.add(const TaskLoadRequested('user-1'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(EmptyState, skipOffstage: false), findsNothing);
    expect(find.text('Rever contrato', skipOffstage: false), findsOneWidget);
    app.tasks.gate!.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('another day never shows the previous tasks nor a flash',
      (tester) async {
    final app = await pumpApp(tester, initial: [task('a', 'Rever contrato')]);
    app.tasks.gate = Completer<void>();
    final hero = tester.widget<DashboardHero>(find.byType(DashboardHero));
    hero.onChangeDate(AppTimeZone.now().add(const Duration(days: 1)));
    await tester.pump();
    expect(find.text('Rever contrato', skipOffstage: false), findsNothing);
    expect(find.byType(EmptyState, skipOffstage: false), findsNothing);
    // A quick read shows no spinner; a slow one does.
    expect(spinner, findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    expect(spinner, findsOneWidget);
    app.tasks.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(EmptyState, skipOffstage: false), findsOneWidget);
    // Opening the day also asks for its Google events.
    expect(app.sync.log.last, startsWith('day '));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the task list survives reloads made by the dashboard',
      (tester) async {
    final app = await pumpApp(tester,
        initial: [task('a', 'Rever contrato')], home: const TaskListScreen());
    expect(find.text('Rever contrato'), findsOneWidget);
    app.bloc.add(TaskDayLoadRequested('user-1', AppTimeZone.now()));
    await tester.pumpAndSettle();
    expect(find.text('Rever contrato'), findsOneWidget);
    expect(find.text('Carregando tarefas...'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('notes stay on screen while they are read again',
      (tester) async {
    final app = await pumpApp(tester);
    final created = DateTime.utc(2026, 12, 1);
    app.notes.notes.add(Note(
      id: 'n1',
      userId: 'user-1',
      titulo: 'Comprar selos',
      conteudo: 'Dez',
      criadoEm: created,
      atualizadoEm: created,
    ));
    await tester.tap(find.text('Notas'));
    await tester.pumpAndSettle();
    expect(find.text('Comprar selos'), findsOneWidget);

    app.notes.gate = Completer<void>();
    tester
        .element(find.text('Comprar selos'))
        .read<NoteBloc>()
        .add(const NoteLoadRequested('user-1'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Comprar selos'), findsOneWidget);
    app.notes.gate!.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('what the previous person had on screen is not shown',
      (tester) async {
    final app = await pumpApp(tester,
        initial: [task('a', 'De outra pessoa').copyWith(userId: 'user-2')]);
    expect(find.text('De outra pessoa', skipOffstage: false), findsNothing);
    app.notes.notes.add(Note(
      id: 'n1',
      userId: 'user-2',
      titulo: 'Nota alheia',
      conteudo: 'x',
      criadoEm: DateTime.utc(2026),
      atualizadoEm: DateTime.utc(2026),
    ));
    await tester.tap(find.text('Notas'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Nota alheia'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
