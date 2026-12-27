import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:equatable/equatable.dart';
import '../../domain/entities/task.dart';
import '../../data/repositories/task_repository.dart';
import '../../../../core/services/notification_service.dart';
import '../../../../core/config/app_timezone.dart';

// Events
abstract class ExecutionEvent extends Equatable {
  const ExecutionEvent();

  @override
  List<Object?> get props => [];
}

class ExecutionStarted extends ExecutionEvent {
  final Task task;

  const ExecutionStarted(this.task);

  @override
  List<Object?> get props => [task];
}

class ExecutionPaused extends ExecutionEvent {}

class _PauseForExit extends ExecutionEvent {
  final Completer<void> completer;
  const _PauseForExit(this.completer);
}

class ExecutionResumed extends ExecutionEvent {}

class ExecutionStopped extends ExecutionEvent {}

class ExecutionSkipped extends ExecutionEvent {}

class ExecutionCancelled extends ExecutionEvent {}

class ExecutionRescheduled extends ExecutionEvent {
  final DateTime newDate;
  const ExecutionRescheduled(this.newDate);
  @override
  List<Object?> get props => [newDate];
}

class ExecutionFinished extends ExecutionEvent {}

class _ExecutionTicked extends ExecutionEvent {
  final int elapsedSeconds;

  const _ExecutionTicked(this.elapsedSeconds);

  @override
  List<Object?> get props => [elapsedSeconds];
}

// States
abstract class ExecutionState extends Equatable {
  final Task? task;
  final int elapsedSeconds;

  const ExecutionState({this.task, this.elapsedSeconds = 0});

  @override
  List<Object?> get props => [task, elapsedSeconds];

  int get durationMinutes => task?.duracaoMinutos ?? 0;
  int get remainingSeconds {
    if (task == null) return 0;
    final totalSeconds = (task!.duracaoMinutos) * 60;
    return totalSeconds - elapsedSeconds;
  }
}

class ExecutionInitial extends ExecutionState {
  const ExecutionInitial();
}

class ExecutionStartFailure extends ExecutionState {
  const ExecutionStartFailure({required Task super.task});
}

class ExecutionRunning extends ExecutionState {
  const ExecutionRunning(
      {required Task super.task, required super.elapsedSeconds});
}

class ExecutionPausedState extends ExecutionState {
  const ExecutionPausedState(
      {required Task super.task, required super.elapsedSeconds});
}

class ExecutionCompletionFailure extends ExecutionPausedState {
  const ExecutionCompletionFailure(
      {required super.task, required super.elapsedSeconds});
}

class ExecutionFinishing extends ExecutionState {
  const ExecutionFinishing(
      {required Task super.task, required super.elapsedSeconds});
}

class ExecutionCompleted extends ExecutionState {
  final int totalTimeSpentMinutes;

  const ExecutionCompleted({
    required Task super.task,
    required super.elapsedSeconds,
    required this.totalTimeSpentMinutes,
  });

  @override
  List<Object?> get props => [task, elapsedSeconds, totalTimeSpentMinutes];
}

// BLoC
class ExecutionBloc extends Bloc<ExecutionEvent, ExecutionState> {
  final TaskRepository _repository;
  final NotificationService _notificationService;

  Timer? _timer;
  int _baseElapsedSeconds = 0;
  DateTime? _runningSinceUtc;
  bool _timeExpiredNotified = false;

  static final Set<ExecutionBloc> _open = {};
  String? _focusedTaskId;
  bool _closing = false;
  bool _visible = true;

  /// Whether a focus screen for this task is already open.
  static bool isFocusOpen(String taskId) =>
      _open.any((bloc) => bloc._focusedTaskId == taskId);

  /// Sends [event] to the open focus screen of this task. Returns false when
  /// there is none.
  static bool dispatchTo(String taskId, ExecutionEvent event) {
    for (final bloc in _open) {
      if (bloc._focusedTaskId == taskId) {
        bloc.add(event);
        return true;
      }
    }
    return false;
  }

  ExecutionBloc({
    required TaskRepository repository,
    required NotificationService notificationService,
  })  : _repository = repository,
        _notificationService = notificationService,
        super(const ExecutionInitial()) {
    // A single event queue prevents pause, finish and timer ticks from
    // modifying the same persisted session concurrently.
    on<ExecutionEvent>(_onEvent,
        transformer: (events, mapper) => events.asyncExpand(mapper));
  }

  Future<void> _onEvent(
      ExecutionEvent event, Emitter<ExecutionState> emit) async {
    if (event is ExecutionStarted) return _onStarted(event, emit);
    if (event is ExecutionPaused) return _onPaused(event, emit);
    if (event is _PauseForExit) return _onPauseForExit(event, emit);
    if (event is ExecutionResumed) return _onResumed(event, emit);
    if (event is ExecutionStopped) return _onStopped(event, emit);
    if (event is ExecutionSkipped) return _onSkipped(event, emit);
    if (event is ExecutionCancelled) return _onCancelled(event, emit);
    if (event is ExecutionRescheduled) return _onRescheduled(event, emit);
    if (event is ExecutionFinished) return _onFinished(event, emit);
    if (event is _ExecutionTicked) _onTicked(event, emit);
  }

