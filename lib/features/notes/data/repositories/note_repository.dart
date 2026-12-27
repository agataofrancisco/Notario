import 'package:sqflite/sqflite.dart';
import '../../../../core/config/app_timezone.dart';
import '../../../../core/database/database_helper.dart';
import '../../domain/entities/note.dart';

/// Notes are stored on-device so creating and reading them never requires
/// Firestore or an active connection.
class NoteRepository {
  NoteRepository({DatabaseHelper? databaseHelper})
      : _databaseHelper = databaseHelper ?? DatabaseHelper.instance;

  final DatabaseHelper _databaseHelper;

  Future<void> create(Note note) async {
    final db = await _databaseHelper.database;
    await db.insert(
      'notes',
      note.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<Note?> getById(String id) async {
    final db = await _databaseHelper.database;
    final rows = await db.query(
      'notes',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : Note.fromMap(rows.first);
  }

  Stream<List<Note>> watchUserNotes(String userId) async* {
    yield await getByUserId(userId);
  }

  Future<List<Note>> getByUserId(String userId) async {
    final db = await _databaseHelper.database;
    final rows = await db.query(
      'notes',
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    // Sorted here because older rows have no offset and do not compare
    // correctly, as text, with the UTC values written now.
    return rows.map(Note.fromMap).toList()
      ..sort((a, b) => b.criadoEm.compareTo(a.criadoEm));
  }

  /// Durable source for reminder recovery after app restart.
  /// [overdue] also includes reminders that were due up to that long ago.
  Future<List<Note>> getFutureReminders(String userId,
      {Duration overdue = Duration.zero}) async {
    final now = AppTimeZone.now().subtract(overdue);
    return (await getByUserId(userId))
        .where((note) => note.lembrete?.isAfter(now) ?? false)
        .toList()
      ..sort((a, b) => a.lembrete!.compareTo(b.lembrete!));
  }

  Future<List<Note>> getPendingReminders(String userId) async {
    final db = await _databaseHelper.database;
    final rows = await db.query(
      'notes',
      where: 'user_id = ? AND notificacao_enviada = 0 '
          'AND data_lembrete IS NOT NULL AND data_lembrete <= ?',
      whereArgs: [userId, DateTime.now().toIso8601String()],
      orderBy: 'data_lembrete ASC',
    );
    return rows.map(Note.fromMap).toList();
  }

  Future<void> update(Note note) async {
    final db = await _databaseHelper.database;
    await db.update(
      'notes',
      note.toMap(),
      where: 'id = ?',
      whereArgs: [note.id],
    );
  }

  Future<void> delete(String id) async {
    final db = await _databaseHelper.database;
    await db.delete('notes', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> markNotificationSent(String id) async {
    final db = await _databaseHelper.database;
    await db.update(
      'notes',
      {
        'notificacao_enviada': 1,
        'atualizado_em': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> clear() async {
    final db = await _databaseHelper.database;
    await db.delete('notes');
  }
}
