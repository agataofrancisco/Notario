import 'dart:isolate';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/execution_bloc.dart';
import 'package:notario/focus_notification_actions.dart';

import 'support/fake_notification_channel.dart';

class _Repository extends TaskRepository {
  Task? task;
  int elapsed = 0;
  bool running = false;
  final completedMinutes = <int>[];

  @override
  Future<Task?> getById(String id) async => task?.id == id ? task : null;
  @override
  Future<void> startTask(String id) async {}
  @override
  Future<int> startFocusSession(String taskId) async {
    running = true;
    return elapsed;
  }

  @override
  Future<void> pauseFocusSession(String taskId, int elapsedSeconds) async {
    running = false;
    elapsed = elapsedSeconds;
  }

  @override
  Future<void> completeTask(String id, int tempoRealMinutos) async {
    running = false;
    completedMinutes.add(tempoRealMinutos);
  }

  @override
  Future<void> skipTask(String id) async {}
  @override
  Future<void> cancelTask(String id) async {}
  @override
  Future<void> rescheduleTask(String id, DateTime newStart) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeNotificationChannel channel;
  late _Repository repository;
  late ExecutionBloc bloc;
  final notifications = NotificationService();

  Task task({EstadoTarefa state = EstadoTarefa.emExecucao}) {
    final start = DateTime.utc(2026, 1, 1, 9);
    return Task(
      id: 'task',
      userId: 'user',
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

  setUp(() {
    AppTimeZone.initialize();
    channel = FakeNotificationChannel()..install();
    repository = _Repository()..task = task();
    bloc = ExecutionBloc(
      repository: repository,
      notificationService: notifications,
    );
  });

  tearDown(() async {
    await bloc.close();
    channel.uninstall();
  });

  Future<void> send(ExecutionEvent event) async {
    bloc.add(event);
    await pumpEventQueue();
  }

  Map<Object?, Object?> specifics() =>
      channel.focusTimer!['platformSpecifics']! as Map<Object?, Object?>;

  List<Object?> buttons() => [
        for (final action in specifics()['actions']! as List)
          (action as Map)['title'],
      ];

  Future<void> act(String action) => handleFocusAction(action, 'task',
      repository: repository, notifications: notifications);

  group('timer in the notification bar', () {
    test('counts down to the end while focus is running', () async {
      repository.elapsed = 10 * 60;
      await send(ExecutionStarted(task()));

      expect(channel.focusTimer!['title'], 'Rever contrato');
      expect(channel.focusTimer!['payload'], 'execution:task');
      expect(specifics()['usesChronometer'], isTrue);
      expect(specifics()['chronometerCountDown'], isTrue);
      expect(specifics()['ongoing'], isTrue);
      expect(specifics()['playSound'], isFalse);
      final end =
          DateTime.fromMillisecondsSinceEpoch(specifics()['when']! as int);
      expect(end.difference(DateTime.now()).inSeconds,
          inInclusiveRange(20 * 60 - 5, 20 * 60));
      expect(buttons(), ['Pausar', 'Concluir']);
    });

    test('stands still while paused and counts again when resumed', () async {
      repository.elapsed = 17 * 60 + 30;
      await send(ExecutionStarted(task()));
      await send(ExecutionPaused());
      expect(specifics()['usesChronometer'], isFalse);
      expect(channel.focusTimer!['body'], 'Em pausa · faltam 12:30');
      expect(buttons(), ['Retomar', 'Concluir']);

      await send(ExecutionResumed());
      expect(specifics()['usesChronometer'], isTrue);
      expect(buttons(), ['Pausar', 'Concluir']);
    });

    test('shows extra time when paused after the end', () async {
      repository.elapsed = 32 * 60 + 5;
      await send(ExecutionStarted(task()));
      await send(ExecutionPaused());
      expect(channel.focusTimer!['body'], 'Em pausa · tempo extra 02:05');
    });

    test('disappears when focus ends in any way', () async {
      for (final event in [
        ExecutionFinished(),
        ExecutionSkipped(),
        ExecutionCancelled(),
        ExecutionRescheduled(AppTimeZone.now().add(const Duration(days: 1))),
        ExecutionStopped(),
      ]) {
        final session = ExecutionBloc(
          repository: repository,
          notificationService: notifications,
        )..add(ExecutionStarted(task()));
        await pumpEventQueue();
        expect(channel.focusTimer, isNotNull);
        session.add(event);
        await pumpEventQueue();
        expect(channel.focusTimer, isNull, reason: '$event');
        await session.close();
      }
    });

    test('disappears when the screen closes, running or paused', () async {
      for (final paused in [false, true]) {
        final session = ExecutionBloc(
          repository: repository,
          notificationService: notifications,
        )..add(ExecutionStarted(task()));
        await pumpEventQueue();
        if (paused) await session.pauseForExit();
        await session.close();
        expect(channel.focusTimer, isNull);
      }
    });
  });

  group('buttons', () {
    test('drive the open focus screen', () async {
      await send(ExecutionStarted(task()));
      await act(focusPauseAction);
      await pumpEventQueue();
      expect(bloc.state, isA<ExecutionPausedState>());
      await act(focusResumeAction);
      await pumpEventQueue();
      expect(bloc.state, isA<ExecutionRunning>());
      await act(focusCompleteAction);
      await pumpEventQueue();
      expect(bloc.state, isA<ExecutionCompleted>());
      expect(repository.completedMinutes, hasLength(1));
    });

    test('pause and resume the stored session without a screen', () async {
      repository.elapsed = 10 * 60;
      await act(focusPauseAction);
      expect(repository.running, isFalse);
      expect(channel.focusTimer!['body'], 'Em pausa · faltam 20:00');
      expect(channel.payloads, isEmpty);

      await act(focusResumeAction);
      expect(repository.running, isTrue);
      expect(specifics()['usesChronometer'], isTrue);
      expect(channel.payloads, ['timer_end:task', 'timer_warn:task']);
    });

    test('complete the stored session without a screen', () async {
      repository.elapsed = 61;
      await act(focusResumeAction);
      await act(focusCompleteAction);
      expect(repository.completedMinutes, [2]);
      expect(channel.focusTimer, isNull);
      expect(channel.payloads, isEmpty);
    });

    test('leave finished or deleted tasks alone', () async {
      for (final value in [task(state: EstadoTarefa.concluida), null]) {
        await notifications.showFocusRunning(task(), elapsedSeconds: 0);
        repository.task = value;
        await act(focusCompleteAction);
        expect(repository.completedMinutes, isEmpty);
        expect(channel.focusTimer, isNull);
      }
    });

    test('reach the running app from the plugin isolate', () async {
      await send(ExecutionStarted(task()));
      listenForFocusActions(
          repository: repository, notifications: notifications);
      addTearDown(
          () => IsolateNameServer.removePortNameMapping(focusActionsPort));
      expect(await deliverToRunningApp(focusPauseAction, 'task'), isTrue);
      for (var i = 0; i < 50 && bloc.state is! ExecutionPausedState; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(bloc.state, isA<ExecutionPausedState>());
    });

    test('ignore a request the sender already gave up on', () async {
      await send(ExecutionStarted(task()));
      listenForFocusActions(
          repository: repository, notifications: notifications);
      addTearDown(
          () => IsolateNameServer.removePortNameMapping(focusActionsPort));
      expect(
          await deliverToRunningApp(focusPauseAction, 'task',
              timeout: Duration.zero),
          isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bloc.state, isA<ExecutionRunning>());
    });

    test('tell screens when the stored task changed', () async {
      final before = storedFocusChanges.value;
      await act(focusPauseAction);
      expect(storedFocusChanges.value, before + 1);
    });

    test('notice when the app behind the port is gone', () async {
      final dead = ReceivePort();
      IsolateNameServer.removePortNameMapping(focusActionsPort);
      IsolateNameServer.registerPortWithName(dead.sendPort, focusActionsPort);
      dead.close();
      expect(
          await deliverToRunningApp(focusPauseAction, 'task',
              timeout: const Duration(milliseconds: 100)),
          isFalse);
      IsolateNameServer.removePortNameMapping(focusActionsPort);
      expect(await deliverToRunningApp(focusPauseAction, 'task'), isFalse);
    });
  });
}
