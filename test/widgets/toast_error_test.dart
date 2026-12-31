@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/isolate.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/db/util/open_database.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/widgets/toast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

const _diskFull = 'Not enough disk space. Free up some space and try again.';
const _busy = 'The database is busy. Please try again later.';

/// The error of [action] on a database that runs in its own isolate, as in the
/// app.
Future<Object> _errorOf(
  WidgetTester tester,
  Future<void> Function(MixinDatabase database, File file) action,
) async => (await tester.runAsync(() async {
  mixinDocumentsDirectory = Directory.systemTemp.createTempSync('toast_error');
  addTearDown(() => mixinDocumentsDirectory.deleteSync(recursive: true));
  final database = MixinDatabase(
    await openQueryExecutor(
      identityNumber: '1000',
      dbName: 'mixin',
      fromMainIsolate: true,
      readCount: 1,
    ),
  );
  try {
    await database.customSelect('SELECT 1').get();
    await action(
      database,
      File(p.join(mixinDocumentsDirectory.path, '1000', 'mixin.db')),
    );
  } catch (error) {
    return error;
  } finally {
    await database.close();
  }
  throw StateError('The action did not fail');
}))!;

Future<String> _textOf(WidgetTester tester, Object error) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [Localization.delegate],
      home: Builder(
        builder: (context) => Text(ToastError.errorToString(context, error)),
      ),
    ),
  );
  await tester.pump();
  return tester.widget<Text>(find.byType(Text)).data!;
}

Future<void> _insert(MixinDatabase database, {int bytes = 1}) =>
    database.customStatement(
      'INSERT INTO properties ("key", "group", "value") VALUES (?, ?, ?)',
      ['secret', 'setting', 'x' * bytes],
    );

Future<void> _fill(MixinDatabase database) async {
  final pages = await database
      .customSelect('PRAGMA page_count')
      .map((row) => row.read<int>('page_count'))
      .getSingle();
  await database.customStatement('PRAGMA max_page_count = $pages');
}

void main() {
  testWidgets('a full disk', (tester) async {
    final error = await _errorOf(tester, (database, _) async {
      await _fill(database);
      await _insert(database, bytes: 1 << 16);
    });
    expect(error, isA<DriftRemoteException>());
    expect(await _textOf(tester, error), _diskFull);
  });

  testWidgets('a full disk after which the rollback fails', (tester) async {
    final error = await _errorOf(tester, (database, _) async {
      await _fill(database);
      // SQLite ends the transaction by itself, so the rollback of drift fails.
      await database.transaction(() => _insert(database, bytes: 1 << 16));
    });
    expect(error, isA<CouldNotRollBackException>());
    expect(await _textOf(tester, error), _diskFull);
  });

  testWidgets('a database that another connection holds', (tester) async {
    final error = await _errorOf(tester, (database, file) async {
      await database.customStatement('PRAGMA busy_timeout = 0');
      final other = MixinDatabase(NativeDatabase(file));
      await other.customStatement('BEGIN IMMEDIATE');
      try {
        await _insert(database);
      } finally {
        await other.customStatement('ROLLBACK');
        await other.close();
      }
    });
    expect(error, isA<DriftRemoteException>());
    expect(await _textOf(tester, error), _busy);
  });

  testWidgets('a locked table', (tester) async {
    final error = SqliteException(
      extendedResultCode: 6,
      message: 'database table is locked',
    );
    expect(await _textOf(tester, error), _busy);
  });

  testWidgets('another database error shows no SQL and no parameters', (
    tester,
  ) async {
    final error = await _errorOf(tester, (database, _) async {
      await _insert(database);
      await _insert(database);
    });
    expect(error.toString(), contains('secret'));
    expect(
      await _textOf(tester, error),
      'UNIQUE constraint failed: properties.key, properties.group (1555)',
    );
  });
}
