import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import '../../features/notes/domain/entities/note.dart';
import '../../features/tasks/domain/entities/task.dart';
import '../config/app_timezone.dart';

/// What happened to a requested reminder. Ordered by how much the person
/// needs to know about it.
enum ReminderOutcome {
  /// There was nothing in the future to schedule.
  none,
  scheduled,

  /// Scheduled without exact alarms, so the system may deliver it late.
  delayed,

  /// Scheduled, but the person has notifications turned off.
  blocked,
  failed;

  /// Text to add to a success message, or null when all is well.
  String? get warning => switch (this) {
        none || scheduled => null,
        delayed => 'Os avisos podem chegar atrasados: activa «Alarmes e '
            'lembretes» nas definições do telemóvel.',
        blocked =>
          'As notificações estão desligadas nas definições do telemóvel.',
        failed => 'Não foi possível agendar o aviso.',
      };

  String appendTo(String message) =>
      warning == null ? message : '$message $warning';
}

typedef _Reminder = ({
  String key,
  String title,
  String body,
  DateTime when,
  NotificationDetails details,
  String payload,
});

/// Buttons of the focus timer notification.
const focusPauseAction = 'focus_pause';
const focusResumeAction = 'focus_resume';
const focusCompleteAction = 'focus_complete';

/// Payload of notifications that belong to a focus session.
const focusPayloadPrefix = 'execution:';

/// Serviço de notificações locais
class NotificationService {
  static final NotificationService _instance = NotificationService._internal();
  factory NotificationService() => _instance;
  NotificationService._internal();

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();

  /// Android allows 500 alarms per app and a year of imported events uses
  /// them all, leaving none for new work. Imported events are therefore only
  /// scheduled this far ahead; each app start brings the window forward.
  static const _importedHorizon = Duration(days: 30);

  static const _exactAlarmsAskedKey = 'exact_alarms_permission_asked_v1';

  bool _initialized = false;
  VoidCallback? _onTap;
  String? _pendingPayload;

  int _stableId(String key) {
    var hash = 0x811c9dc5;
    for (final unit in key.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  /// Inicializar serviço de notificações
  ///
  /// [onBackgroundAction] receives notification buttons. With [background]
  /// there is no screen, so permissions and launch details are skipped.
  Future<void> initialize({
    DidReceiveBackgroundNotificationResponseCallback? onBackgroundAction,
    bool background = false,
  }) async {
    if (_initialized) return;

    // Inicializar timezone
    AppTimeZone.initialize();

    // Configurações Android
    const androidSettings =
        AndroidInitializationSettings('@mipmap/ic_launcher');

    // Configurações iOS
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );

    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );

    await _notifications.initialize(
      initSettings,
      onDidReceiveNotificationResponse: _onNotificationTapped,
      onDidReceiveBackgroundNotificationResponse: onBackgroundAction,
    );
    if (background) {
      _initialized = true;
      return;
    }

    // Solicitar permissões no Android 13+ (API 33+)
    await _requestPermissions();

    // A tap that launched the app never reaches the response callback.
    final launch = await _notifications.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp ?? false) {
      _pendingPayload = launch!.notificationResponse?.payload;
    }

