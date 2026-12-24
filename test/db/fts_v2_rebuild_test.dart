@TestOn('linux || mac-os')
library;

import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/workers/job/delete_old_fts_record_job.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite3;

Message _makeMessage(
  String id, {
  String conversationId = 'conv-1',
  String content = 'hello world',
  int offsetSeconds = 0,
}) => Message(
  messageId: id,
  conversationId: conversationId,
  userId: 'user-1',
  category: MessageCategory.plainText,
  content: content,
  status: MessageStatus.read,
  createdAt: DateTime.utc(2026).add(Duration(seconds: offsetSeconds)),
);

void _createV1FtsWithOrphans(
  File file, {
  int liveCount = 10,
  int orphanCount = 10,
}) {
  final db = sqlite3.sqlite3.open(file.path)
    ..execute(
      'CREATE VIRTUAL TABLE messages_fts USING FTS5( '
      'content, tokenize="unicode61 remove_diacritics 2 categories \'Co L* N* S*\'")',
    )
    ..execute(
      'CREATE TABLE messages_metas ( '
      'doc_id INTEGER NOT NULL, '
      'message_id TEXT NOT NULL, '
      'conversation_id TEXT NOT NULL, '
      'category TEXT NOT NULL, '
      'user_id TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (message_id))',
    )
    ..execute(
      'CREATE INDEX messages_metas_doc_id_created_at '
      'ON messages_metas (doc_id, created_at)',
    )
    ..execute(
      'CREATE INDEX messages_metas_conversation_id_user_id_category '
      'ON messages_metas (conversation_id, user_id, category)',
    )
    ..execute('PRAGMA user_version = 1');

  for (var i = 1; i <= orphanCount; i++) {
    db.execute('INSERT INTO messages_fts (content) VALUES (?)', [
      'orphan token $i',
    ]);
  }
  for (var i = 1; i <= liveCount; i++) {
    db
      ..execute('INSERT INTO messages_fts (content) VALUES (?)', [
        'live token $i',
      ])
      ..execute(
        'INSERT INTO messages_metas '
        '(doc_id, message_id, conversation_id, category, user_id, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        [
          orphanCount + i,
          'live-$i',
          'conv-1',
          MessageCategory.plainText,
          'user-1',
          DateTime.utc(2026).add(Duration(seconds: i)).millisecondsSinceEpoch,
        ],
      );
  }
  db.close();
}

Future<List<String>> _allMetaIds(FtsDatabase fts) async {
  final rows = await fts
      .customSelect('SELECT message_id FROM messages_metas')
      .get();
  return rows.map((r) => r.read<String>('message_id')).toList();
}

Future<bool> _hasTable(FtsDatabase fts, String name) async {
  final row = await fts
      .customSelect(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' "
        "AND name='$name') AS ok",
      )
      .getSingle();
  return row.read<bool>('ok');
}

/// Reports the legacy tables that another connection has just dropped.
class _LateLegacyCheck extends FtsDatabase {
  new(super.e);

  bool sawLegacyTables = false;

