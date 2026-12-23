@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/fts_mutation_owner.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;
import 'package:path/path.dart' as p;

Message _makeMessage(String id, {String content = 'hello world'}) => Message(
  messageId: id,
  conversationId: 'conv-1',
  userId: 'user-1',
  category: MessageCategory.plainText,
  content: content,
  status: MessageStatus.read,
  createdAt: DateTime.utc(2026),
);

/// Runs [event] once, after a query that [when] accepts.
class _After extends QueryInterceptor {
  new(this.when);

  final bool Function(String sql, List<Map<String, Object?>> rows) when;
  Future<void> Function()? event;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor e,
    String sql,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(e, sql, args);
    final run = event;
    if (run != null && when(sql, rows)) {
      event = null;
      await run();
    }
    return rows;
  }
}

void main() {
  test('deletes every FTS row for a batch', () async {
    final fts = FtsDatabase(NativeDatabase.memory());
    addTearDown(fts.close);

    for (var i = 1; i <= 3; i++) {
      await fts.insertFts(_makeMessage('msg-$i', content: 'token alpha $i'));
    }

    await fts.deleteByMessageIds(['msg-1', 'msg-2', 'msg-3']);

    final metas = await fts.select(fts.messagesMetas).get();
    final ftsRows = await fts
        .customSelect('SELECT rowid FROM messages_fts')
        .get();
    expect(metas, isEmpty);
    expect(ftsRows, isEmpty);
  });

  test('main commit survives FTS failure and retry converges', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    await mainDb
        .into(mainDb.conversations)
        .insert(
          Conversation(
            conversationId: 'conv-1',
            category: ConversationCategory.group,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
        );
    final message = _makeMessage('msg-recall', content: 'needle secret');
    await mainDb.into(mainDb.messages).insert(message);
    await ftsDb.insertFts(message);

    var failFts = true;
    final owner = FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
      deleteExecutor: (ids) async {
        if (failFts) throw StateError('fts locked');
        await ftsDb.deleteByMessageIds(ids);
      },
    );
    final db = Database(mainDb, ftsDb, ftsMutationOwner: owner);

    // Main commit succeeds even when FTS delete fails.
    await mainDb.messageDao.deleteMessage('conv-1', 'msg-recall');
    await db.ftsMutationOwner.deleteMessageIds(['msg-recall']);

    expect(
      await mainDb.messageDao.findMessageByMessageId('msg-recall'),
      isNull,
    );

    // Stale FTS row is hidden from search results.
    final search = await db.fuzzySearchMessage(query: 'needle', limit: 10);
    expect(search.items, isEmpty);

    // Retry drains the pending deletion and removes both FTS rows.
    failFts = false;
    await db.ftsMutationOwner.reconcilePendingMutations();

    final metas = await ftsDb.select(ftsDb.messagesMetas).get();
    final ftsRows = await ftsDb
        .customSelect('SELECT rowid FROM messages_fts')
        .get();
    expect(metas, isEmpty);
    expect(ftsRows, isEmpty);
  });

  test('caller waits or durably queues FTS mutation', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);

    final recorded = <String>[];
    final owner = FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
      deleteExecutor: (ids) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        recorded.addAll(ids);
        await ftsDb.deleteByMessageIds(ids);
      },
    );

    final msg = _makeMessage('msg-wait', content: 'wait token');
    await ftsDb.insertFts(msg);
    await owner.deleteMessageIds(['msg-wait']);

    expect(recorded, ['msg-wait']);
    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
  });

  test('app restart drains pending FTS deletion', () async {
    final tempDir = await Directory.systemTemp.createTemp('fts_owner_restart_');
    addTearDown(() => tempDir.delete(recursive: true));
    final mainFile = File(p.join(tempDir.path, 'mixin.db'));
    final ftsFile = File(p.join(tempDir.path, 'fts.db'));

    // First session: insert into FTS, fail delete so it persists in mixin.db.
    final main1 = MixinDatabase(NativeDatabase(mainFile));
    final fts1 = FtsDatabase(NativeDatabase(ftsFile));
    await fts1.insertFts(_makeMessage('msg-restart', content: 'restart token'));
    final owner1 = FtsMutationOwner(
      mixinDatabase: main1,
      ftsDatabase: fts1,
      deleteExecutor: (ids) async => throw StateError('simulated crash'),
    );
    await owner1.deleteMessageIds(['msg-restart']);
    await main1.close();
    await fts1.close();

    // Second session: reconnect and reconcile.
    final main2 = MixinDatabase(NativeDatabase(mainFile));
    final fts2 = FtsDatabase(NativeDatabase(ftsFile));
    addTearDown(main2.close);
    addTearDown(fts2.close);
    final owner2 = FtsMutationOwner(mixinDatabase: main2, ftsDatabase: fts2);
    await owner2.reconcilePendingMutations();

    final metas = await fts2.select(fts2.messagesMetas).get();
    final ftsRows = await fts2
        .customSelect('SELECT rowid FROM messages_fts')
        .get();
    expect(metas, isEmpty);
    expect(ftsRows, isEmpty);
  });

  test('migration from v29 creates fts_pending_mutations table', () async {
    final db = MixinDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          raw.userVersion = 29;
        },
      ),
    );
    addTearDown(db.close);

    final row = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='table' "
          "AND name='fts_pending_mutations'",
        )
        .getSingleOrNull();
    expect(row?.read<String>('name'), 'fts_pending_mutations');
  });

  test(
    'fresh FtsMutationOwner removes pending row without prior reconcile',
    () async {
      final mainDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      addTearDown(mainDb.close);
      addTearDown(ftsDb.close);

      await mainDb.customStatement(
        'INSERT INTO fts_pending_mutations '
        "(message_id, operation, generated_content) VALUES ('m-stale', 'delete', NULL)",
      );
      final freshOwner = FtsMutationOwner(
        mixinDatabase: mainDb,
        ftsDatabase: ftsDb,
      );
      await freshOwner.deleteMessageId('m-stale');

      final remaining = await mainDb
          .customSelect('SELECT message_id FROM fts_pending_mutations')
          .get();
      expect(remaining, isEmpty);
    },
  );

  test('more queued deletions than SQLite variables are drained', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await mainDb.customStatement(
      'WITH RECURSIVE c(x) AS '
      '(SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 40000) '
      "INSERT INTO fts_pending_mutations SELECT 'gone' || x, 'delete', NULL "
      'FROM c',
    );

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
    ).reconcilePendingMutations();

    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
  });

  test('a failed insert is queued and applied later', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    final message = _makeMessage('late');
    await mainDb.into(mainDb.messages).insert(message);

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
      insertExecutor: (_, _) async => throw StateError('fts locked'),
    ).insertMessage(message);
    final queued = await mainDb.select(mainDb.ftsPendingMutations).getSingle();
    expect((queued.messageId, queued.operation), ('late', 'insert'));

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
    ).reconcilePendingMutations();
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
    final page = await ftsDb.fuzzySearchPage(
      query: 'hello',
      limit: 1,
      conversationIds: const [],
    );
    expect(page.rows.single.messageId, 'late');
  });

  test('a message whose index write never ran is indexed later', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await mainDb.into(mainDb.messages).insert(_makeMessage('text'));
    await mainDb
        .into(mainDb.messages)
        .insert(
          _makeMessage('photo', content: '').copyWith(
            category: MessageCategory.plainImage,
            caption: const Value('hello photo'),
          ),
        );
    for (final caption in ['', 'note']) {
      await mainDb
          .into(mainDb.messages)
          .insert(
            _makeMessage('file with caption "$caption"', content: '').copyWith(
              category: MessageCategory.plainData,
              name: const Value('hello file'),
              caption: Value(caption),
            ),
          );
    }
    await mainDb
        .into(mainDb.messages)
        .insert(
          _makeMessage(
            'transcript',
            content: '[]',
          ).copyWith(category: MessageCategory.plainTranscript),
        );
    await mainDb.transcriptMessageDao.insertAll([
      TranscriptMessage(
        transcriptId: 'transcript',
        messageId: 'inner',
        category: MessageCategory.plainText,
        content: 'hello transcript',
        createdAt: DateTime.utc(2026),
      ),
    ]);

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
    ).reconcilePendingMutations();

    final page = await ftsDb.fuzzySearchPage(
      query: 'hello',
      limit: 10,
      conversationIds: const [],
    );
    expect(page.rows.map((row) => row.messageId).toSet(), {
      'text',
      'photo',
      'file with caption ""',
      'file with caption "note"',
      'transcript',
    });
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
  });

  test('a recalled message is not indexed by its queued caption', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await mainDb
        .into(mainDb.messages)
        .insert(
          _makeMessage('photo', content: '').copyWith(
            category: MessageCategory.messageRecall,
            caption: const Value('hello photo'),
          ),
        );

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
    ).reconcilePendingMutations();

    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
  });

  test('a recall during the index write removes the index row', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    final message = _makeMessage('recalled');
    await mainDb.into(mainDb.messages).insert(message);

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
      insertExecutor: (message, content) async {
        await Database(mainDb, ftsDb).recallMessage(
          'conv-1',
          'recalled',
          actorUserId: 'user-1',
          currentUserId: 'user-1',
        );
        await ftsDb.insertFts(message, content);
      },
    ).insertMessage(message);

    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
  });

  test(
    'a queued insert of a deleted message leaves the queue and the index',
    () async {
      final mainDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      addTearDown(mainDb.close);
      addTearDown(ftsDb.close);
      // The app quit after the index write.
      await ftsDb.insertFts(_makeMessage('gone'));
      await mainDb.customStatement(
        "INSERT INTO fts_pending_mutations VALUES ('gone', 'insert', 'text')",
      );
      await FtsMutationOwner(
        mixinDatabase: mainDb,
        ftsDatabase: ftsDb,
      ).reconcilePendingMutations();
      expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
      expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
    },
  );

  bool foundNoMessage(String sql, List<Map<String, Object?>> rows) =>
      sql.contains('messages') && rows.isEmpty;
  bool readQueue(String sql, List<Map<String, Object?>> rows) =>
      sql.contains('fts_pending_mutations') && rows.isNotEmpty;
  for (final (path, moment) in [
    ('a queued insert', foundNoMessage),
    ('a queued insert', readQueue),
    ('a queued delete', foundNoMessage),
    ('a queued delete', readQueue),
    ('insertMessage', foundNoMessage),
  ]) {
    for (final indexed in [true, false]) {
      test('$path keeps a gone message that arrives after '
          '${moment == readQueue ? 'the queue was read' : 'the check for it'}, '
          '${indexed ? 'indexed' : 'not yet indexed'}', () async {
        final after = _After(moment);
        final mainDb = MixinDatabase(
          NativeDatabase.memory().interceptWith(after),
        );
        final ftsDb = FtsDatabase(NativeDatabase.memory());
        addTearDown(mainDb.close);
        addTearDown(ftsDb.close);
        final owner = FtsMutationOwner(
          mixinDatabase: mainDb,
          ftsDatabase: ftsDb,
        );
        final message = _makeMessage('gone', content: '').copyWith(
          category: MessageCategory.plainImage,
          caption: const Value('hello photo'),
        );
        await mainDb.customStatement(
          "INSERT INTO fts_pending_mutations VALUES ('gone', ?, NULL)",
          [if (path == 'a queued delete') 'delete' else 'insert'],
        );
        after.event = () async {
          await mainDb.into(mainDb.messages).insert(message);
          if (indexed) await owner.insertMessage(message, message.caption);
        };

        if (path == 'insertMessage') {
          await owner.insertMessage(message, message.caption);
        } else {
          await owner.reconcilePendingMutations();
        }
        expect(after.event, isNull);
        // The app quits before the index write, and starts again.
        if (!indexed) await owner.reconcilePendingMutations();

        final page = await ftsDb.fuzzySearchPage(
          query: 'hello',
          limit: 10,
          conversationIds: const [],
        );
        expect(page.rows.map((row) => row.messageId), ['gone']);
        expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
      });
    }
  }

  for (final indexed in [true, false]) {
    test('a search keeps a gone message that arrives after the check for it, '
        '${indexed ? 'indexed' : 'not yet indexed'}', () async {
      final after = _After(
        // `miniMessageByIds`, the last check before the delete.
        (sql, rows) =>
            sql.startsWith('SELECT conversation_id AS conversationId') &&
            rows.isEmpty,
      );
      final mainDb = MixinDatabase(
        NativeDatabase.memory().interceptWith(after),
      );
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      addTearDown(mainDb.close);
      addTearDown(ftsDb.close);
      final db = Database(mainDb, ftsDb);
      final message = _makeMessage('gone');
      await ftsDb.insertFts(message);
      after.event = () async {
        await mainDb.into(mainDb.messages).insert(message);
        if (indexed) await db.ftsMutationOwner.insertMessage(message);
      };

      await db.fuzzySearchMessage(query: 'hello', limit: 10);
      expect(after.event, isNull);
      // The search does not wait for the cleanup.
      await pumpEventQueue();
      // The app quits before the index write, and starts again.
      if (!indexed) await db.ftsMutationOwner.reconcilePendingMutations();

      final page = await ftsDb.fuzzySearchPage(
        query: 'hello',
        limit: 10,
        conversationIds: const [],
      );
      expect(page.rows.map((row) => row.messageId), ['gone']);
      expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
    });
  }

  test(
    'deleteStale deletes only the index of a message that is gone',
    () async {
      final mainDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      addTearDown(mainDb.close);
      addTearDown(ftsDb.close);
      final owner = FtsMutationOwner(mixinDatabase: mainDb, ftsDatabase: ftsDb);
      for (final id in ['back', 'gone']) {
        await mainDb.into(mainDb.messages).insert(_makeMessage(id));
        await owner.insertMessage(_makeMessage(id));
        await mainDb.messageDao.deleteMessage('conv-1', id);
      }
      // It arrives again before the delete of its index.
      await mainDb.into(mainDb.messages).insert(_makeMessage('back'));
      await owner.insertMessage(_makeMessage('back'));

      await owner.deleteStale(['back', 'gone']);

      final metas = await ftsDb.select(ftsDb.messagesMetas).get();
      expect(metas.map((meta) => meta.messageId), ['back']);
    },
  );

  test('a recall whose index delete failed is applied at the start', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    final message = _makeMessage('recalled');
    await mainDb.into(mainDb.messages).insert(message);
    await ftsDb.insertFts(message);
    await Database(
      mainDb,
      ftsDb,
      ftsMutationOwner: FtsMutationOwner(
        mixinDatabase: mainDb,
        ftsDatabase: ftsDb,
        deleteExecutor: (_) async => throw StateError('fts locked'),
      ),
    ).recallMessage(
      'conv-1',
      'recalled',
      actorUserId: 'user-1',
      currentUserId: 'user-1',
    );
    final queued = await mainDb.select(mainDb.ftsPendingMutations).getSingle();
    expect(queued.operation, 'delete');

    await FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
    ).reconcilePendingMutations();

    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
    expect(
      await ftsDb.customSelect('SELECT rowid FROM messages_fts').get(),
      isEmpty,
    );
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
  });

  test('a quit after a recall leaves its index delete in the queue', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    final message = _makeMessage('recalled');
    await mainDb.into(mainDb.messages).insert(message);
    final owner = FtsMutationOwner(mixinDatabase: mainDb, ftsDatabase: ftsDb);
    await owner.insertMessage(message);
    final quit = Completer<void>();
    unawaited(
      Database(
        mainDb,
        ftsDb,
        ftsMutationOwner: FtsMutationOwner(
          mixinDatabase: mainDb,
          ftsDatabase: ftsDb,
          deleteExecutor: (_) {
            quit.complete();
            return Completer<void>().future;
          },
        ),
      ).recallMessage(
        'conv-1',
        'recalled',
        actorUserId: 'user-1',
        currentUserId: 'user-1',
      ),
    );
    await quit.future;

    await owner.reconcilePendingMutations();

    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
  });

  test('recalling a message removes its index row', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    final message = _makeMessage('recalled');
    await mainDb.into(mainDb.messages).insert(message);
    await ftsDb.insertFts(message);

    await Database(mainDb, ftsDb).recallMessage(
      'conv-1',
      'recalled',
      actorUserId: 'user-1',
      currentUserId: 'user-1',
    );

    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
  });
}
