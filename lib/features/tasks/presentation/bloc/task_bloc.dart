import 'dart:async';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:equatable/equatable.dart';
import '../../domain/entities/task.dart';
import '../../data/repositories/task_repository.dart';
import '../../../../core/services/notification_service.dart';
import '../../../../core/config/app_timezone.dart';
import '../../domain/services/task_deadline_service.dart';

EventTransformer<E> _sequential<E>() =>
    (events, mapper) => events.asyncExpand(mapper);

// Events
abstract class TaskEvent extends Equatable {
  const TaskEvent();

  @override
  List<Object?> get props => [];
}

class TaskLoadRequested extends TaskEvent {
  final String userId;

  const TaskLoadRequested(this.userId);

  @override
  List<Object?> get props => [userId];
}

class TaskDayLoadRequested extends TaskEvent {
  final String userId;
  final DateTime date;

  const TaskDayLoadRequested(this.userId, this.date);

  @override
  List<Object?> get props => [userId, date];
}

class TaskCreateRequested extends TaskEvent {
  final Task task;

  const TaskCreateRequested(this.task);

  @override
  List<Object?> get props => [task];
}

class TaskUpdateRequested extends TaskEvent {
  final Task task;

  const TaskUpdateRequested(this.task);

  @override
  List<Object?> get props => [task];
}

class TaskDeleteRequested extends TaskEvent {
  final String taskId;

  const TaskDeleteRequested(this.taskId);

  @override
  List<Object?> get props => [taskId];
}

class TaskStartRequested extends TaskEvent {
  final String taskId;

  const TaskStartRequested(this.taskId);

  @override
  List<Object?> get props => [taskId];
}

class TaskCompleteRequested extends TaskEvent {
  final String taskId;
  final int tempoRealMinutos;

  const TaskCompleteRequested(this.taskId, this.tempoRealMinutos);

  @override
  List<Object?> get props => [taskId, tempoRealMinutos];
}

/// Ticks a task or event off in the list, or undoes it.
class TaskDoneChanged extends TaskEvent {
  final String taskId;
  final bool done;

  const TaskDoneChanged(this.taskId, {required this.done});

  @override
  List<Object?> get props => [taskId, done];
}

class TaskSkipRequested extends TaskEvent {
  final String taskId;

  const TaskSkipRequested(this.taskId);

  @override
  List<Object?> get props => [taskId];
}

class TaskValidateDayRequested extends TaskEvent {
  final String userId;
  final DateTime data;
  final int duracaoMinutos;
  final String prioridade;
  final String? taskIdToExclude;

  const TaskValidateDayRequested({
    required this.userId,
    required this.data,
    required this.duracaoMinutos,
    required this.prioridade,
    this.taskIdToExclude,
  });

  @override
  List<Object?> get props =>
      [userId, data, duracaoMinutos, prioridade, taskIdToExclude];
}

class TaskExecuteReschedulingRequested extends TaskEvent {
  final String userId;
  final List<Map<String, dynamic>> reagendamentoSugerido;

  const TaskExecuteReschedulingRequested({
    required this.userId,
    required this.reagendamentoSugerido,
  });

  @override
  List<Object?> get props => [userId, reagendamentoSugerido];
}

class TaskWeeklyStatsRequested extends TaskEvent {
  final String userId;
  final DateTime weekStart;

  const TaskWeeklyStatsRequested({
    required this.userId,
    required this.weekStart,
  });

  @override
  List<Object?> get props => [userId, weekStart];
}

// States
abstract class TaskState extends Equatable {
  const TaskState();

  @override
  List<Object?> get props => [];
}

class TaskInitial extends TaskState {}

class TaskLoading extends TaskState {}

class TaskLoaded extends TaskState {
  final List<Task> tasks;

  const TaskLoaded(this.tasks);

  @override
  List<Object?> get props => [tasks];
}

class TaskDayLoaded extends TaskState {
  final List<Task> tasks;
  final DateTime date;
  final DailyGuidance guidance;

  const TaskDayLoaded(this.tasks, this.date, this.guidance);

  @override
  List<Object?> get props => [tasks, date, guidance];
}

class TaskOperationSuccess extends TaskState {
  final String message;

  const TaskOperationSuccess(this.message);

  @override
  List<Object?> get props => [message];
}

class TaskValidationResult extends TaskState {
  final bool viavel;
  final bool? podeReagendar;
  final int tempoLivreMinutos;
  final String mensagem;
  final List<dynamic>? tarefasParaMover;
  final List<Map<String, dynamic>>? reagendamentoSugerido;
  final List<DateTime>? diasAlternativos;
  final int? tempoLiberado;

  const TaskValidationResult({
    required this.viavel,
    this.podeReagendar,
    required this.tempoLivreMinutos,
    required this.mensagem,
    this.tarefasParaMover,
    this.reagendamentoSugerido,
    this.diasAlternativos,
    this.tempoLiberado,
  });

