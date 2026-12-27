import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;

/// Stands in for the Android side of flutter_local_notifications, so tests
/// observe what the operating system would really have scheduled.
class FakeNotificationChannel {
  static const _channel =
      MethodChannel('dexterous.com/flutter/local_notifications');

  final Map<int, Map<Object?, Object?>> scheduled = {};
  final Map<int, Map<Object?, Object?>> shown = {};
  bool exactAlarmsAllowed = true;
  bool notificationsEnabled = true;
  bool failing = false;

  /// Every call that reached Android, to measure how much work was asked.
  final List<String> calls = [];
  int exactAlarmRequests = 0;

  /// Android refuses more concurrent alarms than this for one app.
  int alarmLimit = 500;

  /// Payload of the notification that launched the app, if any.
  String? launchPayload;

  /// Holds back the launch details until completed.
  Completer<void>? launchGate;

  bool failInitialization = false;

  /// Whether the last initialization registered the button callback.
  bool buttonsRegistered = false;

  void install() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, _handle);
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  }

  Future<void> tap(String payload) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(
        MethodCall('didReceiveNotificationResponse', {
          'notificationId': 1,
          'notificationResponseType': 0,
          'payload': payload,
        }),
      ),
      (_) {},
    );
  }

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'initialize':
        if (failInitialization) throw PlatformException(code: 'unavailable');
        buttonsRegistered =
            (call.arguments as Map).containsKey('callback_handle');
        return true;
      case 'requestNotificationsPermission':
        return true;
      case 'requestExactAlarmsPermission':
        exactAlarmRequests++;
        return true;
      case 'getNotificationAppLaunchDetails':
        await launchGate?.future;
        return {
          'notificationLaunchedApp': launchPayload != null,
          'notificationResponse': {
            'notificationId': 1,
            'notificationResponseType': 0,
            'payload': launchPayload,
          },
        };
      case 'areNotificationsEnabled':
        return notificationsEnabled;
      case 'canScheduleExactNotifications':
        return exactAlarmsAllowed;
    }
    if (failing) throw PlatformException(code: 'unavailable');
    final arguments = call.arguments as Map<Object?, Object?>?;
    switch (call.method) {
      case 'pendingNotificationRequests':
        return [
          for (final entry in scheduled.entries)
            {
              'id': entry.key,
              'title': entry.value['title'],
              'body': entry.value['body'],
              'payload': entry.value['payload'],
            },
        ];
      case 'zonedSchedule':
        final specifics =
            arguments!['platformSpecifics']! as Map<Object?, Object?>;
        final mode = specifics['scheduleMode']! as String;
        if (!exactAlarmsAllowed && !mode.startsWith('inexact')) {
          throw PlatformException(code: 'exact_alarms_not_permitted');
        }
        if (!scheduled.containsKey(arguments['id']) &&
            scheduled.length >= alarmLimit) {
          throw PlatformException(code: 'too_many_alarms');
        }
        scheduled[arguments['id']! as int] = {...arguments, 'mode': mode};
      case 'cancel':
        scheduled.remove(arguments!['id']);
        shown.remove(arguments['id']);
      case 'cancelAll':
        scheduled.clear();
        shown.clear();
      case 'show':
        shown[arguments!['id']! as int] = arguments;
    }
    return null;
  }

  /// The focus timer currently in the notification bar, if any.
  Map<Object?, Object?>? get focusTimer {
    final matches = shown.values.where((n) =>
        (n['platformSpecifics']! as Map)['channelId'] == 'focus_timer');
    return matches.isEmpty ? null : matches.single;
  }

  List<String> get payloads =>
      scheduled.values.map((n) => n['payload']! as String).toList()..sort();

  Map<Object?, Object?> byPayload(String payload) =>
      scheduled.values.singleWhere((n) => n['payload'] == payload);

  DateTime timeOf(String payload) {
    final entry = byPayload(payload);
    expect(entry['timeZoneName'], AppTimeZone.id);
    final wall = DateTime.parse('${entry['scheduledDateTime']}Z');
    return tz.TZDateTime(tz.getLocation(AppTimeZone.id), wall.year, wall.month,
        wall.day, wall.hour, wall.minute, wall.second);
  }
}

/// Drops sub-second precision, which the platform channel does not carry.
DateTime toSecond(DateTime value) => DateTime.fromMillisecondsSinceEpoch(
    value.millisecondsSinceEpoch ~/ 1000 * 1000,
    isUtc: true);

Matcher sameInstantAs(DateTime expected) => predicate<DateTime>(
    (actual) => toSecond(actual).isAtSameMomentAs(toSecond(expected)),
    'is the same instant as ${expected.toUtc()}');
