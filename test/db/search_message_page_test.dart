@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/db/search_message_page.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/ui/home/notifier/search_message_controller.dart';
import 'package:flutter_app/ui/provider/slide_category_provider.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;
import 'package:path/path.dart' as p;

class _FailingFts extends FtsDatabase {
  new(super.e);

  bool fail = true;

  @override
  Future<void> deleteByMessageIds(
    List<String> messageIds, {
    Future<Set<String>> Function(List<String> messageIds)? existing,
  }) async {
    if (fail) throw StateError('fts down');
    await super.deleteByMessageIds(messageIds, existing: existing);
  }
}

Message _makeMessage(
  String id, {
  String conversationId = 'conv-1',
  String userId = 'user-1',
  String category = MessageCategory.plainText,
  String content = 'common keyword',
  DateTime? createdAt,
}) => Message(
  messageId: id,
  conversationId: conversationId,
  userId: userId,
  category: category,
  content: content,
  status: MessageStatus.read,
  createdAt: createdAt ?? DateTime.utc(2026),
);

Future<void> _seedBase(MixinDatabase mainDb) async {
  await mainDb.batch((batch) {
    batch
      ..insert(
        mainDb.users,
        const User(userId: 'user-1', identityNumber: '1', fullName: 'User 1'),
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
      )
      ..insert(
        mainDb.conversations,
        Conversation(
          conversationId: 'conv-2',
          ownerId: 'user-1',
          category: ConversationCategory.contact,
          createdAt: DateTime.utc(2026),
          status: ConversationStatus.success,
        ),
      );
  });
}

