import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../constants/constants.dart';
import '../enum/message_category.dart';
import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import 'fts_database.dart';
import 'mixin_database.dart';

/// Owns all FTS projection writes and deletions.
///
/// The main `mixin.db` is authoritative. Callers commit main-database changes
/// first, then call this owner. A mutation stays in
/// `mixin.db.fts_pending_mutations` until it is in `fts.db`: a trigger queues
/// each new message, and reconciliation applies what a failure or a quit left.
class FtsMutationOwner {
  new({
    required this.mixinDatabase,
    required this.ftsDatabase,
    Future<void> Function(List<String> messageIds)? deleteExecutor,
    Future<void> Function(Message message, String? generatedContent)?
    insertExecutor,
  }) : _customDelete = deleteExecutor,
       _customInsert = insertExecutor;

  final MixinDatabase mixinDatabase;
  final FtsDatabase ftsDatabase;

  final Future<void> Function(List<String> messageIds)? _customDelete;
  final Future<void> Function(Message message, String? generatedContent)?
  _customInsert;

  Future<void> insertMessage(
    Message message, [
    String? generatedContent,
  ]) async {
    var content = generatedContent;
    try {
      if (content == null && message.category.isTranscript) {
        final dao = mixinDatabase.transcriptMessageDao;
        content = await dao.generateTranscriptMessageFts5Content(
          await dao.transcriptMessageByTranscriptId(message.messageId).get(),
        );
      }
      final executor = _customInsert;
      if (executor != null) {
        await executor(message, content);
      } else {
        await ftsDatabase.insertFts(message, content);
      }
      await _removePending([message.messageId]);
      // A clear or a recall may have removed the index row before the insert
      // above.
      if ((await _live([message.messageId])).isEmpty) {
        await _deleteUnlessLive([message.messageId]);
      }
    } catch (error, stackTrace) {
      e('FtsMutationOwner.insertMessage failed: $error\n$stackTrace');
      await _enqueueInsert(message.messageId, content);
    }
  }

  Future<void> deleteMessageId(String messageId) =>
      deleteMessageIds([messageId]);

  Future<void> deleteMessageIds(Iterable<String> messageIds) async {
    // SQLite limits the variables of one statement.
    for (final ids in messageIds.toSet().slices(kDbDeleteLimit)) {
      await _deleteBatch(ids);
    }
  }

  Future<void> _deleteBatch(List<String> ids) async {
    try {
      final executor = _customDelete;
      if (executor != null) {
        await executor(ids);
      } else {
        await ftsDatabase.deleteByMessageIds(ids);
      }
      await _removePending(ids);
    } catch (error, stackTrace) {
      e('FtsMutationOwner.deleteMessageIds failed: $error\n$stackTrace');
      await _enqueueDeletes(ids);
    }
  }

  /// Deletes the index of those [messageIds] that `mixin.db` does not have. A
  /// message can arrive again after the caller looked, so this looks again.
  Future<void> deleteStale(Iterable<String> messageIds) async {
    try {
      for (final ids in messageIds.slices(kDbDeleteLimit)) {
        await _deleteUnlessLive(ids);
      }
    } catch (error, stackTrace) {
      // The next start or the next search finds the rest again.
      e('FtsMutationOwner.deleteStale failed: $error\n$stackTrace');
    }
  }

  /// Deletes the index and the queue rows of the messages that are not [_live].
  /// The others keep both: their index write may still have to run.
  Future<void> _deleteUnlessLive(List<String> messageIds) async {
    await ftsDatabase.deleteByMessageIds(messageIds, existing: _live);
    final ids = jsonEncode(messageIds);
    await mixinDatabase.customStatement(
      'DELETE FROM fts_pending_mutations '
      'WHERE message_id IN (SELECT value FROM json_each(?)) '
      'AND message_id NOT IN ($_selectLive)',
      [ids, ids],
    );
  }

  /// Queues the index of [messageIds] for [applyQueuedDeletes]. Call it in the
  /// transaction that deletes the messages. One row holds the whole batch: a
  /// row per message makes a clear a third slower.
  Future<void> queueDeletes(List<String> messageIds) =>
      mixinDatabase.customStatement(
        'INSERT INTO fts_pending_mutations '
        '(message_id, operation, generated_content) '
        "VALUES (?, 'delete_batch', ?)",
        [const Uuid().v4(), jsonEncode(messageIds)],
      );

