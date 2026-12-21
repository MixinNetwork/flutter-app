@TestOn('linux || mac-os')
library;

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;

Message _makeMessage(
  String id, {
  String conversationId = 'conv-1',
  String category = MessageCategory.plainText,
  String? content = 'hello',
  String? quoteMessageId,
  String? quoteContent,
  int offsetSeconds = 0,
}) => Message(
  messageId: id,
  conversationId: conversationId,
  userId: 'user-1',
  category: category,
  content: content,
  status: MessageStatus.read,
  createdAt: DateTime.utc(2026).add(Duration(seconds: offsetSeconds)),
  quoteMessageId: quoteMessageId,
  quoteContent: quoteContent,
);

void main() {
  test('new message without quote stores null', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    // Simulate decrypt, send, and transfer payloads carrying empty quote id.
    for (final id in const ['decrypt-1', 'send-1', 'transfer-1']) {
      await db.messageDao.insert(
        _makeMessage(id, quoteMessageId: ''),
        'user-1',
        silent: true,
        cleanDraft: false,
      );
      final stored = await db.messageDao.findMessageByMessageId(id);
      expect(stored?.quoteMessageId, isNull, reason: 'caller=$id');
    }
  });

  test('empty quote is excluded', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    await db
        .into(db.messages)
        .insert(_makeMessage('legacy-empty', quoteMessageId: ''));
    await db
        .into(db.messages)
        .insert(_makeMessage('real-quote', quoteMessageId: 'target-1'));
    await db
        .into(db.messages)
        .insert(
          _makeMessage(
            'pin-empty',
            category: MessageCategory.messagePin,
            content: 'pin',
            quoteMessageId: '',
          ),
        );

    expect(await db.messageDao.countMessageByQuoteId('conv-1', ''), 0);

    await db.messageDao.updateQuoteContentByQuoteId(
      'conv-1',
      '',
      'should-not-update',
    );
    final legacyEmpty = await db.messageDao.findMessageByMessageId(
      'legacy-empty',
    );
    expect(legacyEmpty?.quoteContent, isNull);

    await db.messageDao.recallMessage(
      'conv-1',
      '',
      actorUserId: 'user-1',
      currentUserId: 'user-1',
    );
    final pinEmpty = await db.messageDao.findMessageByMessageId('pin-empty');
    expect(pinEmpty?.content, 'pin');
  });

  test('migration replaces full index', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    final row = await db
        .customSelect(
          "SELECT sql FROM sqlite_master WHERE type = 'index' "
          "AND name = 'index_messages_conversation_id_quote_message_id'",
        )
        .getSingle();
    final sql = row.read<String>('sql').toUpperCase();
    expect(sql, contains('WHERE'));
    expect(sql, contains('IS NOT NULL'));
    expect(sql, contains("!= ''"));
  });

  test('partial index plan is available', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    // Realistic cardinality so ANALYZE selects the partial index.
    final now = DateTime.utc(2026);
    for (var start = 0; start < 50000; start += 2000) {
      final end = (start + 2000).clamp(0, 50000);
      await db.batch((batch) {
        batch.insertAll(db.messages, [
          for (var i = start; i < end; i++)
            Message(
              messageId: 'row-$i',
              conversationId: 'conv-1',
              userId: 'user-1',
              category: i % 500 == 0
                  ? MessageCategory.messagePin
                  : MessageCategory.plainText,
              content: 'content $i',
              status: MessageStatus.read,
              createdAt: now.add(Duration(milliseconds: i)),
              quoteMessageId: i % 200 == 0 ? 'quoted-${i ~/ 200}' : null,
            ),
        ]);
      });
    }
    await db.customStatement('ANALYZE');

    final countPlan = await db
        .customSelect(
          'EXPLAIN QUERY PLAN '
          'SELECT COUNT(message_id) FROM messages '
          'WHERE conversation_id = ? AND quote_message_id = ? '
          "AND quote_message_id IS NOT NULL AND quote_message_id != '' "
          'AND quote_content IS NULL',
          variables: [
            const Variable<String>('conv-1'),
            const Variable<String>('quoted-1'),
          ],
        )
        .get();
    final countDetail = countPlan
        .map((r) => r.read<String>('detail'))
        .join(' | ');
    expect(
      countDetail,
      contains('index_messages_conversation_id_quote_message_id'),
    );

    final updatePlan = await db
        .customSelect(
          'EXPLAIN QUERY PLAN '
          'SELECT DISTINCT message_id FROM messages '
          'WHERE conversation_id = ? AND quote_message_id = ? '
          "AND quote_message_id IS NOT NULL AND quote_message_id != ''",
          variables: [
            const Variable<String>('conv-1'),
            const Variable<String>('quoted-1'),
          ],
        )
        .get();
    final updateDetail = updatePlan
        .map((r) => r.read<String>('detail'))
        .join(' | ');
    expect(
      updateDetail,
      contains('index_messages_conversation_id_quote_message_id'),
    );

    final pinPlan = await db
        .customSelect(
          'EXPLAIN QUERY PLAN '
          'SELECT message_id FROM messages '
          'WHERE conversation_id = ? AND category = ? '
          'AND quote_message_id = ? '
          "AND quote_message_id IS NOT NULL AND quote_message_id != '' "
          'AND content IS NOT NULL',
          variables: const [
            Variable<String>('conv-1'),
            Variable<String>(MessageCategory.messagePin),
            Variable<String>('quoted-1'),
          ],
        )
        .get();
    final pinDetail = pinPlan.map((r) => r.read<String>('detail')).join(' | ');
    expect(pinDetail.toUpperCase(), isNot(contains('SCAN MESSAGES')));
  });
}
