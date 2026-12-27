import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'core/config/app_timezone.dart';
import 'core/services/notification_service.dart';
import 'features/tasks/data/repositories/task_repository.dart';
import 'features/tasks/presentation/bloc/execution_bloc.dart';

/// Name under which the running app listens for notification buttons.
@visibleForTesting
const focusActionsPort = 'notario_focus_actions';

/// Changes when a button was applied straight to storage, so that screens
/// showing tasks know they are out of date.
final storedFocusChanges = ValueNotifier<int>(0);

Future<void> _queue = Future<void>.value();

/// Runs one action at a time, so a quick double tap cannot interleave.
Future<void> _enqueue(Future<void> Function() action) =>
    _queue = _queue.then((_) => action()).catchError((Object error) {
      if (kDebugMode) debugPrint('Focus action failed: $error');
    });

/// Receives the notification buttons. Android always delivers them in an
/// isolate of their own, even while the app is running.
@pragma('vm:entry-point')
void onFocusNotificationAction(NotificationResponse response) {
  final action = response.actionId;
  final payload = response.payload ?? '';
  if (action == null || !payload.startsWith(focusPayloadPrefix)) return;
  final taskId = payload.substring(focusPayloadPrefix.length);

  unawaited(_enqueue(() async {
    if (await deliverToRunningApp(action, taskId)) return;
    WidgetsFlutterBinding.ensureInitialized();
    AppTimeZone.initialize();
    final notifications = NotificationService();
    await notifications.initialize(
      onBackgroundAction: onFocusNotificationAction,
      background: true,
    );
    await handleFocusAction(action, taskId,
        repository: TaskRepository(), notifications: notifications);
  }));
}

/// Hands the action to the running app. A registered port can outlive the app
/// behind it, so only a confirmation counts as delivered.
@visibleForTesting
Future<bool> deliverToRunningApp(
  String action,
  String taskId, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final app = IsolateNameServer.lookupPortByName(focusActionsPort);
  if (app == null) return false;
  final confirmation = ReceivePort();
  try {
    final deadline = DateTime.now().add(timeout).millisecondsSinceEpoch;
    app.send([action, taskId, confirmation.sendPort, deadline]);
    await confirmation.first.timeout(timeout);
    return true;
  } on TimeoutException {
    return false;
  } finally {
    confirmation.close();
  }
}

/// Makes this isolate the one that handles notification buttons.
void listenForFocusActions({
  TaskRepository? repository,
  NotificationService? notifications,
}) {
  final tasks = repository ?? TaskRepository();
  final service = notifications ?? NotificationService();
  final port = ReceivePort();
  IsolateNameServer.removePortNameMapping(focusActionsPort);
  IsolateNameServer.registerPortWithName(port.sendPort, focusActionsPort);
  port.listen((message) {
    final [
      action as String,
      taskId as String,
      confirmation as SendPort,
      deadline as int,
    ] = message as List;
    // Too late: the sender gave up waiting and applied the action itself.
    if (DateTime.now().millisecondsSinceEpoch >= deadline) {
      storedFocusChanges.value++;
      return;
    }
    confirmation.send(true);
    unawaited(_enqueue(() => handleFocusAction(action, taskId,
        repository: tasks, notifications: service)));
  });
}

/// Applies a button to the open focus screen or, without one, to the stored
/// session, with the same result.
Future<void> handleFocusAction(
  String action,
  String taskId, {
  required TaskRepository repository,
  required NotificationService notifications,
}) async {
  final event = switch (action) {
    focusPauseAction => ExecutionPaused(),
    focusResumeAction => ExecutionResumed(),
    focusCompleteAction => ExecutionFinished(),
    _ => null,
  };
  if (event == null || ExecutionBloc.dispatchTo(taskId, event)) return;

  final task = await repository.getById(taskId);
  if (task == null || !(task.isPendente || task.isEmExecucao)) {
    await notifications.cancelNotification(taskId);
    return;
  }

  // Also brings the stored elapsed time up to date.
  final elapsed = await repository.startFocusSession(taskId);
  switch (action) {
    case focusPauseAction:
      await repository.pauseFocusSession(taskId, elapsed);
      await notifications.cancelTimerNotifications(taskId);
      await notifications.showFocusPaused(task, elapsedSeconds: elapsed);
    case focusResumeAction:
      await notifications.showFocusRunning(task, elapsedSeconds: elapsed);
      await notifications.scheduleTimerNotifications(
        taskId: taskId,
        title: task.titulo,
        endTime: AppTimeZone.now()
            .add(Duration(seconds: task.duracaoMinutos * 60 - elapsed)),
      );
    case focusCompleteAction:
      // Stops the clock first, in case completing fails.
      await repository.pauseFocusSession(taskId, elapsed);
      await repository.completeTask(taskId, (elapsed / 60).ceil());
      await notifications.cancelNotification(taskId);
  }
  storedFocusChanges.value++;
}