  /// Deletes what [queueDeletes] queued, in a few large transactions: each
  /// commit costs about the same, however many rows it deletes. A batch leaves
  /// the queue only when all of its index is gone.
  Future<void> applyQueuedDeletes() async {
    try {
      final keys = await mixinDatabase
          .customSelect(
            'SELECT message_id FROM fts_pending_mutations '
            "WHERE operation = 'delete_batch'",
          )
          .map((row) => row.read<String>('message_id'))
          .get();
      if (keys.isEmpty) return;
      final keepMetas = await ftsDatabase.isMostOfIndex(
        keys.length * kDbDeleteLimit,
      );
      for (final part in keys.slices(_batchesPerCommit)) {
        await ftsDatabase.deleteBatch(
          await _queuedIds(part),
          keepMetas: keepMetas,
          existing: _live,
        );
        if (!keepMetas) await _removePending(part);
      }
      if (keepMetas) {
        await ftsDatabase.finishLargeDelete();
        for (final part in keys.slices(kDbDeleteLimit)) {
          await _removePending(part);
        }
      }
    } catch (error, stackTrace) {
      // The queue keeps the rest for the next start.
      e('FtsMutationOwner.applyQueuedDeletes failed: $error\n$stackTrace');
    }
  }

  static const _batchesPerCommit = 250;

  Future<List<String>> _queuedIds(List<String> keys) async => [
    for (final row
        in await mixinDatabase
            .customSelect(
              'SELECT generated_content FROM fts_pending_mutations '
              'WHERE message_id IN (${List.filled(keys.length, '?').join(',')})',
              variables: keys.map(Variable<String>.new).toList(),
            )
            .get())
      ...(jsonDecode(row.read<String>('generated_content')) as List)
          .cast<String>(),
  ];

  static const _selectLive =
      'SELECT message_id FROM messages '
      'WHERE message_id IN (SELECT value FROM json_each(?)) '
      "AND category != '${MessageCategory.messageRecall}'";

  /// Which of [messageIds] may have an index: they exist and are not recalled.
  Future<Set<String>> _live(List<String> messageIds) async =>
      (await mixinDatabase
              .customSelect(
                _selectLive,
                variables: [Variable<String>(jsonEncode(messageIds))],
              )
              .map((row) => row.read<String>('message_id'))
              .get())
          .toSet();

  /// The messages decide what to do, and not the queued operation: a message
  /// can arrive again after its delete was queued.
  Future<void> reconcilePendingMutations() async {
    final rows = await mixinDatabase
        .customSelect(
          'SELECT message_id, generated_content '
          "FROM fts_pending_mutations WHERE operation != 'delete_batch'",
        )
        .map(
          (row) => (
            messageId: row.read<String>('message_id'),
            generatedContent: row.readNullable<String>('generated_content'),
          ),
        )
        .get();
    final ids = [for (final row in rows) row.messageId];
    final live = await _live(ids);
    for (final row in rows) {
      if (!live.contains(row.messageId)) continue;
      final message = await mixinDatabase.messageDao.findMessageByMessageId(
        row.messageId,
      );
      if (message == null) continue;
      // A queued delete has no caption.
      await insertMessage(message, row.generatedContent ?? message.caption);
    }

    await deleteStale(ids);
    await applyQueuedDeletes();
  }

  Future<void> _enqueueDeletes(List<String> messageIds) async {
    await mixinDatabase.transaction(() async {
      for (final messageId in messageIds) {
        await mixinDatabase.customStatement(
          'INSERT OR REPLACE INTO fts_pending_mutations '
          '(message_id, operation, generated_content) '
          "VALUES (?, 'delete', NULL)",
          [messageId],
        );
      }
    });
  }

  Future<void> _enqueueInsert(
    String messageId,
    String? generatedContent,
  ) async {
    await mixinDatabase.customStatement(
      'INSERT OR REPLACE INTO fts_pending_mutations '
      '(message_id, operation, generated_content) '
      "VALUES (?, 'insert', ?)",
      [messageId, generatedContent],
    );
  }

  Future<void> _removePending(List<String> messageIds) async {
    final placeholders = List.filled(messageIds.length, '?').join(',');
    await mixinDatabase.customStatement(
      'DELETE FROM fts_pending_mutations WHERE message_id IN ($placeholders)',
      messageIds,
    );
  }
}
