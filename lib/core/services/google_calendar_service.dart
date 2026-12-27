import 'package:googleapis/calendar/v3.dart' as calendar;
import 'package:googleapis/tasks/v1.dart' as google_tasks;
import 'package:googleapis_auth/auth_io.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config/app_timezone.dart';
import 'auth_service.dart';
import 'google_task_time_mapper.dart';

enum GoogleCalendarFailure {
  disconnected,
  permissionDenied,
  reauthorizationRequired,
  remote
}

class GoogleCalendarException implements Exception {
  final GoogleCalendarFailure failure;
  final String message;

  const GoogleCalendarException(this.failure, this.message);

  @override
  String toString() => message;
}

/// Events read from every calendar. [complete] is false when a calendar could
/// not be read, so nothing can be concluded about what is missing.
/// [temporaryFailure] tells whether reading again later may help, unlike with
/// a calendar that is gone or closed to this account.
class GoogleEvents {
  final List<calendar.Event> events;
  final bool complete;
  final GoogleCalendarException? temporaryFailure;

  const GoogleEvents(this.events,
      {required this.complete, this.temporaryFailure});
}

/// Serviço para integração com Google Calendar
class GoogleCalendarService {
  static const connectionPreferenceKey = 'google_calendar_connected_v1';
  static const _calendarScopes = AuthService.calendarScopes;
  static const _requestTimeout = Duration(seconds: 20);

  GoogleCalendarService({
    required AuthService authService,
    required SharedPreferences preferences,
    http.Client Function()? createClient,
  })  : _createClient = createClient ?? http.Client.new,
        _authService = authService,
        _googleSignIn = authService.googleSignIn,
        _preferences = preferences;

  final AuthService _authService;
  final GoogleSignIn _googleSignIn;
  final SharedPreferences _preferences;

  final http.Client Function() _createClient;

  calendar.CalendarApi? _calendarApi;

