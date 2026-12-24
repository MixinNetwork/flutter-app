@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_app/db/chat_cleaner.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/database_event_bus.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/attachment/attachment_util.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/widgets/toast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;
import 'package:path/path.dart' as p;

/// Reports every statement and commit, before and after it runs.
class _Boundaries extends QueryInterceptor {
  new(this.onBoundary);

  final void Function() onBoundary;

  Future<T> _around<T>(Future<T> Function() run) async {
    onBoundary();
    final result = await run();
    onBoundary();
    return result;
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) =>
      _around(() => super.commitTransaction(inner));

  @override
  Future<void> runCustom(QueryExecutor e, String sql, List<Object?> args) =>
      _around(() => super.runCustom(e, sql, args));

  @override
  Future<int> runInsert(QueryExecutor e, String sql, List<Object?> args) =>
      _around(() => super.runInsert(e, sql, args));

  @override
  Future<int> runDelete(QueryExecutor e, String sql, List<Object?> args) =>
      _around(() => super.runDelete(e, sql, args));

  @override
  Future<int> runUpdate(QueryExecutor e, String sql, List<Object?> args) =>
      _around(() => super.runUpdate(e, sql, args));
}

class _RecordSelects extends QueryInterceptor {
  final statements = <(String, List<Object?>)>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor e,
    String sql,
    List<Object?> args,
  ) {
    statements.add((sql, args));
    return super.runSelect(e, sql, args);
  }
}

class _Media extends AttachmentUtilBase {
  new(super.mediaPath, this.beforeDelete);

  final Future<void> Function() beforeDelete;

  @override
  Future<void> deleteMediaOfMessages(
    String conversationId,
    List<({String messageId, String category, String? mediaUrl})> messages,
  ) async {
    await beforeDelete();
    await super.deleteMediaOfMessages(conversationId, messages);
  }
}

class _PausingFts extends FtsDatabase {
  new(super.e, this.beforeDelete);

  final Future<void> Function() beforeDelete;

  @override
  Future<void> deleteBatch(
    List<String> messageIds, {
    required bool keepMetas,
    required Future<Set<String>> Function(List<String> messageIds) existing,
  }) async {
    await beforeDelete();
    await super.deleteBatch(
      messageIds,
      keepMetas: keepMetas,
      existing: existing,
    );
  }

  @override
  Future<void> finishLargeDelete() async {
    await beforeDelete();
    await super.finishLargeDelete();
  }
}

late Directory _temp;

/// One account folder: `mixin.db`, `fts.db` and `Media`.
class _Account {
  new(
    this.dir, {
    QueryInterceptor? interceptor,
    Future<void> Function()? pause,
    int batchSize = 2,
  }) {
    final main = _open('mixin.db', interceptor);
    final fts = _PausingFts(
      _open('fts.db', interceptor),
      () => pause?.call() ?? Future.value(),
    );
    final mixinDatabase = MixinDatabase(main);
    db = Database(mixinDatabase, fts);
    cleaner = ChatCleaner(
      db,
      _Media(p.join(dir.path, 'Media'), () => pause?.call() ?? Future.value()),
      currentUserId: 'me',
      batchSize: batchSize,
    );
  }

  final Directory dir;
  late final Database db;
  late final ChatCleaner cleaner;

  MixinDatabase get main => db.mixinDatabase;

  QueryExecutor _open(String name, QueryInterceptor? interceptor) {
    final executor = NativeDatabase(
      File(p.join(dir.path, name)),
      setup: (raw) => raw
        ..execute('PRAGMA journal_mode=WAL')
        ..execute('PRAGMA foreign_keys=ON')
        ..execute('PRAGMA synchronous=OFF'),
    );
    return interceptor == null ? executor : executor.interceptWith(interceptor);
  }

  File media(String id, String conversationId) =>
      File(p.join(dir.path, 'Media', 'Images', conversationId, '$id.jpg'));

