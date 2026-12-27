import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:googleapis/calendar/v3.dart' as calendar;
import 'package:googleapis/tasks/v1.dart' as google_tasks;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../features/notes/data/repositories/note_repository.dart';
import '../../features/tasks/data/repositories/task_repository.dart';
import '../../features/tasks/domain/entities/task.dart';
import '../repositories/task_firestore_repository.dart';
import 'google_calendar_service.dart';
import 'notification_service.dart';
import '../config/app_timezone.dart';
import '../config/app_config.dart';
import 'progress_backup_service.dart';
import '../../shared/utils/plain_text.dart';
import 'google_task_time_mapper.dart';
import 'google_calendar_event_timing.dart';
import 'dart:convert';

/// Pushes changes only after SQLite committed them; failures remain pending.
class SyncService {
  SyncService(
      {required TaskRepository localRepository,
      required TaskFirestoreRepository firestoreRepository,
      required GoogleCalendarService calendarService,
      required NotificationService notificationService,
      required ProgressBackupService progressBackupService,
      NoteRepository? noteRepository})
      : _local = localRepository,
        _firestore = firestoreRepository,
        _calendar = calendarService,
        _notifications = notificationService,
        _progressBackup = progressBackupService,
        _notes = noteRepository ?? NoteRepository();

  final TaskRepository _local;
  final TaskFirestoreRepository _firestore;
  final GoogleCalendarService _calendar;
  final NotificationService _notifications;
  final ProgressBackupService _progressBackup;
  final NoteRepository _notes;
  final Map<String, Future<void>> _pendingSync = {};
  final Set<String> _syncAgain = {};
  final Map<String, Future<bool>> _pendingCache = {};
  bool _isSyncing = false;
  Timer? _syncTimer;
  Future<void> _remoteOperationQueue = Future<void>.value();

  Future<T> _serializeRemoteOperation<T>(Future<T> Function() operation) {
    final result = _remoteOperationQueue.then((_) => operation());
    _remoteOperationQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  void startPeriodicSync(String userId,
      {Duration interval = const Duration(minutes: 5)}) {
    _syncTimer?.cancel();
    _syncTimer = Timer.periodic(interval, (_) {
      unawaited(syncUser(userId));
    });
    unawaited(syncUser(userId));
  }

  void stopPeriodicSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
  }

  Future<void> syncUser(String userId) {
    final running = _pendingSync[userId];
    if (running != null) {
      // That round may have read the pending work already; look once more.
      _syncAgain.add(userId);
      return running;
    }
    return _pendingSync[userId] = _serializeRemoteOperation(() async {
      do {
        _syncAgain.remove(userId);
        await _syncUser(userId);
      } while (_syncAgain.contains(userId));
    }).whenComplete(() {
      _pendingSync.remove(userId);
    });
  }

  Future<void> _syncUser(String userId) async {
    if (_isSyncing) return;
    _isSyncing = true;
    try {
      await _syncPendingCalendarDeletes(userId);
      for (var task in await _local.getPendingSync(userId)) {
        var synced = task;
        var firestoreSynced = !AppConfig.enableFirestoreSync;
        var remoteSynced = true;

        // A Firebase billing/configuration error must not prevent Calendar
        // synchronization or compromise the local-first record.
        if (AppConfig.enableFirestoreSync) {
          try {
            await _firestore.create(synced);
            firestoreSynced = true;
          } catch (error) {
            firestoreSynced = false;
            if (kDebugMode) debugPrint('Firestore sync pending: $error');
          }
        }

        try {
          final calendarConnected = await _calendar.isConnected;
          if (!calendarConnected &&
              (synced.remoteType == 'local' ||
                  (synced.remoteType == 'google_task' && synced.isConcluida))) {
            remoteSynced = false;
          } else if (synced.remoteType == 'local') {
            final event = synced.googleEventId == null
                ? await _calendar.createEventFromTask(
                    title: synced.titulo,
                    description: synced.descricao,
                    startTime: synced.dataInicio,
                    durationMinutes: synced.duracaoMinutos,
                    reminderMinutes: synced.avisoAntesMinutos)
                : await _calendar.updateEventFromTask(
                    eventId: synced.googleEventId!,
                    title: synced.titulo,
                    description: synced.descricao,
                    startTime: synced.dataInicio,
                    durationMinutes: synced.duracaoMinutos,
                    reminderMinutes: synced.avisoAntesMinutos);
            if (event?.id != null) {
              synced = synced.copyWith(
                  googleEventId: event!.id, googleCalendarSynced: true);
            }
          } else if (synced.remoteType == 'google_task' &&
              synced.isConcluida &&
              synced.googleEventId != null) {
            await _calendar.completeGoogleTask(synced.googleEventId!);
          }
        } catch (error) {
          remoteSynced = false;
          if (kDebugMode) debugPrint('Google sync pending: $error');
        }

        // Keep the assigned Google event ID even while Firestore is pending,
        // otherwise every retry would create a duplicate Calendar event.
        await _local.acknowledgeSync(task, synced,
            fullySynced: firestoreSynced && remoteSynced);
      }
      await _progressBackup.sync(userId);
    } catch (error) {
      if (kDebugMode) debugPrint('Sync pending: $error');
    } finally {
      _isSyncing = false;
    }
  }

