import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:firebase_core/firebase_core.dart';
import 'firebase_options.dart';
import 'core/di/injection.dart';
import 'core/services/notification_service.dart';
import 'core/config/app_timezone.dart';
import 'app.dart';
import 'focus_notification_actions.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  AppTimeZone.initialize();

  // Started before the first frame but never waited for: a permission dialog
  // must not hold back the first screen.
  final notifications = NotificationService();
  // A failure here is retried when the permissions are requested.
  notifications.initialize(onBackgroundAction: onFocusNotificationAction)
      .ignore();
  listenForFocusActions();

  final (_, _, prefs, _) = await (
    Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform),
    initializeDateFormatting('pt_PT', null),
    SharedPreferences.getInstance(),
    configureDependencies(),
  ).wait;

  runApp(NotarioApp(prefs: prefs));

  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await notifications.requestPermissions();
    } catch (error) {
      debugPrint('Notifications unavailable: $error');
    }
  });
}
