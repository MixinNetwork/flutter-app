import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:path/path.dart' as p;

import '../enum/message_category.dart';
import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import '../widgets/message/item/action_card/action_card_data.dart';
import 'converter/millis_date_converter.dart';
import 'database_space_reclaimer.dart';
import 'mixin_database.dart' show Message;
import 'search_message_page.dart';
import 'util/open_database.dart';

part 'fts_database.g.dart';

@DriftDatabase(include: {'moor/fts.drift'})
class FtsDatabase extends _$FtsDatabase {
  new(
    super.e, {
    @visibleForTesting VoidCallback? onUpgradeBeforeCreateV2ForTest,
  }) : _upgradeHookForTest = onUpgradeBeforeCreateV2ForTest;

  final VoidCallback? _upgradeHookForTest;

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
  int get schemaVersion => 2;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await customStatement(
        'INSERT OR IGNORE INTO fts_rebuild (id, cursor) VALUES (1, 0)',
      );
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        // Wrap the entire v1->v2 migration in one transaction so a crash
        // midway leaves v1 intact instead of permanently breaking FTS.
        await super.transaction(() async {
          // Rename keeps existing legacy indexes attached without rebuilding them.
          await customStatement(
            'ALTER TABLE messages_fts RENAME TO messages_fts_old',
          );
          await customStatement(
            'ALTER TABLE messages_metas RENAME TO messages_metas_old',
          );
          _upgradeHookForTest?.call();
          await m.createAll();
          await customStatement(
            'INSERT OR REPLACE INTO fts_rebuild (id, cursor) VALUES (1, 0)',
          );
          // Commit user_version inside the same transaction so a crash before
          // Drift's separate version write cannot leave renamed tables at v1.
          await customStatement('PRAGMA user_version = 2');
        });
      }
    },
  );

  /// Returns `true` while the legacy v1 tables still exist (rebuild pending
  /// or in progress). This is the single source of truth for rebuild state.
  Future<bool> hasLegacyTables() async {
    final row = await customSelect(
      "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' "
      "AND name = 'messages_metas_old') AS ok",
    ).getSingle();
    return row.read<bool>('ok');
  }

  /// How much disk space the rest of the rebuild lacks, 0 when it fits. Only
  /// the DB volume counts, because a same-file copy uses no temp dir. Needs
  /// `rows still to copy * 0.6 KB * 1.5 + current WAL`.
  Future<int> missingBytesForRebuild({
    required Directory dbDir,
    FreeBytesProvider freeBytesProvider =
        DatabaseSpaceReclaimer.defaultFreeBytes,
  }) async {
    final countRow = await customSelect(
      'SELECT COUNT(*) AS cnt FROM messages_metas_old '
      'WHERE doc_id > (SELECT cursor FROM fts_rebuild WHERE id = 1)',
    ).getSingle();
    final indexableRows = countRow.read<int>('cnt');
    final walFile = File(p.join(dbDir.path, 'fts.db-wal'));
    final walSize = walFile.existsSync() ? walFile.lengthSync() : 0;
    final required = (indexableRows * 600 * 1.5).ceil() + walSize;

    return max(0, required - await freeBytesProvider(dbDir));
  }

  /// Copies one pure-SQL batch from `messages_metas_old` +
  /// `messages_fts_old_content` into the canonical v2 tables inside a single
  /// `fts.db` writer transaction. Orphans and metas without FTS content are
  /// skipped automatically.
  Future<bool> rebuildBatch({int batchSize = 5000}) => super.transaction<bool>(
    () async {
      if (!await hasLegacyTables()) return false;

      final stateRow = await customSelect(
        'SELECT cursor FROM fts_rebuild WHERE id = 1',
      ).getSingleOrNull();
      if (stateRow == null) return false;
      final cursor = stateRow.read<int>('cursor');

      final hiRow = await customSelect(
        'SELECT MAX(doc_id) AS hi FROM ( '
        'SELECT doc_id FROM messages_metas_old '
        'WHERE doc_id > ? ORDER BY doc_id ASC LIMIT ?)',
        variables: [Variable<int>(cursor), Variable<int>(batchSize)],
      ).getSingle();
      final hi = hiRow.readNullable<int>('hi');
      if (hi == null) {
        await customStatement('DROP TABLE IF EXISTS messages_fts_old');
        await customStatement('DROP TABLE IF EXISTS messages_metas_old');
        return false;
      }

      final missingContent = (await customSelect(
        'SELECT COUNT(*) AS cnt FROM messages_metas_old m '
        'WHERE m.doc_id > ? AND m.doc_id <= ? '
        'AND NOT EXISTS (SELECT 1 FROM messages_fts_old_content c WHERE c.id = m.doc_id)',
        variables: [Variable<int>(cursor), Variable<int>(hi)],
      ).getSingle()).read<int>('cnt');
      if (missingContent > 0) {
        w(
          'fts rebuild skipped $missingContent meta row(s) '
          'without FTS content in ($cursor, $hi]',
        );
      }

      await customStatement(
        'INSERT OR IGNORE INTO messages_metas '
        '(doc_id, message_id, conversation_id, category, user_id, created_at) '
        'SELECT m.doc_id, m.message_id, m.conversation_id, m.category, '
        'm.user_id, m.created_at '
        'FROM messages_metas_old m '
        'WHERE m.doc_id > ? AND m.doc_id <= ? '
        'AND EXISTS (SELECT 1 FROM messages_fts_old_content c WHERE c.id = m.doc_id) '
        'AND NOT EXISTS (SELECT 1 FROM messages_metas_old n WHERE n.doc_id = m.doc_id AND n.rowid > m.rowid)',
        [cursor, hi],
      );
      await customStatement(
        'INSERT OR REPLACE INTO messages_fts (rowid, content) '
        'SELECT m.doc_id, f.c0 '
        'FROM messages_metas_old m '
        'JOIN messages_fts_old_content f ON f.id = m.doc_id '
        'WHERE m.doc_id > ? AND m.doc_id <= ?',
        [cursor, hi],
      );
      await customStatement('UPDATE fts_rebuild SET cursor = ? WHERE id = 1', [
        hi,
      ]);
      return true;
    },
  );

  /// Runs the same-file SQL rebuild until completion, checkpointing WAL
  /// periodically. Returns `false` if skipped due to insufficient disk or if
  /// no legacy rebuild is pending. A call during a rebuild joins it.
  Future<bool> rebuildAll({
    required Directory dbDir,
    int batchSize = 5000,
    int checkpointEveryBatches = 10,
    FreeBytesProvider freeBytesProvider =
        DatabaseSpaceReclaimer.defaultFreeBytes,
  }) => _rebuild ??= _rebuildAll(
    dbDir: dbDir,
    batchSize: batchSize,
    checkpointEveryBatches: checkpointEveryBatches,
    freeBytesProvider: freeBytesProvider,
  ).whenComplete(() => _rebuild = null);

  Future<bool>? _rebuild;

  Future<bool> _rebuildAll({
    required Directory dbDir,
    required int batchSize,
    required int checkpointEveryBatches,
    required FreeBytesProvider freeBytesProvider,
  }) async {
    if (!await hasLegacyTables()) return false;
    final missing = await missingBytesForRebuild(
      dbDir: dbDir,
      freeBytesProvider: freeBytesProvider,
    );
    if (missing > 0) {
      w('skip FTS v2 rebuild: missing $missing bytes of disk space');
      return false;
    }
    var batches = 0;
    while (await rebuildBatch(batchSize: batchSize)) {
      batches++;
      if (batches % checkpointEveryBatches == 0) {
        await customSelect('PRAGMA wal_checkpoint(PASSIVE)').get();
      }
    }
    await customSelect('PRAGMA wal_checkpoint(PASSIVE)').get();
    return true;
  }

  String? extractFtsContent(Message message, [String? generatedContent]) {
    // Its queued caption is of the time before the recall.
    if (message.category == MessageCategory.messageRecall) return null;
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
    } else if (message.category.isData || message.category.isContact) {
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
    return content.joinWhiteSpace();
  }

  Future<void> insertFts(Message message, [String? generatedContent]) async {
    final ftsContent = extractFtsContent(message, generatedContent);
    if (ftsContent == null) return;

    await super.transaction(() async {
      final hasLegacy = await hasLegacyTables();
      if (hasLegacy) {
        // Check existence on LEGACY metas while legacy exists so we never
        // double-insert a row that is in legacy but not yet copied to v2.
        final existsLegacy = await customSelect(
          'SELECT EXISTS(SELECT 1 FROM messages_metas_old WHERE message_id = ?) AS ok',
          variables: [Variable<String>(message.messageId)],
        ).getSingle();
        if (existsLegacy.read<bool>('ok')) {
          d('Message ${message.messageId} already in legacy metas table');
          return;
        }
        await customStatement(
          'INSERT INTO messages_fts_old (content) VALUES (?)',
          [ftsContent],
        );
        final docId = (await customSelect(
          'SELECT last_insert_rowid() AS id',
        ).getSingle()).read<int>('id');
        await customStatement(
          'INSERT INTO messages_metas_old '
          '(doc_id, message_id, conversation_id, category, user_id, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [
            docId,
            message.messageId,
            message.conversationId,
            message.category,
            message.userId,
            message.createdAt.millisecondsSinceEpoch,
          ],
        );
        // Replace any stale v2 meta at this reused doc_id.
        await customStatement(
          'INSERT OR REPLACE INTO messages_metas '
          '(doc_id, message_id, conversation_id, category, user_id, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [
            docId,
            message.messageId,
            message.conversationId,
            message.category,
            message.userId,
            message.createdAt.millisecondsSinceEpoch,
          ],
        );
        await customStatement(
          'INSERT OR REPLACE INTO messages_fts (rowid, content) VALUES (?, ?)',
          [docId, ftsContent],
        );
        return;
      }

      // A clear deletes the text first and the meta later.
      await customStatement(
        'DELETE FROM messages_metas WHERE message_id = ? '
        'AND doc_id NOT IN (SELECT id FROM messages_fts_docsize)',
        [message.messageId],
      );
      await customStatement(
        'INSERT OR IGNORE INTO messages_metas '
        '(message_id, conversation_id, category, user_id, created_at) '
        'VALUES (?, ?, ?, ?, ?)',
        [
          message.messageId,
          message.conversationId,
          message.category,
          message.userId,
          message.createdAt.millisecondsSinceEpoch,
        ],
      );
      final changed = await customSelect('SELECT changes() AS c').getSingle();
      if (changed.read<int>('c') != 1) return;
      final docId = (await customSelect(
        'SELECT last_insert_rowid() AS id',
      ).getSingle()).read<int>('id');
      await customStatement(
        'INSERT INTO messages_fts (rowid, content) VALUES (?, ?)',
        [docId, ftsContent],
      );
    });
  }

  Future<void> deleteByMessageId(String messageId) =>
      deleteByMessageIds([messageId]);

  /// [existing] is as in [deleteBatch]. Without it, all are deleted.
  Future<void> deleteByMessageIds(
    List<String> messageIds, {
    Future<Set<String>> Function(List<String> messageIds)? existing,
  }) async {
    if (messageIds.isEmpty) return;
    await super.transaction(() async {
      final kept = await existing?.call(messageIds) ?? const <String>{};
      final ids = messageIds.where((id) => !kept.contains(id)).toList();
      if (ids.isEmpty) return;
      final placeholders = List.filled(ids.length, '?').join(',');
      final variables = ids.map(Variable<String>.new).toList();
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
      if (await hasLegacyTables()) {
        await customStatement(
          'DELETE FROM messages_fts_old '
          'WHERE rowid IN ( '
          'SELECT doc_id FROM messages_metas_old WHERE message_id IN ($placeholders)'
          ' )',
          ids,
        );
        await customStatement(
          'DELETE FROM messages_metas_old WHERE message_id IN ($placeholders)',
          ids,
        );
      }
    });
  }

  /// Deletes the index of many messages in one transaction. [existing] tells
  /// which of them keep their index; it runs inside the write lock, so a
  /// message that arrives after it is indexed after this delete.
  ///
  /// [keepMetas] is for most of the index; [finishLargeDelete] must follow.
  /// Until then FTS5 does not merge because of deletes: it would write the
  /// whole index again after each 10%.
  ///
  /// The text in `messages_fts_old` stays until the rebuild drops the table:
  /// search and rebuild reach it only through the metas.
  Future<void> deleteBatch(
    List<String> messageIds, {
    required bool keepMetas,
    required Future<Set<String>> Function(List<String> messageIds) existing,
  }) => super.transaction(() async {
    final kept = await existing(messageIds);
    final ids = jsonEncode([
      for (final id in messageIds)
        if (!kept.contains(id)) id,
    ]);
    // The setting stays in the file. Each batch sets it, so the rest of the
    // queue also repairs it after a quit.
    await _setDeleteMerge(keepMetas ? 0 : _defaultDeleteMerge);
    const deleted = 'message_id IN (SELECT value FROM json_each(?))';
    await customStatement(
      'DELETE FROM messages_fts WHERE rowid IN '
      '(SELECT doc_id FROM messages_metas WHERE $deleted)',
      [ids],
    );
    if (!keepMetas) {
      await customStatement('DELETE FROM messages_metas WHERE $deleted', [ids]);
    }
    if (await hasLegacyTables()) {
      await customStatement('DELETE FROM messages_metas_old WHERE $deleted', [
        ids,
      ]);
    }
  });

  /// Whether [count] is so much of the index that [finishLargeDelete] is
  /// faster than a delete of each meta.
  Future<bool> isMostOfIndex(int count) async {
    final row = await customSelect('SELECT COUNT(*) AS cnt FROM messages_metas')
        .getSingle();
    return count > row.read<int>('cnt') / 2;
  }

  static const _defaultDeleteMerge = 10;

  Future<void> _setDeleteMerge(int percent) => customStatement(
    'INSERT INTO messages_fts (messages_fts, rank) '
    "VALUES ('deletemerge', $percent)",
  );

  /// Deletes the metas without text, and merges the text in short
  /// transactions, so that new messages reach the index in between.
  Future<void> finishLargeDelete() async {
    await _deleteMetasWithoutText();
    // A negative number starts a merge of the whole index, the others go on.
    var pages = -_mergePages;
    while (await _merge(pages)) {
      pages = _mergePages;
    }
    await _setDeleteMerge(_defaultDeleteMerge);
  }

  static const _mergePages = 1000;

  /// Returns whether there is more to merge: FTS5 then changes two rows or more.
  Future<bool> _merge(int pages) => super.transaction(() async {
    Future<int> changes() async => (await customSelect(
      'SELECT total_changes() AS c',
    ).getSingle()).read<int>('c');
    final before = await changes();
    await customStatement(
      'INSERT INTO messages_fts (messages_fts, rank) '
      "VALUES ('merge', $pages)",
    );
    return await changes() - before >= 2;
  });

  /// Copies the other metas and empties the table. A `DELETE` without `WHERE`
  /// frees whole pages, and not each row in the table and its four indexes.
  Future<void> _deleteMetasWithoutText() => super.transaction(() async {
    for (final sql in [
      '''
CREATE TEMP TABLE kept_metas AS SELECT * FROM messages_metas
WHERE doc_id IN (SELECT id FROM messages_fts_docsize)''',
      'DELETE FROM messages_metas',
      'INSERT INTO messages_metas SELECT * FROM kept_metas',
      'DROP TABLE kept_metas',
    ]) {
      await customStatement(sql);
    }
  });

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
      if (await hasLegacyTables()) {
        await customStatement(
          'DELETE FROM messages_fts_old '
          'WHERE rowid IN ( '
          'SELECT doc_id FROM messages_metas_old WHERE conversation_id = ?'
          ' )',
          [conversationId],
        );
        await customStatement(
          'DELETE FROM messages_metas_old WHERE conversation_id = ?',
          [conversationId],
        );
      }
    });
  }

  Future<FtsSearchPage> _querySearchPage({
    required String ftsTable,
    required String metasTable,
    required String query,
    required int limit,
    required List<String> conversationIds,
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
FROM $metasTable
WHERE doc_id IN (SELECT rowid FROM $ftsTable WHERE $ftsTable MATCH ?)$where$cursorClause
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
          ),
        )
        .toList();
    return FtsSearchPage(rows: candidates, exhausted: !hasMoreRaw);
  }

  /// Returns a raw candidate page ordered by `(created_at DESC, message_id DESC)`.
  /// Reads legacy tables while rebuild is in progress, retrying once on v2 if
  /// the finalization drop races the query.
  Future<FtsSearchPage> fuzzySearchPage({
    required String query,
    required int limit,
    required List<String> conversationIds,
    String? userId,
    List<String>? categories,
    SearchCursorKey? cursor,
  }) async {
    final useLegacy = await hasLegacyTables();
    if (useLegacy) {
      try {
        return await _querySearchPage(
          ftsTable: 'messages_fts_old',
          metasTable: 'messages_metas_old',
          query: query,
          limit: limit,
          conversationIds: conversationIds,
          userId: userId,
          categories: categories,
          cursor: cursor,
        );
      } catch (error) {
        if (!error.toString().contains('no such table')) rethrow;
      }
    }
    return await _querySearchPage(
      ftsTable: 'messages_fts',
      metasTable: 'messages_metas',
      query: query,
      limit: limit,
      conversationIds: conversationIds,
      userId: userId,
      categories: categories,
      cursor: cursor,
    );
  }
}
