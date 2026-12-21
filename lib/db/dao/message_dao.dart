import 'dart:async';

import 'package:drift/drift.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:rxdart/rxdart.dart';

import '../../constants/constants.dart';
import '../../enum/media_status.dart';
import '../../enum/message_category.dart';
import '../../utils/extension/extension.dart';
import '../../utils/logger.dart';
import '../database_event_bus.dart';
import '../destructive_operation_lock.dart';
import '../event.dart';
import '../mixin_database.dart';
import '../search_message_page.dart';
import '../util/util.dart';

part 'message_dao.g.dart';

class MessageOrderInfo {
  new({required this.rowId, required this.createdAt});

  final int rowId;
  final int createdAt;
}

@DriftAccessor(include: {'../moor/dao/message.drift'})
class MessageDao extends DatabaseAccessor<MixinDatabase>
    with _$MessageDaoMixin {
  new(super.db);

  final Map<String, _PendingConversationProjection> _pendingProjections = {};
  Timer? _projectionTimer;

  Stream<List<MessageItem>> watchInsertOrReplaceMessageStream(
    String conversationId,
  ) =>
      Rx.merge([
            DataBaseEventBus.instance.insertOrReplaceMessageIdsStream,
            DataBaseEventBus.instance.updateMessageMentionStream,
            DataBaseEventBus.instance.updatePinMessageStream,
          ])
          .map(
            (event) => event.where(
              (element) => element.conversationId == conversationId,
            ),
          )
          .where((event) => event.isNotEmpty)
          .asyncBufferMap((event) async {
            final miniMessageItems = event
                .reduce((value, element) => [...value, ...element])
                .toList();
            final messages = <MessageItem>[];
            final chunked = miniMessageItems.slices(kMarkLimit);
            for (final miniMessageItems in chunked) {
              messages.addAll(
                await _baseMessageItems(
                  (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
                      message.messageId.isIn(
                        miniMessageItems.map((e) => e.messageId),
                      ),
                  (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
                      Limit(miniMessageItems.length, 0),
                ).get(),
              );
            }
            return messages;
          });

  Selectable<MessageItem> _baseMessageItems(
    Expression<bool> Function(
      Messages message,
      Users sender,
      Users participant,
      Snapshots snapshot,
      SafeSnapshots safeSnapshot,
      Assets asset,
      Tokens token,
      Chains chain,
      Stickers sticker,
      Hyperlinks hyperlink,
      Users sharedUser,
      Conversations conversation,
      MessageMentions messageMention,
      PinMessages pinMessage,
      ExpiredMessages em,
    )
    where,
    Limit Function(
      Messages message,
      Users sender,
      Users participant,
      Snapshots snapshot,
      SafeSnapshots safeSnapshot,
      Assets asset,
      Tokens token,
      Chains chain,
      Stickers sticker,
      Hyperlinks hyperlink,
      Users sharedUser,
      Conversations conversation,
      MessageMentions messageMention,
      PinMessages pinMessage,
      ExpiredMessages em,
    )
    limit, {
    OrderBy Function(
      Messages message,
      Users sender,
      Users participant,
      Snapshots snapshot,
      SafeSnapshots safeSnapshot,
      Assets asset,
      Tokens token,
      Stickers sticker,
      Hyperlinks hyperlink,
      Users sharedUser,
      Conversations conversation,
      MessageMentions messageMention,
      PinMessages pinMessage,
      ExpiredMessages em,
    )?
    order,
  }) => db.baseMessageItems(
    where,
    (
      message,
      sender,
      participant,
      snapshot,
      ss,
      asset,
      t,
      _,
      sticker,
      hyperlink,
      sharedUser,
      conversation,
      messageMention,
      pinMessage,
      em,
    ) =>
        order?.call(
          message,
          sender,
          participant,
          snapshot,
          ss,
          asset,
          t,
          sticker,
          hyperlink,
          sharedUser,
          conversation,
          messageMention,
          pinMessage,
          em,
        ) ??
        OrderBy([
          OrderingTerm.desc(message.createdAt),
          OrderingTerm.desc(message.rowId),
        ]),
    limit,
  );

  Future<T> _sendInsertOrReplaceEventWithFuture<T>(
    List<String> messageIds,
    Future<T> future,
  ) async {
    final result = await future;
    // If future is update or delete, return the number of rows updated.
    if (result is int && result <= 0) return result;
    final miniMessage = await miniMessageByIds(messageIds).get();
    DataBaseEventBus.instance.insertOrReplaceMessages(miniMessage);
    miniMessage
        .map((message) => message.conversationId)
        .toSet()
        .forEach(DataBaseEventBus.instance.updateConversation);
    return result;
  }

  void _scheduleConversationProjection(
    Message message,
    String currentUserId, {
    bool cleanDraft = true,
  }) {
    _pendingProjections.update(
      message.conversationId,
      (pending) => pending.merge(
        hasIncoming: message.userId != currentUserId,
        cleanDraft: cleanDraft && message.userId == currentUserId,
      ),
      ifAbsent: () => _PendingConversationProjection(
        currentUserId: currentUserId,
        hasIncoming: message.userId != currentUserId,
        cleanDraft: cleanDraft && message.userId == currentUserId,
      ),
    );
    _projectionTimer ??= Timer(Duration.zero, _flushConversationProjections);
  }

  Future<void> _flushConversationProjections() async {
    _projectionTimer = null;
    final pending = Map.of(_pendingProjections);
    _pendingProjections.clear();
    try {
      await Future.wait([
        for (final entry in pending.entries)
          _updateConversationProjection(entry.key, entry.value),
      ]);
    } catch (error, stackTrace) {
      e('conversation projection failed: $error $stackTrace');
    }
    if (_pendingProjections.isNotEmpty) {
      _projectionTimer = Timer(Duration.zero, _flushConversationProjections);
    }
  }

  Future<void> _updateConversationProjection(
    String conversationId,
    _PendingConversationProjection pending,
  ) async {
    final messages = db.messages;
    final latest =
        await (selectOnly(messages)
              ..addColumns([messages.messageId, messages.createdAt])
              ..where(messages.conversationId.equals(conversationId))
              ..orderBy([
                OrderingTerm.desc(messages.createdAt),
                OrderingTerm.desc(messages.rowId),
              ])
              ..limit(1))
            .map(
              (row) => (
                messageId: row.read(messages.messageId)!,
                createdAt: messages.createdAt.converter.fromSql(
                  row.read(messages.createdAt),
                ),
              ),
            )
            .getSingleOrNull();
    if (latest == null) {
      e(
        'failed to update conversation last message, latest message is null $conversationId',
      );
      return;
    }

    if (!pending.hasIncoming) {
      await db.conversationDao.updateLastSentMessage(
        conversationId,
        latest.messageId,
        latest.createdAt,
        cleanDraft: pending.cleanDraft,
      );
      return;
    }
    if (pending.cleanDraft) {
      await (db.update(db.conversations)
            ..where((row) => row.conversationId.equals(conversationId)))
          .write(const ConversationsCompanion(draft: Value('')));
    }
    await db.conversationDao.updateUnseenMessageCountAndLastMessageId(
      conversationId,
      pending.currentUserId,
      latest.messageId,
      latest.createdAt,
    );
  }

  Future<int> insert(
    Message message,
    String currentUserId, {
    bool? silent = false,
    int expireIn = 0,
    bool cleanDraft = true,
  }) async {
    final normalizedMessage = message.quoteMessageId == ''
        ? message.copyWith(quoteMessageId: const Value(null))
        : message;
    final futures = <Future>[
      into(db.messages).insertOnConflictUpdate(normalizedMessage),
      if (expireIn > 0)
        db.expiredMessageDao.insert(
          messageId: normalizedMessage.messageId,
          expireIn: expireIn,
        ),
    ];
    final result = (await Future.wait(futures)).first as int;

    _scheduleConversationProjection(
      normalizedMessage,
      currentUserId,
      cleanDraft: cleanDraft,
    );

    DataBaseEventBus.instance.insertOrReplaceMessages([
      MiniMessageItem(
        messageId: normalizedMessage.messageId,
        conversationId: normalizedMessage.conversationId,
      ),
    ]);
    if (!(silent ?? false)) {
      DataBaseEventBus.instance.notificationMessage(
        MiniNotificationMessage(
          messageId: normalizedMessage.messageId,
          conversationId: normalizedMessage.conversationId,
          senderId: normalizedMessage.userId,
          type: normalizedMessage.category,
          createdAt: normalizedMessage.createdAt,
        ),
      );
    }

    return result;
  }

  Future<void> deleteMessage(String conversationId, String messageId) async {
    Future<void> updateConversationLastMessageId() async {
      final messages = db.messages;
      final lastTwo =
          await (selectOnly(messages)
                ..addColumns([messages.messageId, messages.createdAt])
                ..where(messages.conversationId.equals(conversationId))
                ..limit(2)
                ..orderBy([OrderingTerm.desc(messages.createdAt)]))
              .map(
                (row) => (
                  row.read(messages.messageId),
                  messages.createdAt.converter.fromSql(
                    row.read(messages.createdAt),
                  ),
                ),
              )
              .get();

      if (lastTwo.isEmpty) return;
      if (lastTwo.firstOrNull?.$1 != messageId) return;

      final newLast = lastTwo.lastOrNull;

      await (update(db.conversations)
            ..where((tbl) => tbl.conversationId.equals(conversationId)))
          .write(
            ConversationsCompanion(
              lastMessageId: Value(newLast?.$1),
              lastMessageCreatedAt: Value(newLast?.$2),
            ),
          )
          .then((value) {
            if (value > 0) {
              DataBaseEventBus.instance.updateConversation(conversationId);
            }

            return value;
          });
    }

    await updateConversationLastMessageId();

    await db.transaction(() async {
      await Future.wait([
        (delete(
          db.messages,
        )..where((tbl) => tbl.messageId.equals(messageId))).go(),
        (delete(
          db.transcriptMessages,
        )..where((tbl) => tbl.transcriptId.equals(messageId))).go(),
        _recallPinMessage(conversationId, messageId),
        db.pinMessageDao.deleteByIds([messageId]),
        db.expiredMessageDao.deleteByMessageId(messageId),
      ]);
    });
    DataBaseEventBus.instance.deleteMessage(messageId);
    DataBaseEventBus.instance.updatePinMessage([
      MiniMessageItem(conversationId: conversationId, messageId: messageId),
    ]);

    DataBaseEventBus.instance.updateTranscriptMessage([
      MiniTranscriptMessage(transcriptId: messageId),
    ]);
  }

  Future<Set<String>> getActiveClearConversationIds() async {
    final rows = await db
        .customSelect('SELECT conversation_id FROM clear_chat_operations')
        .get();
    return rows.map((row) => row.read<String>('conversation_id')).toSet();
  }

  /// Resumes any interrupted clear operations recorded in
  /// `clear_chat_operations`.
  Future<void> resumeActiveClears({
    Future<void> Function(List<String> messageIds)? onBatchDeleted,
    int batchSize = kDbDeleteLimit,
  }) async {
    final activeIds = await getActiveClearConversationIds();
    for (final conversationId in activeIds) {
      await deleteMessagesByConversationId(
        conversationId,
        onBatchDeleted: onBatchDeleted,
        batchSize: batchSize,
      );
    }
  }

  Future<void> deleteMessagesByConversationId(
    String conversationId, {
    void Function(int deleted, int total)? onProgress,
    Future<void> Function(List<String> messageIds)? onBatchDeleted,
    int batchSize = kDbDeleteLimit,
  }) => DestructiveOperationLock.runLocked(() async {
    await db.pinMessageDao.deleteByConversationId(conversationId);

    final op = await db.transaction<({int cutoff, int total, int next})?>(
      () async {
        final existing = await db
            .customSelect(
              'SELECT cutoff_rowid, total_count, next_rowid '
              'FROM clear_chat_operations WHERE conversation_id = ?',
              variables: [Variable<String>(conversationId)],
            )
            .getSingleOrNull();
        if (existing != null) {
          return (
            cutoff: existing.read<int>('cutoff_rowid'),
            total: existing.read<int>('total_count'),
            next: existing.read<int>('next_rowid'),
          );
        }

        final bounds = await db
            .customSelect(
              'SELECT MIN(rowid) AS min_id, MAX(rowid) AS max_id, '
              'COUNT(*) AS cnt FROM messages WHERE conversation_id = ?',
              variables: [Variable<String>(conversationId)],
            )
            .getSingle();
        final total = bounds.read<int>('cnt');
        if (total == 0) return null;

        final minRowid = bounds.read<int>('min_id');
        final cutoffRowid = bounds.read<int>('max_id');
        await db.customStatement(
          'INSERT INTO clear_chat_operations '
          '(conversation_id, cutoff_rowid, total_count, next_rowid) '
          'VALUES (?, ?, ?, ?)',
          [conversationId, cutoffRowid, total, minRowid],
        );
        return (cutoff: cutoffRowid, total: total, next: minRowid);
      },
    );

    if (op == null) {
      DataBaseEventBus.instance.updateConversation(conversationId);
      return;
    }

    var nextRowid = op.next;
    final cutoffRowid = op.cutoff;
    final total = op.total;

    // Delete ascending batches in [nextRowid, cutoffRowid), keeping the cutoff
    // row in place so SQLite keeps MAX(rowid) >= cutoffRowid for new inserts.
    while (true) {
      final batch = await db
          .transaction<({List<String> ids, int next, int deleted})>(() async {
            final rows = await db
                .customSelect(
                  'SELECT rowid, message_id FROM messages '
                  'WHERE conversation_id = ?1 '
                  '  AND rowid >= ?2 '
                  '  AND rowid < ?3 '
                  'ORDER BY rowid ASC '
                  'LIMIT ?4',
                  variables: [
                    Variable<String>(conversationId),
                    Variable<int>(nextRowid),
                    Variable<int>(cutoffRowid),
                    Variable<int>(batchSize),
                  ],
                )
                .get();
            if (rows.isEmpty) {
              return (ids: const <String>[], next: nextRowid, deleted: 0);
            }

            final ids = rows
                .map((row) => row.read<String>('message_id'))
                .toList();
            final lastRowid = rows.last.read<int>('rowid');
            final newNextRowid = lastRowid + 1;
            await (delete(
              db.messages,
            )..where((tbl) => tbl.messageId.isIn(ids))).go();
            await db.customStatement(
              'UPDATE clear_chat_operations SET next_rowid = ? '
              'WHERE conversation_id = ?',
              [newNextRowid, conversationId],
            );
            final remaining = await db
                .customSelect(
                  'SELECT COUNT(*) AS cnt FROM messages '
                  'WHERE conversation_id = ?1 AND rowid <= ?2',
                  variables: [
                    Variable<String>(conversationId),
                    Variable<int>(cutoffRowid),
                  ],
                )
                .getSingle();
            final deletedCount = (total - remaining.read<int>('cnt')).clamp(
              0,
              total,
            );
            return (ids: ids, next: newNextRowid, deleted: deletedCount);
          });

      d('${batch.ids.length} ids to be deleted');
      if (batch.ids.isEmpty) break;

      nextRowid = batch.next;
      if (onBatchDeleted != null) {
        await onBatchDeleted(batch.ids);
      }
      onProgress?.call(batch.deleted, total);
    }

    // Final batch: delete the retained cutoff row itself.
    final cutoffIds = await db.transaction<List<String>>(() async {
      final rows = await db
          .customSelect(
            'SELECT message_id FROM messages '
            'WHERE conversation_id = ?1 AND rowid = ?2',
            variables: [
              Variable<String>(conversationId),
              Variable<int>(cutoffRowid),
            ],
          )
          .get();
      if (rows.isEmpty) return const <String>[];
      final ids = rows.map((row) => row.read<String>('message_id')).toList();
      await (delete(db.messages)..where((tbl) => tbl.messageId.isIn(ids))).go();
      return ids;
    });

    if (cutoffIds.isNotEmpty && onBatchDeleted != null) {
      await onBatchDeleted(cutoffIds);
    }
    onProgress?.call(total, total);
    await db.customStatement(
      'DELETE FROM clear_chat_operations WHERE conversation_id = ?',
      [conversationId],
    );
    DataBaseEventBus.instance.updateConversation(conversationId);
  });

  Future<int> updateMessageStatusById(
    String messageId,
    MessageStatus status,
  ) async {
    final already = await db.hasData(
      db.messages,
      [],
      db.messages.messageId.equals(messageId) &
          db.messages.status.equalsValue(status),
    );
    if (already) return -1;
    return await _sendInsertOrReplaceEventWithFuture(
      [messageId],
      (db.update(db.messages)..where((tbl) => tbl.messageId.equals(messageId)))
          .write(MessagesCompanion(status: Value(status))),
    );
  }

  Future<void> updateMedia({
    required String path,
    required String messageId,
    required int mediaSize,
    required MediaStatus mediaStatus,
    String? content,
    String? transcriptId,
  }) async {
    var messageResult = 0;
    var transcriptMessageResult = 0;
    await db.transaction(() async {
      if (transcriptId == null) {
        messageResult =
            await (db.update(
              db.messages,
            )..where((tbl) => tbl.messageId.equals(messageId))).write(
              MessagesCompanion(
                mediaUrl: Value(path.pathBasename),
                mediaSize: Value(mediaSize),
                mediaStatus: Value(mediaStatus),
              ),
            );
      }

      final update = db.update(db.transcriptMessages);
      if (transcriptId == null) {
        update.where((tbl) => tbl.messageId.equals(messageId));
      } else {
        update.where(
          (tbl) =>
              tbl.transcriptId.equals(transcriptId) &
              tbl.messageId.equals(messageId),
        );
      }
      transcriptMessageResult = await update.write(
        TranscriptMessagesCompanion(
          mediaUrl: Value(path.pathBasename),
          mediaSize: Value(mediaSize),
          mediaStatus: Value(mediaStatus),
          content: content != null ? Value(content) : const Value.absent(),
        ),
      );
    });

    await _notifyEventByMessageId(
      messageId,
      notifyMessageEvent: messageResult > 0,
      notifyTranscriptMessageEvent: transcriptMessageResult > 0,
    );
  }

  Future<void> updateMediaStatus(
    String messageId,
    MediaStatus status, {
    String? transcriptId,
  }) async {
    final hasStatus = transcriptId == null
        ? await hasMediaStatus(messageId, status, true)
        : await transcriptMessageHasMediaStatusById(
            transcriptId,
            messageId,
            status,
            true,
          );
    if (!hasStatus) return;

    var messageResult = 0;
    var transcriptMessageResult = 0;
    await db.transaction(() async {
      if (transcriptId == null) {
        messageResult =
            await (db.update(db.messages)
                  ..where((tbl) => tbl.messageId.equals(messageId)))
                .write(MessagesCompanion(mediaStatus: Value(status)));
      }

      final update = db.update(db.transcriptMessages);
      if (transcriptId == null) {
        update.where((tbl) => tbl.messageId.equals(messageId));
      } else {
        update.where(
          (tbl) =>
              tbl.transcriptId.equals(transcriptId) &
              tbl.messageId.equals(messageId),
        );
      }
      transcriptMessageResult = await update.write(
        TranscriptMessagesCompanion(mediaStatus: Value(status)),
      );
    });

    await _notifyEventByMessageId(
      messageId,
      notifyMessageEvent: messageResult > 0,
      notifyTranscriptMessageEvent: transcriptMessageResult > 0,
    );
  }

  Future<void> _notifyEventByMessageId(
    String messageId, {
    required bool notifyMessageEvent,
    required bool notifyTranscriptMessageEvent,
  }) async {
    if (!notifyMessageEvent && !notifyTranscriptMessageEvent) return;

    Future<void> notifyEventForMessage() async {
      final conversationId = await findConversationIdByMessageId(messageId);
      if (conversationId == null) return;
      DataBaseEventBus.instance.insertOrReplaceMessages([
        MiniMessageItem(messageId: messageId, conversationId: conversationId),
      ]);
    }

    Future<void> notifyEventForTranscriptMessage() async {
      final list = await db.transcriptMessageDao
          .transcriptMessageByMessageId(messageId, maxLimit)
          .get();
      if (list.isEmpty) return;

      final miniTranscriptMessages = list.map(
        (e) => MiniTranscriptMessage(
          transcriptId: e.transcriptId,
          messageId: e.messageId,
        ),
      );
      if (miniTranscriptMessages.isNotEmpty) {
        DataBaseEventBus.instance.updateTranscriptMessage(
          miniTranscriptMessages,
        );
      }

      final miniMessages = await miniMessageByIds(
        list.map((e) => e.transcriptId).toList(),
      ).get();
      if (miniMessages.isEmpty) return;
      DataBaseEventBus.instance.insertOrReplaceMessages(miniMessages);
    }

    await Future.wait([
      if (notifyMessageEvent) notifyEventForMessage(),
      if (notifyTranscriptMessageEvent) notifyEventForTranscriptMessage(),
    ]);
  }

  Future<bool> messageHasMediaStatus(
    String messageId,
    MediaStatus mediaStatus, [
    bool not = false,
  ]) {
    final equalsId = db.messages.messageId.equals(messageId);
    final equalsStatus = db.messages.mediaStatus.equalsValue(mediaStatus);
    final predicate = not
        ? equalsId & equalsStatus.not()
        : equalsId & equalsStatus;
    return db.hasData(db.messages, [], predicate);
  }

  Future<bool> transcriptMessageHasMediaStatus(
    String messageId,
    MediaStatus mediaStatus, [
    bool not = false,
  ]) {
    final equalsId = db.transcriptMessages.messageId.equals(messageId);
    final equalsStatus = db.transcriptMessages.mediaStatus.equalsValue(
      mediaStatus,
    );
    final predicate = not
        ? equalsId & equalsStatus.not()
        : equalsId & equalsStatus;
    return db.hasData(db.transcriptMessages, [], predicate);
  }

  Future<bool> transcriptMessageHasMediaStatusById(
    String transcriptId,
    String messageId,
    MediaStatus mediaStatus, [
    bool not = false,
  ]) {
    final equalsTranscript = db.transcriptMessages.transcriptId.equals(
      transcriptId,
    );
    final equalsId = db.transcriptMessages.messageId.equals(messageId);
    final equalsStatus = db.transcriptMessages.mediaStatus.equalsValue(
      mediaStatus,
    );
    final predicate =
        equalsTranscript &
        (not ? equalsId & equalsStatus.not() : equalsId & equalsStatus);
    return db.hasData(db.transcriptMessages, [], predicate);
  }

  Future<bool> hasMediaStatus(
    String messageId,
    MediaStatus mediaStatus, [
    bool not = false,
  ]) async {
    final result = await Future.wait([
      messageHasMediaStatus(messageId, mediaStatus, not),
      transcriptMessageHasMediaStatus(messageId, mediaStatus, not),
    ]);
    return result.any((element) => element);
  }

  Future<void> syncMessageMedia(String messageId) async {
    var content = db.messages.content;
    var mediaUrl = db.messages.mediaUrl;
    var mediaSize = db.messages.mediaSize;
    var mediaStatus = db.messages.mediaStatus;

    var result =
        await (db.selectOnly(db.messages)
              ..addColumns([content, mediaUrl, mediaSize, mediaStatus])
              ..where(
                db.messages.messageId.equals(messageId) &
                    db.messages.mediaStatus.equalsValue(MediaStatus.done),
              )
              ..limit(1))
            .getSingleOrNull();
    if (result == null) {
      content = db.transcriptMessages.content;
      mediaUrl = db.transcriptMessages.mediaUrl;
      mediaSize = db.transcriptMessages.mediaSize;
      mediaStatus = db.transcriptMessages.mediaStatus;

      result =
          await (db.selectOnly(db.transcriptMessages)
                ..addColumns([content, mediaUrl, mediaSize, mediaStatus])
                ..where(
                  db.transcriptMessages.messageId.equals(messageId) &
                      db.transcriptMessages.mediaStatus.equalsValue(
                        MediaStatus.done,
                      ),
                )
                ..limit(1))
              .getSingleOrNull();
    }

    if (result == null) return;

    await updateMedia(
      path: result.read(mediaUrl)!,
      messageId: messageId,
      mediaSize: result.read(mediaSize)!,
      mediaStatus: mediaStatus.converter.fromSql(result.read(mediaStatus))!,
      content: result.read(content),
    );
  }

  Future<int> takeUnseen(String userId, String conversationId) async {
    final messageId =
        await (db.selectOnly(db.messages)
              ..addColumns([db.messages.messageId])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.status.equalsValue(MessageStatus.read),
              )
              ..orderBy([
                OrderingTerm(
                  expression: db.messages.createdAt,
                  mode: OrderingMode.desc,
                ),
              ])
              ..limit(1))
            .map((row) => row.read(db.messages.messageId))
            .getSingleOrNull();

    final countColumn = db.messages.messageId.count();
    final count =
        await (selectOnly(db.messages)
              ..addColumns([countColumn])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.userId.equals(userId).not() &
                    db.messages.status.isIn(
                      [
                        MessageStatus.sent,
                        MessageStatus.delivered,
                      ].map((e) => db.messages.status.converter.toSql(e)!),
                    ),
              ))
            .map((row) => row.read(countColumn))
            .getSingleOrNull();

    final already = await db.hasData(
      db.conversations,
      [],
      db.conversations.conversationId.equals(conversationId) &
          db.conversations.lastMessageId.equalsNullable(messageId) &
          db.conversations.unseenMessageCount.equalsNullable(count),
    );

    // For reduce update event
    if (already) return -1;

    return await (update(db.conversations)
          ..where((tbl) => tbl.conversationId.equals(conversationId)))
        .write(
          ConversationsCompanion(
            lastReadMessageId: Value(messageId),
            unseenMessageCount: Value(count),
          ),
        )
        .then((value) {
          if (value > 0) {
            DataBaseEventBus.instance.updateConversation(conversationId);
          }
          return value;
        });
  }

  Future<void> markMessageRead(
    Iterable<MiniMessageItem> miniMessageItems, {
    bool updateExpired = true,
  }) async {
    final messageIds = miniMessageItems.map((e) => e.messageId);
    final chunked = messageIds.slices(kMarkLimit);

    for (final messageIds in chunked) {
      await (db.update(db.messages)..where(
            (tbl) =>
                tbl.messageId.isIn(messageIds) &
                tbl.status.equalsValue(MessageStatus.failed).not() &
                tbl.status.equalsValue(MessageStatus.unknown).not(),
          ))
          .write(const MessagesCompanion(status: Value(MessageStatus.read)));
    }

    DataBaseEventBus.instance.insertOrReplaceMessages(miniMessageItems);
    if (updateExpired) {
      await db.expiredMessageDao.onMessageRead(messageIds);
    }
  }

  Future<List<String>> findConversationIdsByMessages(
    List<String> messageIds,
  ) async {
    final future =
        await (db.selectOnly(db.messages, distinct: true)
              ..addColumns([db.messages.conversationId])
              ..where(db.messages.messageId.isIn(messageIds)))
            .map((row) => row.read(db.messages.conversationId))
            .get();
    return future.nonNulls.toList();
  }

  Selectable<MessageItem> messagesByConversationId(
    String conversationId,
    int limit, [
    int offset = 0,
  ]) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, offset),
  );

  Selectable<int> messageCountByConversationId(String conversationId) {
    final countExp = countAll();
    return (db.selectOnly(db.messages)
          ..addColumns([countExp])
          ..where(db.messages.conversationId.equals(conversationId)))
        .map((row) => row.read(countExp)!);
  }

  Future<List<String>> getUnreadMessageIds(
    String conversationId,
    String userId,
  ) async {
    final list =
        await (db.selectOnly(db.messages)
              ..addColumns([db.messages.messageId])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.userId.equals(userId).not() &
                    db.messages.status.isIn(['SENT', 'DELIVERED']),
              ))
            .map((row) => row.read(db.messages.messageId))
            .get();
    final ids = list.nonNulls.toList();
    if (ids.isNotEmpty) {
      await markMessageRead(
        ids.map(
          (e) => MiniMessageItem(conversationId: conversationId, messageId: e),
        ),
      );
    }
    await takeUnseen(userId, conversationId);
    return ids;
  }

  Future<QuoteMessageItem?> findMessageItemById(
    String conversationId,
    String messageId,
  ) => _baseQuoteMessageItem(
    (message, sender, sticker, shareUser, participant, messageMention) =>
        message.conversationId.equals(conversationId) &
        message.messageId.equals(messageId) &
        message.status.equalsValue(MessageStatus.failed).not(),
    (message, sender, sticker, shareUser, participant, messageMention) =>
        ignoreOrderBy,
    (message, sender, sticker, shareUser, participant, messageMention) =>
        Limit(1, 0),
  ).getSingleOrNull();

  Future<QuoteMessageItem?> findMessageItemByMessageId(
    String? messageId,
  ) async {
    if (messageId == null) return null;
    return await _baseQuoteMessageItem(
      (message, sender, sticker, shareUser, participant, messageMention) =>
          message.messageId.equals(messageId) &
          message.status.equalsValue(MessageStatus.failed).not(),
      (message, sender, sticker, shareUser, participant, messageMention) =>
          ignoreOrderBy,
      (message, sender, sticker, shareUser, participant, messageMention) =>
          Limit(1, 0),
    ).getSingleOrNull();
  }

  Future<int> updateMessageQuoteContent(
    String messageId,
    String? quoteContent,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (update(db.messages)..where((tbl) => tbl.messageId.equals(messageId)))
        .write(MessagesCompanion(quoteContent: Value(quoteContent))),
  );

  Future<Message?> findMessageByMessageId(String messageId) =>
      (db.select(db.messages)
            ..where((tbl) => tbl.messageId.equals(messageId))
            ..limit(1))
          .getSingleOrNull();

  Future<String?> findConversationIdByMessageId(String messageId) =>
      (db.selectOnly(db.messages)
            ..addColumns([db.messages.conversationId])
            ..where(db.messages.messageId.equals(messageId)))
          .map((row) => row.read(db.messages.conversationId))
          .getSingleOrNull();

  Future<String?> findMessageIdByMessageId(String messageId) =>
      (db.selectOnly(db.messages)
            ..addColumns([db.messages.messageId])
            ..where(db.messages.messageId.equals(messageId)))
          .map((row) => row.read(db.messages.messageId))
          .getSingleOrNull();

  Future<Message?> findMessageByMessageIdAndUserId(
    String messageId,
    String userId,
  ) =>
      (select(db.messages)..where(
            (r) => r.messageId.equals(messageId) & r.userId.equals(userId),
          ))
          .getSingleOrNull();

  Future<List<String>> findFailedMessages(
    String conversationId,
    String userId,
  ) =>
      (db.selectOnly(db.messages)
            ..addColumns([db.messages.messageId])
            ..where(
              db.messages.conversationId.equals(conversationId) &
                  db.messages.userId.equals(userId) &
                  db.messages.status.equalsValue(MessageStatus.failed),
            )
            ..orderBy([OrderingTerm.desc(db.messages.createdAt)])
            ..limit(1000))
          .map((row) {
            final string = row.read(db.messages.messageId);
            assert(string != null);
            return string!;
          })
          .get();

  Future<int> countMessageByQuoteId(
    String conversationId,
    String messageId, {
    bool nullQuoteContentOnly = true,
  }) {
    var predicate =
        db.messages.conversationId.equals(conversationId) &
        db.messages.quoteMessageId.equals(messageId) &
        db.messages.quoteMessageId.isNotNull() &
        db.messages.quoteMessageId.equals('').not();
    if (nullQuoteContentOnly) {
      predicate = predicate & db.messages.quoteContent.isNull();
    }
    return (db.selectOnly(db.messages)
          ..addColumns([db.messages.messageId.count()])
          ..where(predicate))
        .map((row) => row.read(db.messages.messageId.count())!)
        .getSingle();
  }

  Future<void> updateQuoteContentByQuoteId(
    String conversationId,
    String quoteMessageId,
    String? content,
  ) async {
    final messageIds =
        (await (db.selectOnly(db.messages, distinct: true)
                  ..addColumns([db.messages.messageId])
                  ..where(
                    db.messages.conversationId.equals(conversationId) &
                        db.messages.quoteMessageId.equals(quoteMessageId) &
                        db.messages.quoteMessageId.isNotNull() &
                        db.messages.quoteMessageId.equals('').not(),
                  ))
                .map((row) => row.read(db.messages.messageId))
                .get())
            .nonNulls
            .toList();

    if (messageIds.isEmpty) return;

    await _sendInsertOrReplaceEventWithFuture(
      messageIds,
      (db.update(db.messages)..where(
            (tbl) =>
                tbl.conversationId.equals(conversationId) &
                tbl.quoteMessageId.equals(quoteMessageId) &
                tbl.quoteMessageId.isNotNull() &
                tbl.quoteMessageId.equals('').not(),
          ))
          .write(MessagesCompanion(quoteContent: Value(content))),
    );
  }

  Future<int> updateAttachmentMessageContentAndStatus(
    String messageId,
    String content,
    String? key,
    String? digest,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (db.update(
      db.messages,
    )..where((tbl) => tbl.messageId.equals(messageId))).write(
      MessagesCompanion(
        mediaStatus: const Value(MediaStatus.done),
        status: const Value(MessageStatus.sending),
        mediaKey: key != null ? Value(key) : const Value.absent(),
        mediaDigest: digest != null ? Value(digest) : const Value.absent(),
        content: Value(content),
      ),
    ),
  );

  Future<void> updateMessageContent(String messageId, String content) =>
      _sendInsertOrReplaceEventWithFuture(
        [messageId],
        db.transaction<num>(() async {
          final results = await Future.wait([
            (db.update(db.messages)
                  ..where((tbl) => tbl.messageId.equals(messageId)))
                .write(MessagesCompanion(content: Value(content))),
            (db.update(db.transcriptMessages)
                  ..where((tbl) => tbl.messageId.equals(messageId)))
                .write(TranscriptMessagesCompanion(content: Value(content))),
          ]);
          return results.fold<num>(
            0,
            (previousValue, element) => previousValue + element,
          );
        }),
      );

  Future<int> updateMessageContentAndStatus(
    String messageId,
    String? content,
    MessageStatus status,
  ) async {
    final already = await db.hasData(
      db.messages,
      [],
      db.messages.messageId.equals(messageId) &
          db.messages.status.equalsValue(status) &
          db.messages.category.equals(MessageCategory.messageRecall).not() &
          (content != null ? db.messages.content.equals(content) : ignoreWhere),
    );
    if (already) return -1;

    return await _sendInsertOrReplaceEventWithFuture(
      [messageId],
      (db.update(db.messages)..where(
            (tbl) =>
                tbl.messageId.equals(messageId) &
                tbl.category.equals(MessageCategory.messageRecall).not(),
          ))
          .write(
            MessagesCompanion(
              content: content != null ? Value(content) : const Value.absent(),
              status: Value(status),
            ),
          ),
    );
  }

  Future<int> updateAttachmentMessage(
    String messageId,
    MessagesCompanion messagesCompanion,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (update(
      db.messages,
    )..where((t) => t.messageId.equals(messageId))).write(messagesCompanion),
  );

  Future<int> updateStickerMessage(
    String messageId,
    MessageStatus status,
    String stickerId,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (db.update(db.messages)..where(
          (tbl) =>
              tbl.messageId.equals(messageId) &
              tbl.category.equals(MessageCategory.messageRecall).not(),
        ))
        .write(
          MessagesCompanion(stickerId: Value(stickerId), status: Value(status)),
        ),
  );

  Future<int> updateContactMessage(
    String messageId,
    MessageStatus status,
    String sharedUserId,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (db.update(db.messages)..where(
          (tbl) =>
              tbl.messageId.equals(messageId) &
              tbl.category.equals(MessageCategory.messageRecall).not(),
        ))
        .write(
          MessagesCompanion(
            sharedUserId: Value(sharedUserId),
            status: Value(status),
          ),
        ),
  );

  Future<int> updateLiveMessage(
    String messageId,
    int width,
    int height,
    String url,
    String thumbUrl,
    MessageStatus status,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (db.update(db.messages)..where(
          (tbl) =>
              tbl.messageId.equals(messageId) &
              tbl.category.equals(MessageCategory.signalLive).not(),
        ))
        .write(
          MessagesCompanion(
            mediaWidth: Value(width),
            mediaHeight: Value(height),
            mediaUrl: Value(url),
            thumbUrl: Value(thumbUrl),
            status: Value(status),
          ),
        ),
  );

  Future<int> updateSafeSnapshotMessage(String messageId, String snapshotId) =>
      _sendInsertOrReplaceEventWithFuture(
        [messageId],
        (db.update(db.messages)..where(
              (tbl) =>
                  tbl.messageId.equals(messageId) &
                  tbl.category.equals(MessageCategory.messageRecall).not(),
            ))
            .write(MessagesCompanion(snapshotId: Value(snapshotId))),
      );

  static const _mediaMessageTypes = [
    MessageCategory.signalImage,
    MessageCategory.plainImage,
    MessageCategory.encryptedImage,
    MessageCategory.signalVideo,
    MessageCategory.plainVideo,
    MessageCategory.encryptedVideo,
  ];

  Selectable<MessageItem> mediaMessages(
    String conversationId,
    int limit,
    int offset,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(_mediaMessageTypes),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, offset),
  );

  Selectable<MessageItem> mediaMessagesBefore(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, _) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(_mediaMessageTypes) &
        (message.createdAt.isSmallerThanValue(anchor.createdAt) |
            (message.createdAt.equals(anchor.createdAt) &
                message.rowId.isSmallerThanValue(anchor.rowId))),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, _) => Limit(limit, 0),
    order: (message, _, _, _, _, _, _, _, _, _, _, _, _, _) => OrderBy([
      OrderingTerm.desc(message.createdAt),
      OrderingTerm.desc(message.rowId),
    ]),
  );

  Selectable<MessageItem> mediaMessagesAfter(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(_mediaMessageTypes) &
        (message.createdAt.isBiggerThanValue(anchor.createdAt) |
            (message.createdAt.equals(anchor.createdAt) &
                message.rowId.isBiggerThanValue(anchor.rowId))),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, _) => Limit(limit, 0),
    order: (message, _, _, _, _, _, _, _, _, _, _, _, _, _) => OrderBy([
      OrderingTerm.asc(message.createdAt),
      OrderingTerm.asc(message.rowId),
    ]),
  );

  Selectable<MessageItem> postMessages(
    String conversationId,
    int limit,
    int offset,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(['SIGNAL_POST', 'PLAIN_POST']),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, offset),
  );

  Selectable<MessageItem> postMessagesBefore(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(['SIGNAL_POST', 'PLAIN_POST']) &
        (message.createdAt.isSmallerThanValue(anchor.createdAt) |
            (message.createdAt.equals(anchor.createdAt) &
                message.rowId.isSmallerThanValue(anchor.rowId))),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, 0),
    order: (message, _, _, _, _, _, _, _, _, _, _, _, _, _) => OrderBy([
      OrderingTerm.desc(message.createdAt),
      OrderingTerm.desc(message.rowId),
    ]),
  );

  Selectable<MessageItem> fileMessages(
    String conversationId,
    int limit,
    int offset,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(['SIGNAL_DATA', 'PLAIN_DATA']),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, offset),
  );

  Selectable<MessageItem> fileMessagesBefore(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        message.category.isIn(['SIGNAL_DATA', 'PLAIN_DATA']) &
        (message.createdAt.isSmallerThanValue(anchor.createdAt) |
            message.createdAt.equals(anchor.createdAt) &
                message.rowId.isSmallerThanValue(anchor.rowId)),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, 0),
    order: (message, _, _, _, _, _, _, _, _, _, _, _, _, _) => OrderBy([
      OrderingTerm.desc(message.createdAt),
      OrderingTerm.desc(message.rowId),
    ]),
  );

  Selectable<MessageItem> beforeMessagesByConversationId(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        (message.createdAt.isSmallerThanValue(anchor.createdAt) |
            (message.createdAt.equals(anchor.createdAt) &
                message.rowId.isSmallerThanValue(anchor.rowId))),
    order: (message, _, _, _, _, _, _, _, _, _, _, _, _, em) => OrderBy([
      OrderingTerm.desc(message.createdAt),
      OrderingTerm.desc(message.rowId),
    ]),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, 0),
  );

  Future<List<String>> beforeMessageIdsByConversationId(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) async {
    final sameTime =
        await (selectOnly(db.messages)
              ..addColumns([db.messages.messageId])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.createdAt.equals(anchor.createdAt) &
                    db.messages.rowId.isSmallerThanValue(anchor.rowId),
              )
              ..orderBy([OrderingTerm.desc(db.messages.rowId)])
              ..limit(limit))
            .map((row) => row.read(db.messages.messageId)!)
            .get();
    if (sameTime.length >= limit) return sameTime;

    final older =
        await (selectOnly(db.messages)
              ..addColumns([db.messages.messageId])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.createdAt.isSmallerThanValue(anchor.createdAt),
              )
              ..orderBy([
                OrderingTerm.desc(db.messages.createdAt),
                OrderingTerm.desc(db.messages.rowId),
              ])
              ..limit(limit - sameTime.length))
            .map((row) => row.read(db.messages.messageId)!)
            .get();
    return [...sameTime, ...older];
  }

  Selectable<MessageItem> afterMessagesByConversationId(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) => _baseMessageItems(
    (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
        message.conversationId.equals(conversationId) &
        (message.createdAt.isBiggerThanValue(anchor.createdAt) |
            (message.createdAt.equals(anchor.createdAt) &
                message.rowId.isBiggerThanValue(anchor.rowId))),
    (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(limit, 0),
    order: (message, _, _, _, _, _, _, _, _, _, _, _, _, em) => OrderBy([
      OrderingTerm.asc(message.createdAt),
      OrderingTerm.asc(message.rowId),
    ]),
  );

  Future<List<String>> afterMessageIdsByConversationId(
    MessageOrderInfo anchor,
    String conversationId,
    int limit,
  ) async {
    final sameTime =
        await (selectOnly(db.messages)
              ..addColumns([db.messages.messageId])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.createdAt.equals(anchor.createdAt) &
                    db.messages.rowId.isBiggerThanValue(anchor.rowId),
              )
              ..orderBy([OrderingTerm.asc(db.messages.rowId)])
              ..limit(limit))
            .map((row) => row.read(db.messages.messageId)!)
            .get();
    if (sameTime.length >= limit) return sameTime;

    final newer =
        await (selectOnly(db.messages)
              ..addColumns([db.messages.messageId])
              ..where(
                db.messages.conversationId.equals(conversationId) &
                    db.messages.createdAt.isBiggerThanValue(anchor.createdAt),
              )
              ..orderBy([
                OrderingTerm.asc(db.messages.createdAt),
                OrderingTerm.asc(db.messages.rowId),
              ])
              ..limit(limit - sameTime.length))
            .map((row) => row.read(db.messages.messageId)!)
            .get();
    return [...sameTime, ...newer];
  }

  Selectable<MessageItem> messageItemByMessageId(String messageId) =>
      _baseMessageItems(
        (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
            message.messageId.equals(messageId),
        (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(1, 0),
      );

  Selectable<MessageItem> messageItemByMessageIds(List<String> messageIds) =>
      _baseMessageItems(
        (message, _, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
            message.messageId.isIn(messageIds),
        (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => maxLimit,
        order: (message, _, _, _, _, _, _, _, _, _, _, _, _, em) =>
            OrderBy([OrderingTerm.asc(message.createdAt)]),
      );

  Future<MessageItem?> findNextAudioMessageItem({
    required String conversationId,
    required String messageId,
  }) async {
    final info = await messageOrderInfo(messageId);
    if (info == null) {
      e('findNextAudioMessageItem: message not found: $messageId');
      return null;
    }
    return await _baseMessageItems(
      (message, _, _, _, _, _, _, _, _, _, _, conversation, _, _, em) =>
          conversation.conversationId.equals(conversationId) &
          message.category.isIn([
            MessageCategory.signalAudio,
            MessageCategory.plainAudio,
            MessageCategory.encryptedAudio,
          ]) &
          (message.createdAt.isBiggerThanValue(info.createdAt) |
              (message.createdAt.equals(info.createdAt) &
                  message.rowId.isBiggerThanValue(info.rowId))),
      (_, _, _, _, _, _, _, _, _, _, _, _, _, _, em) => Limit(1, 0),
      order: (message, _, _, _, _, _, _, _, _, _, _, _, _, em) => OrderBy([
        OrderingTerm.asc(message.createdAt),
        OrderingTerm.asc(message.rowId),
      ]),
    ).getSingleOrNull();
  }

  Future<void> _recallPinMessage(
    String conversationId,
    String messageId,
  ) async {
    final messages = db.messages;

    final messageIds =
        (await (db.selectOnly(messages)
                  ..addColumns([messages.messageId])
                  ..where(
                    messages.conversationId.equals(conversationId) &
                        messages.category.equals(MessageCategory.messagePin) &
                        messages.quoteMessageId.equals(messageId) &
                        messages.quoteMessageId.isNotNull() &
                        messages.quoteMessageId.equals('').not() &
                        messages.content.isNotNull(),
                  ))
                .map((row) => row.read(messages.messageId))
                .get())
            .nonNulls;

    if (messageIds.isEmpty) return;

    final chunked = messageIds.slices(kMarkLimit);

    for (final ids in chunked) {
      await (db.update(messages)..where((tbl) => tbl.messageId.isIn(ids)))
          .write(const MessagesCompanion(content: Value(null)));
    }

    DataBaseEventBus.instance.insertOrReplaceMessages(
      messageIds.map(
        (e) => MiniMessageItem(messageId: e, conversationId: conversationId),
      ),
    );
  }

  /// Recalls [messageId] and keeps [actorUserId], the user who recalled it, in
  /// `participant_id`. A FAILED message becomes DELIVERED, so it shows and
  /// counts as an unseen recalled message, as on iOS.
  Future<void> recallMessage(
    String conversationId,
    String messageId, {
    required String actorUserId,
    required String currentUserId,
  }) async {
    final failed =
        await (db.update(db.messages)..where(
              (tbl) =>
                  tbl.messageId.equals(messageId) &
                  tbl.status.equalsValue(MessageStatus.failed),
            ))
            .write(
              const MessagesCompanion(status: Value(MessageStatus.delivered)),
            );
    await (db.update(
      db.messages,
    )..where((tbl) => tbl.messageId.equals(messageId))).write(
      MessagesCompanion(
        category: const Value(MessageCategory.messageRecall),
        content: const Value(null),
        mediaUrl: const Value(null),
        mediaMimeType: const Value(null),
        mediaSize: const Value(null),
        mediaDuration: const Value(null),
        mediaWidth: const Value(null),
        mediaHeight: const Value(null),
        mediaHash: const Value(null),
        thumbImage: const Value(null),
        mediaKey: const Value(null),
        mediaDigest: const Value(null),
        mediaStatus: const Value(null),
        action: const Value(null),
        participantId: Value(actorUserId),
        snapshotId: const Value(null),
        hyperlink: const Value(null),
        name: const Value(null),
        albumId: const Value(null),
        stickerId: const Value(null),
        sharedUserId: const Value(null),
        mediaWaveform: const Value(null),
        quoteMessageId: const Value(null),
        quoteContent: const Value(null),
      ),
    );

    if (failed > 0) await takeUnseen(currentUserId, conversationId);

    await _recallPinMessage(conversationId, messageId);

    await db.pinMessageDao.deleteByIds([messageId]);
    notifyRecalled(conversationId, messageId);
  }

  void notifyRecalled(String conversationId, String messageId) {
    DataBaseEventBus.instance.insertOrReplaceMessages([
      MiniMessageItem(messageId: messageId, conversationId: conversationId),
    ]);
    DataBaseEventBus.instance.updateConversation(conversationId);
    DataBaseEventBus.instance.notificationMessage(
      MiniNotificationMessage(
        messageId: messageId,
        conversationId: conversationId,
        type: MessageCategory.messageRecall,
      ),
    );
  }

  Future<MessageOrderInfo?> messageOrderInfo(String messageId) async {
    final row =
        await (selectOnly(db.messages)
              ..addColumns([db.messages.rowId, db.messages.createdAt])
              ..where(db.messages.messageId.equals(messageId))
              ..limit(1)
              ..orderBy([OrderingTerm.desc(db.messages.createdAt)]))
            .getSingleOrNull();
    if (row == null) {
      return null;
    }
    return MessageOrderInfo(
      rowId: row.read(db.messages.rowId)!,
      createdAt: row.read(db.messages.createdAt)!,
    );
  }

  Future<int> updateTranscriptMessage(
    String? content,
    int? mediaSize,
    MediaStatus? mediaStatus,
    MessageStatus status,
    String messageId,
  ) => _sendInsertOrReplaceEventWithFuture(
    [messageId],
    (db.update(db.messages)..where(
          (tbl) =>
              tbl.messageId.equals(messageId) &
              tbl.category.equals('SIGNAL_TRANSCRIPT').not(),
        ))
        .write(
          MessagesCompanion(
            content: Value(content),
            mediaSize: Value(mediaSize),
            mediaStatus: Value(mediaStatus),
            status: Value(status),
            messageId: Value(messageId),
          ),
        ),
  );

  Future<void> updateGiphyMessage(
    String messageId,
    String mediaUrl,
    int mediaSize,
    String? thumbImage,
  ) async {
    await _sendInsertOrReplaceEventWithFuture(
      [messageId],
      (db.update(
        db.messages,
      )..where((tbl) => tbl.messageId.equals(messageId))).write(
        MessagesCompanion(
          mediaUrl: Value(mediaUrl),
          mediaSize: Value(mediaSize),
          thumbImage: Value(thumbImage),
        ),
      ),
    );
  }

  Future<void> updateCategoryById(String messageId, String category) async {
    await _sendInsertOrReplaceEventWithFuture(
      [messageId],
      (db.update(db.messages)..where((tbl) => tbl.messageId.equals(messageId)))
          .write(MessagesCompanion(category: Value(category))),
    );
  }

  Future<List<(int, Message)>> getMessages(int? rowid, int limit) async {
    final messages =
        await customSelect(
          'SELECT rowid, * FROM messages WHERE ${rowid == null ? '1' : 'rowid < $rowid'} '
          "AND status != 'FAILED' AND status != 'UNKNOWN' "
          'ORDER BY rowid DESC LIMIT $limit',
          readsFrom: {db.messages},
        ).map((row) async {
          final message = await db.messages.mapFromRow(row);
          final rowId = row.read<int>('rowid');
          return (rowId, message);
        }).get();
    return await Future.wait(messages);
  }

  Future<List<(int, Message)>> getDeviceTransferMessages(int rowid, int limit) {
    final messages =
        customSelect(
          'SELECT rowid, * FROM messages WHERE rowid > $rowid '
          "AND status != 'FAILED' AND status != 'UNKNOWN' "
          'ORDER BY rowid ASC LIMIT $limit',
          readsFrom: {db.messages},
        ).asyncMap((row) async {
          final message = await db.messages.mapFromRow(row);
          final rowId = row.read<int>('rowid');
          return (rowId, message);
        });
    return messages.get();
  }

  Future<SearchMessagePage> messagePageByConversationAndUser({
    required String conversationId,
    required String userId,
    required int limit,
    SearchCursor? cursor,
    List<String>? categories,
  }) async {
    final anchorKey = cursor?.logicalKey;
    final variables = <Variable<Object>>[
      Variable<String>(conversationId),
      Variable<String>(userId),
    ];
    final predicates = <String>['conversation_id = ?', 'user_id = ?'];
    if (categories?.isNotEmpty ?? false) {
      final placeholders = List.filled(categories!.length, '?').join(',');
      predicates.add('category IN ($placeholders)');
      variables.addAll(categories.map(Variable<String>.new));
    }
    if (anchorKey != null) {
      predicates.add('(created_at, message_id) < (?, ?)');
      variables.addAll([
        Variable<int>(anchorKey.createdAtMillis),
        Variable<String>(anchorKey.messageId),
      ]);
    }
    variables.add(Variable<int>(limit + 1));

    final rows = await customSelect(
      'SELECT message_id, created_at FROM messages '
      'WHERE ${predicates.join(' AND ')} '
      'ORDER BY created_at DESC, message_id DESC '
      'LIMIT ?',
      variables: variables,
      readsFrom: {db.messages},
    ).get();

    final hasMore = rows.length > limit;
    final pageRows = hasMore ? rows.sublist(0, limit) : rows;
    if (pageRows.isEmpty) {
      return SearchMessagePage.empty;
    }

    final ids = pageRows.map((row) => row.read<String>('message_id')).toList();
    final items = await _searchMessage(
      (m, c, u, o) => m.messageId.isIn(ids),
      (m, c, u, o) => Limit(ids.length, null),
    ).get();
    final byId = {for (final item in items) item.messageId: item};
    final ordered = [
      for (final id in ids)
        if (byId.containsKey(id)) byId[id]!,
    ];
    final last = pageRows.last;
    return SearchMessagePage(
      items: ordered,
      hasMore: hasMore,
      nextCursor: hasMore
          ? SearchCursor(
              logicalKey: SearchCursorKey(
                createdAtMillis: last.read<int>('created_at'),
                messageId: last.read<String>('message_id'),
              ),
            )
          : null,
    );
  }

  Future<List<SearchMessageDetailItem>> messageByConversationAndUser({
    required String conversationId,
    required String userId,
    required int limit,
    String? anchorMessageId,
    List<String>? categories,
  }) async {
    // item1: created_at, item2: row_id
    (int, int)? anchor;
    if (anchorMessageId != null) {
      anchor =
          await (selectOnly(db.messages)
                ..addColumns([db.messages.createdAt, db.messages.rowId])
                ..where(db.messages.messageId.equals(anchorMessageId))
                ..limit(1))
              .map(
                (row) => (
                  row.read(db.messages.createdAt)!,
                  row.read(db.messages.rowId)!,
                ),
              )
              .getSingleOrNull();
    }
    return await _searchMessage((m, c, u, o) {
      var predicate =
          m.conversationId.equals(conversationId) & m.userId.equals(userId);
      if (categories?.isNotEmpty ?? false) {
        predicate = predicate & m.category.isIn(categories!);
      }
      if (anchor != null) {
        final (createdAt, rowId) = anchor;
        predicate =
            predicate &
            (m.createdAt.isSmallerThanValue(createdAt) |
                (m.createdAt.equals(createdAt) &
                    m.rowId.isSmallerThanValue(rowId)));
      }
      return predicate;
    }, (m, c, u, o) => Limit(limit, null)).get();
  }
}

class _PendingConversationProjection {
  const new({
    required this.currentUserId,
    required this.hasIncoming,
    required this.cleanDraft,
  });

  final String currentUserId;
  final bool hasIncoming;
  final bool cleanDraft;

  _PendingConversationProjection merge({
    required bool hasIncoming,
    required bool cleanDraft,
  }) => _PendingConversationProjection(
    currentUserId: currentUserId,
    hasIncoming: this.hasIncoming || hasIncoming,
    cleanDraft: this.cleanDraft || cleanDraft,
  );
}
