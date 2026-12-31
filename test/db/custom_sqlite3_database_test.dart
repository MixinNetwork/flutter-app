@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:flutter_app/db/custom_sqlite3_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a slow statement succeeds when its query plan fails', () {
    final db = DatabaseProfiler(sqlite3.openInMemory(), explain: true);
    addTearDown(db.close);
    db
      ..createFunction(
        functionName: 'slow',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) {
          sleep(const Duration(milliseconds: 30));
          return args.first;
        },
      )
      ..execute('CREATE TABLE source (id INTEGER)')
      ..execute('INSERT INTO source VALUES (1), (2)')
      ..execute('CREATE TEMP TABLE kept AS SELECT slow(id) AS id FROM source');

    expect(db.select('SELECT id FROM kept ORDER BY id').rows, [
      [1],
      [2],
    ]);
  });
}
