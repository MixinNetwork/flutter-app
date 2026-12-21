import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

import '../enum/message_category.dart';
import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import '../widgets/message/item/action_card/action_card_data.dart';
import 'converter/millis_date_converter.dart';
import 'mixin_database.dart' show Message;
import 'search_message_page.dart';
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

  @override
  MigrationStrategy get migration => MigrationStrategy(
    beforeOpen: (details) async {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS messages_metas_created_at_message_id '
        'ON messages_metas (created_at DESC, message_id DESC)',
      );
    },
  );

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

  /// Returns a raw candidate page ordered by `(created_at DESC, message_id DESC)`.
  Future<FtsSearchPage> fuzzySearchPage({
    required String query,
    required int limit,
    required List<String> conversationIds,
    required bool isFromNew,
    String? userId,
    List<String>? categories,
    SearchCursorKey? cursor,
  }) async {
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
    final cursorClause = cursor == null
        ? ''
        : ' AND (created_at, message_id) < (?, ?)';
    if (cursor != null) {
      variables.addAll([
        Variable<int>(cursor.createdAtMillis),
        Variable<String>(cursor.messageId),
      ]);
    }
    variables.add(Variable<int>(limit + 1));

    final rawRows = await customSelect(
      '''
SELECT message_id, created_at
FROM messages_metas
WHERE doc_id IN (SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?)$where$cursorClause
ORDER BY created_at DESC, message_id DESC
LIMIT ?
''',
      variables: variables,
      readsFrom: {messagesMetas, messagesFts},
    ).get();

    final hasMoreRaw = rawRows.length > limit;
    final pageRows = hasMoreRaw ? rawRows.sublist(0, limit) : rawRows;
    final candidates = pageRows
        .map(
          (row) => FtsSearchCandidate(
            messageId: row.read<String>('message_id'),
            createdAtMillis: row.read<int>('created_at'),
            isFromNew: isFromNew,
          ),
        )
        .toList();
    return FtsSearchPage(
      rows: candidates,
      exhausted: !hasMoreRaw,
      lastKey: candidates.isEmpty ? cursor : candidates.last.key,
    );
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
  }) async {
    SearchCursorKey? cursor;
    if (anchorMessageId != null) {
      final anchorRow = await customSelect(
        'SELECT created_at, message_id FROM messages_metas WHERE message_id = ?',
        variables: [Variable<String>(anchorMessageId)],
        readsFrom: {messagesMetas},
      ).getSingleOrNull();
      if (anchorRow != null) {
        cursor = SearchCursorKey(
          createdAtMillis: anchorRow.read<int>('created_at'),
          messageId: anchorRow.read<String>('message_id'),
        );
      }
    }
    final page = await fuzzySearchPage(
      query: query,
      limit: limit,
      conversationIds: conversationIds,
      isFromNew: true,
      userId: userId,
      categories: categories,
      cursor: cursor,
    );
    return page.rows.map((e) => e.messageId).toList();
  }
}
