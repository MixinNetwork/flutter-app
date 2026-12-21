@TestOn('linux || mac-os')
library;

import 'package:drift/native.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/fts_mutation_owner.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/db/search_message_page.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/ui/home/notifier/search_message_controller.dart';
import 'package:flutter_app/ui/provider/slide_category_provider.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;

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

    // Insert into main in reverse chronological order compared to FTS logical order.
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
    final oldFts = FtsDatabase(NativeDatabase.memory());
    final newFts = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(oldFts.close);
    addTearDown(newFts.close);
    await _seedBase(mainDb);

    final sameTime = DateTime.utc(2026, 1, 1, 12);
    final msgs = [
      for (final id in const ['msg-a', 'msg-b', 'msg-c', 'msg-d'])
        _makeMessage(id, createdAt: sameTime),
    ];
    for (final m in msgs) {
      await mainDb.into(mainDb.messages).insert(m);
    }
    // Reversed local doc_id insertion order across old and new.
    // Put 3 equal-timestamp rows in newFts with reversed doc_id order so
    // ORDER BY doc_id DESC LIMIT 2 drops the wrong row before Dart merges.
    await newFts.insertFts(msgs[3]); // msg-d doc_id 1
    await newFts.insertFts(msgs[2]); // msg-c doc_id 2
    await newFts.insertFts(msgs[1]); // msg-b doc_id 3
    await oldFts.insertFts(msgs[0]); // msg-a doc_id 1

    final db = Database(mainDb, newFts, oldFtsDatabase: oldFts);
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

  test('same message in both databases returns once', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final oldFts = FtsDatabase(NativeDatabase.memory());
    final newFts = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(oldFts.close);
    addTearDown(newFts.close);
    await _seedBase(mainDb);

    final m1 = _makeMessage('dup-1', createdAt: DateTime.utc(2026));
    await mainDb.into(mainDb.messages).insert(m1);
    await oldFts.insertFts(m1);
    await newFts.insertFts(m1);

    final db = Database(mainDb, newFts, oldFtsDatabase: oldFts);
    final page = await db.fuzzySearchMessage(query: 'keyword', limit: 10);
    expect(page.items.map((e) => e.messageId).toList(), ['dup-1']);
    expect(page.hasMore, isFalse);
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

  test('page boundary between databases has no duplicate', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final oldFts = FtsDatabase(NativeDatabase.memory());
    final newFts = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(oldFts.close);
    addTearDown(newFts.close);
    await _seedBase(mainDb);

    final t = DateTime.utc(2026);
    final m1 = _makeMessage('m1', createdAt: t.add(const Duration(seconds: 1)));
    final m2 = _makeMessage('m2', createdAt: t.add(const Duration(seconds: 2)));
    final m3 = _makeMessage('m3', createdAt: t.add(const Duration(seconds: 3)));
    final m4 = _makeMessage('m4', createdAt: t.add(const Duration(seconds: 4)));
    for (final m in [m1, m2, m3, m4]) {
      await mainDb.into(mainDb.messages).insert(m);
    }
    await oldFts.insertFts(m1);
    await oldFts.insertFts(m3);
    await newFts.insertFts(m2);
    await newFts.insertFts(m3); // duplicate across both DBs
    await newFts.insertFts(m4);

    final db = Database(mainDb, newFts, oldFtsDatabase: oldFts);
    final p1 = await db.fuzzySearchMessage(query: 'keyword', limit: 2);
    expect(p1.items.map((e) => e.messageId).toList(), ['m4', 'm3']);
    expect(p1.hasMore, isTrue);

    final p2 = await db.fuzzySearchMessage(
      query: 'keyword',
      limit: 2,
      cursor: p1.nextCursor,
    );
    expect(p2.items.map((e) => e.messageId).toList(), ['m2', 'm1']);
    expect(p2.hasMore, isFalse);
  });

  test('conversation/global/category filters apply to both', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final oldFts = FtsDatabase(NativeDatabase.memory());
    final newFts = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(oldFts.close);
    addTearDown(newFts.close);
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
    await oldFts.insertFts(groupMsg);
    await newFts.insertFts(contactMsg);

    final db = Database(mainDb, newFts, oldFtsDatabase: oldFts);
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

  test('stale cleanup is durable', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    addTearDown(ftsDb.close);
    await _seedBase(mainDb);

    await ftsDb.insertFts(_makeMessage('stale-durable'));

    var failFts = true;
    final owner = FtsMutationOwner(
      mixinDatabase: mainDb,
      ftsDatabase: ftsDb,
      deleteExecutor: (ids) async {
        if (failFts) throw StateError('fts down');
        await ftsDb.deleteByMessageIds(ids);
      },
    );
    final db = Database(mainDb, ftsDb, ftsMutationOwner: owner);

    final page = await db.fuzzySearchMessage(query: 'keyword', limit: 10);
    expect(page.items, isEmpty);

    failFts = false;
    await owner.reconcilePendingMutations();
    expect(await ftsDb.select(ftsDb.messagesMetas).get(), isEmpty);
  });

  test('empty-keyword paging orders by (created_at, message_id) in SQL and uses limit+1 for hasMore', () async {
    final mainDb = MixinDatabase(NativeDatabase.memory());
    addTearDown(mainDb.close);
    await _seedBase(mainDb);

    final sameTime = DateTime.utc(2026, 1, 1, 12);
    // Insert in scrambled order so rowid order differs from message_id order.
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
    // Page 1 has 2 more rows (true); page 2 is exact end (false).
    expect(hasMoreFlags, [true, false]);
  });
}
