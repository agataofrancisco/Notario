import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/auth_service.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/auth/presentation/bloc/auth_bloc.dart';
import 'package:notario/features/auth/presentation/bloc/auth_event.dart';
import 'package:notario/features/auth/presentation/bloc/auth_state.dart';
import 'package:notario/features/notes/data/repositories/note_repository.dart';
import 'package:notario/features/notes/domain/entities/note.dart';
import 'package:notario/features/notes/presentation/bloc/note_bloc.dart';
import 'package:notario/features/notes/presentation/screens/note_form_screen.dart';
import 'package:notario/features/notes/presentation/screens/note_list_screen.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/task_bloc.dart';
import 'package:notario/features/tasks/presentation/screens/execution_screen.dart';
import 'package:notario/features/tasks/presentation/screens/task_list_screen.dart';
import 'package:notario/notification_navigation.dart';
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

class _Tasks extends TaskRepository {
  Task? task;
  @override
  Future<Task?> getById(String id) async => task?.id == id ? task : null;
  @override
  Future<List<Task>> getByUserId(String userId) async => [];
  @override
  Future<List<Task>> getByDate(String userId, DateTime date) async => [];
  @override
  Future<void> startTask(String id) async {}
  @override
  Future<int> startFocusSession(String taskId) async => 0;
  @override
  Future<void> pauseFocusSession(String taskId, int elapsedSeconds) async {}
}

class _Notes extends NoteRepository {
  Note? note;
  final saved = <Note>[];
  @override
  Future<Note?> getById(String id) async => note?.id == id ? note : null;
  @override
  Future<List<Note>> getByUserId(String userId) async => [];
  @override
  Future<void> create(Note note) async => saved.add(note);
  @override
  Future<void> update(Note note) async => saved.add(note);
}

