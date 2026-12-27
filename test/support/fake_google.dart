import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:notario/core/services/auth_service.dart';
import 'package:notario/core/services/google_calendar_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Answers like the Calendar and Tasks APIs, with the filters the app uses.
class FakeGoogle implements GoogleSignIn {
  /// Events per calendar, as the API returns them.
  final Map<String, List<Map<String, Object?>>> calendars = {'main': []};

  /// Tasks per list.
  final Map<String, List<Map<String, Object?>>> taskLists = {'inbox': []};

  /// Calendars that answer with an error instead.
  final Map<String, int> failingCalendars = {};
  bool tasksFail = false;

  /// Requests with an older token are refused.
  int validToken = 1;
  int _token = 1;
  bool refuseRenewal = false;
  int calendarsPerPage = 100;
  final List<http.Request> requests = [];

  Iterable<http.Request> get writes =>
      requests.where((request) => request.method != 'GET');

  Future<GoogleCalendarService> connect() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(
        GoogleCalendarService.connectionPreferenceKey, true);
    return GoogleCalendarService(
      authService: AuthService(auth: _SignedOut(), googleSignIn: this),
      preferences: preferences,
      createClient: () => MockClient(_answer),
    );
  }

  Map<String, Object?> task(String id) => taskLists.values
      .expand((tasks) => tasks)
      .singleWhere((task) => task['id'] == id);

  Future<http.Response> _answer(http.Request request) async {
    requests.add(request);
    final token = int.parse(
        request.headers['Authorization']!.replaceFirst('Bearer token-', ''));
    if (token < validToken) {
      return http.Response('{}', 401,
          headers: {'www-authenticate': 'Bearer error="invalid_token"'});
    }
    final path = request.url.pathSegments;
    final query = request.url.queryParameters;
    if (path.contains('calendarList')) return _calendarList(query);
    if (path.last == 'events') return _events(path[path.length - 2], query);
    if (tasksFail) return _error(403);
    if (path.last == 'lists') {
      return _json({
        'items': [
          for (final id in taskLists.keys) {'id': id}
        ]
      });
    }
    final list = taskLists[path[path.indexOf('lists') + 1]]!;
    if (path.last == 'tasks') return _tasks(list, query);
    final index = list.indexWhere((task) => task['id'] == path.last);
    if (index < 0) return _error(404);
    if (request.method != 'GET') {
      list[index] = (jsonDecode(request.body) as Map).cast<String, Object?>();
    }
    return _json(list[index]);
  }

  http.Response _calendarList(Map<String, String> query) {
    final ids = [...calendars.keys, ...failingCalendars.keys];
    final start = int.parse(query['pageToken'] ?? '0');
    final end = start + calendarsPerPage;
    return _json({
      'items': [
        for (final id in ids.skip(start).take(calendarsPerPage)) {'id': id}
      ],
      if (end < ids.length) 'nextPageToken': '$end',
    });
  }

  http.Response _events(String calendar, Map<String, String> query) {
    final failure = failingCalendars[calendar];
    if (failure != null) return _error(failure);
    DateTime moment(Object? value) {
      final map = value! as Map;
      return DateTime.parse('${map['dateTime'] ?? '${map['date']}T00:00:00Z'}');
    }

    final from = DateTime.parse(query['timeMin']!);
    final to = DateTime.parse(query['timeMax']!);
    final since = query['updatedMin'];
    return _json({
      'items': [
        for (final event in calendars[calendar]!)
          if (event['status'] == 'cancelled'
              ? since != null
              : moment(event['end']).isAfter(from) &&
                  moment(event['start']).isBefore(to) &&
                  (since == null || event['changed'] == true))
            event,
      ]
    });
  }

  http.Response _tasks(
      List<Map<String, Object?>> list, Map<String, String> query) {
    bool within(Object? value, String? min, String? max) {
      if (min == null && max == null) return true;
      if (value == null) return false;
      final moment = DateTime.parse('$value');
      return !moment.isBefore(DateTime.parse(min!)) &&
          moment.isBefore(DateTime.parse(max!));
    }

    return _json({
      'items': [
        for (final task in list)
          if (task['status'] != 'completed' ||
              (query['showCompleted'] == 'true' &&
                  query['showHidden'] == 'true'))
            if (within(task['due'], query['dueMin'], query['dueMax']) &&
                within(task['completed'], query['completedMin'],
                    query['completedMax']))
              task,
      ]
    });
  }

  static http.Response _json(Object body) => http.Response.bytes(
      utf8.encode(jsonEncode(body)), 200,
      headers: {'content-type': 'application/json; charset=utf-8'});

  static http.Response _error(int status) => http.Response(
      jsonEncode({
        'error': {'code': status, 'message': 'refused'}
      }),
      status,
      headers: {'content-type': 'application/json'});

  @override
  late final GoogleSignInAccount currentUser = _Account(this);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Account implements GoogleSignInAccount {
  const _Account(this._google);
  final FakeGoogle _google;

  @override
  Future<GoogleSignInAuthentication> get authentication async =>
      _Authentication('token-${_google._token}');
  @override
  Future<void> clearAuthCache() async {
    if (!_google.refuseRenewal) _google._token = _google.validToken;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Authentication implements GoogleSignInAuthentication {
  _Authentication(this.accessToken);
  @override
  final String accessToken;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SignedOut implements FirebaseAuth {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, Object?> googleEvent(String id, String start, String end,
    {String title = 'Evento', bool changed = false}) {
  Map<String, Object?> moment(String value) =>
      value.contains('T') ? {'dateTime': value} : {'date': value};
  return {
    'id': id,
    'status': 'confirmed',
    'summary': title,
    'start': moment(start),
    'end': moment(end),
    'changed': changed,
  };
}

Map<String, Object?> googleTask(String id,
        {String? due, String? completed, String title = 'Tarefa'}) =>
    {
      'id': id,
      'title': title,
      'status': completed == null ? 'needsAction' : 'completed',
      if (due != null) 'due': '${due}T00:00:00.000Z',
      if (completed != null) 'completed': completed,
      if (completed != null) 'hidden': true,
    };