  @override
  List<Object?> get props => [
        viavel,
        podeReagendar,
        tempoLivreMinutos,
        mensagem,
        tarefasParaMover,
        reagendamentoSugerido,
        diasAlternativos,
        tempoLiberado,
      ];
}

class TaskReschedulingResult extends TaskState {
  final bool sucesso;
  final String mensagem;
  final List<Map<String, dynamic>>? tarefasMovidas;

  const TaskReschedulingResult({
    required this.sucesso,
    required this.mensagem,
    this.tarefasMovidas,
  });

  @override
  List<Object?> get props => [sucesso, mensagem, tarefasMovidas];
}

class TaskWeeklyStatsResult extends TaskState {
  final Map<String, dynamic> stats;

  const TaskWeeklyStatsResult(this.stats);

  @override
  List<Object?> get props => [stats];
}

class TaskError extends TaskState {
  final String message;

  const TaskError(this.message);

  @override
  List<Object?> get props => [message];
}

// BLoC
class TaskBloc extends Bloc<TaskEvent, TaskState> {
  final TaskRepository _repository;
  final NotificationService _notificationService;
  final DeadlineGuidanceService _guidanceService =
      const DeadlineGuidanceService();

  TaskBloc({
    required TaskRepository repository,
    required NotificationService notificationService,
  })  : _repository = repository,
        _notificationService = notificationService,
        super(TaskInitial()) {
    on<TaskEvent>(_onTaskEvent, transformer: _sequential());
  }

  Future<void> _onTaskEvent(TaskEvent event, Emitter<TaskState> emit) async {
    if (event is TaskLoadRequested) {
      return _onLoadRequested(event, emit);
    }
    if (event is TaskDayLoadRequested) {
      return _onDayLoadRequested(event, emit);
    }
    if (event is TaskCreateRequested) {
      return _onCreateRequested(event, emit);
    }
    if (event is TaskUpdateRequested) {
      return _onUpdateRequested(event, emit);
    }
    if (event is TaskDeleteRequested) {
      return _onDeleteRequested(event, emit);
    }
    if (event is TaskStartRequested) {
      return _onStartRequested(event, emit);
    }
    if (event is TaskCompleteRequested) {
      return _onCompleteRequested(event, emit);
    }
    if (event is TaskDoneChanged) {
      return _onDoneChanged(event, emit);
    }
    if (event is TaskSkipRequested) {
      return _onSkipRequested(event, emit);
    }
    if (event is TaskValidateDayRequested) {
      return _onValidateDayRequested(event, emit);
    }
    if (event is TaskExecuteReschedulingRequested) {
      return _onExecuteReschedulingRequested(event, emit);
    }
    if (event is TaskWeeklyStatsRequested) {
      return _onWeeklyStatsRequested(event, emit);
    }
  }

  Future<void> _onLoadRequested(
    TaskLoadRequested event,
    Emitter<TaskState> emit,
  ) async {
    emit(TaskLoading());
    try {
      emit(TaskLoaded(await _repository.getByUserId(event.userId)));
    } catch (e) {
      emit(TaskError('Erro ao carregar tarefas: ${e.toString()}'));
    }
  }

  Future<void> _onDayLoadRequested(
    TaskDayLoadRequested event,
    Emitter<TaskState> emit,
  ) async {
    emit(TaskLoading());
    try {
      final dayTasks = await _repository.getByDate(event.userId, event.date);
      final now = AppTimeZone.now();
      final guidance = _guidanceService.evaluate(
        now: now,
        tasks: await _repository.getGuidanceTasks(event.userId, now),
      );
      emit(TaskDayLoaded(dayTasks, event.date, guidance));
    } catch (e) {
      emit(TaskError('Erro ao carregar tarefas do dia: ${e.toString()}'));
    }
  }

  Future<void> _onCreateRequested(
    TaskCreateRequested event,
    Emitter<TaskState> emit,
  ) async {
    try {
      final taskToSave = event.task;

      // SQLite is the source of truth. Remote sync happens asynchronously.
      await _repository.create(taskToSave);

      // Notification permission/alarm failures must not turn a committed
      // local task into an apparent create failure.
      final outcome =
          await _notificationService.scheduleTaskNotifications(taskToSave);

      emit(TaskOperationSuccess(outcome.appendTo(
          'Tarefa guardada no dispositivo. Será sincronizada quando houver rede.')));
    } catch (e) {
      emit(TaskError('Erro ao criar tarefa: ${e.toString()}'));
    }
  }

  Future<void> _onUpdateRequested(
    TaskUpdateRequested event,
    Emitter<TaskState> emit,
  ) async {
    try {
      final taskToSave = event.task;

      // Guardar primeiro: o Calendar é uma integração opcional.
      await _repository.update(taskToSave);

      final outcome =
          await _notificationService.scheduleTaskNotifications(taskToSave);
      emit(TaskOperationSuccess(
          outcome.appendTo('Tarefa atualizada no dispositivo.')));
    } catch (e) {
      emit(TaskError('Erro ao atualizar tarefa: ${e.toString()}'));
    }
  }

