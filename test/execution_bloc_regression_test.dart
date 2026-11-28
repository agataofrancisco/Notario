import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/execution_bloc.dart';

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
  Future<int> startFocusSession(String taskId) async => elapsed;

  @override
  Future<void> pauseFocusSession(String taskId, int elapsedSeconds) async {
    elapsed = elapsedSeconds;
  }

  @override
  Future<void> completeTask(String id, int tempoRealMinutos) async {
    completionCalls++;
    if (failCompletion) throw StateError('storage unavailable');
    await completionGate.future;
  }
}

Task _task() {
  final now = DateTime.utc(2026, 1, 1, 9);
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

  setUp(() {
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
}
