@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/constants/constants.dart';
import 'package:flutter_app/db/destructive_operation_lock.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/fts_mutation_owner.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;
import 'package:path/path.dart' as p;

Message _makeMessage(
  String id, {
  String conversationId = 'conv-1',
  String content = 'hello',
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

Future<int> _rowidOf(MixinDatabase db, String messageId) async {
  final row = await db
      .customSelect(
        'SELECT rowid FROM messages WHERE message_id = ?',
        variables: [Variable<String>(messageId)],
      )
      .getSingle();
  return row.read<int>('rowid');
}

void main() {
  test('clear never deletes a message inserted after tail deletion', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    for (var i = 1; i <= 5; i++) {
      await db
          .into(db.messages)
          .insert(_makeMessage('old-$i', offsetSeconds: i));
    }
    final cutoffRowid = await _rowidOf(db, 'old-5');

    var insertedLate = false;
    late int lateRowid;
    await db.messageDao.deleteMessagesByConversationId(
      'conv-1',
      batchSize: 2,
      onBatchDeleted: (ids) async {
        if (!insertedLate) {
          insertedLate = true;
          await db
              .into(db.messages)
              .insert(_makeMessage('new-after-tail', offsetSeconds: 100));
          lateRowid = await _rowidOf(db, 'new-after-tail');
        }
      },
    );

    expect(lateRowid, greaterThan(cutoffRowid));
    final remaining = await db.select(db.messages).get();
    expect(remaining.map((m) => m.messageId).toList(), ['new-after-tail']);
  });

  test('resumed clear keeps original cutoff', () async {
    final tempDir = await Directory.systemTemp.createTemp('clear_resume_');
    addTearDown(() => tempDir.delete(recursive: true));
    final dbFile = File(p.join(tempDir.path, 'mixin.db'));

    final db1 = MixinDatabase(NativeDatabase(dbFile));
    for (var i = 1; i <= 4; i++) {
      await db1
          .into(db1.messages)
          .insert(_makeMessage('snap-$i', offsetSeconds: i));
    }
    final snap4Rowid = await _rowidOf(db1, 'snap-4');
    final snap1Rowid = await _rowidOf(db1, 'snap-1');
    // Persist an in-progress clear operation with original cutoff at snap-4.
    await db1.customStatement(
      'INSERT INTO clear_chat_operations '
      '(conversation_id, cutoff_rowid, total_count, next_rowid) '
      "VALUES ('conv-1', ?, 4, ?)",
      [snap4Rowid, snap1Rowid],
    );
    await db1.close();

    final db2 = MixinDatabase(NativeDatabase(dbFile));
    addTearDown(db2.close);
    await db2
        .into(db2.messages)
        .insert(_makeMessage('post-restart', offsetSeconds: 99));

    await db2.messageDao.deleteMessagesByConversationId('conv-1', batchSize: 2);

    final remaining = await db2.select(db2.messages).get();
    expect(remaining.map((m) => m.messageId).toList(), ['post-restart']);
    final ops = await db2
        .customSelect('SELECT * FROM clear_chat_operations')
        .get();
    expect(ops, isEmpty);
  });

  test('clear progress uses snapshot count', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    for (var i = 1; i <= 3; i++) {
      await db
          .into(db.messages)
          .insert(_makeMessage('target-$i', offsetSeconds: i));
    }

    final progress = <(int, int)>[];
    var insertedExtra = false;
    await db.messageDao.deleteMessagesByConversationId(
      'conv-1',
      batchSize: 1,
      onBatchDeleted: (ids) async {
        if (!insertedExtra) {
          insertedExtra = true;
          await db
              .into(db.messages)
              .insert(_makeMessage('later-1', offsetSeconds: 10));
          await db
              .into(db.messages)
              .insert(_makeMessage('later-2', offsetSeconds: 11));
        }
      },
      onProgress: (deleted, total) => progress.add((deleted, total)),
    );

    expect(progress, [(1, 3), (2, 3), (3, 3)]);
    for (final (deleted, total) in progress) {
      expect(total, 3);
      expect(deleted, lessThanOrEqualTo(3));
    }
    final remaining = await db.select(db.messages).get();
    expect(remaining.map((m) => m.messageId).toSet(), {'later-1', 'later-2'});
  });

  test('main batch commit precedes retryable FTS projection', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    final fts = FtsDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    addTearDown(fts.close);

    for (var i = 1; i <= 2; i++) {
      final msg = _makeMessage('m-$i', offsetSeconds: i);
      await db.into(db.messages).insert(msg);
      await fts.insertFts(msg);
    }

    final owner = FtsMutationOwner(
      mixinDatabase: db,
      ftsDatabase: fts,
      deleteExecutor: (ids) async => throw StateError('fts failed'),
    );

    await db.messageDao.deleteMessagesByConversationId(
      'conv-1',
      batchSize: 1,
      onBatchDeleted: owner.deleteMessageIds,
    );

    expect(await db.select(db.messages).get(), isEmpty);
    final pending = await db
        .customSelect('SELECT message_id FROM fts_pending_mutations')
        .get();
    expect(pending.map((r) => r.read<String>('message_id')).toSet(), {
      'm-1',
      'm-2',
    });
  });

  test('v1 migration skips active clear', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    await db.into(db.messages).insert(_makeMessage('clearing-msg'));
    await db.customStatement(
      'INSERT INTO clear_chat_operations '
      '(conversation_id, cutoff_rowid, total_count, next_rowid) '
      "VALUES ('conv-1', 1, 1, 1)",
    );

    final active = await db.messageDao.getActiveClearConversationIds();
    expect(active, {'conv-1'});
  });

  test('selected batch constant is set to benchmarked value', () {
    expect(kDbDeleteLimit, anyOf(5000, 2500, 1000));
  });

  test('migration from v30 creates clear_chat_operations table', () async {
    final db = MixinDatabase(
      NativeDatabase.memory(
        setup: (raw) {
          raw.userVersion = 30;
        },
      ),
    );
    addTearDown(db.close);

    final row = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='table' "
          "AND name='clear_chat_operations'",
        )
        .getSingleOrNull();
    expect(row?.read<String>('name'), 'clear_chat_operations');
  });

  test('clear waits for DestructiveOperationLock', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.messages).insert(_makeMessage('locked-msg'));

    var holderDone = false;
    var holderDoneWhenClearRan = false;
    final holder = DestructiveOperationLock.runLocked(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      holderDone = true;
    });
    final clear = db.messageDao.deleteMessagesByConversationId(
      'conv-1',
      onBatchDeleted: (_) async {
        holderDoneWhenClearRan = holderDone;
      },
    );
    await Future.wait([holder, clear]);
    expect(holderDoneWhenClearRan, isTrue);
    expect(DestructiveOperationLock.isLocked, isFalse);
  });
}
