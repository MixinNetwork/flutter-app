@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_app/db/chat_cleaner.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/destructive_operation_lock.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/fts_mutation_owner.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/attachment/attachment_util.dart';
import 'package:flutter_app/utils/event_bus.dart';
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
    final fts = FtsDatabase(_open('fts.db', interceptor));
    final mixinDatabase = MixinDatabase(main);
    db = Database(
      mixinDatabase,
      fts,
      ftsMutationOwner: FtsMutationOwner(
        mixinDatabase: mixinDatabase,
        ftsDatabase: fts,
        deleteExecutor: (ids) async {
          await pause?.call();
          await fts.deleteByMessageIds(ids);
        },
      ),
    );
    cleaner = ChatCleaner(
      db,
      _Media(p.join(dir.path, 'Media'), () => pause?.call() ?? Future.value()),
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

  Future<void> addConversation(String id) => main
      .into(main.conversations)
      .insert(
        Conversation(
          conversationId: id,
          category: ConversationCategory.group,
          createdAt: DateTime.utc(2026),
          status: ConversationStatus.success,
        ),
        mode: InsertMode.insertOrIgnore,
      );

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
    return {
      'messages': await column('messages'),
      'mentions': await column('message_mentions'),
      'index': await column('messages_metas', database: fts),
      'media': mediaIds(),
    };
  }

  Future<void> restart() async {
    await db.ftsMutationOwner.reconcilePendingMutations();
    await cleaner.resume();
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
/// and compares all stores with the expected content. The [event] runs at the
/// pause with index [at]. Returns the number of interruptions, or null when the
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
  var closedBefore = false;
  account = _Account(
    live,
    interceptor: _Boundaries(snapshot),
    pause: () async {
      snapshot();
      if (!recording || pauses++ != at) return;
      recording = false;
      closedBefore = (await account.column(
        'clear_chat_operations',
        column: 'conversation_id',
      )).isEmpty;
      await account.addConversation('c1');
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
  final old = {for (var i = 1; i <= 3; i++) 'old$i'};

  recording = true;
  await account.cleaner.run('c1', deleteConversation: deleteConversation);
  snapshot();
  recording = false;
  await account.db.dispose();
  if (pauses <= at) return null;

  for (final (i, snapshot) in snapshots.indexed) {
    final restarted = _Account(snapshot.dir);
    final started =
        (await restarted.column(
          'clear_chat_operations',
          column: 'conversation_id',
        )).isNotEmpty ||
        !(await restarted.column('messages')).contains('old1');
    await restarted.restart();
    final survives =
        snapshot.newMessage && (!deleteConversation || closedBefore);
    expect(
      await restarted.content(),
      _everywhere({...keep, if (!started) ...old, if (survives) 'new'}),
      reason: 'event at pause $at, interrupted at boundary $i',
    );
    expect(await restarted.column('pin_messages'), {
      'keep1',
      if (!started) 'old1',
      if (survives) 'new',
    });
    expect(await restarted.column('conversations', column: 'conversation_id'), {
      'c2',
      if (!deleteConversation || !started || survives) 'c1',
    });
    expect(
      await restarted.column(
        'clear_chat_operations',
        column: 'conversation_id',
      ),
      isEmpty,
    );
    expect(await restarted.column('fts_pending_mutations'), isEmpty);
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
  ]) {
    test('the cutoff follows the highest row: delete $order', () async {
      final account = await _account();
      await account.addMessage('old1');
      await account.addMessage('other', conversationId: 'c2');
      await account.addMessage('old2');
      await account.main.customStatement(
        "INSERT INTO clear_chat_operations VALUES ('c1', 3, 0)",
      );
      for (final id in order) {
        await account.main.messageDao.deleteMessage('c1', id);
      }
      await account.addMessage('new');
      await account.cleaner.resume();

      expect(await account.column('messages'), {'new'});
    });
  }

  test('deleting the last row lets a new message reuse rowid 1', () async {
    final account = await _account();
    await account.addMessage('old1');
    await account.main.customStatement(
      "INSERT INTO clear_chat_operations VALUES ('c1', 1, 0)",
    );
    await account.main.messageDao.deleteMessage('c1', 'old1');
    await account.addMessage('new');
    await account.cleaner.resume();

    expect(await account.column('messages'), {'new'});
  });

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
      await account.main.customStatement('DROP TRIGGER full');
      await account.addMessage('after-failure');

      await account.cleaner.run('c1');

      expect(await account.content(), _everywhere({}));
    },
  );

  test('checkpoints are rare only while a clear runs', () async {
    late final _Account account;
    Future<List<int>> pages() async => [
      for (final db in <DatabaseConnectionUser>[
        account.main,
        account.db.ftsDatabase,
      ])
        (await db.customSelect('PRAGMA wal_autocheckpoint').getSingle())
            .read<int>('wal_autocheckpoint'),
    ];
    final during = <List<int>>[];
    account = await _account(
      pause: () async {
        during.add(await pages());
        if (during.length == 2) throw StateError('index delete failed');
        if (during.length == 3) throw StateError('media failed');
      },
    );
    final before = await pages();
    await account.main
        .into(account.main.messages)
        .insert(
          Message(
            messageId: 'old1',
            conversationId: 'c1',
            userId: 'user-1',
            category: MessageCategory.plainText,
            status: MessageStatus.read,
            createdAt: DateTime.utc(2026),
          ),
        );
    await account.cleaner.run('c1');
    expect(during.first.every((pages) => pages > before.first), isTrue);
    expect(await pages(), before);

    await expectLater(account.cleaner.run('c1'), throwsStateError);
    expect(await pages(), before);
  });

  test('an operation closes the pins and mentions it found', () async {
    final account = await _account();
    await account.main.customStatement(
      "INSERT INTO message_mentions VALUES ('expired', 'c1', 0)",
    );
    await account.addMessage('old1');
    await account.pin('old1');
    await account.cleaner.run('c1');
    expect(await account.column('pin_messages'), isEmpty);
    expect(await account.column('message_mentions'), isEmpty);
  });

  test('clear keeps a mention whose message is about to arrive', () async {
    final account = await _account();
    await account.addMessage('old1');
    await account.main.customStatement(
      "INSERT INTO message_mentions VALUES ('arriving', 'c1', 0)",
    );
    await account.cleaner.run('c1');
    expect(await account.column('message_mentions'), {'arriving'});
  });

  test('delete chat removes a mention without a message', () async {
    final account = await _account();
    await account.addMessage('old1');
    await account.main.customStatement(
      "INSERT INTO message_mentions VALUES ('expired', 'c1', 0)",
    );
    await account.cleaner.run('c1', deleteConversation: true);
    expect(await account.column('message_mentions'), isEmpty);
  });

  test('resume keeps a pin that was added after the request', () async {
    final account = await _account();
    await account.addMessage('old1');
    await account.main.customStatement(
      "INSERT INTO clear_chat_operations VALUES ('c1', 1, 0)",
    );
    await account.addMessage('new');
    await account.pin('new');
    await account.cleaner.resume();
    expect(await account.column('pin_messages'), {'new'});
  });

  test('delete chat removes files that no message names', () async {
    final account = await _account();
    await account.addMessage('old1');
    await account.addMessage('old2');
    account.media('leftover', 'c1').writeAsStringSync('x');
    await account.cleaner.run('c1', deleteConversation: true);
    expect(account.mediaIds(), isEmpty);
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

  test('progress waits for the index', () async {
    final gate = Completer<void>();
    var pauses = 0;
    // Pauses: before the files of a batch, then before its index delete.
    final account = await _account(
      batchSize: 1,
      pause: () async {
        if (++pauses == 2) await gate.future;
      },
    );
    await account.addMessage('old1');
    await account.addMessage('old2');
    var reported = false;
    final clear = account.cleaner.run(
      'c1',
      onProgress: (_, _) => reported = true,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(pauses, 2);
    expect(reported, isFalse);
    gate.complete();
    await clear;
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

  test('clear waits for DestructiveOperationLock', () async {
    final account = await _account();
    await account.addMessage('old1');
    final gate = Completer<void>();
    final holder = DestructiveOperationLock.runLocked(() => gate.future);
    final clear = account.cleaner.run('c1');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await account.column('messages'), {'old1'});
    gate.complete();
    await Future.wait([holder, clear]);
    expect(await account.column('messages'), isEmpty);
  });

  test('migration from v29 adds the operation table and its trigger', () async {
    final dir = _temp.createTempSync('v29_');
    final file = File(p.join(dir.path, 'mixin.db'));
    final before = MixinDatabase(NativeDatabase(file));
    for (final sql in [
      'DROP TRIGGER trigger_messages_delete_clear_chat_cutoff',
      'DROP TABLE clear_chat_operations',
      'DROP TABLE fts_pending_mutations',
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
          "WHERE name LIKE '%clear_chat%' AND name NOT LIKE 'sqlite_%'",
        )
        .map((row) => row.read<String>('name'))
        .get();
    expect(names.toSet(), {
      'clear_chat_operations',
      'trigger_messages_delete_clear_chat_cutoff',
    });
  });
}