  /// Runs a request and, if Google says the authorization expired, renews it
  /// and tries once more. Access tokens last about an hour.
  Future<T> _withAuthorization<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on GoogleCalendarException catch (error) {
      final account = _googleSignIn.currentUser;
      if (error.failure != GoogleCalendarFailure.reauthorizationRequired ||
          account == null ||
          !await isConnected) {
        rethrow;
      }
      _calendarApi = null;
      await account.clearAuthCache();
      return request();
    }
  }

  GoogleCalendarException _failure(Object error, String message) =>
      switch (error) {
        GoogleCalendarException() => error,
        AccessDeniedException() => _apiException(401, error),
        calendar.DetailedApiRequestError() =>
          _apiException(error.status, error),
        _ => GoogleCalendarException(
            GoogleCalendarFailure.remote, '$message: $error'),
      };

  GoogleCalendarException _apiException(int? status, Object error) {
    if (status == 401) {
      return const GoogleCalendarException(
        GoogleCalendarFailure.reauthorizationRequired,
        'A autorização Google expirou. Liga o Calendar novamente.',
      );
    }
    if (status == 403) {
      return const GoogleCalendarException(
        GoogleCalendarFailure.permissionDenied,
        'O Google recusou o acesso ao Calendar ou às Tasks. Verifica as permissões.',
      );
    }
    return GoogleCalendarException(
        GoogleCalendarFailure.remote, 'Falha na API Google ($status): $error');
  }

  Future<bool> get isConnected async =>
      _preferences.getBool(connectionPreferenceKey) ?? false;

  Future<bool> connect() async {
    try {
      final granted = await _authService.requestCalendarAccess();
      if (!granted) {
        throw const GoogleCalendarException(
          GoogleCalendarFailure.permissionDenied,
          'Acesso ao Google Calendar não autorizado.',
        );
      }
      await _preferences.setBool(connectionPreferenceKey, true);
      _calendarApi = null;
      return true;
    } on GoogleCalendarException {
      rethrow;
    } catch (error) {
      throw GoogleCalendarException(GoogleCalendarFailure.remote,
          'Não foi possível ligar o Calendar: $error');
    }
  }

  Future<void> disconnect() async {
    await _preferences.setBool(connectionPreferenceKey, false);
    _calendarApi = null;
    try {
      await _authService.disconnectGoogleAccess();
    } catch (error) {
      if (kDebugMode) debugPrint('Calendar disconnected locally: $error');
    }
  }

  Future<void> _ensureWriteAccess() async {
    if (!await isConnected) {
      throw const GoogleCalendarException(
        GoogleCalendarFailure.disconnected,
        'Liga o Google Calendar nas definições da agenda para sincronizar.',
      );
    }
  }

  /// Generated Google API models have represented all-day `date` as either a
  /// String or DateTime across versions/platforms. Accept both forms.
  static DateTime? parseGoogleDate(Object? value) {
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  /// Inicializar API do Calendar com autenticação
  Future<void> initialize() async {
    final credentials = await _credentialsForCurrentAccount();
    final client = authenticatedClient(_createClient(), credentials);
    _calendarApi = calendar.CalendarApi(client);
  }

  Future<AccessCredentials> _credentialsForCurrentAccount() async {
    if (!await isConnected) {
      throw const GoogleCalendarException(
        GoogleCalendarFailure.disconnected,
        'Google Calendar não está ligado.',
      );
    }
    final account =
        _googleSignIn.currentUser ?? await _googleSignIn.signInSilently();
    if (account == null) {
      await _preferences.setBool(connectionPreferenceKey, false);
      throw const GoogleCalendarException(
        GoogleCalendarFailure.reauthorizationRequired,
        'A sessão Google expirou. Liga o Calendar novamente.',
      );
    }

    // Web needs an explicit scope validity check; mobile keeps the user's
    // granted scopes with the same Google account session.
    if (kIsWeb) {
      final alreadyGranted =
          await _googleSignIn.canAccessScopes(_calendarScopes);
      if (!alreadyGranted) {
        await _preferences.setBool(connectionPreferenceKey, false);
        throw const GoogleCalendarException(
          GoogleCalendarFailure.reauthorizationRequired,
          'A autorização do Google expirou. Liga o Calendar novamente.',
        );
      }
    }

    final authentication = await account.authentication;
    final accessToken = authentication.accessToken;
    if (accessToken == null || accessToken.isEmpty) {
      await _preferences.setBool(connectionPreferenceKey, false);
      throw const GoogleCalendarException(
        GoogleCalendarFailure.reauthorizationRequired,
        'Não foi possível obter autorização. Liga o Calendar novamente.',
      );
    }
    return AccessCredentials(
      AccessToken(
        'Bearer',
        accessToken,
        DateTime.now().toUtc().add(const Duration(hours: 1)),
      ),
      null,
      _calendarScopes,
    );
  }

  /// Reads the events of every calendar within an interval whose boundaries
  /// are derived from Africa/Luanda.
  ///
  /// With [updatedSince], only events changed after that moment are returned,
  /// including the ones deleted since, with status `cancelled`.
  Future<GoogleEvents> getEventsForRange(
          DateTime startInclusive, DateTime endExclusive,
          {DateTime? updatedSince}) =>
      _withAuthorization(
          () => _readEvents(startInclusive, endExclusive, updatedSince));

  Future<GoogleEvents> _readEvents(DateTime startInclusive,
      DateTime endExclusive, DateTime? updatedSince) async {
    try {
      if (_calendarApi == null) await initialize();
      final events = <calendar.Event>[];
      final calendarIds = await _calendarIds();
      GoogleCalendarException? firstFailure;
      GoogleCalendarException? temporaryFailure;
      var calendarsRead = 0;
      for (final calendarId in calendarIds) {
        try {
          String? pageToken;
          do {
            final result = await _calendarApi!.events
                .list(
                  calendarId,
                  timeMin: startInclusive.toUtc(),
                  timeMax: endExclusive.toUtc(),
                  updatedMin: updatedSince?.toUtc(),
                  singleEvents: true,
                  orderBy: 'startTime',
                  showDeleted: false,
                  maxResults: 2500,
                  pageToken: pageToken,
                )
                .timeout(_requestTimeout);
            events.addAll(result.items ?? const []);
            pageToken = result.nextPageToken;
          } while (pageToken != null && pageToken.isNotEmpty);
          calendarsRead++;
        } catch (error) {
          // One calendar with a problem must not hide the others.
          final failure = _failure(error, 'Erro ao buscar eventos');
          if (failure.failure ==
              GoogleCalendarFailure.reauthorizationRequired) {
            throw failure;
          }
          firstFailure ??= failure;
          final status =
              error is calendar.DetailedApiRequestError ? error.status : null;
          if (!const [403, 404, 410].contains(status)) {
            temporaryFailure ??= failure;
          }
          if (kDebugMode) debugPrint('Calendar skipped: $error');
        }
      }
      if (calendarsRead == 0 && firstFailure != null) throw firstFailure;
      return GoogleEvents(events,
          complete: firstFailure == null, temporaryFailure: temporaryFailure);
    } catch (error) {
      throw _failure(error, 'Erro ao buscar eventos');
    }
  }

  Future<Set<String>> _calendarIds() async {
    final ids = <String>{};
    String? pageToken;
    do {
      final page = await _calendarApi!.calendarList
          .list(
              showHidden: false,
              minAccessRole: 'reader',
              maxResults: 250,
              pageToken: pageToken)
          .timeout(_requestTimeout);
      for (final entry in page.items ?? const <calendar.CalendarListEntry>[]) {
        if (entry.id != null && entry.hidden != true) ids.add(entry.id!);
      }
      pageToken = page.nextPageToken;
    } while (pageToken != null && pageToken.isNotEmpty);
    return ids.isEmpty ? {'primary'} : ids;
  }

  /// Reads the Google Tasks of an interval, done or not. Undated tasks count
  /// as today's while open and as the day they were completed afterwards.
  Future<List<google_tasks.Task>> getTasksForRange(
          DateTime startInclusive, DateTime endExclusive) =>
      _withTasksApi('Erro ao buscar Tasks', (api) async {
        final start = startInclusive.toUtc();
        final end = endExclusive.toUtc();
        // A due date is a civil day at midnight UTC, whatever the time zone.
        // Ask for a day more on each side and choose precisely below.
        const margin = Duration(days: 1);
        final dueFrom = start.subtract(margin).toIso8601String();
        final dueTo = end.add(margin).toIso8601String();
        final found = <String, google_tasks.Task>{};

        Future<void> read(
            Future<google_tasks.Tasks> Function(String? pageToken) list) async {
          String? pageToken;
          do {
            final page = await list(pageToken).timeout(_requestTimeout);
            for (final task in page.items ?? const <google_tasks.Task>[]) {
              final planned = GoogleTaskTimeMapper.startOf(task);
              if (task.id == null ||
                  planned.isBefore(start) ||
                  !planned.isBefore(end)) {
                continue;
              }
              found[task.id!] = task;
            }
            pageToken = page.nextPageToken;
          } while (pageToken != null && pageToken.isNotEmpty);
        }

        // Asking for everything at once would bring years of finished tasks.
        await for (final listId in _taskListIds(api)) {
          await read((page) => api.tasks.list(listId,
              showCompleted: false, maxResults: 100, pageToken: page));
          await read((page) => api.tasks.list(listId,
              showCompleted: true,
              showHidden: true,
              dueMin: dueFrom,
              dueMax: dueTo,
              maxResults: 100,
              pageToken: page));
          await read((page) => api.tasks.list(listId,
              showCompleted: true,
              showHidden: true,
              completedMin: start.toIso8601String(),
              completedMax: end.toIso8601String(),
              maxResults: 100,
              pageToken: page));
        }
        return found.values.toList();
      });

  /// Which of these tasks no longer exist in any list.
  Future<Set<String>> deletedGoogleTasks(Set<String> ids) =>
      _withTasksApi('Erro ao confirmar as tarefas Google', (api) async {
        final missing = {...ids};
        await for (final listId in _taskListIds(api)) {
          for (final id in missing.toList()) {
            try {
              final task =
                  await api.tasks.get(listId, id).timeout(_requestTimeout);
              if (task.deleted != true) missing.remove(id);
            } on google_tasks.DetailedApiRequestError catch (error) {
              if (error.status != 404) rethrow;
            }
          }
        }
        return missing;
      });

  /// Completes or reopens a Google Task. A task completed in Google after
  /// [changedAt] is not reopened. A task that no longer exists needs nothing.
  Future<void> setGoogleTaskDone(String taskId,
      {required bool done, required DateTime changedAt}) async {
    await _ensureWriteAccess();
    await _withTasksApi('Erro ao actualizar a tarefa Google', (api) async {
      await for (final listId in _taskListIds(api)) {
        final google_tasks.Task task;
        try {
          task = await api.tasks.get(listId, taskId).timeout(_requestTimeout);
        } on google_tasks.DetailedApiRequestError catch (error) {
          if (error.status == 404) continue; // It is in another list.
          rethrow;
        }
        final isDone = task.status == 'completed';
        if (isDone == done) return;
        final completed = DateTime.tryParse(task.completed ?? '');
        if (!done && completed != null && completed.isAfter(changedAt)) return;
        task
          ..status = done ? 'completed' : 'needsAction'
          ..completed = done ? changedAt.toUtc().toIso8601String() : null;
        await api.tasks.update(task, listId, taskId).timeout(_requestTimeout);
        return;
      }
    });
  }

  Stream<String> _taskListIds(google_tasks.TasksApi api) async* {
    String? pageToken;
    do {
      final page = await api.tasklists
          .list(maxResults: 100, pageToken: pageToken)
          .timeout(_requestTimeout);
      for (final list in page.items ?? const <google_tasks.TaskList>[]) {
        if (list.id != null) yield list.id!;
      }
      pageToken = page.nextPageToken;
    } while (pageToken != null && pageToken.isNotEmpty);
  }

  Future<T> _withTasksApi<T>(
          String message, Future<T> Function(google_tasks.TasksApi) use) =>
      _withAuthorization(() async {
        final client = authenticatedClient(
            _createClient(), await _credentialsForCurrentAccount());
        try {
          return await use(google_tasks.TasksApi(client));
        } catch (error) {
          throw _failure(error, message);
        } finally {
          client.close();
        }
      });

  /// The Calendar event for a task: always in Luanda time and with the same
  /// reminder the person chose in the app. Zero means no reminder at all,
  /// not even the calendar's defaults.
  @visibleForTesting
  static calendar.Event buildTaskEvent({
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) {
    final endTime = startTime.add(Duration(minutes: durationMinutes));
    return calendar.Event()
      ..summary = title
      ..description = description ?? ''
      ..start = calendar.EventDateTime(
        dateTime: startTime.toUtc(),
        timeZone: AppTimeZone.id,
      )
      ..end = calendar.EventDateTime(
        dateTime: endTime.toUtc(),
        timeZone: AppTimeZone.id,
      )
      ..reminders = (calendar.EventReminders()
        ..useDefault = false
        ..overrides = [
          if (reminderMinutes > 0)
            calendar.EventReminder()
              ..method = 'popup'
              ..minutes = reminderMinutes,
        ]);
  }

  /// Criar evento no Google Calendar a partir de uma tarefa
  Future<calendar.Event?> createEventFromTask({
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) =>
      _withAuthorization(() => _createEventFromTask(
            title: title,
            description: description,
            startTime: startTime,
            durationMinutes: durationMinutes,
            reminderMinutes: reminderMinutes,
          ));

  Future<calendar.Event?> _createEventFromTask({
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) async {
    try {
      await _ensureWriteAccess();
      if (_calendarApi == null) await initialize();

      final event = buildTaskEvent(
        title: title,
        description: description,
        startTime: startTime,
        durationMinutes: durationMinutes,
        reminderMinutes: reminderMinutes,
      );

      final created = await _calendarApi!.events
          .insert(event, 'primary')
          .timeout(_requestTimeout);
      if (created.id == null || created.id!.isEmpty) {
        throw Exception('O Google não devolveu o ID do evento criado');
      }
      return created;
    } on calendar.DetailedApiRequestError catch (e) {
      // Erro específico da API do Google Calendar
      if (kDebugMode) {
        print('Erro da API do Google Calendar: ${e.status} - ${e.message}');
      }
      if (e.status == 403) {
        if (kDebugMode) {
          print(
              'Permissão negada. Verifique as permissões do Google Calendar.');
        }
      } else if (e.status == 409) {
        if (kDebugMode) {
          print('Conflito ao criar evento. O dia pode estar cheio.');
        }
      }
      throw _apiException(e.status, e);
    } catch (e) {
      // Outros erros (rede, parsing, etc)
      if (kDebugMode) {
        print('Erro inesperado ao criar evento no Google Calendar: $e');
      }
      throw _failure(e, 'Falha ao criar evento no Google Calendar');
    }
  }

  /// Atualizar evento existente
  Future<calendar.Event?> updateEvent({
    required String eventId,
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) =>
      _withAuthorization(() => _updateEvent(
            eventId: eventId,
            title: title,
            description: description,
            startTime: startTime,
            durationMinutes: durationMinutes,
            reminderMinutes: reminderMinutes,
          ));

  Future<calendar.Event?> _updateEvent({
    required String eventId,
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) async {
    try {
      await _ensureWriteAccess();
      if (_calendarApi == null) await initialize();

      final event = buildTaskEvent(
        title: title,
        description: description,
        startTime: startTime,
        durationMinutes: durationMinutes,
        reminderMinutes: reminderMinutes,
      );

      return await _calendarApi!.events
          .update(event, 'primary', eventId)
          .timeout(_requestTimeout);
    } on calendar.DetailedApiRequestError catch (e) {
      if (kDebugMode) {
        print(
            'Erro da API do Google Calendar ao atualizar: ${e.status} - ${e.message}');
      }
      throw _apiException(e.status, e);
    } catch (e) {
      if (kDebugMode) {
        print('Erro inesperado ao atualizar evento no Google Calendar: $e');
      }
      throw _failure(e, 'Falha ao atualizar evento no Google Calendar');
    }
  }

  /// Atualizar evento no Google Calendar a partir de uma tarefa
  Future<calendar.Event?> updateEventFromTask({
    required String eventId,
    required String title,
    required String? description,
    required DateTime startTime,
    required int durationMinutes,
    required int reminderMinutes,
  }) async {
    return updateEvent(
      eventId: eventId,
      title: title,
      description: description,
      startTime: startTime,
      durationMinutes: durationMinutes,
      reminderMinutes: reminderMinutes,
    );
  }

  /// Deletar evento
  Future<void> deleteEvent(String eventId) =>
      _withAuthorization(() => _deleteEvent(eventId));

  Future<void> _deleteEvent(String eventId) async {
    await _ensureWriteAccess();
    if (_calendarApi == null) await initialize();

    try {
      await _calendarApi!.events
          .delete('primary', eventId)
          .timeout(_requestTimeout);
    } catch (e) {
      if (e is calendar.DetailedApiRequestError) {
        // Deletion is idempotent: a remote event already removed elsewhere is
        // equivalent to a successful retry of the local tombstone.
        if (e.status == 404) return;
        throw _apiException(e.status, e);
      }
      throw _failure(e, 'Erro ao deletar evento');
    }
  }

  /// Verificar se usuário tem permissão de Calendar
  Future<bool> hasCalendarPermission() async {
    try {
      if (!await isConnected) return false;
      final account = _googleSignIn.currentUser;
      if (account == null) return false;

      final auth = await account.authentication;
      return auth.accessToken != null;
    } catch (e) {
      return false;
    }
  }
}
