@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/database_space_reclaimer.dart';
import 'package:flutter_app/db/destructive_operation_lock.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/widgets/toast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite3;

class _Account {
  new(this.dir, {required int readers}) {
    main = MixinDatabase(_open(mainFile, readers));
    fts = FtsDatabase(_open(ftsFile, readers));
  }

  final Directory dir;
  late final MixinDatabase main;
  late final FtsDatabase fts;

  File get mainFile => File(p.join(dir.path, 'mixin.db'));

  File get ftsFile => File(p.join(dir.path, 'fts.db'));

  Directory get temp => Directory(p.join(dir.path, 'temp'));

  static QueryExecutor _open(File file, int readers) {
    QueryExecutor connect() => NativeDatabase(
      file,
      setup: (raw) => raw.execute('PRAGMA journal_mode = WAL'),
    );
    return readers == 0
        ? connect()
        : MultiExecutor.withReadPool(
            reads: List.generate(readers, (_) => connect()),
            write: connect(),
          );
  }

  var _next = 0;

  /// Adds messages of about 2 KB.
  Future<void> fill(int count) async {
    final from = _next;
    _next += count;
    await main.customStatement(
      'WITH RECURSIVE c(x) AS '
      '(SELECT ? + 1 UNION ALL SELECT x + 1 FROM c WHERE x < ?) '
      'INSERT INTO messages (message_id, conversation_id, user_id, category, '
      "content, status, created_at) SELECT 'm' || x, 'conv-1', 'user-1', "
      "'PLAIN_TEXT', hex(randomblob(1000)), 'READ', x FROM c",
      [from, _next],
    );
  }

  Future<void> fillIndex(int count) => fts.transaction(() async {
    for (var i = 0; i < count; i++) {
      await fts.insertFts(
        Message(
          messageId: 'f$i',
          conversationId: 'conv-1',
          userId: 'user-1',
          category: MessageCategory.plainText,
          content: List.generate(100, (j) => 'w${i}x$j').join(' '),
          status: MessageStatus.read,
          createdAt: DateTime.utc(2026),
        ),
      );
    }
  });

  Future<void> checkpoint() async {
    await main.customSelect('PRAGMA wal_checkpoint(TRUNCATE)').get();
    await fts.customSelect('PRAGMA wal_checkpoint(TRUNCATE)').get();
  }

  Future<int> liveBytes() async {
    final row = await main
        .customSelect(
          'SELECT (page_count - freelist_count) * page_size AS bytes '
          'FROM pragma_page_count, pragma_freelist_count, pragma_page_size',
        )
        .getSingle();
    return row.read<int>('bytes');
  }

  Future<ReclaimSpaceResult> reclaim({
    int Function(Directory directory)? freeBytes,
    void Function()? onVacuum,
    void Function(int attempt, int busy)? onCheckpointAttempt,
  }) => Database(main, fts).reclaimSpace(
    dbFile: mainFile,
    ftsDbFile: ftsFile,
    tempDir: temp,
    freeBytesProvider: (d) async => freeBytes?.call(d) ?? 1 << 40,
    retryDelay: Duration.zero,
    onVacuum: onVacuum,
    onCheckpointAttempt: onCheckpointAttempt,
  );
}

Future<_Account> _account({int readers = 0, int legacyIndexRows = 0}) async {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final dir = Directory.systemTemp.createTempSync('reclaim_');
  addTearDown(() => dir.deleteSync(recursive: true));
  if (legacyIndexRows > 0) {
    sqlite3.sqlite3.open(p.join(dir.path, 'fts.db'))
      ..execute(
        'CREATE VIRTUAL TABLE messages_fts USING FTS5( '
        'content, tokenize="unicode61 remove_diacritics 2 '
        "categories 'Co L* N* S*'\")",
      )
      ..execute(
        'CREATE TABLE messages_metas ( '
        'doc_id INTEGER NOT NULL, message_id TEXT NOT NULL PRIMARY KEY, '
        'conversation_id TEXT NOT NULL, category TEXT NOT NULL, '
        'user_id TEXT NOT NULL, created_at INTEGER NOT NULL)',
      )
      ..execute(
        'WITH RECURSIVE c(x) AS '
        '(SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < $legacyIndexRows) '
        'INSERT INTO messages_metas '
        "SELECT x, 'm' || x, 'conv-1', 'PLAIN_TEXT', 'user-1', x FROM c",
      )
      ..execute(
        'INSERT INTO messages_fts (rowid, content) '
        "SELECT doc_id, 'word' FROM messages_metas",
      )
      ..execute('PRAGMA user_version = 1')
      ..close();
  }
  final account = _Account(dir, readers: readers);
  addTearDown(() async {
    await account.main.close();
    await account.fts.close();
  });
  account.temp.createSync();
  await account.main.customSelect('SELECT 1').get();
  await account.fts.customSelect('SELECT 1').get();
  return account;
}

