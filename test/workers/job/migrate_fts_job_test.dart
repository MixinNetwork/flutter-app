@TestOn('linux || mac-os')
library;

import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/extension/job.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/workers/job/migrate_fts_job.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;

class _AfterCommit extends QueryInterceptor {
  Future<void> Function()? action;

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    await super.commitTransaction(inner);
    final run = action;
    action = null;
    // Leaves the zone of the transaction, which is closed now.
    if (run != null) await Zone.root.run(run);
  }
}

class _HookedFts extends FtsDatabase {
  new() : super(NativeDatabase.memory());

  Future<void> Function(Message message)? afterInsert;

  @override
  Future<void> insertFts(Message message, [String? generatedContent]) async {
    await super.insertFts(message, generatedContent);
    await afterInsert?.call(message);
  }
}

void main() {
  setUpAll(EventBus.initialize);

  late _AfterCommit afterCommit;
  late _HookedFts fts;
  late Database database;

  setUp(() async {
    afterCommit = _AfterCommit();
    fts = _HookedFts();
    database = Database(
      MixinDatabase(NativeDatabase.memory().interceptWith(afterCommit)),
      fts,
    );
    addTearDown(database.dispose);
    final db = database.mixinDatabase;
    for (final (id, conversationId) in [
      ('a', 'chat'),
      ('b', 'chat'),
      ('c', 'other'),
    ]) {
      await db
          .into(db.messages)
          .insert(
            Message(
              messageId: id,
              conversationId: conversationId,
              userId: 'user',
              category: MessageCategory.plainText,
              content: 'hello',
              status: MessageStatus.read,
              createdAt: DateTime.utc(2026),
            ),
          );
    }
    await db.jobDao.insert(createMigrationFtsJob(null));
  });

  Future<Set<String>> indexed() async => {
    for (final meta in await fts.select(fts.messagesMetas).get())
      meta.messageId,
  };

  Future<int> jobs() async =>
      (await database.mixinDatabase.select(database.mixinDatabase.jobs).get())
          .length;

  Future<void> startClear() => database.mixinDatabase.customStatement(
    "INSERT INTO clear_chat_operations VALUES ('chat', 2, 0)",
  );

  Future<void> migrate() async {
    final job = MigrateFtsJob(database: database);
    addTearDown(job.stop);
    for (var i = 0; i < 300 && await jobs() > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await jobs(), 0, reason: 'the migration finishes');
  }

  test('the migration waits for a clear in progress', () async {
    await startClear();
    final migration = migrate();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await indexed(), isEmpty);

    await database.mixinDatabase.customStatement(
      'DELETE FROM clear_chat_operations',
    );
    await migration;
    expect(await indexed(), {'a', 'b', 'c'});
  });

  test(
    'the migration skips a chat whose clear starts after the read',
    () async {
      afterCommit.action = startClear;
      await migrate();
      expect(await indexed(), {'c'});
    },
  );

  test('the migration skips a message deleted after the read', () async {
    fts.afterInsert = (message) async {
      if (message.messageId == 'b') {
        await database.messageDao.deleteMessage('chat', 'a');
      }
    };
    await migrate();
    expect(await indexed(), {'b', 'c'});
  });
}
