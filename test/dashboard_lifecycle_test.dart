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
import 'package:notario/features/progress/data/progress_repository.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/task_bloc.dart';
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
  Future<List<Task>> getByDate(String userId, DateTime date) async => [];
  @override
  Future<List<Task>> getByUserId(String userId) async => [];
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
  Future<bool> refreshGoogleCache(String userId, {bool force = false}) async {
    log.add('refresh');
    return false;
  }

  @override
  void startPeriodicSync(String userId,
          {Duration interval = const Duration(minutes: 5)}) =>
      log.add('start');
  @override
  void stopPeriodicSync() => log.add('stop');
  @override
  Future<void> syncUser(String userId) async => log.add('sync');
}

void main() {
  testWidgets('Google work follows the app on and off the screen',
      (tester) async {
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

    final tasks = _Tasks();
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
        ],
        child: const MaterialApp(home: DashboardScreen()),
      ),
    ));
    await tester.pumpAndSettle();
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
    final now = AppTimeZone.now();
    bloc.add(TaskCreateRequested(Task(
      id: 't1',
      userId: 'user-1',
      titulo: 'Rever contrato',
      dataInicio: now,
      dataFim: now.add(const Duration(minutes: 30)),
      duracaoMinutos: 30,
      prioridade: Prioridade.alta,
      criadoEm: now,
      atualizadoEm: now,
    )));
    await tester.pumpAndSettle();
    expect(sync.log, ['sync']);

    await tester.pumpWidget(const SizedBox());
  });
}