  @override
  Future<void> close() async {
    _timer?.cancel();
    _closing = true;
    _open.remove(this);
    final task = state.task;
    final wasRunning = state is ExecutionRunning && task != null;
    try {
      if (wasRunning) {
        await _repository.pauseFocusSession(task.id, _currentElapsed());
      }
    } finally {
      await super.close();
      _timer?.cancel();
      if (wasRunning) {
        await _notificationService.cancelTimerNotifications(task.id);
      }
      final focused = _focusedTaskId;
      if (focused != null) {
        await _notificationService.cancelFocusNotification(focused);
      }
    }
  }

  Future<void> _onStarted(
      ExecutionStarted event, Emitter<ExecutionState> emit) async {
    if (state is! ExecutionInitial && state is! ExecutionStartFailure) return;
    _timer?.cancel();
    _timeExpiredNotified = false;
    _baseElapsedSeconds = 0;
    _runningSinceUtc = null;

    // Atualizar estado da tarefa no banco
    try {
      await _repository.startTask(event.task.id);
      _baseElapsedSeconds = await _repository.startFocusSession(event.task.id);
      _runningSinceUtc = DateTime.now().toUtc();
    } catch (_) {
      emit(ExecutionStartFailure(task: event.task));
      return;
    }

    await _notificationService.cancelNotification(event.task.id);
    if (await _stoppedByClosing(event.task.id)) return;
    _focusedTaskId = event.task.id;
    _open.add(this);

    emit(ExecutionRunning(
        task: event.task, elapsedSeconds: _baseElapsedSeconds));
    _startTicker();
    await _announceRunning(event.task);
  }

  /// The screen can close while a session is still being opened in storage.
  /// Then nobody is left to pause it, so it is paused here.
  Future<bool> _stoppedByClosing(String taskId) async {
    if (!_closing) return false;
    await _repository.pauseFocusSession(taskId, _currentElapsed());
    return true;
  }

  /// Shows the timer in the notification bar and announces the end of the
  /// time still left, counted from now.
  Future<void> _announceRunning(Task task) async {
    await _notificationService.showFocusRunning(task,
        elapsedSeconds: _currentElapsed());
    await _notificationService.scheduleTimerNotifications(
      taskId: task.id,
      title: task.titulo,
      endTime: AppTimeZone.now().add(
          Duration(seconds: task.duracaoMinutos * 60 - _currentElapsed())),
    );
    if (_closing) {
      await _notificationService.cancelTimerNotifications(task.id);
      await _notificationService.cancelFocusNotification(task.id);
    }
  }

  Future<void> _announcePaused(Task task, int elapsedSeconds) async {
    await _notificationService.cancelTimerNotifications(task.id);
    await _notificationService.showFocusPaused(task,
        elapsedSeconds: elapsedSeconds);
    if (_closing) await _notificationService.cancelFocusNotification(task.id);
  }

  Future<void> _onPaused(
      ExecutionPaused event, Emitter<ExecutionState> emit) async {
    if (state is ExecutionRunning) {
      _timer?.cancel();
      final elapsed = _currentElapsed();
      _baseElapsedSeconds = elapsed;
      _runningSinceUtc = null;
      await _repository.pauseFocusSession(state.task!.id, elapsed);
      await _announcePaused(state.task!, elapsed);
      emit(ExecutionPausedState(task: state.task!, elapsedSeconds: elapsed));
    }
  }

  Future<void> pauseForExit() {
    final completer = Completer<void>();
    add(_PauseForExit(completer));
    return completer.future;
  }

  Future<void> _onPauseForExit(
      _PauseForExit event, Emitter<ExecutionState> emit) async {
    try {
      if (state is ExecutionRunning) {
        _timer?.cancel();
        final elapsed = _currentElapsed();
        _baseElapsedSeconds = elapsed;
        _runningSinceUtc = null;
        await _repository.pauseFocusSession(state.task!.id, elapsed);
        await _notificationService.cancelTimerNotifications(state.task!.id);
        emit(ExecutionPausedState(task: state.task!, elapsedSeconds: elapsed));
      }
    } finally {
      if (!event.completer.isCompleted) event.completer.complete();
    }
  }

  Future<void> _onResumed(
      ExecutionResumed event, Emitter<ExecutionState> emit) async {
    if (state is ExecutionPausedState) {
      _baseElapsedSeconds = await _repository.startFocusSession(state.task!.id);
      _runningSinceUtc = DateTime.now().toUtc();
      final task = state.task!;
      if (await _stoppedByClosing(task.id)) return;
      emit(ExecutionRunning(task: task, elapsedSeconds: _baseElapsedSeconds));
      _startTicker();
      await _announceRunning(task);
    }
  }

  Future<void> _onStopped(
      ExecutionStopped event, Emitter<ExecutionState> emit) async {
    _timer?.cancel();
    final task = state.task;
    if (task != null && state is ExecutionRunning) {
      final elapsed = _currentElapsed();
      await _repository.pauseFocusSession(task.id, elapsed);
      await _notificationService.cancelTimerNotifications(task.id);
    }
    if (task != null) {
      await _notificationService.cancelFocusNotification(task.id);
    }
    _runningSinceUtc = null;
    emit(const ExecutionInitial());
  }