void main() {
  test('the disk check counts live pages, the WAL and a margin', () async {
    final account = await _account();
    await account.fill(400);
    await account.main.customStatement('DELETE FROM messages');
    await account.checkpoint();
    await account.fill(20);

    final live = await account.liveBytes();
    final wal = File('${account.mainFile.path}-wal').lengthSync();
    final required = (live * 2.2).ceil() + wal;
    expect(wal, greaterThan(0));
    expect(required, lessThan(account.mainFile.lengthSync()));

    for (final fullVolume in [account.dir.path, account.temp.path]) {
      final short = await account.reclaim(
        freeBytes: (d) => d.path == fullVolume ? required - 1 : 1 << 40,
      );
      expect(
        short.main,
        isA<ReclaimNeedsSpace>().having((o) => o.missingBytes, 'missing', 1),
      );
    }

    final enough = await account.reclaim(freeBytes: (_) => required);
    expect(
      enough.main,
      isA<Reclaimed>().having((o) => o.freedBytes, 'freed', greaterThan(0)),
    );
  });

  test('a file without enough space does not stop the other', () async {
    final account = await _account();
    await account.fill(400);
    await account.fillIndex(400);
    await account.main.customStatement('DELETE FROM messages');
    await account.fts.deleteByConversationId('conv-1');
    await account.checkpoint();
    final ftsBefore = account.ftsFile.lengthSync();

    // Enough for the emptied index, too little for a main file with rows.
    await account.fill(400);
    final result = await account.reclaim(freeBytes: (_) => 300 * 1024);

    expect(result.main, isA<ReclaimNeedsSpace>());
    expect(result.fts, isA<Reclaimed>());
    expect(account.ftsFile.lengthSync(), lessThan(ftsBefore));
  });

  test('a file that fails does not stop the other', () async {
    final account = await _account();
    await account.fillIndex(400);
    await account.fts.deleteByConversationId('conv-1');
    await account.checkpoint();
    var calls = 0;
    final result = await account.reclaim(
      freeBytes: (_) => calls++ == 0 ? throw StateError('df') : 1 << 40,
    );
    expect(result.main, isA<ReclaimFailed>());
    expect(
      result.fts,
      isA<Reclaimed>().having((o) => o.freedBytes, 'freed', greaterThan(0)),
    );
  });

  test(
    'both databases become FULL and a second run does not VACUUM either',
    () async {
      final account = await _account(readers: 4);
      // Every reader opens the file before the conversion, as in the app.
      for (var i = 0; i < 16; i++) {
        await account.main.customSelect('PRAGMA auto_vacuum').get();
      }
      var vacuums = 0;
      await account.fill(400);
      await account.fillIndex(400);
      await account.reclaim(onVacuum: () => vacuums++);
      expect(vacuums, 2, reason: 'mixin.db and fts.db');

      for (final file in [account.mainFile, account.ftsFile]) {
        final raw = sqlite3.sqlite3.open(file.path);
        try {
          expect(raw.select('PRAGMA auto_vacuum').single.values.first, 1);
        } finally {
          raw.close();
        }
      }

      final beforeMain = account.mainFile.lengthSync();
      final beforeFts = account.ftsFile.lengthSync();
      await account.main.customStatement('DELETE FROM messages');
      await account.fts.deleteByConversationId('conv-1');
      await account.checkpoint();
      await account.reclaim(onVacuum: () => vacuums++);

      expect(vacuums, 2, reason: 'neither database VACUUMs again');
      expect(account.mainFile.lengthSync(), lessThan(beforeMain ~/ 2));
      expect(account.ftsFile.lengthSync(), lessThan(beforeFts ~/ 2));
    },
  );

  test('INCREMENTAL database becomes FULL without VACUUM', () async {
    final account = await _account();
    await account.fill(400);
    await account.main.customStatement('PRAGMA auto_vacuum = INCREMENTAL');
    await account.main.customStatement('VACUUM');
    await account.main.customStatement('DELETE FROM messages WHERE rowid > 50');
    await account.checkpoint();
    final beforeMain = account.mainFile.lengthSync();

    var vacuums = 0;
    final result = await account.reclaim(onVacuum: () => vacuums++);
    expect(result.main, isA<Reclaimed>());
    expect(result.fts, isA<Reclaimed>());
    expect(vacuums, 1, reason: 'only fts.db VACUUMs');
    expect(account.mainFile.lengthSync(), lessThan(beforeMain ~/ 2));

    final raw = sqlite3.sqlite3.open(account.mainFile.path);
    try {
      expect(raw.select('PRAGMA auto_vacuum').single.values.first, 1);
      expect(raw.select('PRAGMA freelist_count').single.values.first, 0);
    } finally {
      raw.close();
    }
  });

  test('FULL database automatically reclaims free pages on delete', () async {
    final account = await _account();
    await account.fill(400);
    await account.reclaim();
    final beforeMain = account.mainFile.lengthSync();

    final expected = await account.main
        .customSelect(
          'SELECT message_id, content FROM messages WHERE rowid <= 100 '
          'ORDER BY rowid',
        )
        .get();
    await account.main.customStatement(
      'DELETE FROM messages WHERE rowid > 100',
    );
    await account.checkpoint();

    final freelist =
        (await account.main.customSelect('PRAGMA freelist_count').getSingle())
            .data
            .values
            .first;
    expect(freelist, 0);
    expect(account.mainFile.lengthSync(), lessThan(beforeMain ~/ 2));

    final remaining = await account.main
        .customSelect('SELECT message_id, content FROM messages ORDER BY rowid')
        .get();
    expect(remaining.length, 100);
    expect(
      [
        for (final r in remaining)
          (r.read<String>('message_id'), r.read<String>('content')),
      ],
      [
        for (final r in expected)
          (r.read<String>('message_id'), r.read<String>('content')),
      ],
    );
  });

  test('an unfinished index rebuild is reported', () async {
    final account = await _account(legacyIndexRows: 1000);
    // The rebuild needs 900 bytes for each of the 1000 rows.
    final short = await account.reclaim(freeBytes: (_) => 800 * 1000);
    expect(short.fts, isA<ReclaimNeedsSpace>());
    expect(await account.fts.hasLegacyTables(), isTrue);

    expect((await account.reclaim()).fts, isA<ReclaimIndexRebuilding>());
    // Without space, only a rebuild that already runs can finish.
    final finished = await account.fts.rebuildAll(
      dbDir: account.dir,
      freeBytesProvider: (_) async => 0,
    );
    expect(finished, isTrue);
    expect(await account.fts.hasLegacyTables(), isFalse);
  });

  test('a half-done rebuild needs space only for the other rows', () async {
    final account = await _account(legacyIndexRows: 1000);
    await account.fts.rebuildBatch(batchSize: 900);
    final wal = File('${account.ftsFile.path}-wal').lengthSync();
    // 100 rows * 900 bytes.
    for (final (free, rebuilt) in [(90000 - 1, false), (90000, true)]) {
      expect(
        await account.fts.rebuildAll(
          dbDir: account.dir,
          freeBytesProvider: (_) async => wal + free,
        ),
        rebuilt,
      );
    }
  });

  test('reclamation does not start while a clear runs', () async {
    final account = await _account();
    final gate = Completer<void>();
    final clear = DestructiveOperationLock.runLocked(() => gate.future);
    var vacuums = 0;
    final refused = expectLater(
      account.reclaim(onVacuum: () => vacuums++),
      throwsA(isA<ToastError>()),
    );
    gate.complete();
    await clear;
    await refused;
    expect(vacuums, 0);
  });

  test('a busy checkpoint is retried without another VACUUM', () async {
    final account = await _account();
    await account.fill(1);
    await account.reclaim();
    final reader = sqlite3.sqlite3.open(account.mainFile.path);
    addTearDown(reader.close);
    reader
      ..execute('BEGIN')
      ..select('SELECT * FROM messages');
    await account.fill(10);

    // The two files share the callbacks; mixin.db is first.
    var vacuums = 0;
    final attempts = <int>[];
    final result = await account.reclaim(
      onVacuum: () => vacuums++,
      onCheckpointAttempt: (attempt, busy) {
        attempts.add(attempt);
        if (attempts.length == 1) {
          expect(busy, isNot(0));
          reader.execute('COMMIT');
        }
      },
    );

    expect(result.main, isA<Reclaimed>());
    expect(attempts, [1, 2, 1]);
    expect(vacuums, 0, reason: 'both are already FULL');
    expect(File('${account.mainFile.path}-wal').lengthSync(), 0);
  });

  test('a checkpoint that stays busy is not a success', () async {
    final account = await _account();
    await account.fill(1);
    final reader = sqlite3.sqlite3.open(account.mainFile.path);
    addTearDown(reader.close);
    reader
      ..execute('BEGIN')
      ..select('SELECT * FROM messages');
    final result = await account.reclaim();
    expect(result.main, isA<ReclaimBusy>());
    expect(result.fts, isA<Reclaimed>());
  });

  test('VACUUM preserves message rowids', () async {
    final account = await _account();
    await account.fill(5);
    await account.main.customStatement(
      'DELETE FROM messages WHERE rowid IN (2, 4)',
    );
    Future<Map<String, int>> rowids() async => {
      for (final row
          in await account.main
              .customSelect('SELECT rowid AS r, message_id AS m FROM messages')
              .get())
        row.read<String>('m'): row.read<int>('r'),
    };
    final before = await rowids();
    expect((await account.reclaim()).main, isA<Reclaimed>());
    expect(await rowids(), before);
  });

  test('needsCompress is true until both databases are FULL', () async {
    final account = await _account();
    final db = Database(account.main, account.fts);
    expect(await db.needsCompress(), isTrue);

    await account.main.customStatement('PRAGMA auto_vacuum = FULL');
    await account.main.customStatement('VACUUM');
    expect(await db.needsCompress(), isTrue);

    await account.reclaim();
    expect(await db.needsCompress(), isFalse);
  });
}