void main() {
  late FakeNotificationChannel channel;
  late _Tasks tasks;
  late _Notes notes;
  late AuthBloc auth;
  final navigatorKey = GlobalKey<NavigatorState>();

  // Shared by the whole app, so it is prepared outside any test's clock.
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final setup = FakeNotificationChannel()..install();
    await NotificationService().initialize();
    setup.uninstall();
  });

  Task task({
    EstadoTarefa state = EstadoTarefa.pendente,
    String userId = 'user-1',
  }) {
    final start = AppTimeZone.now();
    return Task(
      id: 't1',
      userId: userId,
      titulo: 'Rever contrato',
      dataInicio: start,
      dataFim: start.add(const Duration(minutes: 30)),
      duracaoMinutos: 30,
      prioridade: Prioridade.alta,
      estado: state,
      criadoEm: start,
      atualizadoEm: start,
    );
  }

  Note note({DateTime? reminder, String userId = 'user-1'}) => Note(
        id: 'n1',
        userId: userId,
        titulo: 'Ligar ao cliente',
        conteudo: 'Confirmar a escritura',
        lembrete: reminder,
        criadoEm: DateTime.utc(2026, 12, 1),
        atualizadoEm: DateTime.utc(2026, 12, 1),
      );

  Future<void> pumpApp(WidgetTester tester, {Widget? home}) async {
    AppTimeZone.initialize();
    await initializeDateFormatting('pt_PT', null);
    channel = FakeNotificationChannel()..install();
    addTearDown(channel.uninstall);
    SharedPreferences.setMockInitialValues({});
    auth = AuthBloc(
      authService: AuthService(auth: _FirebaseAuth()),
      prefs: await SharedPreferences.getInstance(),
    );
    final signedIn = auth.stream.firstWhere((s) => s is AuthAuthenticated);
    auth.add(AuthCheckRequested());
    await signedIn;
    tasks = _Tasks();
    notes = _Notes();
    final notifications = NotificationService();
    await tester.pumpWidget(MultiRepositoryProvider(
      providers: [
        RepositoryProvider<TaskRepository>.value(value: tasks),
        RepositoryProvider<NoteRepository>.value(value: notes),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider<AuthBloc>.value(value: auth),
          BlocProvider(
              create: (_) => TaskBloc(
                  repository: tasks, notificationService: notifications)),
          BlocProvider(
              create: (_) => NoteBloc(
                  repository: notes, notificationService: notifications)),
        ],
        child: MaterialApp(
          navigatorKey: navigatorKey,
          home: home ?? const Scaffold(body: Text('home')),
        ),
      ),
    ));
  }

  Future<void> open(WidgetTester tester, String payload) async {
    openNotificationPayload(navigatorKey.currentState!, payload).ignore();
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('the early reminder opens the task list', (tester) async {
    await pumpApp(tester);
    await open(tester, 'task:t1');
    expect(find.byType(TaskListScreen), findsOneWidget);
    await closeApp(tester);
  });

  for (final kind in ['task_start', 'timer_end', 'timer_warn', 'execution']) {
    testWidgets('$kind opens focus mode once', (tester) async {
      await pumpApp(tester);
      tasks.task = task();
      await open(tester, '$kind:t1');
      expect(find.byType(ExecutionScreen), findsOneWidget);
      await open(tester, 'timer_end:t1');
      expect(find.byType(ExecutionScreen, skipOffstage: false), findsOneWidget);
      await closeApp(tester);
    });
  }

  testWidgets('a missing, finished or foreign task opens the list',
      (tester) async {
    for (final value in [
      null,
      task(state: EstadoTarefa.concluida),
      task(userId: 'someone-else'),
    ]) {
      await pumpApp(tester);
      tasks.task = value;
      await open(tester, 'task_start:t1');
      expect(find.byType(ExecutionScreen), findsNothing);
      expect(find.byType(TaskListScreen), findsOneWidget);
      await closeApp(tester);
    }
  });

  testWidgets('a note reminder opens that note', (tester) async {
    await pumpApp(tester);
    notes.note = note();
    await open(tester, 'note:n1');
    expect(find.byType(NoteFormScreen), findsOneWidget);
    expect(find.text('Ligar ao cliente'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets('a missing or foreign note opens the list', (tester) async {
    for (final value in [null, note(userId: 'someone-else')]) {
      await pumpApp(tester);
      notes.note = value;
      await open(tester, 'note:n1');
      expect(find.byType(NoteFormScreen), findsNothing);
      expect(find.byType(NoteListScreen), findsOneWidget);
      await closeApp(tester);
    }
  });

  testWidgets('a tap is kept until someone takes it', (tester) async {
    await pumpApp(tester);
    final service = NotificationService();
    var taps = 0;
    service.setOnTap(() => taps++);
    await channel.tap('note:n1');
    expect(taps, 1);
    expect(service.takePendingPayload(), 'note:n1');
    expect(service.takePendingPayload(), isNull);
    await closeApp(tester);
  });

  group('note form', () {
    test('only accepts a future time, in Luanda', () {
      AppTimeZone.initialize();
      final now = AppTimeZone.at(DateTime(2026, 12, 30), 14, 0);
      final day = DateTime(2026, 12, 30);
      const three = TimeOfDay(hour: 15, minute: 0);
      final accepted = NoteFormScreen.resolveReminder(day, three, now);
      expect(accepted!.toUtc(), DateTime.utc(2026, 12, 30, 14));
      const one = TimeOfDay(hour: 13, minute: 0);
      expect(NoteFormScreen.resolveReminder(day, one, now), isNull);
    });

    testWidgets('picks and saves a reminder in Luanda time', (tester) async {
      await pumpApp(tester, home: NoteFormScreen(note: note()));
      await tester.tap(find.text('Adicionar lembrete'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Lembrete: '), findsOneWidget);
      await tester.ensureVisible(find.text('Salvar Alterações'));
      await tester.tap(find.text('Salvar Alterações'));
      await tester.pump();
      final saved = notes.saved.single.lembrete!;
      expect(saved.timeZoneOffset, const Duration(hours: 1));
      expect(saved.difference(DateTime.now()).inMinutes,
          inInclusiveRange(57, 60));
      await closeApp(tester);
    });

    testWidgets('an old reminder can be replaced and does not block editing',
        (tester) async {
      await pumpApp(tester,
          home: NoteFormScreen(
              note: note(reminder: DateTime.utc(2026, 1, 5, 9))));
      expect(find.text('Lembrete: 05/01/2026 10:00'), findsOneWidget);
      await tester.tap(find.text('Lembrete: 05/01/2026 10:00'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Salvar Alterações'));
      await tester.tap(find.text('Salvar Alterações'));
      await tester.pump();
      expect(notes.saved, hasLength(1));
      await closeApp(tester);
    });
  });
}
