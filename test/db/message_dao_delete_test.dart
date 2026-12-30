@TestOn('linux || mac-os')
library;

import 'package:drift/native.dart';
import 'package:flutter_app/db/database_event_bus.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

void main() {
  setUpAll(EventBus.initialize);

  test('deleting a message removes its mention only', () async {
    final database = MixinDatabase(NativeDatabase.memory());
    addTearDown(database.close);

    await database.batch((batch) {
      for (final id in ['first', 'second']) {
        batch
          ..insert(
            database.messages,
            Message(
              messageId: id,
              conversationId: 'conversation',
              userId: 'user',
              category: MessageCategory.plainText,
              status: MessageStatus.delivered,
              createdAt: DateTime(2026),
            ),
          )
          ..insert(
            database.messageMentions,
            MessageMention(
              messageId: id,
              conversationId: 'conversation',
              hasRead: false,
            ),
          );
      }
    });

    final mentionEvents = <String>[];
    final subscription = DataBaseEventBus.instance.updateMessageMentionStream
        .listen(
          (events) =>
              mentionEvents.addAll(events.map((event) => event.conversationId)),
        );
    addTearDown(subscription.cancel);

    await database.messageDao.deleteMessage('conversation', 'first');

    final unread = await database.messageMentionDao
        .unreadMentionMessageByConversationId('conversation')
        .get();
    expect(unread.map((mention) => mention.messageId), ['second']);

    await pumpEventQueue();
    expect(mentionEvents, contains('conversation'));
  });
}
