import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/execution_bloc.dart';

import 'support/fake_notification_channel.dart';

class _Repository extends TaskRepository {
  bool failStart = false;
  bool failCompletion = false;
  int completionCalls = 0;
  int elapsed = 0;
  final completionGate = Completer<void>();

  @override
  Future<void> startTask(String id) async {
    if (failStart) throw StateError('storage unavailable');
  }

  @override
  Future<int> startFocusSession(String taskId) async {
    sessionRunning = true;
    await sessionGate?.future;
    return elapsed;
  }

  bool sessionRunning = false;
  Completer<void>? sessionGate;

  @override
  Future<void> pauseFocusSession(String taskId, int elapsedSeconds) async {
    elapsed = elapsedSeconds;
    sessionRunning = false;
  }

  @override
  Future<void> completeTask(String id, int tempoRealMinutos) async {
    completionCalls++;
    if (failCompletion) throw StateError('storage unavailable');
    await completionGate.future;
  }

  @override
  Future<void> skipTask(String id) async {}

  @override
  Future<void> cancelTask(String id) async {}

  @override
  Future<void> rescheduleTask(String id, DateTime newStart) async {}
}

Task _task({DateTime? start}) {
  final now = start ?? DateTime.utc(2026, 1, 1, 9);
  return Task(
    id: 'task',
    userId: 'user',
    titulo: 'Focus',
    dataInicio: now,
    dataFim: now.add(const Duration(minutes: 30)),
    duracaoMinutos: 30,
    prioridade: Prioridade.alta,
    criadoEm: now,
    atualizadoEm: now,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Repository repository;
  late ExecutionBloc bloc;
  late FakeNotificationChannel channel;

  setUp(() {
    AppTimeZone.initialize();
    channel = FakeNotificationChannel()..install();
    repository = _Repository();
    bloc = ExecutionBloc(
      repository: repository,
      notificationService: NotificationService(),
    );
  });

  tearDown(() async {
    if (!repository.completionGate.isCompleted) {
      repository.completionGate.complete();
    }
    await bloc.close();
    channel.uninstall();
  });

  Future<ExecutionState> dispatch(
      ExecutionEvent event, bool Function(ExecutionState) predicate) {
    final next = bloc.stream.firstWhere(predicate);
    bloc.add(event);
    return next.timeout(const Duration(seconds: 5));
  }

  test('failed start does not create an apparent running session', () async {
    repository.failStart = true;
    final failed = await dispatch(
        ExecutionStarted(_task()), (s) => s is ExecutionStartFailure);
    expect(failed.task!.id, 'task');
    expect(bloc.state, isA<ExecutionStartFailure>());

    repository.failStart = false;
    await dispatch(ExecutionStarted(_task()), (s) => s is ExecutionRunning);
    expect(bloc.state, isA<ExecutionRunning>());
  });

  test('failed completion stays paused and can be retried', () async {
    repository.elapsed = 125;
    await dispatch(ExecutionStarted(_task()), (s) => s is ExecutionRunning);
    repository.failCompletion = true;
    final failed = await dispatch(
        ExecutionFinished(), (s) => s is ExecutionCompletionFailure);
    expect(failed.elapsedSeconds, greaterThanOrEqualTo(125));
    expect(bloc.state, isA<ExecutionPausedState>());
    expect(repository.completionCalls, 1);

    repository.failCompletion = false;
    repository.completionGate.complete();
    final completed = await dispatch(
        ExecutionFinished(), (s) => s is ExecutionCompleted);
    expect(completed.elapsedSeconds, failed.elapsedSeconds);
    expect(repository.completionCalls, 2);
  });

  test('duplicate finish events write completion only once', () async {
    await dispatch(ExecutionStarted(_task()), (s) => s is ExecutionRunning);
    await dispatch(ExecutionFinished(), (s) => s is ExecutionFinishing);
    bloc.add(ExecutionFinished());
    final completed = bloc.stream.firstWhere((s) => s is ExecutionCompleted);
    repository.completionGate.complete();
    await completed.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(repository.completionCalls, 1);
  });

  test('pause prevents subsequent ticks from restoring running state', () async {
    await dispatch(ExecutionStarted(_task()), (s) => s is ExecutionRunning);
    await dispatch(ExecutionPaused(), (s) => s is ExecutionPausedState);
    final elapsed = bloc.state.elapsedSeconds;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(bloc.state, isA<ExecutionPausedState>());
    expect(bloc.state.elapsedSeconds, elapsed);
  });

  Future<void> startFocus([Task? task]) async {
    await dispatch(
        ExecutionStarted(task ?? _task()), (s) => s is ExecutionRunning);
    await pumpEventQueue();
  }

  test('the timer only has notifications while it is running', () async {
    repository.elapsed = 10 * 60;
    await startFocus();
    expect(channel.payloads, ['timer_end:task', 'timer_warn:task']);

    await dispatch(ExecutionPaused(), (s) => s is ExecutionPausedState);
    await pumpEventQueue();
    expect(channel.payloads, isEmpty);

    await dispatch(ExecutionResumed(), (s) => s is ExecutionRunning);
    await pumpEventQueue();
    final remaining = channel
        .timeOf('timer_end:task')
        .difference(DateTime.now())
        .inSeconds;
    expect(remaining, inInclusiveRange(20 * 60 - 5, 20 * 60));
  });

  test('with three minutes left only the end is announced', () async {
    repository.elapsed = 27 * 60;
    await startFocus();
    expect(channel.payloads, ['timer_end:task']);
  });

  test('skipping, cancelling or completing leaves no notification', () async {
    repository.completionGate.complete();
    for (final event in [
      ExecutionSkipped(),
      ExecutionCancelled(),
      ExecutionFinished(),
    ]) {
      await startFocus();
      expect(channel.payloads, isNotEmpty);
      bloc.add(event);
      await pumpEventQueue();
      expect(channel.payloads, isEmpty, reason: '$event');
    }
  });

  test('rescheduling announces the new time at once', () async {
    await startFocus();
    final newStart = AppTimeZone.now().add(const Duration(days: 1));
    await dispatch(
        ExecutionRescheduled(newStart), (s) => s is ExecutionInitial);
    await pumpEventQueue();
    expect(channel.payloads, ['task:task', 'task_start:task']);
    expect(channel.timeOf('task:task'),
        sameInstantAs(newStart.subtract(const Duration(minutes: 10))));
    expect(channel.timeOf('task_start:task'), sameInstantAs(newStart));
  });

  test('a notification failure does not block leaving focus mode', () async {
    await startFocus();
    channel.failing = true;
    await dispatch(ExecutionSkipped(), (s) => s is ExecutionInitial);
  });

  test('leaving the screen cancels the timer notifications', () async {
    await startFocus();
    await bloc.close();
    expect(channel.payloads, isEmpty);
  });

  test('the expiry alert is the only one visible', () async {
    repository.elapsed = 30 * 60 - 1;
    await startFocus();
    expect(channel.payloads, ['timer_end:task']);
    for (var i = 0; i < 100 && channel.shown.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(channel.scheduled, isEmpty);
    expect(channel.focusTimer, isNotNull);
    expect(channel.shown, hasLength(2));
  });

  test('closing while the session starts leaves nothing running', () async {
    repository.sessionGate = Completer<void>();
    bloc.add(ExecutionStarted(_task()));
    await pumpEventQueue();
    final closing = bloc.close();
    repository.sessionGate!.complete();
    await closing;
    await pumpEventQueue();
    expect(repository.sessionRunning, isFalse);
    expect(ExecutionBloc.isFocusOpen('task'), isFalse);
    expect(channel.payloads, isEmpty);
  });

  test('closing while the session resumes leaves nothing running', () async {
    await startFocus();
    await dispatch(ExecutionPaused(), (s) => s is ExecutionPausedState);
    repository.sessionGate = Completer<void>();
    bloc.add(ExecutionResumed());
    await pumpEventQueue();
    final closing = bloc.close();
    repository.sessionGate!.complete();
    await closing;
    await pumpEventQueue();
    expect(repository.sessionRunning, isFalse);
    expect(channel.payloads, isEmpty);
  });

  test('two open focus screens are tracked separately', () async {
    await startFocus();
    final other = ExecutionBloc(
      repository: _Repository(),
      notificationService: NotificationService(),
    )..add(ExecutionStarted(_task().copyWith(id: 'other')));
    await other.stream.firstWhere((s) => s is ExecutionRunning);
    await other.close();
    expect(ExecutionBloc.isFocusOpen('other'), isFalse);
    expect(ExecutionBloc.isFocusOpen('task'), isTrue);
  });
}
