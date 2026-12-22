import 'dart:math';

import 'package:drift/drift.dart';

import '../constants/constants.dart';
import '../utils/attachment/attachment_util.dart';
import 'database.dart';
import 'database_event_bus.dart';
import 'destructive_operation_lock.dart';

/// Owns "clear chat" and "delete chat" from the request to the last file.
///
/// The row in `clear_chat_operations` makes a request durable: it exists until
/// the transaction that deletes the last message, so [resume] can finish the
/// whole operation after a crash.
class ChatCleaner {
  new(this._database, this._media, {this._batchSize = kDbDeleteLimit});

  final Database _database;
  final AttachmentUtilBase _media;
  final int _batchSize;

  // Message ids are random, so each batch changes pages all over the indexes.
  // At SQLite's default every commit would write those pages to the file again.
  static const _defaultCheckpointPages = 1000;
  static const _checkpointPages = 20000;

  static const _doomedMessages =
      'FROM clear_chat_operations o CROSS JOIN messages m '
      'ON m.conversation_id = o.conversation_id '
      'AND (o.delete_conversation OR m.rowid <= o.cutoff_rowid) '
      'WHERE o.conversation_id = ?';

  Future<void> run(
    String conversationId, {
    bool deleteConversation = false,
    void Function(int deleted, int total)? onProgress,
  }) => DestructiveOperationLock.runLocked(() async {
    final total =
        (await _database.mixinDatabase
                .customSelect(
                  'SELECT COUNT(*) AS cnt FROM messages '
                  'WHERE conversation_id = ?',
                  variables: [Variable<String>(conversationId)],
                )
                .getSingle())
            .read<int>('cnt');
    await _begin(conversationId, deleteConversation: deleteConversation);
    await _finish(
      conversationId,
      onDeleted: (deleted) => onProgress?.call(min(deleted, total), total),
    );
    onProgress?.call(total, total);
  });

  /// Finishes the operations that an earlier session left behind.
  Future<void> resume() async {
    final conversationIds = await _database.messageDao
        .getActiveClearConversationIds();
    for (final conversationId in conversationIds) {
      await DestructiveOperationLock.runLocked(() => _finish(conversationId));
    }
  }

  Future<void> _begin(
    String conversationId, {
    required bool deleteConversation,
  }) => _database.transaction(() async {
    final db = _database.mixinDatabase;
    await db.customStatement(
      'INSERT OR REPLACE INTO clear_chat_operations '
      '(conversation_id, cutoff_rowid, delete_conversation) '
      'VALUES (?, (SELECT IFNULL(MAX(rowid), 0) FROM messages), ?)',
      [conversationId, if (deleteConversation) 1 else 0],
    );
    await db.pinMessageDao.deleteByConversationId(conversationId);
    // Expired messages leave their mention behind, so batches cannot find
    // every mention. The newest one stays: the worker writes a mention just
    // before its message.
    await db.customStatement(
      'DELETE FROM message_mentions WHERE conversation_id = ? '
      'AND rowid < (SELECT MAX(rowid) FROM message_mentions)',
      [conversationId],
    );
  });

  Future<void> _finish(
    String conversationId, {
    void Function(int deleted)? onDeleted,
  }) async {
    final db = _database.mixinDatabase;
    final operation = await (db.select(
      db.clearChatOperations,
    )..where((t) => t.conversationId.equals(conversationId))).getSingleOrNull();
    if (operation == null) return;

    await _setCheckpointPages(_checkpointPages);
    try {
      await _deleteAll(
        conversationId,
        deleteConversation: operation.deleteConversation,
        onDeleted: onDeleted,
      );
    } finally {
      await _setCheckpointPages(_defaultCheckpointPages);
    }
    DataBaseEventBus.instance
      ..updateMessageMentionsForConversation(conversationId)
      ..updateConversation(conversationId);
  }

  Future<void> _setCheckpointPages(int pages) async {
    for (final db in [_database.mixinDatabase, _database.ftsDatabase]) {
      await db.customStatement('PRAGMA wal_autocheckpoint = $pages');
    }
  }

  Future<void> _deleteAll(
    String conversationId, {
    required bool deleteConversation,
    void Function(int deleted)? onDeleted,
  }) async {
    final db = _database.mixinDatabase;
    var deleted = 0;
    while (true) {
      final batch = await db
          .customSelect(
            'SELECT m.message_id, m.category, m.media_url $_doomedMessages '
            // Neighbours in time are neighbours on disk; the index gives this
            // order without a sort.
            'ORDER BY m.created_at LIMIT ?',
            variables: [
              Variable<String>(conversationId),
              Variable<int>(_batchSize),
            ],
          )
          .map(
            (row) => (
              messageId: row.read<String>('message_id'),
              category: row.read<String>('category'),
              mediaUrl: row.readNullable<String>('media_url'),
            ),
          )
          .get();
      final messageIds = [for (final message in batch) message.messageId];

      // Files go first: the operation row still names their messages, so a
      // crash here cannot leave a file that nothing refers to.
      await _media.deleteMediaOfMessages(conversationId, batch);
      if (deleteConversation) {
        await _media.deleteMediaOfConversation(conversationId);
      }

      final done = await _database.transaction(
        () => _deleteBatch(
          conversationId,
          messageIds,
          deleteConversation: deleteConversation,
        ),
      );
      await _database.ftsMutationOwner.deleteMessageIds(messageIds);
      if (done) break;
      onDeleted?.call(deleted += messageIds.length);
    }
  }

  /// Returns true when it also closed the operation.
  Future<bool> _deleteBatch(
    String conversationId,
    List<String> messageIds, {
    required bool deleteConversation,
  }) async {
    final db = _database.mixinDatabase;
    final placeholders = List.filled(messageIds.length, '?').join(',');
    await db.customStatement(
      'INSERT OR REPLACE INTO fts_pending_mutations (message_id, operation) '
      "SELECT message_id, 'delete' FROM messages "
      'WHERE message_id IN ($placeholders)',
      messageIds,
    );
    for (final table in ['message_mentions', 'messages']) {
      await db.customStatement(
        'DELETE FROM $table WHERE message_id IN ($placeholders)',
        messageIds,
      );
    }

    final remaining = await db
        .customSelect(
          'SELECT 1 $_doomedMessages LIMIT 1',
          variables: [Variable<String>(conversationId)],
        )
        .get();
    if (remaining.isNotEmpty) return false;

    await (db.delete(
      db.clearChatOperations,
    )..where((t) => t.conversationId.equals(conversationId))).go();
    if (deleteConversation) {
      await db.pinMessageDao.deleteByConversationId(conversationId);
      await db.messageMentionDao.clearMessageMentionByConversationId(
        conversationId,
      );
      await db.conversationDao.deleteConversation(conversationId);
    }
    return true;
  }
}
