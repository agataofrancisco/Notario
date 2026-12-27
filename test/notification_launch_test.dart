import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:notario/app.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/auth_service.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/auth/presentation/bloc/auth_bloc.dart';
import 'package:notario/features/auth/presentation/bloc/auth_event.dart';
import 'package:notario/features/auth/presentation/bloc/auth_state.dart';
import 'package:notario/features/tasks/presentation/screens/task_list_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_notification_channel.dart';

class _User implements User {
  @override
  String get uid => 'user-1';
  @override
  String? get email => 'user@example.com';
  @override
  String? get displayName => 'Test User';
  @override
  String? get photoURL => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FirebaseAuth implements FirebaseAuth {
  @override
  User? get currentUser => _User();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AuthService extends AuthService {
  _AuthService() : super(auth: _FirebaseAuth());
  @override
  Future<void> signOut() async {}
}

// NotificationService is a singleton, so the launch is exercised once, in a
// file of its own.
void main() {
  testWidgets('a tap that launched the app opens after sign-in',
      (tester) async {
    AppTimeZone.initialize();
    await initializeDateFormatting('pt_PT', null);
    final channel = FakeNotificationChannel()
      ..launchPayload = 'task:t1'
      ..install();
    addTearDown(channel.uninstall);

    await NotificationService().initialize();
    expect(channel.exactAlarmRequests, 1);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('exact_alarms_permission_asked_v1'), isTrue);

    await tester.pumpWidget(
        NotarioApp(prefs: prefs, authService: _AuthService()));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      // The dashboard underneath needs Firebase, which tests do not have.
      final error = tester.takeException();
      expect(error, anyOf(isNull, isA<FirebaseException>()));
    }
    expect(find.byType(TaskListScreen), findsOneWidget);
    expect(NotificationService().takePendingPayload(), isNull);
    await tester.pumpWidget(const SizedBox());
    // Disposing that dashboard fails for the same reason.
    expect(tester.takeException(), anyOf(isNull, isA<TypeError>()));
    await tester.pump(const Duration(seconds: 1));
  });

  test('signing out removes every scheduled notification', () async {
    AppTimeZone.initialize();
    final channel = FakeNotificationChannel()..install();
    addTearDown(channel.uninstall);
    await NotificationService().scheduleNoteReminder(
      noteId: 'n1',
      title: 'Ligar ao cliente',
      content: 'Confirmar a escritura',
      reminderTime: DateTime.now().add(const Duration(hours: 1)),
    );
    expect(channel.payloads, ['note:n1']);

    final bloc = AuthBloc(
      authService: _AuthService(),
      prefs: await SharedPreferences.getInstance(),
    );
    addTearDown(bloc.close);
    final signedOut = bloc.stream.firstWhere((s) => s is AuthUnauthenticated);
    bloc.add(AuthLogoutRequested());
    await signedOut;
    expect(channel.payloads, isEmpty);
  });
}