    _initialized = true;
  }

  /// Verifica se as notificações estão habilitadas no sistema (Android 13+)
  Future<bool> areNotificationsEnabled() async {
    final androidPlugin = _notifications.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin == null) return true;
    return await androidPlugin.areNotificationsEnabled() ?? true;
  }

  /// Solicitar permissões necessárias
  Future<void> _requestPermissions() async {
    // Android 13+ requer permissão explícita para notificações
    final androidPlugin = _notifications.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();

    if (androidPlugin != null) {
      // Solicitar permissão para notificações
      await androidPlugin.requestNotificationsPermission();

      // Solicitar permissão para alarmes exatos (Android 12+)
      // Este pedido abre as definições do sistema, por isso só se faz uma vez.
      final preferences = await SharedPreferences.getInstance();
      if (!(preferences.getBool(_exactAlarmsAskedKey) ?? false)) {
        await preferences.setBool(_exactAlarmsAskedKey, true);
        await androidPlugin.requestExactAlarmsPermission();
      }
    }

    // iOS - permissões já solicitadas na inicialização
    final iosPlugin = _notifications.resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin>();

    if (iosPlugin != null) {
      await iosPlugin.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
    }
  }

  /// Called whenever a tapped notification is waiting in [takePendingPayload].
  void setOnTap(VoidCallback handler) {
    _onTap = handler;
  }

  /// Returns the payload of the last tapped notification once. It stays
  /// available until a signed-in session is ready to open it.
  String? takePendingPayload() {
    final payload = _pendingPayload;
    _pendingPayload = null;
    return payload == null || payload.isEmpty ? null : payload;
  }

  void _onNotificationTapped(NotificationResponse response) {
    _pendingPayload = response.payload;
    _onTap?.call();
  }

  /// Replaces the reminder and start notifications of [task]. A task that is
  /// no longer active is left without any. Never throws: a notification
  /// problem must not undo work already saved.
  Future<ReminderOutcome> scheduleTaskNotifications(Task task) =>
      _replaceReminders(
        'task ${task.id}',
        keys: ['reminder:${task.id}', 'start:${task.id}'],
        reminders: _remindersOf(task, AppTimeZone.now()),
      );

  /// Replaces the reminder of a note. Never throws, for the same reason as
  /// [scheduleTaskNotifications].
  Future<ReminderOutcome> scheduleNoteReminder({
    required String noteId,
    required String title,
    required String content,
    required DateTime reminderTime,
  }) =>
      _replaceReminders(
        'note $noteId',
        keys: ['note:$noteId'],
        reminders: _noteReminder(
            noteId, title, content, reminderTime, AppTimeZone.now()),
      );

  Future<ReminderOutcome> _replaceReminders(
    String subject, {
    required List<String> keys,
    required List<_Reminder> reminders,
  }) async {
    try {
      if (!_initialized) await initialize();
      for (final key in keys) {
        await _notifications.cancel(_stableId(key));
      }
      if (reminders.isEmpty) return ReminderOutcome.none;
      final mode = await _scheduleMode();
      for (final reminder in reminders) {
        await _schedule(reminder, mode);
      }
      return await _outcomeFor(mode);
    } catch (error) {
      return _failure(subject, error);
    }
  }

  /// Brings the scheduled reminders in line with what is stored, asking
  /// Android only for what is needed: one listing, the removal of reminders
  /// that no longer apply and the ones still ahead, nearest first.
  Future<void> restoreReminders({
    required List<Task> tasks,
    required List<Note> notes,
  }) =>
      _guarded('reminder restoration', () async {
        if (!_initialized) await initialize();
        final now = AppTimeZone.now();
        final wanted = [
          for (final task in tasks) ..._remindersOf(task, now),
          for (final note in notes)
            if (note.lembrete != null)
              ..._noteReminder(
                  note.id, note.titulo, note.conteudo, note.lembrete!, now),
        ]..sort((a, b) => a.when.compareTo(b.when));

        final keptIds = {
          for (final item in wanted) _stableId(item.key),
          // Without exact alarms Android may still be about to deliver these.
          for (final task in tasks)
            if (task.isPendente || task.isEmExecucao) ...[
              if (!task.dataInicio
                  .subtract(Duration(minutes: task.avisoAntesMinutos))
                  .isAfter(now))
                _stableId('reminder:${task.id}'),
              if (!task.dataInicio.isAfter(now)) _stableId('start:${task.id}'),
            ],
          for (final note in notes)
            if (!(note.lembrete?.isAfter(now) ?? true))
              _stableId('note:${note.id}'),
        };
        for (final pending
            in await _notifications.pendingNotificationRequests()) {
          final payload = pending.payload ?? '';
          final isReminder = _reminderPayloads.any(payload.startsWith);
          if (isReminder && !keptIds.contains(pending.id)) {
            await _notifications.cancel(pending.id);
          }
        }

        if (wanted.isEmpty) return;
        final mode = await _scheduleMode();
        for (final reminder in wanted) {
          await _guarded(reminder.key, () => _schedule(reminder, mode));
        }
      });

  /// How long after its time a reminder may still be on its way.
  static const lateDelivery = Duration(hours: 24);

  static const _reminderPayloads = ['task:', 'task_start:', 'note:'];

  /// The notifications a task should have from [now] on.
  List<_Reminder> _remindersOf(Task task, DateTime now) {
    final start = task.dataInicio;
    if (!task.isPendente && !task.isEmExecucao) return const [];
    if (!start.isAfter(now)) return const [];
    if (task.remoteType != 'local' &&
        start.isAfter(now.add(_importedHorizon))) {
      return const [];
    }
    final minutesBefore = task.avisoAntesMinutos;
    final early = start.subtract(Duration(minutes: minutesBefore));
    return [
      if (minutesBefore > 0 && early.isAfter(now))
        (
          key: 'reminder:${task.id}',
          title: 'Tarefa em $minutesBefore minutos',
          body: task.titulo,
          when: early,
          details: _highPriorityDetails(
              'task_reminders',
              'Lembretes de Tarefas',
              'Notificações para lembrar de tarefas próximas'),
          payload: 'task:${task.id}',
        ),
      (
        key: 'start:${task.id}',
        title: 'Hora da tarefa! ⏰',
        body: task.titulo,
        when: start,
        details: _highPriorityDetails('task_start', 'Início de Tarefas',
            'Notificações no horário da tarefa'),
        payload: 'task_start:${task.id}',
      ),
    ];
  }

  List<_Reminder> _noteReminder(String noteId, String title, String content,
          DateTime when, DateTime now) =>
      [
        if (when.isAfter(now))
          (
            key: 'note:$noteId',
            title: title,
            body: content,
            when: when,
            details: _highPriorityDetails('note_reminders',
                'Lembretes de Notas', 'Notificações para lembretes de notas'),
            payload: 'note:$noteId',
          ),
      ];

  Future<void> _schedule(_Reminder reminder, AndroidScheduleMode mode) =>
      _zonedSchedule(
        key: reminder.key,
        title: reminder.title,
        body: reminder.body,
        when: reminder.when,
        mode: mode,
        details: reminder.details,
        payload: reminder.payload,
      );

  /// Exact alarms can be refused by the person or by Android itself. A late
  /// notification is better than none.
  Future<AndroidScheduleMode> _scheduleMode() async {
    final androidPlugin = _notifications.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    final exact = await androidPlugin?.canScheduleExactNotifications() ?? true;
    return exact
        ? AndroidScheduleMode.exactAllowWhileIdle
        : AndroidScheduleMode.inexactAllowWhileIdle;
  }

  Future<ReminderOutcome> _outcomeFor(AndroidScheduleMode mode) async {
    if (!await areNotificationsEnabled()) return ReminderOutcome.blocked;
    return mode == AndroidScheduleMode.exactAllowWhileIdle
        ? ReminderOutcome.scheduled
        : ReminderOutcome.delayed;
  }

  ReminderOutcome _failure(String subject, Object error) {
    if (kDebugMode) {
      debugPrint('Notification scheduling failed for $subject: $error');
    }
    return ReminderOutcome.failed;
  }

  Future<void> _zonedSchedule({
    required String key,
    required String title,
    required String body,
    required DateTime when,
    required AndroidScheduleMode mode,
    required NotificationDetails details,
    required String payload,
  }) =>
      _notifications.zonedSchedule(
        _stableId(key),
        title,
        body,
        AppTimeZone.inAppZone(when),
        details,
        androidScheduleMode: mode,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
        payload: payload,
      );

  NotificationDetails _highPriorityDetails(
          String channelId, String channelName, String description) =>
      NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: description,
          importance: Importance.high,
          priority: Priority.high,
          playSound: true,
          icon: '@mipmap/ic_launcher',
        ),
        iOS: const DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      );

  /// Agendar notificações do timer de execução
  Future<void> scheduleTimerNotifications({
    required String taskId,
    required String title,
    required DateTime endTime,
  }) =>
      _guarded('timer of $taskId', () async {
        if (!_initialized) await initialize();
        final now = AppTimeZone.now();
        if (!endTime.isAfter(now)) return;
        final mode = await _scheduleMode();

        await _zonedSchedule(
          key: 'end:$taskId',
          title: 'Tempo esgotado! ⏳',
          body: 'O tempo para "$title" terminou.',
          when: endTime,
          mode: mode,
          details: const NotificationDetails(
            android: AndroidNotificationDetails(
              'timer_end',
              'Término de Timer',
              channelDescription: 'Notificações de término de atividade',
              importance: Importance.max,
              priority: Priority.max,
              playSound: true,
              enableVibration: true,
              fullScreenIntent: true,
            ),
            iOS: DarwinNotificationDetails(
              presentAlert: true,
              presentSound: true,
              interruptionLevel: InterruptionLevel.timeSensitive,
            ),
          ),
          payload: 'timer_end:$taskId',
        );

        // Aviso de 5 minutos restantes (se houver tempo)
        final warningTime = endTime.subtract(const Duration(minutes: 5));
        if (!warningTime.isAfter(now)) return;
        await _zonedSchedule(
          key: 'warning:$taskId',
          title: '5 minutos restantes ⏱️',
          body: 'Finalize "$title" em breve.',
          when: warningTime,
          mode: mode,
          details: const NotificationDetails(
            android: AndroidNotificationDetails(
              'timer_warning',
              'Aviso de Timer',
              channelDescription: 'Avisos de pouco tempo restante',
              importance: Importance.high,
              priority: Priority.high,
            ),
            iOS: DarwinNotificationDetails(
              presentAlert: true,
              presentSound: true,
            ),
          ),
          payload: 'timer_warn:$taskId',
        );
      });

  /// Shows that the planned time is over, in place of the scheduled end
  /// notification, so the person sees a single alert.
  Future<void> showTimeExpired(Task task) =>
      _guarded('expiry of ${task.id}', () async {
        if (!_initialized) await initialize();
        final id = _stableId('end:${task.id}');
        await _notifications.cancel(id);
        await _notifications.show(
          id,
          'Tempo Esgotado! ⏰',
          "O tempo para '${task.titulo}' acabou. Deseja concluir ou continuar?",
          _highPriorityDetails('immediate', 'Notificações Imediatas',
              'Notificações instantâneas'),
          payload: '$focusPayloadPrefix${task.id}',
        );
      });

  /// Shows the focus timer counting down in the notification bar. Android
  /// itself does the counting, so nothing has to run in the app.
  Future<void> showFocusRunning(Task task, {required int elapsedSeconds}) {
    final end = AppTimeZone.now()
        .add(Duration(seconds: task.duracaoMinutos * 60 - elapsedSeconds));
    final hour = end.hour.toString().padLeft(2, '0');
    final minute = end.minute.toString().padLeft(2, '0');
    return _showFocus(
      task,
      body: 'Modo foco · termina às $hour:$minute',
      countDownTo: end,
      actions: const [
        AndroidNotificationAction(focusPauseAction, 'Pausar',
            cancelNotification: false),
        _completeFocusButton,
      ],
    );
  }

  /// Shows the same notification standing still.
  Future<void> showFocusPaused(Task task, {required int elapsedSeconds}) {
    final remaining = task.duracaoMinutos * 60 - elapsedSeconds;
    final time = _minutesAndSeconds(remaining.abs());
    return _showFocus(
      task,
      body: remaining >= 0
          ? 'Em pausa · faltam $time'
          : 'Em pausa · tempo extra $time',
      actions: const [
        AndroidNotificationAction(focusResumeAction, 'Retomar',
            cancelNotification: false),
        _completeFocusButton,
      ],
    );
  }

  static const _completeFocusButton = AndroidNotificationAction(
      focusCompleteAction, 'Concluir',
      cancelNotification: false);

  static String _minutesAndSeconds(int seconds) =>
      '${(seconds ~/ 60).toString().padLeft(2, '0')}:'
      '${(seconds % 60).toString().padLeft(2, '0')}';

  Future<void> _showFocus(
    Task task, {
    required String body,
    required List<AndroidNotificationAction> actions,
    DateTime? countDownTo,
  }) =>
      _guarded('focus timer of ${task.id}', () async {
        // Only Android has a counting notification with buttons.
        if (defaultTargetPlatform != TargetPlatform.android) return;
        if (!_initialized) await initialize();
        await _notifications.show(
          _stableId('focus:${task.id}'),
          task.titulo,
          body,
          NotificationDetails(
            android: AndroidNotificationDetails(
              'focus_timer',
              'Temporizador do modo foco',
              channelDescription: 'Tempo restante enquanto o modo foco corre',
              importance: Importance.low,
              priority: Priority.low,
              playSound: false,
              enableVibration: false,
              onlyAlertOnce: true,
              ongoing: true,
              autoCancel: false,
              category: AndroidNotificationCategory.stopwatch,
              showWhen: countDownTo != null,
              when: countDownTo?.millisecondsSinceEpoch,
              usesChronometer: countDownTo != null,
              chronometerCountDown: countDownTo != null,
              icon: '@mipmap/ic_launcher',
              actions: actions,
            ),
          ),
          payload: '$focusPayloadPrefix${task.id}',
        );
      });

  Future<void> cancelFocusNotification(String taskId) =>
      _cancelKeys(['focus'], taskId);

  /// Cancels every notification of a task.
  Future<void> cancelNotification(String taskId) =>
      _cancelKeys(['reminder', 'start', 'end', 'warning', 'focus'], taskId);

  /// Cancels only the focus timer notifications of a task.
  Future<void> cancelTimerNotifications(String taskId) =>
      _cancelKeys(['end', 'warning'], taskId);

  Future<void> cancelNoteReminder(String noteId) =>
      _cancelKeys(['note'], noteId);

  Future<void> _cancelKeys(List<String> kinds, String id) =>
      _guarded('cancellation for $id', () async {
        for (final kind in kinds) {
          await _notifications.cancel(_stableId('$kind:$id'));
        }
      });

  /// Notifications are a complement: a platform failure is logged and never
  /// interrupts the action that caused it.
  Future<void> _guarded(String subject, Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (kDebugMode) debugPrint('Notification skipped ($subject): $error');
    }
  }

  /// Cancelar todas as notificações
  Future<void> cancelAllNotifications() =>
      _guarded('cancel all', _notifications.cancelAll);

  /// Solicitar permissões (iOS)
  Future<bool> requestPermissions() async {
    if (!_initialized) await initialize();

    final result = await _notifications
        .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin>()
        ?.requestPermissions(
          alert: true,
          badge: true,
          sound: true,
        );

    return result ?? true;
  }

  /// Agendar notificações semanais (domingo às 20h)
  Future<void> scheduleWeeklyNotifications({
    required String userId,
    required Map<String, dynamic> weeklyStats,
  }) async {
    if (!_initialized) await initialize();

    final now = AppTimeZone.now();

    // Calcular próximo domingo às 20h
    final daysUntilSunday = (7 - now.weekday) % 7;
    final nextSunday =
        now.add(Duration(days: daysUntilSunday == 0 ? 7 : daysUntilSunday));
    final notificationTime = tz.TZDateTime(
      tz.local,
      nextSunday.year,
      nextSunday.month,
      nextSunday.day,
      20, // 20h
      0,
    );

    // Se já passou das 20h de domingo, agendar para próximo domingo
    final finalTime = notificationTime.isBefore(now)
        ? notificationTime.add(const Duration(days: 7))
        : notificationTime;

    final tarefasDefinidas = weeklyStats['tarefasDefinidas'] as int;
    final tarefasConcluidas = weeklyStats['tarefasConcluidas'] as int;
    final percentualConclusao = weeklyStats['percentualConclusao'] as int;

    String title = 'Resumo Semanal 📊';
    String body;

    if (tarefasDefinidas == 0) {
      body =
          'Nenhuma tarefa foi definida esta semana. Que tal planejar a próxima?';
    } else {
      body =
          'Definidas: $tarefasDefinidas | Concluídas: $tarefasConcluidas ($percentualConclusao%)';

      if (percentualConclusao >= 80) {
        body += ' 🎉 Excelente semana!';
      } else if (percentualConclusao >= 60) {
        body += ' 👍 Boa semana!';
      } else if (percentualConclusao >= 40) {
        body += ' 💪 Pode melhorar!';
      } else {
        body += ' 🎯 Foque na próxima semana!';
      }
    }

    await _notifications.zonedSchedule(
      _stableId('weekly_summary'),
      title,
      body,
      tz.TZDateTime.from(finalTime, tz.local),
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'weekly_summary',
          'Resumo Semanal',
          channelDescription:
              'Notificações com resumo semanal de produtividade',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          icon: '@mipmap/ic_launcher',
          styleInformation: BigTextStyleInformation(''),
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      ),
      androidScheduleMode: await _scheduleMode(),
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
      payload: 'weekly_summary:$userId',
    );
  }

  /// Agendar notificação de planejamento semanal (domingo às 19h)
  Future<void> scheduleWeeklyPlanningReminder({
    required String userId,
  }) async {
    if (!_initialized) await initialize();

    final now = AppTimeZone.now();

    // Calcular próximo domingo às 19h
    final daysUntilSunday = (7 - now.weekday) % 7;
    final nextSunday =
        now.add(Duration(days: daysUntilSunday == 0 ? 7 : daysUntilSunday));
    final notificationTime = tz.TZDateTime(
      tz.local,
      nextSunday.year,
      nextSunday.month,
      nextSunday.day,
      19, // 19h
      0,
    );

    // Se já passou das 19h de domingo, agendar para próximo domingo
    final finalTime = notificationTime.isBefore(now)
        ? notificationTime.add(const Duration(days: 7))
        : notificationTime;

    await _notifications.zonedSchedule(
      _stableId('weekly_planning'),
      'Hora de Planejar! 📅',
      'Reserve um tempo para organizar as tarefas da próxima semana.',
      tz.TZDateTime.from(finalTime, tz.local),
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'weekly_planning',
          'Planejamento Semanal',
          channelDescription: 'Lembretes para planejar a semana',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
          icon: '@mipmap/ic_launcher',
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      ),
      androidScheduleMode: await _scheduleMode(),
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
      payload: 'weekly_planning:$userId',
    );
  }

  /// Cancelar notificações semanais
  Future<void> cancelWeeklyNotifications() async {
    await _notifications.cancel(_stableId('weekly_summary'));
    await _notifications.cancel(_stableId('weekly_planning'));
  }
}
