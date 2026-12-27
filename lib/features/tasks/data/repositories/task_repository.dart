import '../../../tasks/domain/entities/task.dart';
import '../../../../core/database/database_helper.dart';
import '../../../../core/config/app_timezone.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/services/google_task_time_mapper.dart';
import '../../../progress/data/progress_repository.dart';
import 'package:sqflite/sqflite.dart';
import 'dart:convert';
import 'package:uuid/uuid.dart';

/// What an import changed on the device.
class ImportResult {
  final List<Task> changed;

  /// Ids of rows that turned out to be duplicates.
  final List<String> removed;

  const ImportResult({this.changed = const [], this.removed = const []});
}

class TaskRepository {
  TaskRepository({DatabaseHelper? databaseHelper})
      : _dbHelper = databaseHelper ?? DatabaseHelper.instance;

  final DatabaseHelper _dbHelper;

  // Criar tarefa
  Future<Task> create(Task task) async {
    final db = await _dbHelper.database;
    final pending = task.copyWith(
      syncStatus: SyncStatus.pending,
      atualizadoEm: AppTimeZone.now().toUtc(),
    );
    await db.insert('tasks', pending.toMap());
    return pending;
  }

  // Obter tarefa por ID
  Future<Task?> getById(String id) async {
    final db = await _dbHelper.database;
    final maps = await db.query(
      'tasks',
      where: 'id = ?',
      whereArgs: [id],
    );

    if (maps.isEmpty) return null;
    return Task.fromMap(maps.first);
  }

  // Obter todas as tarefas do utilizador
  Future<List<Task>> getByUserId(String userId) async {
    final db = await _dbHelper.database;
    final maps = await db.query(
      'tasks',
      where: 'user_id = ?',
      whereArgs: [userId],
      orderBy: 'data_inicio ASC',
    );

    return maps.map((map) => Task.fromMap(map)).toList();
  }

  /// What starts within a period, plus the events that started before it and
  /// are still going on.
  static const _withinPeriod = '''user_id = ? AND (
      (data_inicio >= ? AND data_inicio < ?)
      OR (remote_type = 'google_calendar'
          AND data_inicio < ? AND data_fim > ?))''';

  static List<Object> _periodArguments(
      String userId, DateTime start, DateTime end) {
    final from = start.toUtc().toIso8601String();
    return [userId, from, end.toUtc().toIso8601String(), from, from];
  }

  /// The tasks daily guidance looks at: today's, and open ones with a
  /// deadline. Google events never become suggestions.
  Future<List<Task>> getGuidanceTasks(String userId, DateTime now) async {
    final db = await _dbHelper.database;
    final rows = await db.query(
      'tasks',
      where: '''user_id = ? AND (
          (data_inicio >= ? AND data_inicio < ?)
          OR (estado = ? AND deadline IS NOT NULL AND remote_type != ?))''',
      whereArgs: [
        userId,
        AppTimeZone.dayStartUtc(now).toIso8601String(),
        AppTimeZone.dayEndUtc(now).toIso8601String(),
        EstadoTarefa.pendente.toJson(),
        'google_calendar',
      ],
    );
    return rows.map(Task.fromMap).toList();
  }

  // Obter tarefas de um dia específico
  Future<List<Task>> getByDate(String userId, DateTime date) async {
    final requestedDay = AppTimeZone.dayStartUtc(date);
    final today = AppTimeZone.dayStartUtc(AppTimeZone.now());
    if (requestedDay == today) {
      await rollUnscheduledGoogleTasksToToday(userId);
    }
    final db = await _dbHelper.database;
    final startOfDay = AppTimeZone.dayStartUtc(date);
    final endOfDay = AppTimeZone.dayEndUtc(date);

    final maps = await db.query(
      'tasks',
      where: _withinPeriod,
      whereArgs: _periodArguments(userId, startOfDay, endOfDay),
      orderBy: 'data_inicio ASC',
    );

    return maps.map((map) => Task.fromMap(map)).toList();
  }

