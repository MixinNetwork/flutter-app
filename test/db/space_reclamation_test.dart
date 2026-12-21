@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/database_space_reclaimer.dart';
import 'package:flutter_app/db/destructive_operation_lock.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite3;

Message _makeMessage(String id, {String content = 'payload', int offset = 0}) =>
    Message(
      messageId: id,
      conversationId: 'conv-1',
      userId: 'user-1',
      category: MessageCategory.plainText,
      content: content,
      status: MessageStatus.read,
      createdAt: DateTime.utc(2026).add(Duration(seconds: offset)),
    );

void main() {
  test('conversion disk check includes WAL and headroom', () async {
    final tempDir = await Directory.systemTemp.createTemp('reclaim_disk_');
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final walFile = File('${mainFile.path}-wal');
    final mainDb = MixinDatabase(NativeDatabase(mainFile));
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    await mainDb.customStatement('PRAGMA auto_vacuum = NONE');
    await mainDb.customStatement('PRAGMA journal_mode = WAL');
    await mainDb.into(mainDb.messages).insert(_makeMessage('m1'));
    // Ensure a non-zero WAL file exists.
    final dbSize = await mainFile.length();
    final walSize = walFile.existsSync() ? await walFile.length() : 0;
    final exactRequired = (2.5 * (dbSize + walSize)).ceil();

    final db = Database(mainDb, ftsDb);
    final skipped = await db.reclaimSpace(
      dbFile: mainFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async => exactRequired,
    );
    expect(skipped, ReclaimSpaceResult.skippedInsufficientSpace);

    final ok = await db.reclaimSpace(
      dbFile: mainFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async => exactRequired + 1024 * 1024,
    );
    expect(ok, ReclaimSpaceResult.completed);
    final mode = await mainDb.customSelect('PRAGMA auto_vacuum').getSingle();
    expect(mode.data.values.first, 2); // INCREMENTAL
  });

  test('busy checkpoint retries without VACUUM', () async {
    final tempDir = await Directory.systemTemp.createTemp('reclaim_busy_');
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final walFile = File('${mainFile.path}-wal');
    final mainDb = MixinDatabase(NativeDatabase(mainFile));
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    await mainDb.customStatement('PRAGMA journal_mode = WAL');
    await mainDb.customStatement('PRAGMA auto_vacuum = INCREMENTAL');
    await mainDb.customStatement('VACUUM');
    await mainDb.into(mainDb.messages).insert(_makeMessage('m1'));
    // Hold a read transaction on a separate sqlite3 connection to make checkpoint busy.
    final reader = sqlite3.sqlite3.open(mainFile.path);
    addTearDown(reader.close);
    reader
      ..execute('PRAGMA busy_timeout = 0')
      ..execute('BEGIN')
      ..select('SELECT * FROM messages');

    await mainDb
        .into(mainDb.messages)
        .insert(_makeMessage('m2', content: 'x' * 4000, offset: 1));
    expect(walFile.existsSync() && walFile.lengthSync() > 0, isTrue);

    var attempts = 0;
    var vacuumCalls = 0;
    final db = Database(mainDb, ftsDb);
    final result = await db.reclaimSpace(
      dbFile: mainFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async => 1 << 40,
      maxCheckpointRetries: 3,
      retryDelay: Duration.zero,
      onCheckpointAttempt: (attempt, busy) {
        attempts = attempt;
        if (attempt == 1) {
          expect(busy, isNot(0));
          // Release reader before next retry.
          reader.execute('COMMIT');
        }
      },
      onVacuum: () => vacuumCalls++,
    );

    expect(result, ReclaimSpaceResult.completed);
    expect(attempts, greaterThanOrEqualTo(2));
    expect(vacuumCalls, 0);
    expect(walFile.existsSync() ? walFile.lengthSync() : 0, 0);
  });

  test('VACUUM preserves message rowids', () async {
    final tempDir = await Directory.systemTemp.createTemp('reclaim_rowids_');
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final mainDb = MixinDatabase(NativeDatabase(mainFile));
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    for (var i = 1; i <= 5; i++) {
      await mainDb.into(mainDb.messages).insert(_makeMessage('r$i', offset: i));
    }
    await mainDb.customStatement(
      "DELETE FROM messages WHERE message_id = 'r2'",
    );
    await mainDb.customStatement(
      "DELETE FROM messages WHERE message_id = 'r4'",
    );

    Future<Map<String, int>> readRowids() async {
      final rows = await mainDb
          .customSelect('SELECT rowid, message_id FROM messages ORDER BY rowid')
          .get();
      return {
        for (final r in rows)
          r.read<String>('message_id'): r.read<int>('rowid'),
      };
    }

    final before = await readRowids();
    final db = Database(mainDb, ftsDb);
    final result = await db.reclaimSpace(
      dbFile: mainFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async => 1 << 40,
    );
    expect(result, ReclaimSpaceResult.completed);
    final after = await readRowids();
    expect(after, before);
  });

  test('reclamation lock excludes clear and migration', () async {
    final order = <String>[];
    final first = DestructiveOperationLock.runLocked(() async {
      order.add('reclaim-start');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      order.add('reclaim-end');
    });
    final second = DestructiveOperationLock.runLocked(() async {
      order
        ..add('other-start')
        ..add('other-end');
    });
    await Future.wait([first, second]);
    expect(order, ['reclaim-start', 'reclaim-end', 'other-start', 'other-end']);
  });

  test('reclaim skips when cross-isolate clear operation is active', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'reclaim_active_clear_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final mainDb = MixinDatabase(NativeDatabase(mainFile));
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    await mainDb.customStatement(
      'INSERT INTO clear_chat_operations '
      '(conversation_id, cutoff_rowid, total_count, next_rowid) '
      "VALUES ('conv-active', 1, 1, 1)",
    );

    final db = Database(mainDb, ftsDb);
    final result = await db.reclaimSpace(
      dbFile: mainFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async => 1 << 40,
    );
    expect(result, ReclaimSpaceResult.skippedOperationInProgress);
  });

  test('M2: reclaim skips FTS VACUUM when free space is insufficient or legacy exists', () async {
    final tempDir = await Directory.systemTemp.createTemp('reclaim_m2_');
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));
    final mainDb = MixinDatabase(NativeDatabase(mainFile));
    final ftsDb = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    await mainDb.customStatement('PRAGMA auto_vacuum = INCREMENTAL');
    await mainDb.customStatement('VACUUM');
    await ftsDb.customSelect('SELECT 1').get();

    final db = Database(mainDb, ftsDb);
    var freeBytesCalls = 0;
    final result = await db.reclaimSpace(
      dbFile: mainFile,
      ftsDbFile: ftsFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async {
        freeBytesCalls++;
        return 0;
      },
    );
    expect(result, ReclaimSpaceResult.skippedFtsInsufficientSpace);
    expect(freeBytesCalls, greaterThanOrEqualTo(1));
  });

  test('L2: reclaim returns completed when mixin.db succeeds and FTS is still rebuilding', () async {
    final tempDir = await Directory.systemTemp.createTemp('reclaim_l2_');
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));

    sqlite3.sqlite3.open(ftsFile.path)
      ..execute(
        'CREATE VIRTUAL TABLE messages_fts USING FTS5( '
        'content, tokenize="unicode61 remove_diacritics 2 categories \'Co L* N* S*\'")',
      )
      ..execute(
        'CREATE TABLE messages_metas ( '
        'doc_id INTEGER NOT NULL, message_id TEXT NOT NULL PRIMARY KEY, '
        'conversation_id TEXT NOT NULL, category TEXT NOT NULL, '
        'user_id TEXT NOT NULL, created_at INTEGER NOT NULL)',
      )
      ..execute('PRAGMA user_version = 1')
      ..close();

    final mainDb = MixinDatabase(NativeDatabase(mainFile));
    final ftsDb = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await ftsDb.customSelect('SELECT 1').get();
    expect(await ftsDb.hasLegacyTables(), isTrue);

    final db = Database(mainDb, ftsDb);
    final result = await db.reclaimSpace(
      dbFile: mainFile,
      ftsDbFile: ftsFile,
      tempDir: tempDir,
      freeBytesProvider: (_) async => 1 << 40,
    );
    expect(result, ReclaimSpaceResult.completed);
  });
}