  Future<void> _syncPendingCalendarDeletes(String userId) async {
    if (!await _calendar.isConnected) return;
    for (final queued in await _local.getPendingCalendarDeletes(userId)) {
      final queueId = queued['id']! as String;
      try {
        final payload =
            jsonDecode(queued['payload']! as String) as Map<String, dynamic>;
        final eventId = payload['googleEventId'] as String?;
        if (eventId == null || eventId.isEmpty) {
          throw const FormatException('ID do evento Google em falta.');
        }
        await _calendar.deleteEvent(eventId);
        await _local.markCalendarDeleteProcessed(queueId);
      } catch (error) {
        await _local.recordCalendarDeleteFailure(queueId, error);
        if (kDebugMode) debugPrint('Google delete sync pending: $error');
      }
    }
  }

  /// Re-register OS reminders from durable records. This needs no network and
  /// is safe at every app launch because notifications use stable IDs.
  Future<void> restoreLocalNotifications(String userId) async {
    await _local.rollUnscheduledGoogleTasksToToday(userId);
    await _notifications.restoreReminders(
      tasks: await _local.getFutureActive(userId,
          overdue: NotificationService.lateDelivery),
      notes: await _notes.getFutureReminders(userId,
          overdue: NotificationService.lateDelivery),
    );
    for (final focus in await _local.getRunningFocus(userId)) {
      await _notifications.showFocusRunning(focus.task,
          elapsedSeconds: focus.elapsedSeconds);
    }
  }

  /// Days read again on every refresh. Beyond them, only what changed in
  /// Google since the last refresh is requested.
  static const _daysBack = 7;
  static const _daysAhead = 30;

  /// Everything kept for offline use, read in full the first time.
  static const _cacheDaysBack = 30;
  static const _cacheDaysAhead = 365;
  static const _refreshInterval = Duration(minutes: 30);

  /// Google does not answer questions about changes much older than this.
  static const _changesLimit = Duration(days: 20);

  /// Days outside the window already imported since the app opened.
  final Set<String> _importedDays = {};

  /// Refreshes the offline copy of Google, at most every [_refreshInterval].
  /// With [force], as after connecting an account, everything is read again.
  /// Returns whether it was refreshed.
  Future<bool> refreshGoogleCache(String userId, {bool force = false}) async {
    if (force) {
      await _pendingCache[userId];
      _importedDays.clear();
    }
    return _pendingCache.putIfAbsent(userId, () {
      return _serializeRemoteOperation(() async {
        if (!await _calendar.isConnected) return false;
        final preferences = await SharedPreferences.getInstance();
        final key = 'google_cache_refreshed_at_v1_$userId';
        final now = DateTime.now();
        final stored = preferences.getInt(key);
        DateTime? last;
        if (!force && stored != null) {
          last = DateTime.fromMillisecondsSinceEpoch(stored);
          final age = now.difference(last);
          if (!age.isNegative && age < _refreshInterval) return false;
          if (age.isNegative || age > _changesLimit) last = null;
        }
        if (!await _refreshGoogleCache(userId, changedSince: last)) {
          return false;
        }
        await preferences.setInt(key, now.millisecondsSinceEpoch);
        return true;
      }).whenComplete(() {
        _pendingCache.remove(userId);
      });
    });
  }