  Future<void> _onDeleteRequested(
    TaskDeleteRequested event,
    Emitter<TaskState> emit,
  ) async {
    try {
      await _repository.delete(event.taskId);
      await _notificationService.cancelNotification(event.taskId);
      emit(const TaskOperationSuccess('Tarefa eliminada com sucesso!'));
    } catch (e) {
      emit(TaskError('Erro ao eliminar tarefa: ${e.toString()}'));
    }
  }

  Future<void> _onStartRequested(
    TaskStartRequested event,
    Emitter<TaskState> emit,
  ) async {
    try {
      await _repository.startTask(event.taskId);
      emit(const TaskOperationSuccess('Tarefa iniciada!'));
    } catch (e) {
      emit(TaskError('Erro ao iniciar tarefa: ${e.toString()}'));
    }
  }

  Future<void> _onCompleteRequested(
    TaskCompleteRequested event,
    Emitter<TaskState> emit,
  ) async {
    try {
      await _repository.completeTask(event.taskId, event.tempoRealMinutos);
      await _notificationService.cancelNotification(event.taskId);
      emit(const TaskOperationSuccess('Tarefa concluída!'));
    } catch (e) {
      emit(TaskError('Erro ao concluir tarefa: ${e.toString()}'));
    }
  }

  Future<void> _onDoneChanged(
    TaskDoneChanged event,
    Emitter<TaskState> emit,
  ) async {
    try {
      if (event.done) {
        await _repository.markDone(event.taskId);
        await _notificationService.cancelNotification(event.taskId);
        emit(const TaskOperationSuccess('Marcado como feito.'));
        return;
      }
      final reopened = await _repository.reopenTask(event.taskId);
      if (reopened != null) {
        await _notificationService.scheduleTaskNotifications(reopened);
      }
      emit(const TaskOperationSuccess('Voltou a estar por fazer.'));
    } catch (e) {
      emit(TaskError('Erro ao actualizar o estado: ${e.toString()}'));
    }
  }

  Future<void> _onSkipRequested(
    TaskSkipRequested event,
    Emitter<TaskState> emit,
  ) async {
    try {
      await _repository.skipTask(event.taskId);
      await _notificationService.cancelNotification(event.taskId);
      emit(const TaskOperationSuccess('Tarefa pulada'));
    } catch (e) {
      emit(TaskError('Erro ao pular tarefa: ${e.toString()}'));
    }
  }

  Future<void> _onValidateDayRequested(
    TaskValidateDayRequested event,
    Emitter<TaskState> emit,
  ) async {
    emit(TaskLoading());
    try {
      final result = await _repository.validateDay(
        data: event.data,
        duracaoMinutos: event.duracaoMinutos,
        prioridade: event.prioridade,
        userId: event.userId,
        taskIdToExclude: event.taskIdToExclude,
      );

      emit(TaskValidationResult(
        viavel: result['viavel'] as bool,
        podeReagendar: result['podeReagendar'] as bool?,
        tempoLivreMinutos: result['tempoLivreMinutos'] as int,
        mensagem: result['mensagem'] as String,
        tarefasParaMover: result['tarefasParaMover'] as List<dynamic>?,
        reagendamentoSugerido:
            (result['reagendamentoSugerido'] as List<dynamic>?)
                ?.cast<Map<String, dynamic>>(),
        diasAlternativos: (result['diasAlternativos'] as List<dynamic>?)
            ?.map((e) => DateTime.parse(e as String))
            .toList(),
        tempoLiberado: result['tempoLiberado'] as int?,
      ));
    } catch (e) {
      emit(TaskError('Erro ao validar dia: ${e.toString()}'));
    }
  }

  Future<void> _onExecuteReschedulingRequested(
    TaskExecuteReschedulingRequested event,
    Emitter<TaskState> emit,
  ) async {
    emit(TaskLoading());
    try {
      final result = await _repository.executarReagendamento(
        userId: event.userId,
        reagendamentoSugerido: event.reagendamentoSugerido,
      );

      emit(TaskReschedulingResult(
        sucesso: result['sucesso'] as bool,
        mensagem: result['mensagem'] as String,
        tarefasMovidas: (result['tarefasMovidas'] as List<dynamic>?)
            ?.cast<Map<String, dynamic>>(),
      ));
    } catch (e) {
      emit(TaskError('Erro ao executar reagendamento: ${e.toString()}'));
    }
  }

  Future<void> _onWeeklyStatsRequested(
    TaskWeeklyStatsRequested event,
    Emitter<TaskState> emit,
  ) async {
    emit(TaskLoading());
    try {
      final stats =
          await _repository.getWeeklyStats(event.userId, event.weekStart);
      emit(TaskWeeklyStatsResult(stats));
    } catch (e) {
      emit(TaskError('Erro ao obter estatísticas semanais: ${e.toString()}'));
    }
  }
}