void main() {
  setUpAll(EventBus.initialize);

  test('returns FTS order after main materialization', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    final t = DateTime.utc(2026);
    final m1 = _makeMessage(
      'a-oldest',
      createdAt: t.add(const Duration(seconds: 1)),
    );
    final m2 = _makeMessage(
      'b-middle',
      createdAt: t.add(const Duration(seconds: 2)),
    );
    final m3 = _makeMessage(
      'c-newest',
      createdAt: t.add(const Duration(seconds: 3)),
    );
    for (final m in [m3, m2, m1]) {
      await mainDb.into(mainDb.messages).insert(m);
    }
    for (final m in [m1, m2, m3]) {
      await ftsDb.insertFts(m);
    }

    final db = Database(mainDb, ftsDb);
    final page = await db.fuzzySearchMessage(query: 'keyword', limit: 10);
    expect(page.items.map((e) => e.messageId).toList(), [
      'c-newest',
      'b-middle',
      'a-oldest',
    ]);
    expect(page.hasMore, isFalse);
  });

  test('same timestamp uses message_id, not local doc_id', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    final sameTime = DateTime.utc(2026, 1, 1, 12);
    final msgs = [
      for (final id in const ['msg-a', 'msg-b', 'msg-c', 'msg-d'])
        _makeMessage(id, createdAt: sameTime),
    ];
    for (final m in msgs) {
      await mainDb.into(mainDb.messages).insert(m);
    }
    // Insert in scrambled doc_id order so doc_id DESC != message_id DESC.
    await ftsDb.insertFts(msgs[3]); // msg-d doc_id 1
    await ftsDb.insertFts(msgs[2]); // msg-c doc_id 2
    await ftsDb.insertFts(msgs[1]); // msg-b doc_id 3
    await ftsDb.insertFts(msgs[0]); // msg-a doc_id 4

    final db = Database(mainDb, ftsDb);
    final collected = <String>[];
    SearchCursor? cursor;
    while (true) {
      final page = await db.fuzzySearchMessage(
        query: 'keyword',
        limit: 2,
        cursor: cursor,
      );
      collected.addAll(page.items.map((e) => e.messageId));
      if (!page.hasMore) break;
      cursor = page.nextCursor;
    }

    expect(collected, ['msg-d', 'msg-c', 'msg-b', 'msg-a']);
  });

  test('stale-only page drains to older live rows', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    final t = DateTime.utc(2026);
    final liveOld = _makeMessage(
      'live-old',
      createdAt: t.add(const Duration(seconds: 1)),
    );
    final stale1 = _makeMessage(
      'stale-1',
      createdAt: t.add(const Duration(seconds: 2)),
    );
    final stale2 = _makeMessage(
      'stale-2',
      createdAt: t.add(const Duration(seconds: 3)),
    );
    await mainDb.into(mainDb.messages).insert(liveOld);
    for (final m in [liveOld, stale1, stale2]) {
      await ftsDb.insertFts(m);
    }

    final db = Database(mainDb, ftsDb);
    final page = await db.fuzzySearchMessage(query: 'keyword', limit: 2);
    expect(page.items.map((e) => e.messageId).toList(), ['live-old']);
    expect(page.hasMore, isFalse);
  });

  test('all remaining rows stale terminates', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    final t = DateTime.utc(2026);
    for (var i = 1; i <= 4; i++) {
      await ftsDb.insertFts(
        _makeMessage('stale-$i', createdAt: t.add(Duration(seconds: i))),
      );
    }

    final db = Database(mainDb, ftsDb);
    final page = await db.fuzzySearchMessage(query: 'keyword', limit: 2);
    expect(page.items, isEmpty);
    expect(page.hasMore, isFalse);
    expect(page.nextCursor, isNull);
  });

  test('conversation/global/category filters apply', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    final t = DateTime.utc(2026);
    final groupMsg = _makeMessage('g1', createdAt: t);
    final contactMsg = _makeMessage(
      'c1',
      conversationId: 'conv-2',
      createdAt: t.add(const Duration(seconds: 1)),
    );
    await mainDb.into(mainDb.messages).insert(groupMsg);
    await mainDb.into(mainDb.messages).insert(contactMsg);
    await ftsDb.insertFts(groupMsg);
    await ftsDb.insertFts(contactMsg);

    final db = Database(mainDb, ftsDb);
    final all = await db.fuzzySearchMessage(query: 'keyword', limit: 10);
    expect(all.items.map((e) => e.messageId).toList(), ['c1', 'g1']);

    final convOnly = await db.fuzzySearchMessage(
      query: 'keyword',
      limit: 10,
      conversationIds: const ['conv-1'],
    );
    expect(convOnly.items.map((e) => e.messageId).toList(), ['g1']);

    final byCat = await db.fuzzySearchMessageByCategory(
      'keyword',
      limit: 10,
      category: const SlideCategoryState(type: SlideCategoryType.groups),
    );
    expect(byCat.items.map((e) => e.messageId).toList(), ['g1']);
  });

  test('empty-keyword search page propagates through controller', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    final t = DateTime.utc(2026);
    for (var i = 1; i <= 3; i++) {
      await mainDb
          .into(mainDb.messages)
          .insert(_makeMessage('e$i', createdAt: t.add(Duration(seconds: i))));
    }

    final db = Database(mainDb, ftsDb);
    final controller = SearchMessageController.conversation(
      database: db,
      conversationId: 'conv-1',
      keyword: '',
      userId: 'user-1',
      categories: null,
      limit: 2,
    );
    addTearDown(controller.dispose);
    for (var i = 0; i < 100 && controller.value.items.length < 2; i++) {
      await pumpEventQueue();
    }
    expect(controller.value.items.map((e) => e.messageId).toList(), [
      'e3',
      'e2',
    ]);
  });

  test('a search keeps the index of messages it cannot show yet', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);
    for (var i = 1; i <= 10; i++) {
      final message = _makeMessage('unknown-$i', userId: 'not-synced');
      await mainDb.into(mainDb.messages).insert(message);
      await ftsDb.insertFts(message);
    }
    await ftsDb.insertFts(_makeMessage('deleted', userId: 'not-synced'));

    final page = await Database(
      mainDb,
      ftsDb,
    ).fuzzySearchMessage(query: 'keyword', limit: 4);

    expect(page.items, isEmpty);
    await pumpEventQueue();
    final indexed = await ftsDb.select(ftsDb.messagesMetas).get();
    expect(
      {for (final meta in indexed) meta.messageId},
      {for (var i = 1; i <= 10; i++) 'unknown-$i'},
    );
  });

  test('a search does not wait for a long write in fts.db', () async {
    final dir = Directory.systemTemp.createTempSync('search_wait_');
    addTearDown(() => dir.deleteSync(recursive: true));
    // Like the app: readers do not wait for the writer.
    QueryExecutor open(String name) => NativeDatabase.createInBackground(
      File(p.join(dir.path, name)),
      readPool: 1,
      setup: (raw) => raw.execute('PRAGMA journal_mode=WAL'),
    );
    final mainDb = MixinDatabase(open('mixin.db'));
    final ftsDb = FtsDatabase(open('fts.db'));
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);
    await ftsDb.insertFts(_makeMessage('stale'));

    final locked = Completer<void>();
    final gate = Completer<void>();
    final write = ftsDb.transaction(() async {
      locked.complete();
      await gate.future;
    });
    await locked.future;
    final page = await Database(mainDb, ftsDb)
        .fuzzySearchMessage(query: 'keyword', limit: 10)
        .timeout(
          const Duration(seconds: 5),
          onTimeout: () => fail('the search waits for the write'),
        )
        .whenComplete(gate.complete);
    expect(page.items, isEmpty);
    await write;

    await ftsDb
        .select(ftsDb.messagesMetas)
        .watch()
        .firstWhere((rows) => rows.isEmpty)
        .timeout(const Duration(seconds: 5));
  });

  test('stale cleanup is durable', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = _FailingFts(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);
    await ftsDb.insertFts(_makeMessage('stale-durable'));
    final db = Database(mainDb, ftsDb);

    final page = await db.fuzzySearchMessage(query: 'keyword', limit: 10);
    expect(page.items, isEmpty);
    // The search does not wait for the cleanup.
    await pumpEventQueue();
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), hasLength(1));

    ftsDb.fail = false;
    await db.ftsMutationOwner.reconcilePendingMutations();
    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
    expect(await mainDb.select(mainDb.ftsPendingMutations).get(), isEmpty);
  });

  test('empty-keyword paging orders by (created_at, message_id) in SQL and uses limit+1 for hasMore', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    await _seedBase(mainDb);

    final sameTime = DateTime.utc(2026, 1, 1, 12);
    for (final id in const ['m_d', 'm_b', 'm_c', 'm_a']) {
      await mainDb
          .into(mainDb.messages)
          .insert(_makeMessage(id, createdAt: sameTime));
    }

    final collected = <String>[];
    SearchCursor? cursor;
    final hasMoreFlags = <bool>[];
    while (true) {
      final page = await mainDb.messageDao.messagePageByConversationAndUser(
        conversationId: 'conv-1',
        userId: 'user-1',
        limit: 2,
        cursor: cursor,
      );
      collected.addAll(page.items.map((e) => e.messageId));
      hasMoreFlags.add(page.hasMore);
      if (!page.hasMore) break;
      cursor = page.nextCursor;
    }

    expect(collected, ['m_d', 'm_c', 'm_b', 'm_a']);
    expect(hasMoreFlags, [true, false]);
  });

  test('paging returns every live message once between stale ones', () async {
    // The stale row makes the first call stop inside its second index page.
    for (final count in [5, 8]) {
      final mainDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      addTearDown(mainDb.close);
      addTearDown(ftsDb.close);
      await _seedBase(mainDb);
      final db = Database(mainDb, ftsDb);
      final start = DateTime.utc(2026);
      for (var i = 1; i <= count; i++) {
        final message = _makeMessage(
          'live-$i',
          createdAt: start.add(Duration(seconds: i)),
        );
        await mainDb.into(mainDb.messages).insert(message);
        await ftsDb.insertFts(message);
      }
      await ftsDb.insertFts(
        _makeMessage('stale', createdAt: start.add(const Duration(days: 1))),
      );

      final found = <String>[];
      SearchCursor? cursor;
      do {
        final page = await db.fuzzySearchMessage(
          query: 'keyword',
          limit: 4,
          cursor: cursor,
        );
        found.addAll(page.items.map((item) => item.messageId));
        cursor = page.nextCursor;
      } while (cursor != null);

      expect(found, [for (var i = count; i > 0; i--) 'live-$i']);
    }
  });

  test('a page that ends with the last match has no more', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);
    for (var i = 1; i <= 4; i++) {
      final message = _makeMessage('live-$i');
      await mainDb.into(mainDb.messages).insert(message);
      await ftsDb.insertFts(message);
    }
    final page = await Database(
      mainDb,
      ftsDb,
    ).fuzzySearchMessage(query: 'keyword', limit: 4);
    expect(page.items, hasLength(4));
    expect(page.hasMore, isFalse);
  });
}
