import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/features/tasks/data/repositories/task_repository.dart';
import 'package:notario/features/tasks/domain/entities/task.dart';
import 'package:notario/features/tasks/presentation/bloc/execution_bloc.dart';
import 'package:notario/features/tasks/presentation/screens/execution_screen.dart';

import 'support/fake_notification_channel.dart';

class _Tasks extends TaskRepository {
  int elapsed = 0;
  @override
  Future<void> startTask(String id) async {}
  @override
  Future<int> startFocusSession(String taskId) async => elapsed;
  @override
  Future<void> pauseFocusSession(String taskId, int elapsedSeconds) async {}
}

void main() {
  late FakeNotificationChannel channel;
  late _Tasks tasks;

  Task task() {
    final start = AppTimeZone.now();
    return Task(
      id: 't1',
      userId: 'user-1',
      titulo: 'Rever contrato',
      dataInicio: start,
      dataFim: start.add(const Duration(minutes: 30)),
      duracaoMinutos: 30,
      prioridade: Prioridade.alta,
      criadoEm: start,
      atualizadoEm: start,
    );
  }

  setUp(() {
    AppTimeZone.initialize();
    channel = FakeNotificationChannel()..install();
    tasks = _Tasks();
  });
  tearDown(() => channel.uninstall());

  Future<void> pumpFocus(WidgetTester tester) async {
    await tester.pumpWidget(RepositoryProvider<TaskRepository>.value(
      value: tasks,
      child: MaterialApp(home: ExecutionScreen(task: task())),
    ));
    await tester.pump();
    await tester.pump();
  }

  /// Lets real time pass, since the timer reads the clock.
  Future<void> wait(WidgetTester tester, int milliseconds) async {
    await tester.runAsync(
        () => Future<void>.delayed(Duration(milliseconds: milliseconds)));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
  }

  void hide(WidgetTester tester) {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  void show(WidgetTester tester) {
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  String clock(WidgetTester tester) => tester
      .widgetList<Text>(find.byType(Text))
      .map((text) => text.data ?? '')
      .firstWhere(RegExp(r'^\d\d:\d\d$').hasMatch);

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }

  testWidgets('each second only rebuilds the clock', (tester) async {
    await pumpFocus(tester);
    final before = clock(tester);
    final title = tester.widget(find.text('Rever contrato'));
    final button = tester.widget(find.byType(FilledButton));

    await wait(tester, 1100);
    expect(clock(tester), isNot(before));
    expect(tester.widget(find.text('Rever contrato')), same(title));
    expect(tester.widget(find.byType(FilledButton)), same(button));

    // Pausing still changes the buttons.
    await tester.tap(find.text('Pausar'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Retomar'), findsOneWidget);
    expect(find.text('Sessão pausada'), findsOneWidget);
    await close(tester);
  });

  testWidgets('nothing ticks while the app is not on screen', (tester) async {
    await pumpFocus(tester);
    final before = clock(tester);
    var updates = 0;
    final updating = tester
        .element(find.text('Rever contrato'))
        .read<ExecutionBloc>()
        .stream
        .listen((_) => updates++);
    addTearDown(updating.cancel);

    hide(tester);
    await wait(tester, 1100);
    await wait(tester, 100);
    expect(updates, 0);

    show(tester);
    await tester.pump();
    await tester.pump();
    expect(clock(tester), isNot(before));
    await close(tester);
  });

  testWidgets('the end is still announced on time out of sight',
      (tester) async {
    tasks.elapsed = 30 * 60 - 1;
    await pumpFocus(tester);
    hide(tester);
    final alerts = channel.calls.where((c) => c == 'show').length;
    await wait(tester, 1100);
    expect(channel.calls.where((c) => c == 'show').length, alerts + 1);
    await wait(tester, 1100);
    expect(channel.calls.where((c) => c == 'show').length, alerts + 1);
    show(tester);
    await close(tester);
  });

  testWidgets('coming back after the end does not alert again',
      (tester) async {
    tasks.elapsed = 30 * 60 - 1;
    await pumpFocus(tester);
    hide(tester);
    await wait(tester, 1100);
    channel.shown.clear(); // The scheduled alert was seen and dismissed.
    show(tester);
    await wait(tester, 0);
    expect(find.text('TEMPO EXTRA'), findsNothing); // Exactly at zero.
    expect(channel.shown, isEmpty);
    await close(tester);
  });
}
