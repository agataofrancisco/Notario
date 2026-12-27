import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/google_calendar_service.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';

import 'support/fake_notification_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = NotificationService();
  late FakeNotificationChannel channel;

  Task task({
    Duration startsIn = const Duration(hours: 1),
    int minutesBefore = 10,
    EstadoTarefa state = EstadoTarefa.pendente,
  }) {
    final start = AppTimeZone.now().add(startsIn);
    return Task(
      id: 't1',
      userId: 'user-1',
      titulo: 'Rever contrato',
      dataInicio: start,
      dataFim: start.add(const Duration(minutes: 30)),
      duracaoMinutos: 30,
      prioridade: Prioridade.alta,
      avisoAntesMinutos: minutesBefore,
      estado: state,
      criadoEm: start,
      atualizadoEm: start,
    );
  }

  setUp(() {
    AppTimeZone.initialize();
    channel = FakeNotificationChannel()..install();
  });
  tearDown(() => channel.uninstall());

  test('a reminder already in the past leaves only the start', () async {
    final outcome = await service.scheduleTaskNotifications(
        task(startsIn: const Duration(minutes: 5)));
    expect(outcome, ReminderOutcome.scheduled);
    expect(channel.payloads, ['task_start:t1']);
  });

  test('a started task has nothing to schedule', () async {
    final outcome = await service.scheduleTaskNotifications(
        task(startsIn: const Duration(minutes: -5)));
    expect(outcome, ReminderOutcome.none);
    expect(channel.payloads, isEmpty);
  });

  test('a finished task loses the notifications it had', () async {
    for (final state in [
      EstadoTarefa.concluida,
      EstadoTarefa.pulada,
      EstadoTarefa.cancelada,
    ]) {
      await service.scheduleTaskNotifications(task());
      expect(channel.payloads, hasLength(2));
      final outcome =
          await service.scheduleTaskNotifications(task(state: state));
      expect(outcome, ReminderOutcome.none);
      expect(channel.payloads, isEmpty, reason: state.name);
    }
  });

  test('each problem has its own outcome', () async {
    channel.exactAlarmsAllowed = false;
    expect(await service.scheduleTaskNotifications(task()),
        ReminderOutcome.delayed);
    expect(channel.byPayload('task_start:t1')['mode'], 'inexactAllowWhileIdle');
    channel.notificationsEnabled = false;
    expect(await service.scheduleTaskNotifications(task()),
        ReminderOutcome.blocked);
    channel.failing = true;
    expect(await service.scheduleTaskNotifications(task()),
        ReminderOutcome.failed);
  });

  test('exact alarms are used when allowed', () async {
    await service.scheduleTaskNotifications(task());
    expect(channel.byPayload('task_start:t1')['mode'], 'exactAllowWhileIdle');
  });

  test('weekly planning also works without exact alarms', () async {
    channel.exactAlarmsAllowed = false;
    await service.scheduleWeeklyPlanningReminder(userId: 'user-1');
    expect(channel.payloads, ['weekly_planning:user-1']);
  });

  group('Calendar event', () {
    // 09:00 in Luanda.
    final start = DateTime.utc(2026, 12, 30, 8);

    for (final minutes in [30, 5]) {
      test('reminds $minutes minutes before, in Luanda time', () {
        final event = GoogleCalendarService.buildTaskEvent(
          title: 'Rever contrato',
          description: null,
          startTime: start,
          durationMinutes: 45,
          reminderMinutes: minutes,
        );
        expect(event.start!.timeZone, 'Africa/Luanda');
        expect(event.end!.timeZone, 'Africa/Luanda');
        expect(event.start!.dateTime, DateTime.utc(2026, 12, 30, 8));
        expect(event.end!.dateTime, DateTime.utc(2026, 12, 30, 8, 45));
        expect(event.reminders!.useDefault, isFalse);
        expect(event.reminders!.overrides!.single.minutes, minutes);
      });
    }

    test('has no reminder when the task has none', () {
      final event = GoogleCalendarService.buildTaskEvent(
        title: 'Rever contrato',
        description: null,
        startTime: start,
        durationMinutes: 45,
        reminderMinutes: 0,
      );
      expect(event.reminders!.useDefault, isFalse);
      expect(event.reminders!.overrides, isEmpty);
    });
  });
}
