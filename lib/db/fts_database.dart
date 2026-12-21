import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

import '../enum/message_category.dart';
import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import '../widgets/message/item/action_card/action_card_data.dart';
import 'converter/millis_date_converter.dart';
import 'mixin_database.dart' show Message;
import 'util/open_database.dart';

part 'fts_database.g.dart';

@DriftDatabase(include: {'moor/fts.drift'})
class FtsDatabase extends _$FtsDatabase {
  new(super.e);

  /// Connect to the database.
  static Future<FtsDatabase> connect(
    String identityNumber, {
    bool fromMainIsolate = false,
  }) async {
    final queryExecutor = await openQueryExecutor(
      identityNumber: identityNumber,
      dbName: 'fts',
      readCount: 4,
      fromMainIsolate: fromMainIsolate,
    );
    return FtsDatabase(queryExecutor);
  }

  @override
  int get schemaVersion => 1;

  Future<List<String>> getAllMessageIds() =>
      (select(messagesMetas)..orderBy([
            (t) =>
                OrderingTerm(expression: t.messageId, mode: OrderingMode.desc),
          ]))
          .map((e) => e.messageId)
          .get();

  /// Insert a message fts content into the database.
  /// return the row id of the inserted message. null if the message is not inserted.
  Future<int?> insertFtsOnly(
    Message message, [
    String? generatedContent,
  ]) async {
    if (message.status == MessageStatus.unknown ||
        message.status == MessageStatus.failed) {
      e('Message ${message.messageId} status is ${message.status}');
      return null;
    }

    String? content;
    if (generatedContent != null) {
      content = generatedContent;
    } else if (message.category.isText || message.category.isPost) {
      content = message.content;
    } else if (message.category.isData) {
      content = message.name;
    } else if (message.category.isContact) {
      content = message.name;
    } else if (message.category == MessageCategory.appCard) {
      final appCard = AppCardData.fromJson(
        jsonDecode(message.content!) as Map<String, dynamic>,
      );
      content = '${appCard.title} ${appCard.description}';
    }

    if (content == null || content.isEmpty) {
      return null;
    }
    final ftsContent = content.joinWhiteSpace();
    return await into(messagesFts).insert(MessagesFt(content: ftsContent));
  }

  Future<void> insertFts(Message message, [String? generatedContent]) async {
    // check if the message is already in the fts table
    final existed = await checkMessageMetaExists(message.messageId).getSingle();
    if (existed) {
      d('Message ${message.messageId} already in metas table');
      return;
    }
    final rowId = await insertFtsOnly(message, generatedContent);
    if (rowId == null) {
      return;
    }
    await into(messagesMetas).insert(
      MessagesMeta(
        docId: rowId,
        messageId: message.messageId,
        conversationId: message.conversationId,
        category: message.category,
        userId: message.userId,
        createdAt: message.createdAt,
      ),
    );
  }

  Future<void> deleteByMessageId(String messageId) =>
      deleteByMessageIds([messageId]);

  Future<void> deleteByMessageIds(List<String> messageIds) async {
    if (messageIds.isEmpty) return;
    final placeholders = List.filled(messageIds.length, '?').join(',');
    final variables = messageIds.map(Variable<String>.new).toList();
    await super.transaction(() async {
      await customUpdate(
        'DELETE FROM messages_fts '
        'WHERE rowid IN ( '
        'SELECT doc_id FROM messages_metas WHERE message_id IN ($placeholders)'
        ' )',
        variables: variables,
        updates: {messagesFts},
      );
      await customUpdate(
        'DELETE FROM messages_metas WHERE message_id IN ($placeholders)',
        variables: variables,
        updates: {messagesMetas},
      );
    });
  }

  Future<void> deleteByConversationId(String conversationId) async {
    final variables = [Variable<String>(conversationId)];
    await super.transaction(() async {
      await customUpdate(
        'DELETE FROM messages_fts '
        'WHERE rowid IN ( '
        'SELECT doc_id FROM messages_metas WHERE conversation_id = ?'
        ' )',
        variables: variables,
        updates: {messagesFts},
      );
      await customUpdate(
        'DELETE FROM messages_metas WHERE conversation_id = ?',
        variables: variables,
        updates: {messagesMetas},
      );
    });
  }

  /// query the fts table.
  /// [anchorMessageId]. only return message after this message.
  /// return messageId list.
  Future<List<String>> fuzzySearchMessage({
    required String query,
    required int limit,
    required List<String> conversationIds,
    String? userId,
    List<String>? categories,
    String? anchorMessageId,
  }) {
    final keywordFts5 = query.trim().escapeFts5();

    final variables = <Variable<Object>>[Variable<String>(keywordFts5)];
    final predicates = <String>[];

    String inClause<T extends Object>(List<T> values) =>
        values.map((_) => '?').join(',');

    if (conversationIds.isNotEmpty) {
      predicates.add('conversation_id IN (${inClause(conversationIds)})');
      variables.addAll(conversationIds.map(Variable<String>.new));
    }
    if (userId != null) {
      predicates.add('user_id = ?');
      variables.add(Variable<String>(userId));
    }
    if (categories != null && categories.isNotEmpty) {
      predicates.add('category IN (${inClause(categories)})');
      variables.addAll(categories.map(Variable<String>.new));
    }

    final where = predicates.isEmpty ? '' : ' AND ${predicates.join(' AND ')}';

    if (anchorMessageId == null) {
      variables.add(Variable<int>(limit));
      return customSelect(
        '''
SELECT message_id
FROM messages_metas
WHERE doc_id IN (SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?)$where
ORDER BY created_at DESC, rowid DESC
LIMIT ?
''',
        variables: variables,
        readsFrom: {messagesMetas, messagesFts},
      ).map((row) => row.read<String>('message_id')).get();
    }

    variables.addAll([Variable<String>(anchorMessageId), Variable<int>(limit)]);
    // One row-value comparison keeps the doc_id index; the equal OR form made
    // SQLite scan all of messages_metas, seconds per page on a large index.
    return customSelect(
      '''
SELECT message_id
FROM messages_metas
WHERE doc_id IN (SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?)$where
  AND (created_at, rowid) <
    (SELECT created_at, rowid FROM messages_metas WHERE message_id = ?)
ORDER BY created_at DESC, rowid DESC
LIMIT ?
''',
      variables: variables,
      readsFrom: {messagesMetas, messagesFts},
    ).map((row) => row.read<String>('message_id')).get();
  }
}
