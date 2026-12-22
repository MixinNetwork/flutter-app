import 'dart:math';

import 'package:drift/drift.dart';

import '../constants/constants.dart';
import '../utils/attachment/attachment_util.dart';
import 'database.dart';
import 'database_event_bus.dart';
import 'destructive_operation_lock.dart';

/// Deletes the messages that a chat has when the user asks for it.
///
/// A message that arrives later is never touched. If the app quits or a batch
/// fails, the rest of the old messages stays, and the user can clear again.
class ChatCleaner {
  new(this._database, this._media, {this._batchSize = kDbDeleteLimit});

  final Database _database;
  final AttachmentUtilBase _media;
  final int _batchSize;

  Future<void> run(
    String conversationId, {
    bool deleteConversation = false,
    void Function(int deleted, int total)? onProgress,
  }) => DestructiveOperationLock.runLocked(() async {
    final db = _database.mixinDatabase;
    final total =
        (await db
                .customSelect(
                  'SELECT COUNT(*) AS cnt FROM messages '
                  'WHERE conversation_id = ?',
                  variables: [Variable<String>(conversationId)],
                )
                .getSingle())
            .read<int>('cnt');
    await _begin(conversationId);
    try {
      await _deleteOldMessages(
        conversationId,
        onDeleted: (deleted) => onProgress?.call(min(deleted, total), total),
      );
      if (deleteConversation) {
        await db.conversationDao.deleteEmptyConversation(conversationId);
      }
    } finally {
      DataBaseEventBus.instance
        ..updateMessageMentionsForConversation(conversationId)
        ..updateConversation(conversationId);
      await (db.delete(
        db.clearChatOperations,
      )..where((t) => t.conversationId.equals(conversationId))).go();
    }
  });

  Future<void> _begin(String conversationId) => _database.transaction(() async {
    final db = _database.mixinDatabase;
    await db.customStatement(
      'INSERT OR REPLACE INTO clear_chat_operations '
      '(conversation_id, cutoff_rowid) '
      'VALUES (?, (SELECT IFNULL(MAX(rowid), 0) FROM messages))',
      [conversationId],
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

  Future<void> _deleteOldMessages(
    String conversationId, {
    required void Function(int deleted) onDeleted,
  }) async {
    var deleted = 0;
    while (true) {
      final batch = await _database.mixinDatabase
          .customSelect(
            'SELECT m.message_id, m.category, m.media_url '
            'FROM clear_chat_operations o CROSS JOIN messages m '
            'ON m.conversation_id = o.conversation_id '
            'AND m.rowid <= o.cutoff_rowid WHERE o.conversation_id = ? '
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
      if (batch.isEmpty) return;
      final messageIds = [for (final message in batch) message.messageId];
      // Files go first: a crash then leaves a message without its file, which
      // the next clear deletes, and not a file that nothing names.
      await _media.deleteMediaOfMessages(conversationId, batch);
      await _database.transaction(() => _deleteBatch(messageIds));
      await _database.ftsMutationOwner.deleteMessageIds(messageIds);
      onDeleted(deleted += messageIds.length);
    }
  }

  Future<void> _deleteBatch(List<String> messageIds) async {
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
  }
}