  Future<bool> _refreshGoogleCache(String userId,
      {required DateTime? changedSince}) async {
    final today = AppTimeZone.dayStart(AppTimeZone.now());
    DateTime from(int days) =>
        AppTimeZone.dayStartUtc(today.subtract(Duration(days: days)));
    DateTime until(int days) =>
        AppTimeZone.dayEndUtc(today.add(Duration(days: days)));
    try {
      final cacheStart = from(_cacheDaysBack);
      final cacheEnd = until(_cacheDaysAhead);
      final events = changedSince == null
          ? await _calendar.getEventsForRange(cacheStart, cacheEnd)
          : [
              ...await _calendar.getEventsForRange(
                  from(_daysBack), until(_daysAhead)),
              // Catches events moved out of the window above.
              ...await _calendar.getEventsForRange(cacheStart, cacheEnd,
                  updatedSince: changedSince),
            ];
      // Google Tasks are always downloaded whole and filtered here, so a
      // shorter range would only hide tasks without saving anything.
      final tasks = await _calendar.getTasksForRange(cacheStart, cacheEnd);
      await _storeImported(userId, events, tasks);
      return true;
    } catch (error) {
      if (kDebugMode) debugPrint('Google cache refresh skipped: $error');
      return false;
    }
  }

  /// Imports a day outside the background window the first time it is opened.
  /// Returns whether it was imported; failures are retried on the next visit.
  Future<bool> importDayIfNeeded(String userId, DateTime date) async {
    final today = AppTimeZone.dayStart(AppTimeZone.now());
    final day = AppTimeZone.dayStart(date);
    final distance = day.difference(today).inDays;
    if (distance >= -_daysBack && distance <= _daysAhead) return false;
    final key = '$userId ${day.toIso8601String()}';
    if (_importedDays.contains(key) || !await _calendar.isConnected) {
      return false;
    }
    try {
      await importGoogleDay(userId, day);
      _importedDays.add(key);
      return true;
    } catch (error) {
      if (kDebugMode) debugPrint('Google day import skipped: $error');
      return false;
    }
  }

  /// Imports into the same local entity consumed by focus mode/notifications.
  Future<void> importGoogleDay(String userId, DateTime date) async {
    return _serializeRemoteOperation(() async {
      if (!await _calendar.isConnected) {
        throw const GoogleCalendarException(
          GoogleCalendarFailure.disconnected,
          'Liga o Google Calendar para importar eventos e tarefas.',
        );
      }
      await _importGoogleDay(userId, date);
    });
  }

  Future<void> _importGoogleDay(String userId, DateTime date) async {
    final start = AppTimeZone.dayStartUtc(date);
    final end = AppTimeZone.dayEndUtc(date);
    await _storeImported(
      userId,
      await _calendar.getEventsForRange(start, end),
      await _calendar.getTasksForRange(start, end),
    );
  }

  Future<void> _storeImported(
    String userId,
    List<calendar.Event> events,
    List<google_tasks.Task> remoteTasks,
  ) async {
    final now = AppTimeZone.now().toUtc();
    final imported = <Task>[];
    for (final event in events) {
      if (event.id == null || event.status == 'cancelled') continue;
      final timing = GoogleCalendarEventTiming.fromGoogle(
        timedStart: event.start?.dateTime,
        timedEnd: event.end?.dateTime,
        allDayStart: event.start?.date,
      );
      if (timing == null) continue;
      final description = toPlainText(event.description);
      imported.add(Task(
          id: const Uuid().v4(),
          userId: userId,
          googleEventId: event.id,
          titulo: event.summary ?? 'Evento Google',
          descricao: description.isEmpty ? null : description,
          dataInicio: timing.startUtc,
          dataFim:
              timing.startUtc.add(Duration(minutes: timing.durationMinutes)),
          duracaoMinutos: timing.durationMinutes,
          prioridade: Prioridade.media,
          criadoEm: now,
          atualizadoEm: now,
          remoteType: 'google_calendar',
          googleCalendarSynced: true));
    }
    for (final remote in remoteTasks) {
      if (remote.id == null) continue;
      final due = GoogleTaskTimeMapper.plannedStart(remote.due) ??
          GoogleTaskTimeMapper.unscheduledStart(AppTimeZone.now());
      final description = toPlainText(remote.notes);
      imported.add(Task(
          id: const Uuid().v4(),
          userId: userId,
          googleEventId: remote.id,
          titulo: remote.title ?? 'Tarefa Google',
          descricao: description.isEmpty ? null : description,
          dataInicio: due,
          dataFim: due.add(const Duration(
              minutes: GoogleTaskTimeMapper.defaultDurationMinutes)),
          duracaoMinutos: GoogleTaskTimeMapper.defaultDurationMinutes,
          prioridade: Prioridade.media,
          criadoEm: now,
          atualizadoEm: now,
          deadline: GoogleTaskTimeMapper.deadline(remote.due),
          remoteType: 'google_task',
          googleCalendarSynced: true));
    }
    for (final task in await _local.upsertImportedAll(imported)) {
      await _notifications.scheduleTaskNotifications(task);
    }
  }
}
