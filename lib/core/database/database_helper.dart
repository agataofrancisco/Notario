import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

class DatabaseHelper {
  static final DatabaseHelper instance = DatabaseHelper._init();

  DatabaseHelper._init();
  DatabaseHelper.forTesting(Database database) : _database = database;

  Database? _database;

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDB('notario.db');
    return _database!;
  }

  Future<Database> _initDB(String filePath) async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, filePath);

    return await openDatabase(
      path,
      version: 8,
      onCreate: _createDB,
      onUpgrade: _onUpgrade,
      onOpen: ensureIndexes,
    );
  }

  /// Only speeds up reading, so it is added at opening instead of through a
  /// new version: an older app can still open the same database.
  @visibleForTesting
  static Future<void> ensureIndexes(Database db) => db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tasks_user_inicio '
        'ON tasks(user_id, data_inicio)',
      );

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await db.execute(
          'ALTER TABLE tasks ADD COLUMN is_negotiable INTEGER DEFAULT 1');
      await db.execute(
          'ALTER TABLE tasks ADD COLUMN safety_margin_minutes INTEGER DEFAULT 0');
    }
    if (oldVersion < 3) {
      await db.execute("UPDATE users SET timezone = 'Africa/Luanda'");
      await db.execute(
          "ALTER TABLE tasks ADD COLUMN remote_type TEXT DEFAULT 'local'");
      await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_tasks_remote_event ON tasks(user_id, google_event_id)');
    }
    if (oldVersion < 4) {
      await _createProgressTables(db);
    }
    if (oldVersion < 5) {
      await _createFocusSessionTable(db);
    }
    if (oldVersion < 6) {
      await db.execute('DROP INDEX IF EXISTS idx_tasks_remote_event');
      await db
          .execute('''CREATE UNIQUE INDEX IF NOT EXISTS idx_tasks_remote_event
        ON tasks(user_id, remote_type, google_event_id)''');
    }
    if (oldVersion < 7) {
      await db.execute('ALTER TABLE notes RENAME TO notes_old');
      await _createNotesTable(db);
      await db.execute('''
        INSERT INTO notes (
          id, user_id, google_event_id, titulo, conteudo, data_lembrete,
          notificacao_enviada, sincronizado, versao, criado_em, atualizado_em, sync_status
        )
        SELECT id, user_id, google_event_id, titulo, conteudo,
          NULLIF(data_lembrete, ''), 0, sincronizado, versao, criado_em,
          atualizado_em, sync_status
        FROM notes_old
      ''');
      await db.execute('DROP TABLE notes_old');
      await db.execute('CREATE INDEX idx_notes_user_id ON notes(user_id)');
      await db.execute(
          'CREATE INDEX idx_notes_data_lembrete ON notes(data_lembrete)');
    }
    if (oldVersion < 8) {
      await db.execute('ALTER TABLE tasks ADD COLUMN deadline TEXT');
    }
  }

  Future<void> _createDB(Database db, int version) async {
    // Tabela de utilizadores
    await db.execute('''
      CREATE TABLE users (
        id TEXT PRIMARY KEY,
        google_id TEXT NOT NULL,
        email TEXT NOT NULL,
        nome TEXT NOT NULL,
        foto_url TEXT,
        google_calendar_id TEXT,
        timezone TEXT DEFAULT 'Africa/Luanda',
        criado_em TEXT NOT NULL,
        atualizado_em TEXT NOT NULL
      )
    ''');

    // Tabela de tarefas
    await db.execute('''
      CREATE TABLE tasks (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        google_event_id TEXT,
        titulo TEXT NOT NULL,
        descricao TEXT,
        data_inicio TEXT NOT NULL,
        data_fim TEXT NOT NULL,
        duracao_minutos INTEGER NOT NULL,
        prioridade TEXT NOT NULL,
        aviso_antes_minutos INTEGER DEFAULT 10,
        aviso_depois_minutos INTEGER DEFAULT 5,
        estado TEXT DEFAULT 'pendente',
        tempo_real_minutos INTEGER,
        is_negotiable INTEGER DEFAULT 1,
        safety_margin_minutes INTEGER DEFAULT 0,
        sincronizado INTEGER DEFAULT 0,
        versao INTEGER DEFAULT 2,
        criado_em TEXT NOT NULL,
        atualizado_em TEXT NOT NULL,
        concluido_em TEXT,
        deadline TEXT,
        sync_status TEXT DEFAULT 'synced',
        remote_type TEXT DEFAULT 'local',
        FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
      )
    ''');

    // Índices para tarefas
    await db.execute('''
      CREATE INDEX idx_tasks_user_id ON tasks(user_id)
    ''');
    await db.execute('''
      CREATE INDEX idx_tasks_data_inicio ON tasks(data_inicio)
    ''');
    await db.execute('''
      CREATE INDEX idx_tasks_sync_status ON tasks(sync_status)
    ''');
    await db.execute('''
      CREATE UNIQUE INDEX idx_tasks_remote_event
      ON tasks(user_id, remote_type, google_event_id)
    ''');

    // Tabela de notas
    await _createNotesTable(db);

    // Índices para notas
    await db.execute('''
      CREATE INDEX idx_notes_user_id ON notes(user_id)
    ''');
    await db.execute('''
      CREATE INDEX idx_notes_data_lembrete ON notes(data_lembrete)
    ''');

    // Tabela de estatísticas
    await db.execute('''
      CREATE TABLE statistics (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        data TEXT NOT NULL,
        tarefas_planejadas INTEGER DEFAULT 0,
        tarefas_concluidas INTEGER DEFAULT 0,
        tempo_planejado_minutos INTEGER DEFAULT 0,
        tempo_real_minutos INTEGER DEFAULT 0,
        pontuacao REAL DEFAULT 0,
        criado_em TEXT NOT NULL,
        atualizado_em TEXT NOT NULL,
        UNIQUE(user_id, data),
        FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
      )
    ''');

    // Tabela de fila de sincronização
    await db.execute('''
      CREATE TABLE sync_queue (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        entidade_tipo TEXT NOT NULL,
        entidade_id TEXT NOT NULL,
        operacao TEXT NOT NULL,
        payload TEXT NOT NULL,
        processado INTEGER DEFAULT 0,
        tentativas INTEGER DEFAULT 0,
        erro TEXT,
        criado_em TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE INDEX idx_sync_queue_processado ON sync_queue(processado)
    ''');
    await _createProgressTables(db);
    await _createFocusSessionTable(db);
  }

  Future<void> _createNotesTable(Database db) async {
    await db.execute('''
      CREATE TABLE notes (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        google_event_id TEXT,
        titulo TEXT NOT NULL,
        conteudo TEXT NOT NULL,
        data_lembrete TEXT,
        notificacao_enviada INTEGER DEFAULT 0,
        sincronizado INTEGER DEFAULT 0,
        versao INTEGER DEFAULT 1,
        criado_em TEXT NOT NULL,
        atualizado_em TEXT NOT NULL,
        sync_status TEXT DEFAULT 'synced',
        FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
      )
    ''');
  }

  Future<void> _createFocusSessionTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS focus_sessions (
        task_id TEXT PRIMARY KEY,
        elapsed_seconds INTEGER NOT NULL DEFAULT 0,
        running_since_utc TEXT,
        updated_at_utc TEXT NOT NULL
      )
    ''');
  }

  Future<void> _createProgressTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS progress_events (
        operation_id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        completed_at TEXT NOT NULL,
        actual_minutes INTEGER NOT NULL,
        kind TEXT NOT NULL DEFAULT 'completed',
        sync_status TEXT NOT NULL DEFAULT 'pending',
        attempts INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_progress_events_pending
      ON progress_events(user_id, sync_status, created_at)
    ''');
  }

  Future<void> close() async {
    await (await database).close();
  }
}