  Future<void> addConversation(String id) async {
    // Search shows only messages of a known sender.
    await main.customStatement(
      'INSERT OR IGNORE INTO users (user_id, identity_number) '
      "VALUES ('user-1', '1')",
    );
    await main
        .into(main.conversations)
        .insert(
          Conversation(
            conversationId: id,
            ownerId: 'user-1',
            category: ConversationCategory.group,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }

  Future<Set<String>> search() async => {
    for (final item in (await db.fuzzySearchMessage(
      query: 'caption',
      limit: 100,
    )).items)
      item.messageId,
  };

  /// A photo with a caption, a mention and a file.
  Future<void> addMessage(String id, {String conversationId = 'c1'}) async {
    media(id, conversationId)
      ..createSync(recursive: true)
      ..writeAsStringSync(id);
    await main
        .into(main.messageMentions)
        .insert(MessageMention(messageId: id, conversationId: conversationId));
    final message = Message(
      messageId: id,
      conversationId: conversationId,
      userId: 'user-1',
      category: MessageCategory.plainImage,
      content: '',
      mediaUrl: '$id.jpg',
      status: MessageStatus.read,
      createdAt: DateTime.utc(2026),
    );
    await main.into(main.messages).insert(message);
    await db.ftsMutationOwner.insertMessage(message, 'caption $id');
  }

  Future<void> pin(String id, {String conversationId = 'c1'}) => main
      .into(main.pinMessages)
      .insert(
        PinMessage(
          messageId: id,
          conversationId: conversationId,
          createdAt: DateTime.utc(2026),
        ),
      );

  Future<Set<String>> column(
    String table, {
    String column = 'message_id',
    DatabaseConnectionUser? database,
  }) async => {
    for (final row
        in await (database ?? main)
            .customSelect('SELECT $column AS c FROM $table')
            .get())
      row.read<String>('c'),
  };

  Set<String> mediaIds() => {
    for (final file in Directory(
      p.join(dir.path, 'Media', 'Images'),
    ).listSync(recursive: true).whereType<File>())
      p.basenameWithoutExtension(file.path),
  };

  /// Ids per store. A clear is complete when all stores agree.
  Future<Map<String, Set<String>>> content() async {
    final fts = db.ftsDatabase;
    final unmatched = await fts
        .customSelect(
          'SELECT (SELECT COUNT(*) FROM messages_fts) - '
          '(SELECT COUNT(*) FROM messages_metas) AS c',
        )
        .getSingle();
    expect(unmatched.read<int>('c'), 0, reason: 'index rows without a meta');
    final deleteMerge = await fts
        .customSelect(
          "SELECT v FROM messages_fts_config WHERE k = 'deletemerge'",
        )
        .getSingleOrNull();
    expect(deleteMerge?.read<int>('v') ?? 10, 10);
    return {
      'messages': await column('messages'),
      'mentions': await column('message_mentions'),
      'index': await column('messages_metas', database: fts),
      'media': mediaIds(),
    };
  }
}

Map<String, Set<String>> _everywhere(Set<String> ids) => {
  for (final store in ['messages', 'mentions', 'index', 'media']) store: ids,
};

Future<_Account> _account({
  QueryInterceptor? interceptor,
  Future<void> Function()? pause,
  int batchSize = 2,
}) async {
  final dir = _temp.createTempSync('account_');
  final account = _Account(
    dir,
    interceptor: interceptor,
    pause: pause,
    batchSize: batchSize,
  );
  addTearDown(account.db.dispose);
  await account.addConversation('c1');
  await account.addConversation('c2');
  return account;
}

void _copy(Directory from, Directory to) {
  for (final file in from.listSync(recursive: true).whereType<File>()) {
    if (file.path.endsWith('-shm')) continue;
    final target = p.join(to.path, p.relative(file.path, from: from.path));
    Directory(p.dirname(target)).createSync(recursive: true);
    file.copySync(target);
  }
}

typedef _Snapshot = ({Directory dir, bool newMessage});

/// Clears `c1`, interrupts it at every statement of both databases, restarts,
/// and compares all stores. The [event] runs at the pause with index [at], and
/// then a message arrives. Returns the number of interruptions, or null when the
/// clear has fewer pauses than that.
Future<int?> _interruptEverywhere({
  required int at,
  required bool deleteConversation,
  required Future<void> Function(_Account account) event,
}) async {
  final root = _temp.createTempSync('kill_');
  final live = Directory(p.join(root.path, 'live'))..createSync();

  final snapshots = <_Snapshot>[];
  var recording = false;
  var arrived = false;
  void snapshot() {
    if (!recording) return;
    final dir = Directory(p.join(root.path, '${snapshots.length}'));
    _copy(live, dir);
    snapshots.add((dir: dir, newMessage: arrived));
  }

  late final _Account account;
  var pauses = 0;
  account = _Account(
    live,
    interceptor: _Boundaries(snapshot),
    pause: () async {
      snapshot();
      if (!recording || pauses++ != at) return;
      recording = false;
      await event(account);
      await account.addMessage('new');
      await account.pin('new');
      arrived = true;
      recording = true;
      snapshot();
    },
  );
  await account.addConversation('c1');
  await account.addConversation('c2');
  for (var i = 1; i <= 3; i++) {
    await account.addMessage('keep$i', conversationId: 'c2');
    await account.addMessage('old$i');
  }
  await account.pin('keep1', conversationId: 'c2');
  await account.pin('old1');

  final keep = {for (var i = 1; i <= 3; i++) 'keep$i'};

  recording = true;
  await account.cleaner.run('c1', deleteConversation: deleteConversation);
  snapshot();
  recording = false;
  final after = await account.content();
  final conversations = await account.column(
    'conversations',
    column: 'conversation_id',
  );
  await account.db.dispose();
  if (pauses <= at) {
    expect(after, _everywhere(keep));
    expect(conversations, {'c2', if (!deleteConversation) 'c1'});
    return null;
  }
  expect(after, _everywhere({...keep, 'new'}));
  expect(conversations, {'c1', 'c2'});

  for (final (i, snapshot) in snapshots.indexed) {
    // Before the queue is applied. In a copy, because a search also cleans up.
    final copy = Directory('${snapshot.dir.path}_search');
    _copy(snapshot.dir, copy);
    final early = _Account(copy);
    final present = await early.column('messages');
    final unindexed = await early.column(
      "fts_pending_mutations WHERE operation = 'insert'",
    );
    final found = await early.search();
    expect(present, containsAll(found));
    expect(found, containsAll(present.difference(unindexed)));
    await early.db.dispose();

    final restarted = _Account(snapshot.dir);
    await restarted.db.ftsMutationOwner.reconcilePendingMutations();
    final reason = 'event at pause $at, interrupted at boundary $i';
    final content = await restarted.content();
    final survivors = {...keep, if (snapshot.newMessage) 'new'};
    for (final ids in content.values) {
      expect(ids, containsAll(survivors), reason: reason);
    }
    expect(content['index'], content['messages'], reason: reason);
    expect(await restarted.search(), content['messages'], reason: reason);
    expect(await restarted.column('fts_pending_mutations'), isEmpty);
    expect(
      await restarted.column('pin_messages'),
      containsAll(['keep1', if (snapshot.newMessage) 'new']),
    );
    // What is left of the old messages goes with the next clear.
    await restarted.cleaner.run('c1');
    expect(await restarted.content(), _everywhere(keep), reason: reason);
    await restarted.db.dispose();
  }
  // Only files: AttachmentUtilBase creates its folder without waiting.
  for (final file in root.listSync(recursive: true).whereType<File>()) {
    file.deleteSync();
  }
  return snapshots.length;
}

void main() {
  setUpAll(() {
    EventBus.initialize();
    _temp = Directory.systemTemp.createTempSync('chat_cleaner_');
  });
  tearDownAll(() => _temp.deleteSync(recursive: true));

  final scenarios = {
    'clear chat': (deleteConversation: false, expire: false),
    'clear chat while its newest message expires': (
      deleteConversation: false,
      expire: true,
    ),
    'delete chat': (deleteConversation: true, expire: false),
  };
  for (final MapEntry(key: name, value: scenario) in scenarios.entries) {
    test('$name survives an interruption at every statement', () async {
      var interruptions = 0;
      for (var at = 0; ; at++) {
        final count = await _interruptEverywhere(
          at: at,
          deleteConversation: scenario.deleteConversation,
          event: (account) async {
            if (!scenario.expire) return;
            await account.main.messageDao.deleteMessage('c1', 'old3');
            await account.db.ftsDatabase.deleteByMessageId('old3');
            await account.main.messageMentionDao.deleteMessageMention(
              const MessageMention(messageId: 'old3', conversationId: 'c1'),
            );
            final file = account.media('old3', 'c1');
            if (file.existsSync()) file.deleteSync();
          },
        );
        if (count == null) break;
        interruptions += count;
      }
      expect(interruptions, greaterThan(100));
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  for (final order in [
    ['old2', 'other'],
    ['other', 'old2'],
    ['other', 'old2', 'old1'],
  ]) {
    test('the cutoff stays below a new message: delete $order', () async {
      final account = await _account();
      await account.addMessage('old1');
      await account.addMessage('old2');
      await account.addMessage('other', conversationId: 'c2');
      await account.main.customStatement(
        "INSERT INTO clear_chat_operations VALUES ('c1', 3)",
      );
      for (final id in order) {
        await account.main.messageDao.deleteMessage('c1', id);
      }
      await account.addMessage('new');

      final old = await account.main
          .customSelect(
            'SELECT message_id FROM messages WHERE rowid <= '
            '(SELECT cutoff_rowid FROM clear_chat_operations)',
          )
          .map((row) => row.read<String>('message_id'))
          .get();
      expect(old, ['old1', 'old2', 'other'].where((id) => !order.contains(id)));
    });
  }

  test(
    'a new request after a failure covers the messages of that moment',
    () async {
      final account = await _account();
      for (var i = 1; i <= 4; i++) {
        await account.addMessage('old$i');
      }
      await account.main.customStatement(
        'CREATE TRIGGER full BEFORE DELETE ON messages '
        "BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END",
      );
      await expectLater(account.cleaner.run('c1'), throwsA(anything));
      expect(await account.column('message_mentions'), {
        for (var i = 1; i <= 4; i++) 'old$i',
      });
      await account.main.customStatement('DROP TRIGGER full');
      expect(
        await account.column(
          'clear_chat_operations',
          column: 'conversation_id',
        ),
        isEmpty,
      );
      await account.addMessage('after-failure');

      await account.cleaner.run('c1');

      expect(await account.content(), _everywhere({}));
    },
  );

  test('a failed clear deletes the index of the messages it deleted', () async {
    var pauses = 0;
    final account = await _account(
      // Pause 2 is before the files of the second batch.
      pause: () async {
        if (++pauses == 2) throw const FileSystemException('disk full');
      },
    );
    for (var i = 1; i <= 4; i++) {
      await account.addMessage('old$i');
    }

    await expectLater(
      account.cleaner.run('c1', deleteConversation: true),
      throwsA(isA<FileSystemException>()),
    );

    final messages = await account.column('messages');
    expect(messages, hasLength(2));
    expect((await account.content())['index'], messages);
    expect(await account.column('fts_pending_mutations'), isEmpty);
    expect(await account.column('conversations', column: 'conversation_id'), {
      'c1',
      'c2',
    });
  });

  test('an operation closes the pins and mentions it found', () async {
    final account = await _account();
    await account.main.customStatement(
      "INSERT INTO message_mentions VALUES ('expired', 'c1', 0)",
    );
    await account.addMessage('old1');
    await account.main.customStatement(
      "INSERT INTO message_mentions VALUES ('deleted', 'c1', 0)",
    );
    await account.pin('old1');
    await account.cleaner.run('c1');
    expect(await account.column('pin_messages'), isEmpty);
    expect(await account.column('message_mentions'), isEmpty);
  });

  test('messages that expire during a clear leave no mention', () async {
    late final _Account account;
    var pauses = 0;
    account = await _account(
      batchSize: 1,
      pause: () async {
        if (++pauses != 1) return;
        for (final id in ['old1', 'old2']) {
          await account.main.messageDao.deleteMessage('c1', id);
        }
      },
    );
    await account.addMessage('old1');
    await account.addMessage('old2');
    await account.cleaner.run('c1');
    expect(await account.column('message_mentions'), isEmpty);
  });

  test('a clear counts only the messages that arrived during it', () async {
    late final _Account account;
    var pauses = 0;
    account = await _account(
      batchSize: 1,
      pause: () async {
        if (++pauses != 2) return;
        // It was sent before the old message that is still there.
        await account.main.messageDao.insert(
          Message(
            messageId: 'new',
            conversationId: 'c1',
            userId: 'user-1',
            category: MessageCategory.plainText,
            status: MessageStatus.delivered,
            createdAt: DateTime.utc(2025),
          ),
          'me',
        );
        // The worker updates the conversation from the rows of this moment.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      },
    );
    await account.addMessage('old1');
    await account.addMessage('old2');
    await account.main.customStatement(
      "UPDATE messages SET status = 'DELIVERED'",
    );
    final cleared = expectLater(
      DataBaseEventBus.instance.clearChatStream,
      emits('c1'),
    );

    await account.cleaner.run('c1', deleteConversation: true);
    await cleared;

    final conversation = await account.main.conversationDao
        .conversationById('c1')
        .getSingle();
    expect(conversation?.unseenMessageCount, 1);
    expect(conversation?.lastMessageId, 'new');
    expect(conversation?.lastMessageCreatedAt, DateTime.utc(2025));
  });

  test('clear keeps a mention whose message is about to arrive', () async {
    final account = await _account();
    await account.addMessage('old1');
    await account.main.customStatement(
      "INSERT INTO flood_messages VALUES ('arriving', '', 0)",
    );
    await account.main.customStatement(
      "INSERT INTO message_mentions VALUES ('arriving', 'c1', 0)",
    );
    await account.cleaner.run('c1');
    expect(await account.column('message_mentions'), {'arriving'});
  });

  test('clear removes only files inside the folder of the chat', () async {
    final account = await _account();
    await account.addMessage('keep', conversationId: 'c2');
    await account.addMessage('old1');
    await account.main.customStatement(
      "UPDATE messages SET media_url = '../c2/keep.jpg' "
      "WHERE message_id = 'old1'",
    );
    await account.cleaner.run('c1');
    expect(account.media('keep', 'c2').existsSync(), isTrue);
  });

  for (final copied in [0, 2]) {
    test('clear before the index rebuild ends, $copied rows copied', () async {
      final account = await _account();
      final fts = account.db.ftsDatabase;
      for (final sql in [
        'CREATE VIRTUAL TABLE messages_fts_old USING FTS5(content)',
        '''
CREATE TABLE messages_metas_old (doc_id INTEGER NOT NULL,
message_id TEXT NOT NULL PRIMARY KEY, conversation_id TEXT NOT NULL,
category TEXT NOT NULL, user_id TEXT NOT NULL, created_at INTEGER NOT NULL)''',
      ]) {
        await fts.customStatement(sql);
      }
      await account.addMessage('old1');
      await account.addMessage('keep', conversationId: 'c2');
      await account.addMessage('old2');
      if (copied == 0) {
        await fts.customStatement('DELETE FROM messages_fts');
        await fts.customStatement('DELETE FROM messages_metas');
      } else {
        await fts.rebuildBatch(batchSize: copied);
      }

      Future<List<String>> found() async => [
        for (final row in (await account.db.fuzzySearchMessage(
          query: 'caption',
          limit: 10,
        )).items)
          row.messageId,
      ];
      expect(await found(), hasLength(3));

      await account.cleaner.run('c1');
      // A search would remove what the clear left.
      expect(await account.column('messages_metas_old', database: fts), {
        'keep',
      });
      await account.addMessage('new');

      expect(await found(), unorderedEquals(['keep', 'new']));
      while (await fts.rebuildBatch()) {}
      expect(await fts.hasLegacyTables(), isFalse);
      expect(await found(), unorderedEquals(['keep', 'new']));
      expect(await account.content(), _everywhere({'keep', 'new'}));
    });
  }

  test('a message deleted before its index write is not indexed', () async {
    final account = await _account();
    await account.addMessage('old1');
    final message = await account.main.messageDao.findMessageByMessageId(
      'old1',
    );
    await account.cleaner.run('c1');
    await account.db.ftsMutationOwner.insertMessage(message!, 'caption');
    expect((await account.content())['index'], isEmpty);
  });

  test('progress counts the messages of the request', () async {
    final account = await _account(batchSize: 1);
    for (var i = 1; i <= 3; i++) {
      await account.addMessage('old$i');
    }
    final progress = <(int, int)>[];
    final arrivals = <Future<void>>[];
    await account.cleaner.run(
      'c1',
      onProgress: (deleted, total) {
        if (progress.isEmpty) arrivals.add(account.addMessage('new'));
        progress.add((deleted, total));
      },
    );
    await Future.wait(arrivals);
    expect(progress, [(1, 3), (2, 3), (3, 3)]);
    expect(await account.column('messages'), {'new'});
  });

  test('the clear waits for the index', () async {
    final gate = Completer<void>();
    var pauses = 0;
    // Pauses: before the files of a batch, then before the index delete.
    final account = await _account(
      pause: () async {
        if (++pauses == 2) await gate.future;
      },
    );
    await account.addMessage('old1');
    await account.addMessage('old2');
    await account.main.customStatement(
      'UPDATE conversations SET unseen_message_count = 2',
    );
    var done = false;
    final clear = account.cleaner.run('c1').then((_) => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(pauses, 2);
    expect(await account.column('messages'), isEmpty);
    expect(done, isFalse);
    // A quit now must not leave an empty chat with unread messages.
    final conversation = await account.main.conversationDao
        .conversationById('c1')
        .getSingle();
    expect(conversation?.unseenMessageCount, 0);
    // The index still has them, but a search shows no deleted message.
    final fts = account.db.ftsDatabase;
    expect(await account.column('messages_metas', database: fts), hasLength(2));
    final page = await account.db.fuzzySearchMessage(
      query: 'caption',
      limit: 10,
    );
    expect(page.items, isEmpty);
    gate.complete();
    await clear;
    expect((await account.content())['index'], isEmpty);
  });

  for (final at in [2, 3]) {
    test(
      'a deleted message that arrives again at pause $at keeps its index',
      () async {
        final started = Completer<void>();
        final gate = Completer<void>();
        var pauses = 0;
        final account = await _account(
          pause: () async {
            if (++pauses != at) return;
            started.complete();
            await gate.future;
          },
        );
        await account.addMessage('old1');
        await account.addMessage('old2');
        final clear = account.cleaner.run('c1');
        await started.future;
        await account.addMessage('old1');
        gate.complete();
        await clear;
        expect(await account.content(), _everywhere({'old1'}));
      },
    );
  }

  for (final large in [true, false]) {
    test('a message that arrives after the check for it is indexed, '
        '${large ? 'deleteBatch' : 'deleteByMessageIds'}', () async {
      final account = await _account();
      final fts = account.db.ftsDatabase;
      await account.addMessage('old1');
      await account.main.customStatement('DELETE FROM messages');
      await account.main.customStatement('DELETE FROM message_mentions');
      // An index write in the transaction of the delete would not wait for it.
      final outside = Zone.current;
      late final Future<void> arrival;
      Future<Set<String>> existing(List<String> _) async {
        arrival = outside.run(() => account.addMessage('old1'));
        // Time for the index write, if no lock holds it back.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return {};
      }

      if (large) {
        await fts.deleteBatch(['old1'], keepMetas: false, existing: existing);
      } else {
        await fts.deleteByMessageIds(['old1'], existing: existing);
      }
      await arrival;
      expect(await account.content(), _everywhere({'old1'}));
      expect(await account.search(), {'old1'});
    });
  }

  for (final at in [2, 3]) {
    test('a deleted message that arrives again and is recalled at pause $at '
        'has no index', () async {
      var pauses = 0;
      late final _Account account;
      account = await _account(
        pause: () async {
          if (++pauses != at) return;
          await account.addMessage('old1');
          await account.db.recallMessage(
            'c1',
            'old1',
            actorUserId: 'user-1',
            currentUserId: 'user-1',
          );
        },
      );
      await account.addMessage('old1');
      await account.addMessage('old2');
      await account.cleaner.run('c1');
      expect(await account.column('messages'), {'old1'});
      expect((await account.content())['index'], isEmpty);
      expect(await account.column('fts_pending_mutations'), isEmpty);
    });
  }

  test('a quit in a large delete does not leave deletemerge off', () async {
    final account = await _account();
    final fts = account.db.ftsDatabase;
    await account.addMessage('old1');
    await account.addMessage('old2');
    // The first batch of a large delete ran, and then the app quit.
    await account.db.ftsMutationOwner.queueDeletes(['old1']);
    await account.main.customStatement(
      "DELETE FROM messages WHERE message_id = 'old1'",
    );
    await fts.deleteBatch(['old1'], keepMetas: true, existing: (_) async => {});
    Future<int> deleteMerge() async =>
        (await fts
                .customSelect(
                  "SELECT v FROM messages_fts_config WHERE k = 'deletemerge'",
                )
                .getSingle())
            .read<int>('v');
    expect(await deleteMerge(), 0);
    // So many new messages that the rest is not most of the index any more.
    for (var i = 1; i <= 3000; i++) {
      await fts.customStatement(
        "INSERT INTO messages_metas VALUES (${i + 10}, 'm$i', 'c2', 'TEXT', "
        "'user-1', 0)",
      );
      await fts.customStatement(
        "INSERT INTO messages_fts (rowid, content) VALUES (${i + 10}, 'text')",
      );
    }
    await account.db.ftsMutationOwner.reconcilePendingMutations();
    expect(await deleteMerge(), 10);
    expect((await account.content())['index'], hasLength(3001));
  });

  test('a small clear deletes only its own index', () async {
    final account = await _account();
    for (var i = 1; i <= 3001; i++) {
      await account.db.ftsDatabase.customStatement(
        "INSERT INTO messages_metas VALUES ($i, 'm$i', 'c2', 'TEXT', 'user-1', 0)",
      );
      await account.db.ftsDatabase.customStatement(
        "INSERT INTO messages_fts (rowid, content) VALUES ($i, 'text')",
      );
    }
    await account.addMessage('old1');
    await account.cleaner.run('c1');
    expect((await account.content())['index'], hasLength(3001));
  });

  test('no statement scans the table or sorts the chat', () async {
    final recorder = _RecordSelects();
    final account = await _account(interceptor: recorder);
    for (var i = 1; i <= 4; i++) {
      await account.addMessage('old$i');
    }
    recorder.statements.clear();
    await account.cleaner.run('c1');

    // EXPLAIN adds selects of its own.
    final statements = recorder.statements
        .where((s) => s.$1.contains(' messages '))
        .toList();
    expect(statements, isNotEmpty);
    for (final (sql, args) in statements) {
      final plan = await account.main
          .customSelect(
            'EXPLAIN QUERY PLAN $sql',
            variables: [for (final arg in args) Variable<Object>(arg)],
          )
          .map((row) => row.read<String>('detail'))
          .get();
      expect(plan.join('\n'), isNot(contains('TEMP B-TREE')), reason: sql);
      expect(plan.join('\n'), isNot(contains('SCAN m')), reason: sql);
    }
  });

  test('a message that arrives right after the request survives', () async {
    final account = await _account();
    await account.addMessage('old1');
    final clear = account.cleaner.run('c1');
    final arrival = account.main
        .into(account.main.messages)
        .insert(
          Message(
            messageId: 'new',
            conversationId: 'c1',
            userId: 'user-1',
            category: MessageCategory.plainText,
            status: MessageStatus.read,
            createdAt: DateTime.utc(2026),
          ),
        );
    await Future.wait([clear, arrival]);
    expect(await account.column('messages'), {'new'});
  });

  for (final running in ['a clear of another chat', 'free space']) {
    for (final deleteConversation in [false, true]) {
      test('a message that arrives during $running survives a request to '
          '${deleteConversation ? 'delete' : 'clear'} its chat', () async {
        final started = Completer<void>();
        final gate = Completer<void>();
        Future<void> hold() async {
          if (!started.isCompleted) started.complete();
          await gate.future;
        }

        var holding = false;
        final account = await _account(
          pause: () async {
            if (holding) await hold();
          },
        );
        await account.addMessage('old1');
        await account.addMessage('old2', conversationId: 'c2');
        holding = true;
        final first = running == 'free space'
            ? account.db.reclaimSpace(
                dbFile: File(p.join(account.dir.path, 'mixin.db')),
                ftsDbFile: File(p.join(account.dir.path, 'fts.db')),
                freeBytesProvider: (_) async {
                  await hold();
                  return 1 << 40;
                },
              )
            : account.cleaner.run('c1');
        await started.future;
        holding = false;

        Object? error;
        final second = account.cleaner
            .run('c2', deleteConversation: deleteConversation)
            .catchError((Object e) => error = e);
        await account.addMessage('new', conversationId: 'c2');
        gate.complete();
        await first;
        await second;

        expect(
          await account.content(),
          _everywhere({if (running == 'free space') 'old1', 'old2', 'new'}),
        );
        expect(error, isA<ToastError>());
        // The next request is not refused.
        await account.cleaner.run('c2');
        expect(await account.column('messages'), {
          if (running == 'free space') 'old1',
        });
      });
    }
  }

  test(
    'migration from v29 adds the operation table and the triggers',
    () async {
      final dir = _temp.createTempSync('v29_');
      final file = File(p.join(dir.path, 'mixin.db'));
      final before = MixinDatabase(NativeDatabase(file));
      for (final sql in [
        'DROP TRIGGER trigger_messages_delete_clear_chat_cutoff',
        'DROP TRIGGER trigger_messages_insert_fts_pending',
        'DROP TABLE clear_chat_operations',
        'DROP TABLE fts_pending_mutations',
        'DROP TABLE tokens_extra',
        'PRAGMA user_version = 29',
      ]) {
        await before.customStatement(sql);
      }
      await before.close();

      final after = MixinDatabase(NativeDatabase(file));
      addTearDown(after.close);
      final names = await after
          .customSelect(
            'SELECT name FROM sqlite_master '
            "WHERE name LIKE '%clear_chat%' AND name NOT LIKE 'sqlite_%' "
            "OR name = 'trigger_messages_insert_fts_pending'",
          )
          .map((row) => row.read<String>('name'))
          .get();
      expect(names.toSet(), {
        'clear_chat_operations',
        'trigger_messages_delete_clear_chat_cutoff',
        'trigger_messages_insert_fts_pending',
      });
    },
  );
}
