@TestOn('linux || mac-os')
library;

import 'package:drift/drift.dart' hide Column;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart' hide Offset;
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/ui/home/notifier/search_message_controller.dart';
import 'package:flutter_app/ui/provider/slide_category_provider.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

const _matches = 55;

String _id(int index) => 'm${index.toString().padLeft(2, '0')}';

/// Records the query plan of each search page query.
class _PlanRecorder extends QueryInterceptor {
  final plans = <String>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('messages_fts MATCH')) {
      final plan = await executor.runSelect(
        'EXPLAIN QUERY PLAN $statement',
        args,
      );
      plans.add(plan.map((row) => row['detail']).join('\n'));
    }
    return await executor.runSelect(statement, args);
  }
}

void main() {
  setUpAll(EventBus.initialize);

  test('the unseen filter keeps only unseen conversations', () async {
    final mixinDatabase = MixinDatabase(NativeDatabase.memory());
    final ftsDatabase = FtsDatabase(NativeDatabase.memory());
    addTearDown(() async {
      await mixinDatabase.close();
      await ftsDatabase.close();
    });
    final messages = [
      for (final (index, conversationId) in ['seen', 'unseen'].indexed)
        Message(
          messageId: conversationId,
          conversationId: conversationId,
          userId: 'user',
          category: MessageCategory.plainText,
          content: 'keyword',
          status: MessageStatus.read,
          createdAt: DateTime(2026).add(Duration(minutes: index)),
        ),
    ];
    await mixinDatabase.batch(
      (batch) => batch
        ..insert(
          mixinDatabase.users,
          const User(userId: 'user', identityNumber: '1', fullName: 'User'),
        )
        ..insertAll(mixinDatabase.conversations, [
          for (final (conversationId, unseen) in [('seen', 0), ('unseen', 2)])
            Conversation(
              conversationId: conversationId,
              ownerId: 'user',
              category: ConversationCategory.contact,
              createdAt: DateTime(2026),
              status: ConversationStatus.success,
              unseenMessageCount: unseen,
            ),
        ])
        ..insertAll(mixinDatabase.messages, messages),
    );
    for (final message in messages) {
      await ftsDatabase.insertFts(message);
    }

    final controller = SearchMessageController.slideCategory(
      database: Database(mixinDatabase, ftsDatabase),
      keyword: 'keyword',
      category: const SlideCategoryState(type: SlideCategoryType.chats),
      unseenConversationOnly: true,
      limit: kSearchMessagePageSize,
    );
    addTearDown(controller.dispose);
    for (var i = 0; i < 100 && controller.value.items.isEmpty; i++) {
      await pumpEventQueue();
    }

    expect(controller.value.items.map((item) => item.messageId), ['unseen']);
  });

  testWidgets('scrolling reaches every match, and each page uses an index', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final plans = _PlanRecorder();
    final mixinDatabase = MixinDatabase(NativeDatabase.memory());
    final ftsDatabase = FtsDatabase(
      NativeDatabase.memory().interceptWith(plans),
    );
    final database = Database(mixinDatabase, ftsDatabase);
    final messages = [
      for (var i = 1; i <= _matches; i++)
        Message(
          messageId: _id(i),
          conversationId: 'chat',
          userId: 'user',
          category: MessageCategory.plainText,
          content: 'keyword $i',
          status: MessageStatus.read,
          // Every three messages share a time, so pages also split ties.
          createdAt: DateTime(2026).add(Duration(minutes: i ~/ 3)),
        ),
    ];
    await tester.runAsync(() async {
      await mixinDatabase.batch(
        (batch) => batch
          ..insert(
            mixinDatabase.users,
            const User(userId: 'user', identityNumber: '1', fullName: 'User'),
          )
          ..insert(
            mixinDatabase.conversations,
            Conversation(
              conversationId: 'chat',
              ownerId: 'user',
              category: ConversationCategory.contact,
              createdAt: DateTime(2026),
              status: ConversationStatus.success,
            ),
          )
          ..insertAll(mixinDatabase.messages, messages),
      );
      for (final message in messages) {
        await ftsDatabase.insertFts(message);
      }
    });

    final controller = SearchMessageController.slideCategory(
      database: database,
      keyword: 'keyword',
      category: const SlideCategoryState(type: SlideCategoryType.chats),
      unseenConversationOnly: false,
      limit: kSearchMessagePageSize,
    );
    addTearDown(() async {
      controller.dispose();
      await tester.runAsync(() async {
        await mixinDatabase.close();
        await ftsDatabase.close();
      });
    });

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PageStorage(
          bucket: PageStorageBucket(),
          child: ValueListenableBuilder(
            valueListenable: controller,
            builder: (context, state, _) => state.items.isEmpty
                ? const SizedBox()
                : ScrollablePositionedList.builder(
                    itemPositionsListener: controller.itemPositionsListener,
                    itemCount: state.items.length,
                    itemBuilder: (context, index) => SizedBox(
                      height: 64,
                      child: Text(state.items[index].messageId),
                    ),
                  ),
          ),
        ),
      ),
    );

    // Each round lets a page query finish, then scrolls to the end.
    for (var round = 0; round < 10; round++) {
      await tester.runAsync(() => Future.delayed(Duration.zero));
      await tester.pump();
      final list = find.byType(ScrollablePositionedList);
      if (list.evaluate().isNotEmpty) {
        await tester.drag(list, const Offset(0, -5000));
        await tester.pump();
      }
    }

    expect(controller.value.items.map((item) => item.messageId).toList(), [
      for (var i = _matches; i >= 1; i--) _id(i),
    ]);
    // A full scan of messages_metas took seconds on a large local index.
    expect(plans.plans, hasLength(_matches ~/ kSearchMessagePageSize + 1));
    for (final plan in plans.plans) {
      expect(plan, isNot(contains('SCAN messages_metas')));
    }
  });
}
