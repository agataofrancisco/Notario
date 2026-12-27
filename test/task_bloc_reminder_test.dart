import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/task_bloc.dart';

import 'support/fake_notification_channel.dart';

class _Repository extends TaskRepository {
  @override
  Future<Task> create(Task task) async => task;
  @override
  Future<void> update(Task task) async {}
  @override
  Future<void> delete(String id) async {}
  @override
  Future<void> completeTask(String id, int tempoRealMinutos) async {}
  @override
  Future<void> skipTask(String id) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeNotificationChannel channel;
  late TaskBloc bloc;
  late DateTime start;

  Task task({int minutesBefore = 10, DateTime? at}) => Task(
        id: 't1',
        userId: 'user-1',
        titulo: 'Rever contrato',
        dataInicio: at ?? start,
        dataFim: (at ?? start).add(const Duration(minutes: 30)),
        duracaoMinutos: 30,
        prioridade: Prioridade.alta,
        avisoAntesMinutos: minutesBefore,
        criadoEm: start,
        atualizadoEm: start,
      );

  setUp(() {
    AppTimeZone.initialize();
    start = AppTimeZone.now().add(const Duration(hours: 1));
    channel = FakeNotificationChannel()..install();
    bloc = TaskBloc(
      repository: _Repository(),
      notificationService: NotificationService(),
    );
  });

  tearDown(() async {
    await bloc.close();
    channel.uninstall();
  });

  Future<TaskState> dispatch(TaskEvent event) {
    final next = bloc.stream.first;
    bloc.add(event);
    return next.timeout(const Duration(seconds: 5));
  }

  test('a future task is announced before and at its start', () async {
    await dispatch(TaskCreateRequested(task()));
    expect(channel.payloads, ['task:t1', 'task_start:t1']);
    expect(channel.timeOf('task:t1'),
        sameInstantAs(start.subtract(const Duration(minutes: 10))));
    expect(channel.timeOf('task_start:t1'), sameInstantAs(start));
  });

  test('without a reminder only the start is announced', () async {
    await dispatch(TaskCreateRequested(task(minutesBefore: 0)));
    expect(channel.payloads, ['task_start:t1']);
  });

  test('editing the start time replaces both notifications', () async {
    await dispatch(TaskCreateRequested(task()));
    final later = start.add(const Duration(hours: 2));
    await dispatch(TaskUpdateRequested(task(at: later)));
    expect(channel.scheduled, hasLength(2));
    expect(channel.timeOf('task_start:t1'), sameInstantAs(later));
  });

  for (final event in const <TaskEvent>[
    TaskCompleteRequested('t1', 20),
    TaskSkipRequested('t1'),
    TaskDeleteRequested('t1'),
  ]) {
    test('${event.runtimeType} cancels the notifications', () async {
      await dispatch(TaskCreateRequested(task()));
      await dispatch(event);
      expect(channel.payloads, isEmpty);
    });
  }

  test('without exact alarms the task is still announced and explained',
      () async {
    channel.exactAlarmsAllowed = false;
    final state = await dispatch(TaskCreateRequested(task()));
    expect(channel.payloads, ['task:t1', 'task_start:t1']);
    expect((state as TaskOperationSuccess).message, contains('atrasados'));
  });

  test('disabled notifications are explained', () async {
    channel.notificationsEnabled = false;
    final state = await dispatch(TaskCreateRequested(task()));
    expect((state as TaskOperationSuccess).message, contains('desligadas'));
  });

  test('Android declares the receivers that deliver and restore alarms', () {
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('.ScheduledNotificationReceiver"'));
    expect(manifest, contains('.ScheduledNotificationBootReceiver"'));
    expect(manifest, contains('.ActionBroadcastReceiver"'));
    expect(manifest, contains('android.intent.action.BOOT_COMPLETED'));
    expect(manifest, contains('RECEIVE_BOOT_COMPLETED'));
  });

  test('release builds keep the generic types the plugin stores', () {
    final gradle = File('android/app/build.gradle').readAsStringSync();
    expect(gradle, contains("'proguard-rules.pro'"));
    final rules = File('android/app/proguard-rules.pro').readAsStringSync();
    expect(rules, contains('-keepattributes Signature'));
    expect(rules, contains('extends com.google.gson.reflect.TypeToken'));
  });
}