  Future<void> _onSkipped(ExecutionSkipped event, Emitter<ExecutionState> emit) async {
    if (state is! ExecutionRunning && state is! ExecutionPausedState) return;
    _timer?.cancel();
    final task = state.task;
    if (task != null) {
      await _repository.skipTask(task.id);
      await _notificationService.cancelNotification(task.id);
    }
    emit(const ExecutionInitial());
  }

  Future<void> _onRescheduled(
      ExecutionRescheduled event, Emitter<ExecutionState> emit) async {
    if (state is! ExecutionRunning && state is! ExecutionPausedState) return;
    _timer?.cancel();
    final task = state.task;
    if (task != null) {
      await _repository.rescheduleTask(task.id, event.newDate);
      await _notificationService.cancelNotification(task.id);
      await _notificationService.scheduleTaskNotifications(task.copyWith(
        dataInicio: event.newDate,
        estado: EstadoTarefa.pendente,
      ));
    }
    emit(const ExecutionInitial());
  }

  Future<void> _onCancelled(
      ExecutionCancelled event, Emitter<ExecutionState> emit) async {
    if (state is! ExecutionRunning && state is! ExecutionPausedState) return;
    _timer?.cancel();
    final task = state.task;
    if (task != null) {
      await _repository.cancelTask(task.id);
      await _notificationService.cancelNotification(task.id);
    }
    emit(const ExecutionInitial());
  }

  Future<void> _onFinished(
      ExecutionFinished event, Emitter<ExecutionState> emit) async {
    if (state is! ExecutionRunning && state is! ExecutionPausedState) return;
    _timer?.cancel();

    final task = state.task!;

    final elapsed =
        state is ExecutionRunning ? _currentElapsed() : state.elapsedSeconds;
    final totalMinutes = (elapsed / 60).ceil();

    emit(ExecutionFinishing(
      task: task,
      elapsedSeconds: elapsed,
    ));

    _baseElapsedSeconds = elapsed;
    _runningSinceUtc = null;
    try {
      // Freeze the persisted timer before attempting completion, so a
      // retry doesn't count time spent waiting for storage.
      await _repository.pauseFocusSession(task.id, elapsed);
      await _repository.completeTask(task.id, totalMinutes);
    } catch (_) {
      await _announcePaused(task, elapsed);
      emit(ExecutionCompletionFailure(task: task, elapsedSeconds: elapsed));
      return;
    }
    await _notificationService.cancelNotification(task.id);

    emit(ExecutionCompleted(
      task: task,
      elapsedSeconds: elapsed,
      totalTimeSpentMinutes: totalMinutes,
    ));

    // Emitir notificação de sucesso??
  }

  void _onTicked(_ExecutionTicked event, Emitter<ExecutionState> emit) {
    if (state is! ExecutionRunning) return;

    final elapsed = _currentElapsed();
    emit(ExecutionRunning(
      task: state.task!,
      elapsedSeconds: elapsed,
    ));

    // Verificar se o tempo acabou
    final totalSeconds = (state.task!.duracaoMinutos) * 60;
    if (elapsed >= totalSeconds && !_timeExpiredNotified) {
      _timeExpiredNotified = true;
      unawaited(_notificationService.showTimeExpired(state.task!));
    }
  }

  /// Follows whether the screen can be seen. Out of sight nothing ticks: the
  /// notification counts by itself, and the app wakes only once, at the end.
  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    final task = state.task;
    if (state is! ExecutionRunning || task == null) return;
    if (!visible) {
      _startTicker();
      return;
    }
    // An end reached meanwhile was announced by the scheduled notification.
    if (_currentElapsed() >= task.duracaoMinutos * 60) {
      _timeExpiredNotified = true;
    }
    add(_ExecutionTicked(_currentElapsed()));
    _startTicker();
  }

  /// Backs up the scheduled notification, which Android may deliver late when
  /// exact alarms are refused.
  void _waitForEnd() {
    final total = (state.task?.duracaoMinutos ?? 0) * 60;
    final left = total - _currentElapsed();
    if (_timeExpiredNotified || left <= 0) return;
    _timer = Timer(Duration(seconds: left), () {
      // Android can freeze the app; by the time it wakes, the scheduled
      // notification has done its job.
      if (_currentElapsed() - total > 5) _timeExpiredNotified = true;
      add(_ExecutionTicked(_currentElapsed()));
    });
  }

  void _startTicker() {
    _timer?.cancel();
    if (!_visible) {
      _waitForEnd();
      return;
    }
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      add(_ExecutionTicked(_currentElapsed()));
    });
  }

  int _currentElapsed() {
    final started = _runningSinceUtc;
    if (started == null) return _baseElapsedSeconds;
    return _baseElapsedSeconds +
        DateTime.now().toUtc().difference(started).inSeconds.clamp(0, 1 << 30);
  }
}
