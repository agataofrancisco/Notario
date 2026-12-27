import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/database/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test('the app database opens with the index for reading a day', () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final folder = await Directory.systemTemp.createTemp('notario-db');
    addTearDown(() => folder.delete(recursive: true));
    await databaseFactory.setDatabasesPath(folder.path);

    final database = await DatabaseHelper.instance.database;
    addTearDown(DatabaseHelper.instance.close);
    final indexes = await database.query('sqlite_master',
        where: "type = 'index' AND name = 'idx_tasks_user_inicio'");
    expect(indexes, hasLength(1));
    expect(await database.getVersion(), 8);
  });
}