  /// An undated Google Task is a rolling inbox item. Keep pending items in the
  /// current Luanda day without marking them for remote update: Google has no
  /// schedule to change, while the local agenda must remain useful offline.
  Future<void> rollUnscheduledGoogleTasksToToday(String userId) async {
    final db = await _dbHelper.database;
    final now = AppTimeZone.now();
    final todayStart = AppTimeZone.dayStartUtc(now);
    final todayEnd = AppTimeZone.dayEndUtc(now);
    final localStart = GoogleTaskTimeMapper.unscheduledStart(now);
    final rows = await db.query(
      'tasks',
      columns: ['id', 'duracao_minutos'],
      where: '''user_id = ?
          AND remote_type = ?
          AND deadline IS NULL
          AND estado IN (?, ?)
          AND (data_inicio < ? OR data_inicio >= ?)''',
      whereArgs: [
        userId,
        'google_task',
        EstadoTarefa.pendente.toJson(),
        EstadoTarefa.emExecucao.toJson(),
        todayStart.toIso8601String(),
        todayEnd.toIso8601String(),
      ],
    );
    if (rows.isEmpty) return;
    await db.transaction((txn) async {
      for (final row in rows) {
        final duration = row['duracao_minutos']! as int;
        await txn.update(
          'tasks',
          {
            'data_inicio': localStart.toIso8601String(),
            'data_fim':
                localStart.add(Duration(minutes: duration)).toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [row['id']],
        );
      }
    });
  }

  /// Reads a planning interval from SQLite. Dashboard calendar indicators must
  /// use this durable local source, never a Firestore query.
  Future<List<Task>> getByRange(
    String userId, {
    required DateTime startInclusive,
    required DateTime endExclusive,
  }) async {
    final db = await _dbHelper.database;
    final maps = await db.query(
      'tasks',
      where: _withinPeriod,
      whereArgs: _periodArguments(userId, startInclusive, endExclusive),
      orderBy: 'data_inicio ASC',
    );
    return maps.map(Task.fromMap).toList();
  }

  // Obter tarefas por estado
  Future<List<Task>> getByEstado(String userId, EstadoTarefa estado) async {
    final db = await _dbHelper.database;
    final maps = await db.query(
      'tasks',
      where: 'user_id = ? AND estado = ?',
      whereArgs: [userId, estado.toJson()],
      orderBy: 'data_inicio ASC',
    );

    return maps.map((map) => Task.fromMap(map)).toList();
  }

  // Obter tarefas pendentes de sincronização
  Future<List<Task>> getPendingSync(String userId) async {
    final db = await _dbHelper.database;
    final maps = await db.query(
      'tasks',
      where: 'user_id = ? AND sync_status = ?',
      whereArgs: [userId, SyncStatus.pending.toJson()],
    );

    return maps.map((map) => Task.fromMap(map)).toList();
  }

  // Atualizar tarefa
  Future<void> update(Task task) async {
    final db = await _dbHelper.database;
    final pending = task.copyWith(
      syncStatus: SyncStatus.pending,
      atualizadoEm: AppTimeZone.now().toUtc(),
    );
    await db.update(
      'tasks',
      pending.toMap(),
      where: 'id = ?',
      whereArgs: [task.id],
    );
  }

  // Deletar tarefa
  Future<void> delete(String id) async {
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'tasks',
        columns: ['user_id', 'google_event_id', 'remote_type'],
        where: 'id = ?',
        whereArgs: [id],
      );
      if (rows.isNotEmpty) {
        final row = rows.first;
        final remoteEventId = row['google_event_id'] as String?;
        final remoteType = row['remote_type'] as String? ?? 'local';
        if (remoteType == 'local' && remoteEventId != null) {
          final userId = row['user_id']! as String;
          await txn.insert('sync_queue', {
            'id': const Uuid().v4(),
            'user_id': userId,
            'entidade_tipo': 'google_calendar_event',
            'entidade_id': id,
            'operacao': 'delete',
            'payload': jsonEncode({'googleEventId': remoteEventId}),
            'processado': 0,
            'tentativas': 0,
            'criado_em': AppTimeZone.now().toUtc().toIso8601String(),
          });
        }
      }
      await txn.delete('focus_sessions', where: 'task_id = ?', whereArgs: [id]);
      await txn.delete('tasks', where: 'id = ?', whereArgs: [id]);
    });
  }

  Future<List<Map<String, Object?>>> getPendingCalendarDeletes(
      String userId) async {
    final db = await _dbHelper.database;
    return db.query(
      'sync_queue',
      where:
          'user_id = ? AND entidade_tipo = ? AND operacao = ? AND processado = 0',
      whereArgs: [userId, 'google_calendar_event', 'delete'],
      orderBy: 'criado_em ASC',
    );
  }

  Future<void> markCalendarDeleteProcessed(String queueId) async {
    final db = await _dbHelper.database;
    await db.update(
      'sync_queue',
      {'processado': 1, 'erro': null},
      where: 'id = ?',
      whereArgs: [queueId],
    );
  }

  Future<void> recordCalendarDeleteFailure(String queueId, Object error) async {
    final db = await _dbHelper.database;
    await db.rawUpdate(
      'UPDATE sync_queue SET tentativas = tentativas + 1, erro = ? WHERE id = ?',
      [error.toString(), queueId],
    );
  }

  // Marcar como sincronizada
  Future<void> markAsSynced(String id) async {
    final db = await _dbHelper.database;
    await db.update(
      'tasks',
      {
        'sync_status': SyncStatus.synced.toJson(),
        'sincronizado': 1,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Apply remote acknowledgement without replacing task content. A local
  /// edit made during the network request must remain pending.
  Future<void> acknowledgeSync(Task snapshot, Task remoteResult,
      {required bool fullySynced}) async {
    final db = await _dbHelper.database;
    await db.transaction((txn) async {
      if (remoteResult.googleEventId != null) {
        await txn.update(
          'tasks',
          {
            'google_event_id': remoteResult.googleEventId,
            'sincronizado': remoteResult.googleCalendarSynced ? 1 : 0,
          },
          where: 'id = ? AND user_id = ? AND google_event_id IS NULL',
          whereArgs: [snapshot.id, snapshot.userId],
        );
      }
      if (fullySynced) {
        await txn.update(
          'tasks',
          {'sync_status': SyncStatus.synced.toJson()},
          where: 'id = ? AND user_id = ? AND atualizado_em = ?',
          whereArgs: [
            snapshot.id,
            snapshot.userId,
            snapshot.atualizadoEm.toUtc().toIso8601String(),
          ],
        );
      }
    });
  }

  /// Import is idempotent by the Google ID. It intentionally does not mark a
  /// remote record as pending: downloading from Google must work offline later
  /// without echoing the item back as a newly-created event.
  Future<ImportResult> upsertImportedAll(List<Task> tasks) async {
    if (tasks.isEmpty) return const ImportResult();
    final db = await _dbHelper.database;
    String keyOf(String type, String? googleId) => '$type:$googleId';
    final rows = await db.query('tasks',
        where: 'user_id = ? AND google_event_id IS NOT NULL',
        whereArgs: [tasks.first.userId]);
    final stored = {
      for (final task in rows.map(Task.fromMap))
        keyOf(task.remoteType, task.googleEventId): task
    };

    final changed = <String, Task>{};
    final removed = <String>[];
    final batch = db.batch();
    for (final task in tasks) {
      var imported = task.copyWith(
        syncStatus: SyncStatus.synced,
        googleCalendarSynced: true,
      );
      var key = keyOf(imported.remoteType, imported.googleEventId);

      // A task created here generated this event: they are the same thing.
      final ownKey = keyOf('local', imported.googleEventId);
      final own = imported.isEvent ? stored[ownKey] : null;
      if (own != null) {
        final duplicate = stored.remove(key);
        if (duplicate != null) {
          batch.delete('tasks', where: 'id = ?', whereArgs: [duplicate.id]);
          removed.add(duplicate.id);
          changed.remove(key);
          if (duplicate.isConcluida) {
            imported = imported.copyWith(
              estado: EstadoTarefa.concluida,
              concluidoEm: duplicate.concluidoEm,
              tempoRealMinutos: duplicate.tempoRealMinutos,
            );
          }
        }
        key = ownKey;
      }

      final local = stored[key];
      if (local == null) {
        batch.insert('tasks', imported.toMap());
        stored[key] = changed[key] = imported;
        continue;
      }
      // Do not overwrite a local change waiting to be sent to Google.
      if (local.syncStatus == SyncStatus.pending) continue;
      final merged = _merge(local, imported);
      if (_hasSameContent(local, merged)) continue;
      batch.update('tasks', merged.toMap(),
          where: 'id = ?', whereArgs: [local.id]);
      stored[key] = changed[key] = merged;
    }
    if (changed.isNotEmpty || removed.isNotEmpty) {
      await batch.commit(noResult: true);
    }
    return ImportResult(changed: changed.values.toList(), removed: removed);
  }

  /// What Google says, keeping what only the app knows.
  static Task _merge(Task local, Task imported) {
    final merged = imported.copyWith(
      id: local.id,
      remoteType: local.remoteType,
      prioridade: local.prioridade,
      avisoAntesMinutos: local.avisoAntesMinutos,
      avisoDepoisMinutos: local.avisoDepoisMinutos,
      isNegotiable: local.isNegotiable,
      safetyMarginMinutes: local.safetyMarginMinutes,
      criadoEm: local.criadoEm,
      deadline: imported.deadline ?? (imported.isEvent ? local.deadline : null),
    );
    if (imported.isGoogleTask) {
      // Google only knows the date; the time and duration are chosen here.
      final sameDay = AppTimeZone.dayStart(
              AppTimeZone.inAppZone(local.dataInicio)) ==
          AppTimeZone.dayStart(AppTimeZone.inAppZone(imported.dataInicio));
      // An open undated task follows today; one skipped or cancelled stays on
      // the day that was decided.
      final settled = imported.deadline == null &&
          (local.isPulada || local.isCancelada) &&
          !imported.isConcluida;
      final timed = sameDay || settled
          ? merged.copyWith(
              dataInicio: local.dataInicio,
              dataFim: local.dataFim,
              duracaoMinutos: local.duracaoMinutos,
            )
          : merged;
      if (imported.isConcluida) {
        return timed.copyWith(tempoRealMinutos: local.tempoRealMinutos);
      }
      return timed.copyWith(
          estado: local.isConcluida ? EstadoTarefa.pendente : local.estado);
    }
    // Google has no notion of a finished event, so that is decided here.
    if (imported.isConcluida && !local.isConcluida) return merged;
    return merged.copyWith(
      estado: local.estado,
      concluidoEm: local.concluidoEm,
      tempoRealMinutos: local.tempoRealMinutos,
    );
  }

  static bool _hasSameContent(Task local, Task merged) =>
      local.titulo == merged.titulo &&
      local.descricao == merged.descricao &&
      local.estado == merged.estado &&
      local.duracaoMinutos == merged.duracaoMinutos &&
      local.dataInicio.isAtSameMomentAs(merged.dataInicio) &&
      local.dataFim.isAtSameMomentAs(merged.dataFim) &&
      local.deadline?.millisecondsSinceEpoch ==
          merged.deadline?.millisecondsSinceEpoch;

  /// Imported items of a period that Google did not return, as Google id by
  /// id. Tasks created here and changes still to be sent are never included.
  Future<Map<String, String>> findMissingImported(
    String userId, {
    required String remoteType,
    required DateTime from,
    required DateTime to,
    required Set<String> present,
  }) async {
    final db = await _dbHelper.database;
    final rows = await db.query(
      'tasks',
      columns: ['id', 'google_event_id'],
      where: '''user_id = ? AND remote_type = ? AND sync_status = ?
          AND google_event_id IS NOT NULL
          AND data_inicio >= ? AND data_inicio < ?''',
      whereArgs: [
        userId,
        remoteType,
        SyncStatus.synced.toJson(),
        from.toUtc().toIso8601String(),
        to.toUtc().toIso8601String(),
      ],
    );
    return {
      for (final row in rows)
        if (!present.contains(row['google_event_id']))
          row['id']! as String: row['google_event_id']! as String
    };
  }

  /// Removes items that no longer exist in Google, without echoing it back.
  Future<void> removeImported(Iterable<String> ids) async {
    if (ids.isEmpty) return;
    final db = await _dbHelper.database;
    final batch = db.batch();
    for (final id in ids) {
      batch.delete('tasks', where: 'id = ?', whereArgs: [id]);
      batch.delete('focus_sessions', where: 'task_id = ?', whereArgs: [id]);
    }
    await batch.commit(noResult: true);
  }

  Stream<List<Task>> watchUserTasks(String userId) async* {
    yield await getByUserId(userId);
  }

  Stream<List<Task>> watchDayTasks(String userId, DateTime date) async* {
    yield await getByDate(userId, date);
  }

  // Marcar como pendente de sincronização
  Future<void> markAsPending(String id) async {
    final db = await _dbHelper.database;
    await db.update(
      'tasks',
      {'sync_status': SyncStatus.pending.toJson()},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // Limpar todas as tarefas (útil para logout)
  Future<void> clear() async {
    final db = await _dbHelper.database;
    await db.delete('tasks');
  }

  // Obter tarefas de hoje
  Future<List<Task>> getToday(String userId) async {
    return getByDate(userId, AppTimeZone.now());
  }

  // Obter tarefas atrasadas
  Future<List<Task>> getOverdue(String userId) async {
    final db = await _dbHelper.database;
    final now = AppTimeZone.now().toUtc();

    final maps = await db.query(
      'tasks',
      where: 'user_id = ? AND estado = ? AND data_inicio < ?',
      whereArgs: [
        userId,
        EstadoTarefa.pendente.toJson(),
        now.toIso8601String(),
      ],
      orderBy: 'data_inicio ASC',
    );

    return maps.map((map) => Task.fromMap(map)).toList();
  }

  // Obter próximas tarefas (próximos 7 dias)
  Future<List<Task>> getUpcoming(String userId, {int days = 7}) async {
    final db = await _dbHelper.database;
    final now = AppTimeZone.now().toUtc();
    final future = now.add(Duration(days: days));

    final maps = await db.query(
      'tasks',
      where: 'user_id = ? AND data_inicio >= ? AND data_inicio < ?',
      whereArgs: [
        userId,
        now.toIso8601String(),
        future.toIso8601String(),
      ],
      orderBy: 'data_inicio ASC',
    );

    return maps.map((map) => Task.fromMap(map)).toList();
  }

  /// Durable source for reminder recovery after app restart. Completed and
  /// cancelled work must never produce a new notification.
  ///
  /// [overdue] also includes tasks that started up to that long ago.
  Future<List<Task>> getFutureActive(String userId,
      {Duration overdue = Duration.zero}) async {
    final db = await _dbHelper.database;
    final maps = await db.query(
      'tasks',
      where: 'user_id = ? AND data_inicio >= ? AND estado IN (?, ?)',
      whereArgs: [
        userId,
        AppTimeZone.now().subtract(overdue).toUtc().toIso8601String(),
        EstadoTarefa.pendente.toJson(),
        EstadoTarefa.emExecucao.toJson(),
      ],
      orderBy: 'data_inicio ASC',
    );
    return maps.map(Task.fromMap).toList();
  }

  /// Starts a task that is still open. A finished one is refused: a screen
  /// with an old copy of the task must not undo its completion.
  Future<void> startTask(String id) async {
    final db = await _dbHelper.database;
    final changed = await db.update(
      'tasks',
      {
        'estado': EstadoTarefa.emExecucao.toJson(),
        'atualizado_em': AppTimeZone.now().toUtc().toIso8601String(),
        'sync_status': SyncStatus.pending.toJson(),
      },
      where: 'id = ? AND estado IN (?, ?)',
      whereArgs: [
        id,
        EstadoTarefa.pendente.toJson(),
        EstadoTarefa.emExecucao.toJson(),
      ],
    );
    if (changed == 0) throw StateError('A tarefa já não está activa.');
  }

  /// Start or recover a focus timer. The persisted UTC anchor lets elapsed
  /// time survive app suspension and process death without ticking in memory.
  Future<int> startFocusSession(String taskId) async {
    final db = await _dbHelper.database;
    final now = AppTimeZone.now().toUtc();
    final rows = await db.query('focus_sessions',
        where: 'task_id = ?', whereArgs: [taskId], limit: 1);
    if (rows.isEmpty) {
      await db.insert('focus_sessions', {
        'task_id': taskId,
        'elapsed_seconds': 0,
        'running_since_utc': now.toIso8601String(),
        'updated_at_utc': now.toIso8601String(),
      });
      return 0;
    }
    final row = rows.first;
    final elapsed = (row['elapsed_seconds'] as int?) ?? 0;
    final runningSince =
        DateTime.tryParse(row['running_since_utc'] as String? ?? '');
    final currentElapsed = elapsed +
        (runningSince == null
            ? 0
            : now
                .difference(runningSince.toUtc())
                .inSeconds
                .clamp(0, 1 << 30)
                .toInt());
    await db.update(
        'focus_sessions',
        {
          'elapsed_seconds': currentElapsed,
          'running_since_utc': now.toIso8601String(),
          'updated_at_utc': now.toIso8601String(),
        },
        where: 'task_id = ?',
        whereArgs: [taskId]);
    return currentElapsed;
  }

  Future<void> pauseFocusSession(String taskId, int elapsedSeconds) async {
    final db = await _dbHelper.database;
    final now = AppTimeZone.now().toUtc();
    await db.insert(
        'focus_sessions',
        {
          'task_id': taskId,
          'elapsed_seconds': elapsedSeconds,
          'running_since_utc': null,
          'updated_at_utc': now.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Focus sessions still counting, with the time elapsed so far. Pass a user
  /// to leave out everyone else's.
  Future<List<({Task task, int elapsedSeconds})>> getRunningFocus(
      [String? userId]) async {
    final db = await _dbHelper.database;
    final rows = await db.query('focus_sessions',
        columns: ['task_id'], where: 'running_since_utc IS NOT NULL');
    final running = <({Task task, int elapsedSeconds})>[];
    for (final row in rows) {
      final task = await getById(row['task_id']! as String);
      if (task == null || (userId != null && task.userId != userId)) continue;
      running.add((
        task: task,
        elapsedSeconds: await startFocusSession(task.id),
      ));
    }
    return running;
  }

  /// Stops every focus session that is still counting, keeping its time.
  Future<void> pauseRunningFocus() async {
    for (final focus in await getRunningFocus()) {
      await pauseFocusSession(focus.task.id, focus.elapsedSeconds);
    }
  }

  Future<void> clearFocusSession(String taskId) async {
    final db = await _dbHelper.database;
    await db
        .delete('focus_sessions', where: 'task_id = ?', whereArgs: [taskId]);
  }

  /// Completes a task or event after [tempoRealMinutos] of work.
  Future<void> completeTask(String id, int tempoRealMinutos) =>
      _complete(id, tempoRealMinutos);

  /// Ticks a task or event off. The real time is only known if focus mode
  /// measured it.
  Future<void> markDone(String id) => _complete(id, null);

  Future<void> _complete(String id, int? tempoRealMinutos) async {
    final db = await _dbHelper.database;
    final existing = await getById(id);
    if (existing == null) return;
    final sessions = await db.query('focus_sessions',
        columns: ['elapsed_seconds'], where: 'task_id = ?', whereArgs: [id]);
    final measured = sessions.isEmpty ? 0 : await startFocusSession(id);
    final minutes =
        tempoRealMinutos ?? (measured > 0 ? (measured / 60).ceil() : null);
    final completedAt = AppTimeZone.now().toUtc();
    await db.update(
      'tasks',
      {
        'estado': EstadoTarefa.concluida.toJson(),
        'tempo_real_minutos': minutes,
        'concluido_em': completedAt.toIso8601String(),
        'atualizado_em': completedAt.toIso8601String(),
        // Google Calendar cannot hold this state, so there is nothing to send.
        if (!existing.isEvent) 'sync_status': SyncStatus.pending.toJson(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    await clearReopened(id);
    if (!existing.isConcluida) {
      await ProgressRepository(databaseHelper: _dbHelper).enqueueCompletion(
        userId: existing.userId,
        actualMinutes: minutes ?? existing.duracaoMinutos,
        completedAt: completedAt,
      );
    }
    await clearFocusSession(id);
  }

  /// Undoes a completion. Returns the task as it is now, or null if there was
  /// nothing to undo.
  Future<Task?> reopenTask(String id) async {
    final db = await _dbHelper.database;
    final existing = await getById(id);
    if (existing == null || !existing.isConcluida) return null;
    await db.update(
      'tasks',
      {
        'estado': EstadoTarefa.pendente.toJson(),
        'tempo_real_minutos': null,
        'concluido_em': null,
        'atualizado_em': AppTimeZone.now().toUtc().toIso8601String(),
        if (!existing.isEvent) 'sync_status': SyncStatus.pending.toJson(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    if (existing.isGoogleTask) {
      await clearReopened(id);
      await db.insert('sync_queue', {
        'id': const Uuid().v4(),
        'user_id': existing.userId,
        'entidade_tipo': 'google_task',
        'entidade_id': id,
        'operacao': 'reopen',
        'payload': '{}',
        'criado_em': AppTimeZone.now().toUtc().toIso8601String(),
      });
    }
    if (existing.concluidoEm != null) {
      await ProgressRepository(databaseHelper: _dbHelper)
          .withdrawCompletion(existing.userId, existing.concluidoEm!);
    }
    return getById(id);
  }

  static const _reopened =
      "entidade_tipo = 'google_task' AND operacao = 'reopen' AND entidade_id = ?";

  /// When a Google Task was reopened here, while Google does not know yet.
  /// Other changes also leave a task pending and must not reopen it there.
  Future<DateTime?> reopenedAt(String id) async {
    final db = await _dbHelper.database;
    final rows = await db.query('sync_queue',
        columns: ['criado_em'], where: _reopened, whereArgs: [id]);
    return rows.isEmpty
        ? null
        : DateTime.parse(rows.first['criado_em']! as String);
  }

  Future<void> clearReopened(String id) async {
    final db = await _dbHelper.database;
    await db.delete('sync_queue', where: _reopened, whereArgs: [id]);
  }

  // Pular tarefa
  Future<void> skipTask(String id) async {
    final db = await _dbHelper.database;
    await db.update(
      'tasks',
      {
        'estado': EstadoTarefa.pulada.toJson(),
        'atualizado_em': AppTimeZone.now().toUtc().toIso8601String(),
        'sync_status': SyncStatus.pending.toJson(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    await clearFocusSession(id);
  }

  // Cancelar tarefa
  Future<void> cancelTask(String id) async {
    final db = await _dbHelper.database;
    await db.update(
      'tasks',
      {
        'estado': EstadoTarefa.cancelada.toJson(),
        'atualizado_em': AppTimeZone.now().toUtc().toIso8601String(),
        'sync_status': SyncStatus.pending.toJson(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    await clearFocusSession(id);
  }

  // Reagendar tarefa
  Future<void> rescheduleTask(String id, DateTime newStart) async {
    final db = await _dbHelper.database;
    final taskMap = await getById(id);
    if (taskMap != null) {
      final newEnd = newStart.add(Duration(minutes: taskMap.duracaoMinutos));
      await db.update(
        'tasks',
        {
          'data_inicio': newStart.toUtc().toIso8601String(),
          'data_fim': newEnd.toUtc().toIso8601String(),
          'estado': EstadoTarefa.pendente.toJson(), // Volta para pendente
          'atualizado_em': AppTimeZone.now().toUtc().toIso8601String(),
          'sync_status': SyncStatus.pending.toJson(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await clearFocusSession(id);
    }
  }

  Future<Map<String, dynamic>> validateDay({
    required DateTime data,
    required int duracaoMinutos,
    required String prioridade,
    required String userId,
    String? taskIdToExclude,
  }) async {
    const capacity = AppConfig.workMinutesPerDay;
    final tasks = (await getByDate(userId, data))
        .where((task) => task.id != taskIdToExclude && !task.isCancelada)
        .toList();
    // A completed task consumes what was actually spent. This returns any
    // unused planned time to the day's capacity.
    final occupied = tasks.fold<int>(0, (sum, task) {
      if (task.isConcluida) {
        return sum + (task.tempoRealMinutos ?? task.minutesOn(data));
      }
      return sum + task.minutesOn(data);
    });
    final free = (capacity - occupied).clamp(0, capacity);
    return {
      'viavel': free >= duracaoMinutos,
      'podeReagendar': false,
      'tempoLivreMinutos': free,
      'mensagem': free >= duracaoMinutos
          ? 'Há $free min livres. Pode agendar!'
          : 'Não há tempo livre suficiente.',
    };
  }

  Future<Map<String, dynamic>> executarReagendamento({
    required String userId,
    required List<Map<String, dynamic>> reagendamentoSugerido,
  }) async {
    for (final item in reagendamentoSugerido) {
      final id = item['tarefaId'] as String?;
      final date = DateTime.tryParse(item['dataSugerida'] as String? ?? '');
      if (id != null && date != null) {
        await rescheduleTask(id, date);
      }
    }
    return {
      'sucesso': true,
      'mensagem': 'Reagendamento guardado localmente.',
      'tarefasMovidas': reagendamentoSugerido
    };
  }

  Future<Map<String, dynamic>> getWeeklyStats(
      String userId, DateTime weekStart) async {
    // By id, because an event is listed on every day it occupies.
    final byId = <String, Task>{};
    for (var offset = 0; offset < 7; offset++) {
      for (final task in await getByDate(
          userId, weekStart.add(Duration(days: offset)))) {
        byId[task.id] = task;
      }
    }
    final tasks = byId.values;
    final completed = tasks.where((t) => t.isConcluida).length;
    return {
      'tarefasDefinidas': tasks.length,
      'tarefasConcluidas': completed,
      'percentualConclusao':
          tasks.isEmpty ? 0 : (completed * 100 / tasks.length).round()
    };
  }
}