  @override
  Future<bool> hasLegacyTables() async =>
      sawLegacyTables || await super.hasLegacyTables();
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    '1. upgrade fixture with orphans gives parity and drops orphans',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fts_same_upgrade_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 25, orphanCount: 30);

      final fts = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts.close);

      expect(await _hasTable(fts, 'messages_metas_old'), isTrue);
      final before = await fts.fuzzySearchPage(
        query: 'live token',
        limit: 100,
        conversationIds: const [],
      );
      expect(before.rows.length, 25);

      final finished = await fts.rebuildAll(
        batchSize: 7,
        dbDir: tempDir,
        freeBytesProvider: (_) async => 1 << 40,
      );
      expect(finished, isTrue);

      expect(await _hasTable(fts, 'messages_metas_old'), isFalse);
      expect(await _hasTable(fts, 'messages_fts_old'), isFalse);

      final after = await fts.fuzzySearchPage(
        query: 'live token',
        limit: 100,
        conversationIds: const [],
      );
      expect(
        after.rows.map((r) => r.messageId).toSet(),
        before.rows.map((r) => r.messageId).toSet(),
      );

      final orphanHits = await fts.fuzzySearchPage(
        query: 'orphan',
        limit: 100,
        conversationIds: const [],
      );
      expect(orphanHits.rows, isEmpty);

      final ic = await fts.customSelect('PRAGMA integrity_check').getSingle();
      expect(ic.data.values.first, 'ok');
    },
  );

  test(
    '2. random interleaving of insert, delete, duplicate, and rebuild batches',
    () async {
      for (final seed in const [1, 7, 42]) {
        final tempDir = await Directory.systemTemp.createTemp(
          'fts_same_seed_${seed}_',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final ftsFile = File(p.join(tempDir.path, 'fts.db'));
        _createV1FtsWithOrphans(ftsFile, liveCount: 20, orphanCount: 15);

        final fts = FtsDatabase(NativeDatabase(ftsFile));
        final expected = <String>{for (var i = 1; i <= 20; i++) 'live-$i'};
        final rng = Random(seed);
        var nextId = 1;

        while (true) {
          final op = rng.nextInt(4);
          if (op == 0) {
            final id = 'new-${nextId++}';
            await fts.insertFts(_makeMessage(id, content: 'interleave $id'));
            expected.add(id);
          } else if (op == 1 && expected.isNotEmpty) {
            final victim = expected.elementAt(rng.nextInt(expected.length));
            await fts.deleteByMessageId(victim);
            expected.remove(victim);
          } else if (op == 2 && expected.isNotEmpty) {
            final dup = expected.elementAt(rng.nextInt(expected.length));
            await fts.insertFts(_makeMessage(dup, content: 'dup $dup'));
          } else {
            final more = await fts.rebuildBatch(
              batchSize: const [1, 7, 50][rng.nextInt(3)],
            );
            if (!more) break;
          }
        }

        final actual = (await _allMetaIds(fts)).toSet();
        expect(actual, expected, reason: 'seed=$seed');
        final docsize = await fts
            .customSelect('SELECT COUNT(*) AS c FROM messages_fts_docsize')
            .getSingle();
        expect(docsize.read<int>('c'), expected.length, reason: 'seed=$seed');
        final ic = await fts.customSelect('PRAGMA integrity_check').getSingle();
        expect(ic.data.values.first, 'ok', reason: 'seed=$seed');
        await fts.close();
      }
    },
  );

  test(
    '3. restart after batch k resumes and reaches exact same result',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fts_same_restart_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 30);

      final fts1 = FtsDatabase(NativeDatabase(ftsFile));
      expect(await fts1.rebuildBatch(batchSize: 10), isTrue);
      expect(await _hasTable(fts1, 'messages_metas_old'), isTrue);
      await fts1.close();

      final fts2 = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts2.close);
      final finished = await fts2.rebuildAll(
        batchSize: 10,
        dbDir: tempDir,
        freeBytesProvider: (_) async => 1 << 40,
      );
      expect(finished, isTrue);
      expect(await _hasTable(fts2, 'messages_metas_old'), isFalse);
      expect((await _allMetaIds(fts2)).length, 30);
    },
  );

  test(
    '4. clear conversation during rebuild removes all cleared ids from v2',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('fts_same_clear_');
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 20, orphanCount: 5);

      final fts = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts.close);
      await fts.insertFts(
        _makeMessage('keep-1', conversationId: 'conv-other', content: 'keepme'),
      );
      expect(await fts.rebuildBatch(batchSize: 5), isTrue);
      await fts.deleteByConversationId('conv-1');

      final finished = await fts.rebuildAll(
        batchSize: 5,
        dbDir: tempDir,
        freeBytesProvider: (_) async => 1 << 40,
      );
      expect(finished, isTrue);
      expect(await _allMetaIds(fts), ['keep-1']);
    },
  );

  test('5. done drops legacy tables and search serves from v2', () async {
    final tempDir = await Directory.systemTemp.createTemp('fts_same_done_');
    addTearDown(() => tempDir.delete(recursive: true));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));
    _createV1FtsWithOrphans(ftsFile, liveCount: 5, orphanCount: 2);

    final fts = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(fts.close);
    await fts.rebuildAll(
      batchSize: 100,
      dbDir: tempDir,
      freeBytesProvider: (_) async => 1 << 40,
    );

    expect(await _hasTable(fts, 'messages_fts_old'), isFalse);
    expect(await _hasTable(fts, 'messages_metas_old'), isFalse);
    expect(await fts.hasLegacyTables(), isFalse);

    final hits = await fts.fuzzySearchPage(
      query: 'live token',
      limit: 10,
      conversationIds: const [],
    );
    expect(hits.rows.length, 5);
  });

  test('6. disk-insufficient skips rebuild and legacy keeps serving', () async {
    final tempDir = await Directory.systemTemp.createTemp('fts_same_disk_');
    addTearDown(() => tempDir.delete(recursive: true));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));
    _createV1FtsWithOrphans(ftsFile, orphanCount: 5);

    final fts = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(fts.close);

    final started = await fts.rebuildAll(
      batchSize: 5,
      dbDir: tempDir,
      freeBytesProvider: (_) async => 0,
    );
    expect(started, isFalse);
    expect(await _hasTable(fts, 'messages_metas_old'), isTrue);

    final hits = await fts.fuzzySearchPage(
      query: 'live token',
      limit: 20,
      conversationIds: const [],
    );
    expect(hits.rows.length, 10);
  });

  test(
    'H1: aborting midway through v1->v2 upgrade leaves v1 intact for retry',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('fts_same_h1_');
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 3, orphanCount: 1);

      final failing = FtsDatabase(
        NativeDatabase(ftsFile),
        onUpgradeBeforeCreateV2ForTest: () =>
            throw StateError('simulated crash after renames'),
      );
      await expectLater(
        failing.customSelect('SELECT 1').get(),
        throwsA(isA<StateError>()),
      );
      await failing.close();

      final raw = sqlite3.sqlite3.open(ftsFile.path);
      final version =
          raw.select('PRAGMA user_version').first.values.first! as int;
      final tables = raw
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((r) => r['name'] as String)
          .toSet();
      raw.close();
      expect(version, 1);
      expect(tables, containsAll(['messages_fts', 'messages_metas']));
      expect(tables, isNot(contains('messages_fts_old')));

      final recovered = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(recovered.close);
      expect(await _hasTable(recovered, 'messages_metas_old'), isTrue);
      final ic = await recovered
          .customSelect('PRAGMA integrity_check')
          .getSingle();
      expect(ic.data.values.first, 'ok');
    },
  );

  test(
    'M1: v1->v2 migration keeps legacy indexes without creating *_old indexes',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('fts_same_m1_');
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 5, orphanCount: 2);

      final fts = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts.close);
      expect(await _hasTable(fts, 'messages_metas_old'), isTrue);

      final indexes = await fts
          .customSelect("SELECT name FROM sqlite_master WHERE type='index'")
          .get();
      final names = indexes.map((r) => r.read<String>('name')).toSet();
      expect(names, isNot(contains('messages_metas_old_doc_id_created_at')));
      expect(names, isNot(contains('messages_metas_old_conv_user_cat')));
      expect(names, isNot(contains('messages_metas_old_created_msg')));
      expect(
        names,
        containsAll([
          'messages_metas_v2_doc_id_created_at',
          'messages_metas_v2_conversation_id_user_id_category',
          'messages_metas_v2_created_at_message_id',
        ]),
      );
    },
  );

  test(
    'M3: rebuild preflight does not check tempDir and uses 0.6 KB * 1.5 + WAL',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('fts_same_m3_');
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 100);

      final fts = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts.close);

      // 100 rows * 600 bytes * 1.5 = 90000 bytes (plus current WAL = 0 here).
      final started = await fts.rebuildAll(
        dbDir: tempDir,
        freeBytesProvider: (_) async => 90001,
      );
      expect(started, isTrue);
      expect(await _hasTable(fts, 'messages_metas_old'), isFalse);
    },
  );

  test('L1: orphaned legacy meta without FTS content cannot steal new message doc_id', () async {
    final tempDir = await Directory.systemTemp.createTemp('fts_same_l1_');
    addTearDown(() => tempDir.delete(recursive: true));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));
    _createV1FtsWithOrphans(ftsFile, liveCount: 5, orphanCount: 0);

    sqlite3.sqlite3.open(ftsFile.path)
      ..execute('DELETE FROM messages_fts WHERE rowid = 5')
      ..close();

    final fts = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(fts.close);
    expect(await fts.rebuildBatch(batchSize: 10), isTrue);
    expect(await _allMetaIds(fts), isNot(contains('live-5')));

    await fts.insertFts(_makeMessage('new-1', content: 'fresh token'));
    expect(await fts.rebuildBatch(batchSize: 10), isFalse);

    final hits = await fts.fuzzySearchPage(
      query: 'fresh',
      limit: 10,
      conversationIds: const [],
    );
    expect(hits.rows.map((r) => r.messageId).toList(), ['new-1']);
  });

  test('M1: crash between migration COMMIT and drift user_version write recovers on restart', () async {
    final tempDir = await Directory.systemTemp.createTemp('fts_win_m1_');
    addTearDown(() => tempDir.delete(recursive: true));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));
    _createV1FtsWithOrphans(ftsFile, liveCount: 5, orphanCount: 0);

    var inMigration = false;
    var commitsAfter = 0;
    final fts1 = FtsDatabase(
      NativeDatabase(
        ftsFile,
        setup: (db) {
          db.commitFilter = () {
            if (!inMigration) return true;
            commitsAfter++;
            return commitsAfter == 1;
          };
        },
      ),
      onUpgradeBeforeCreateV2ForTest: () => inMigration = true,
    );
    try {
      await fts1.customSelect('SELECT 1').get();
    } catch (_) {}
    await fts1.close().catchError((_) {});

    final fts2 = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(fts2.close);
    await fts2.insertFts(_makeMessage('after-crash', content: 'after crash'));
    final page = await fts2.fuzzySearchPage(
      query: 'live token',
      limit: 10,
      conversationIds: const [],
    );
    expect(page.rows.length, 5);
  });

  test(
    'L1 residual: doc_id reused before upgrade keeps newer message in v2',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('fts_dup_l1_');
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 5, orphanCount: 0);

      final raw = sqlite3.sqlite3.open(ftsFile.path)
        ..execute('DELETE FROM messages_fts WHERE rowid = 5')
        ..execute("INSERT INTO messages_fts(content) VALUES ('fresh token')");
      final reused =
          raw.select('SELECT last_insert_rowid() r').first['r'] as int;
      raw
        ..execute('INSERT INTO messages_metas VALUES (?, ?, ?, ?, ?, ?)', [
          reused,
          'new',
          'conv-1',
          MessageCategory.plainText,
          'user-1',
          1 << 50,
        ])
        ..close();

      final fts = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts.close);
      await fts.rebuildAll(
        dbDir: tempDir,
        freeBytesProvider: (_) async => 1 << 50,
      );
      final v2 = await fts.fuzzySearchPage(
        query: 'fresh',
        limit: 10,
        conversationIds: const [],
      );
      expect(v2.rows.map((r) => r.messageId).toList(), contains('new'));
    },
  );

  for (final (name, liveCreatedAt, staleCreatedAt) in [
    ('live newer created_at', 500, 10),
    ('live older created_at', 10, 500),
  ]) {
    test('duplicate doc_id keeps last-inserted meta ($name)', () async {
      final tempDir = await Directory.systemTemp.createTemp('fts_dup_rowid_');
      addTearDown(() => tempDir.delete(recursive: true));
      final ftsFile = File(p.join(tempDir.path, 'fts.db'));
      _createV1FtsWithOrphans(ftsFile, liveCount: 5, orphanCount: 0);

      final raw = sqlite3.sqlite3.open(ftsFile.path)
        ..execute('UPDATE messages_metas SET created_at = ? WHERE doc_id = 5', [
          staleCreatedAt,
        ])
        ..execute('DELETE FROM messages_fts WHERE rowid = 5')
        ..execute("INSERT INTO messages_fts(content) VALUES ('reusedtoken')");
      final reused =
          raw.select('SELECT last_insert_rowid() r').first['r'] as int;
      expect(reused, 5);
      raw
        ..execute('INSERT INTO messages_metas VALUES (?, ?, ?, ?, ?, ?)', [
          reused,
          'live-reused',
          'conv-1',
          MessageCategory.plainText,
          'user-1',
          liveCreatedAt,
        ])
        ..close();

      final fts = FtsDatabase(NativeDatabase(ftsFile));
      addTearDown(fts.close);
      await fts.rebuildAll(
        dbDir: tempDir,
        freeBytesProvider: (_) async => 1 << 50,
      );
      final v2 = await fts.fuzzySearchPage(
        query: 'reusedtoken',
        limit: 10,
        conversationIds: const [],
      );
      final ids = v2.rows.map((r) => r.messageId).toList();
      expect(ids, contains('live-reused'));
      expect(ids, isNot(contains('live-5')));
    });
  }

  test('legacy-main cleanup leaves serving fts.db intact', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final fts = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(fts.close);

    await mainDb.customStatement(
      'CREATE VIRTUAL TABLE messages_fts USING FTS5(content)',
    );
    await mainDb.customStatement(
      "INSERT INTO messages_fts(content) VALUES ('legacy row')",
    );
    await fts.insertFts(_makeMessage('live-1', content: 'serving row'));

    await mainDb.batch((b) {
      b
        ..insert(
          mainDb.users,
          const User(userId: 'user-1', identityNumber: '1', fullName: 'U'),
        )
        ..insert(
          mainDb.conversations,
          Conversation(
            conversationId: 'conv-1',
            ownerId: 'user-1',
            category: ConversationCategory.group,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
        );
    });

    final job = DeleteOldFtsRecordJob(database: Database(mainDb, fts));
    await job.run([true]);

    final legacyRows = await mainDb
        .customSelect('SELECT rowid FROM messages_fts')
        .get();
    expect(legacyRows, isEmpty);
    expect(await _allMetaIds(fts), ['live-1']);
  });

  Future<FtsDatabase> openLegacy({int liveCount = 4}) async {
    final dir = Directory.systemTemp.createTempSync('fts_legacy_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(p.join(dir.path, 'fts.db'));
    _createV1FtsWithOrphans(file, liveCount: liveCount, orphanCount: 0);
    final fts = FtsDatabase(NativeDatabase(file));
    addTearDown(fts.close);
    expect(await fts.hasLegacyTables(), isTrue);
    return fts;
  }

  Future<List<String>> search(FtsDatabase fts, String query) async =>
      (await fts.fuzzySearchPage(
        query: query,
        limit: 100,
        conversationIds: const [],
      )).rows.map((row) => row.messageId).toList();

  Future<void> failWrite(FtsDatabase fts, String event) => fts.customStatement(
    'CREATE TRIGGER fail BEFORE $event '
    "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
  );

  test('a failed delete leaves the index row and its meta', () async {
    final fts = FtsDatabase(NativeDatabase.memory());
    addTearDown(fts.close);
    await fts.insertFts(_makeMessage('a'));
    await failWrite(fts, 'DELETE ON messages_metas');
    await expectLater(fts.deleteByMessageIds(['a']), throwsA(anything));
    expect(await search(fts, 'hello'), ['a']);
  });

  test('a failed rebuild batch copies nothing', () async {
    final fts = await openLegacy();
    await failWrite(fts, 'UPDATE ON fts_rebuild');
    await expectLater(fts.rebuildBatch(), throwsA(anything));
    expect(await _allMetaIds(fts), isEmpty);
  });

  test('a new message replaces the copied row of a reused doc id', () async {
    final fts = await openLegacy();
    await fts.rebuildBatch();
    // The newest legacy row is gone but its copy is not.
    await fts.customStatement('DELETE FROM messages_fts_old WHERE rowid = 4');
    await fts.customStatement(
      'DELETE FROM messages_metas_old WHERE doc_id = 4',
    );
    await fts.insertFts(_makeMessage('new', content: 'fresh'));
    while (await fts.rebuildBatch()) {}
    expect(await search(fts, 'fresh'), ['new']);
    expect(await _allMetaIds(fts), ['live-1', 'live-2', 'live-3', 'new']);
  });

  test('indexing a message twice keeps its first row', () async {
    final fts = FtsDatabase(NativeDatabase.memory());
    addTearDown(fts.close);
    await fts.insertFts(_makeMessage('a'));
    await fts.insertFts(_makeMessage('b'));
    await fts.insertFts(_makeMessage('a', content: 'other'));
    expect(await search(fts, 'other'), isEmpty);
    expect(await search(fts, 'hello'), ['b', 'a']);
  });

  test('rows deleted during a rebuild do not come back', () async {
    for (final (delete, left) in [
      (
        (FtsDatabase fts) => fts.deleteByMessageIds(['live-1']),
        ['live-4', 'live-3', 'live-2'],
      ),
      ((FtsDatabase fts) => fts.deleteByConversationId('conv-1'), <String>[]),
    ]) {
      final fts = await openLegacy();
      await delete(fts);
      expect(await search(fts, 'live'), left);
      final legacy = await fts
          .customSelect('SELECT message_id FROM messages_metas_old')
          .get();
      expect(legacy, hasLength(left.length));
      while (await fts.rebuildBatch()) {}
      expect(await search(fts, 'live'), left);
    }
  });

  test('a search survives the drop of the legacy tables', () async {
    final fts = _LateLegacyCheck(NativeDatabase.memory());
    addTearDown(fts.close);
    await fts.insertFts(_makeMessage('a'));
    fts.sawLegacyTables = true;
    expect(await search(fts, 'hello'), ['a']);
  });
}
