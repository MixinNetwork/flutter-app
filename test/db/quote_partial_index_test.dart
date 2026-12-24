@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;
import 'package:path/path.dart' as p;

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

class _RecordQuoteQueries extends QueryInterceptor {
  final statements = <(String, List<Object?>)>[];

  void _record(String sql, List<Object?> args) {
    final where = sql.indexOf('WHERE');
    if (where >= 0 && sql.contains('quote_message_id', where)) {
      statements.add((sql, args));
    }
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor e,
    String sql,
    List<Object?> args,
  ) {
    _record(sql, args);
    return super.runSelect(e, sql, args);
  }

  @override
  Future<int> runUpdate(QueryExecutor e, String sql, List<Object?> args) {
    _record(sql, args);
    return super.runUpdate(e, sql, args);
  }
}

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
    final dir = Directory.systemTemp.createTempSync('quote_index_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(p.join(dir.path, 'mixin.db'));
    final before = MixinDatabase(NativeDatabase(file));
    for (final sql in [
      'DROP INDEX index_messages_conversation_id_quote_message_id',
      'DROP TRIGGER trigger_messages_delete_clear_chat_cutoff',
      'DROP TABLE clear_chat_operations',
      'DROP TABLE fts_pending_mutations',
      'DROP TABLE tokens_extra',
      'PRAGMA user_version = 29',
    ]) {
      await before.customStatement(sql);
    }
    await before.customStatement(
      'CREATE INDEX index_messages_conversation_id_quote_message_id '
      'ON messages (conversation_id, quote_message_id)',
    );
    await before.close();

    final db = MixinDatabase(NativeDatabase(file));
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

  test('the queries that drift sends use the partial index', () async {
    final recorder = _RecordQuoteQueries();
    final db = MixinDatabase(NativeDatabase.memory().interceptWith(recorder));
    addTearDown(db.close);

    // One big chat with few quotes: a wrong plan reads the whole chat.
    await db.customStatement(
      'WITH RECURSIVE c(x) AS '
      '(SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000) '
      'INSERT INTO messages (message_id, conversation_id, user_id, category, '
      'content, status, created_at, quote_message_id) '
      "SELECT 'm' || x, 'conv-1', 'user-1', "
      "iif(x % 100 = 0, 'MESSAGE_PIN', 'PLAIN_TEXT'), 'content', 'READ', x, "
      "iif(x % 100 = 0, 'quoted-' || (x / 100), NULL) FROM c",
    );
    await db.customStatement('ANALYZE');
    recorder.statements.clear();

    await db.messageDao.countMessageByQuoteId('conv-1', 'quoted-1');
    await db.messageDao.updateQuoteContentByQuoteId('conv-1', 'quoted-1', 'q');
    await db.messageDao.recallMessage(
      'conv-1',
      'quoted-1',
      actorUserId: 'user-1',
      currentUserId: 'user-1',
    );

    final statements = [...recorder.statements];
    expect(statements, hasLength(4));
    for (final (sql, args) in statements) {
      final plan = await db
          .customSelect(
            'EXPLAIN QUERY PLAN $sql',
            variables: [for (final arg in args) Variable<Object>(arg)],
          )
          .map((row) => row.read<String>('detail'))
          .get();
      expect(
        plan.first,
        contains('index_messages_conversation_id_quote_message_id'),
        reason: sql,
      );
    }
  });
}
