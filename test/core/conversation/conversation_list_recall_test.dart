@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, TransactionExecutor;
import 'package:drift/native.dart';
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_app/account/send_message_helper.dart';
import 'package:flutter_app/blaze/vo/recall_message.dart';
import 'package:flutter_app/core/conversation/conversation_list_store.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/dao/message_dao.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/database_event_bus.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/attachment/attachment_util.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/workers/decrypt_message.dart';
import 'package:flutter_app/workers/job/ack_job.dart';
import 'package:flutter_app/workers/job/sending_job.dart';
import 'package:flutter_app/workers/job/sync_inscription_message_job.dart';
import 'package:flutter_app/workers/job/update_asset_job.dart';
import 'package:flutter_app/workers/job/update_sticker_job.dart';
import 'package:flutter_app/workers/job/update_token_job.dart';
import 'package:flutter_app/workers/sender.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    hide Conversation, User;

void main() {
  setUpAll(EventBus.initialize);

  for (final selfRecall in [true, false]) {
    for (final isLatest in [true, false]) {
      test(
        '${selfRecall ? 'self recall' : 'peer MESSAGE_RECALL'} of the '
        '${isLatest ? 'latest message refreshes' : 'older message preserves'} '
        'the chat list preview',
        () async {
          const conversationId = 'conversation';
          const messageId = 'recalled';
          const accountId = 'self';
          final actorId = selfRecall ? accountId : 'peer';
          final older = DateTime.utc(2026);
          final latest = older.add(const Duration(minutes: 1));
          final changedIds = <String>[];
          final reads = _ReadListBeforeCommit(changedIds);

          final QueryExecutor executor;
          MixinDatabase? listDatabase;
          if (selfRecall) {
            final directory = await Directory.systemTemp.createTemp('recall-');
            addTearDown(() => directory.delete(recursive: true));
            final file = File('${directory.path}/test.db');
            executor = NativeDatabase(
              file,
              setup: (db) => db.execute('PRAGMA journal_mode=WAL'),
            ).interceptWith(reads);
            final listExecutor = NativeDatabase(file);
            reads.listExecutor = listExecutor;
            listDatabase = MixinDatabase(listExecutor.interceptWith(reads));
            addTearDown(listDatabase.close);
          } else {
            executor = NativeDatabase.memory();
          }
          final db = MixinDatabase(executor);
          final database = Database(db, FtsDatabase(NativeDatabase.memory()));
          addTearDown(database.dispose);
          final store = ConversationListStore(listDatabase ?? db);
          addTearDown(store.close);

          await db.batch((batch) {
            batch
              ..insertAll(db.users, const [
                User(userId: accountId, identityNumber: '1'),
                User(userId: 'peer', identityNumber: '2'),
              ])
              ..insert(
                db.conversations,
                Conversation(
                  conversationId: conversationId,
                  ownerId: 'peer',
                  category: ConversationCategory.contact,
                  createdAt: older,
                  status: ConversationStatus.success,
                  lastMessageId: isLatest ? messageId : 'newer',
                  lastMessageCreatedAt: latest,
                ),
              )
              ..insertAll(db.messages, [
                Message(
                  messageId: messageId,
                  conversationId: conversationId,
                  userId: actorId,
                  category: MessageCategory.plainText,
                  content: 'Original message',
                  status: MessageStatus.read,
                  createdAt: isLatest ? latest : older,
                ),
                if (!isLatest)
                  Message(
                    messageId: 'newer',
                    conversationId: conversationId,
                    userId: 'peer',
                    category: MessageCategory.plainText,
                    content: 'Newer message',
                    status: MessageStatus.read,
                    createdAt: latest,
                  ),
              ]);
          });
          await store.start();
          final before = store.items.single;
          expect(
            before.content,
            isLatest ? 'Original message' : 'Newer message',
          );
          final busSubscription = DataBaseEventBus.instance
              .watchUpdateConversationStream([conversationId])
              .listen(changedIds.addAll);
          final deltaIds = <String>{};
          final firstDelta = Completer<void>();
          final listSubscription = store.events.listen((event) {
            if (event is ConversationListDelta) {
              deltaIds.addAll(event.changedIds);
              if (!firstDelta.isCompleted) firstDelta.complete();
            }
          });
          addTearDown(busSubscription.cancel);
          addTearDown(listSubscription.cancel);
          if (listDatabase != null) reads.watchNextRead();

          final eventReads = <String?>[];
          StreamSubscription<List<MiniMessageItem>>? messageEventSubscription;
          if (listDatabase != null) {
            messageEventSubscription = DataBaseEventBus.instance
                .watchInsertOrReplaceMessageIdsStream(messageIds: [messageId])
                .listen((events) async {
                  if (!events.any((event) => event.messageId == messageId)) {
                    return;
                  }
                  final row = await listDatabase!.messageDao
                      .findMessageByMessageId(messageId);
                  eventReads.add(row?.category);
                  reads.completeMessageEventRead();
                });
            addTearDown(messageEventSubscription.cancel);
          }

          if (selfRecall) {
            await SendMessageHelper(
              database,
              _OfflineDependencies(),
              (_) {},
            ).sendRecallMessage(conversationId, [messageId], accountId);
          } else {
            await _receiveRecall(
              database,
              conversationId,
              messageId,
              actorId,
              latest,
            );
          }

          if (selfRecall) {
            expect(
              reads.precommitContentType,
              MessageCategory.plainText,
              reason: 'The chat list must read the preview before commit.',
            );
          }

          final message = await database.messageDao.findMessageByMessageId(
            messageId,
          );
          expect(message?.category, MessageCategory.messageRecall);
          expect(message?.content, isNull);
          expect(message?.participantId, actorId);
          final conversation = await database.conversationDao
              .conversationById(conversationId)
              .getSingle();
          expect(conversation?.lastMessageId, isLatest ? messageId : 'newer');
          expect(conversation?.lastMessageCreatedAt, latest);
          final preview = await database.conversationDao
              .conversationItem(conversationId)
              .getSingle();
          expect(
            preview.contentType,
            isLatest
                ? MessageCategory.messageRecall
                : MessageCategory.plainText,
          );
          expect(preview.content, isLatest ? isNull : 'Newer message');
          expect(preview.participantUserId, isLatest ? actorId : isNull);

          expect(changedIds, contains(conversationId));
          if (isLatest) {
            await firstDelta.future.timeout(
              const Duration(seconds: 2),
              onTimeout: () {},
            );
          }
          expect(
            store.items.single.contentType,
            preview.contentType,
            reason: 'The chat list must show the committed joined preview.',
          );
          expect(store.items.single, preview);
          expect(deltaIds, isLatest ? {conversationId} : isEmpty);

          if (listDatabase != null) {
            final deadline = DateTime.now().add(const Duration(seconds: 2));
            while (eventReads.length < 2 && DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(
              eventReads.last,
              MessageCategory.messageRecall,
              reason:
                  'The last insertOrReplaceMessages event for the recalled '
                  'message must already be committed when the event arrives. '
                  'Reads: $eventReads',
            );
          }
        },
      );
    }
  }
}

class _ReadListBeforeCommit extends QueryInterceptor {
  _ReadListBeforeCommit(this.changedIds);

  final List<String> changedIds;
  QueryExecutor? listExecutor;
  Object? precommitContentType;
  Completer<void>? _listRead;
  final Completer<void> _messageEventRead = Completer<void>();

  void watchNextRead() => _listRead = Completer<void>();

  void completeMessageEventRead() {
    if (!_messageEventRead.isCompleted) _messageEventRead.complete();
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    final listRead = _listRead;
    if (changedIds.isNotEmpty && listRead != null) {
      // Both event consumers must read the committed snapshot before it changes.
      await Future.wait([
        listRead.future,
        _messageEventRead.future,
      ]).timeout(const Duration(seconds: 2), onTimeout: () => []);
      _listRead = null;
    }
    await super.commitTransaction(inner);
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    final listRead = _listRead;
    if (identical(executor, listExecutor) &&
        listRead != null &&
        !listRead.isCompleted &&
        statement.contains('lastMessage.category AS contentType') &&
        statement.contains('WHERE "conversation"."conversation_id" IN (')) {
      precommitContentType = rows.singleOrNull?['contentType'];
      listRead.complete();
    }
    return rows;
  }
}

Future<void> _receiveRecall(
  Database database,
  String conversationId,
  String messageId,
  String senderId,
  DateTime sentAt,
) async {
  const accountId = 'self';
  const sessionId = 'session';
  final offline = _OfflineDependencies();
  final key = ed.generateKey().privateKey;
  final signal = SignalProtocol(accountId);
  final ackJob = AckJob(database: database, client: offline)..stop();
  final worker = DecryptMessage(
    accountId,
    database,
    signal,
    offline,
    offline,
    sessionId,
    key,
    (_, [_]) {},
    '1',
    ackJob,
    SendingJob(
      database: database,
      sender: offline,
      userId: accountId,
      sessionId: sessionId,
      privateKey: key,
      signalProtocol: signal,
      deleteAttachment: (_) {},
    )..stop(),
    UpdateStickerJob(database: database, client: offline)..stop(),
    UpdateAssetJob(database: database, client: offline)..stop(),
    null,
    UpdateTokenJob(database: database, client: offline)..stop(),
    SyncInscriptionMessageJob(database: database, client: offline)..stop(),
  );
  final data = BlazeMessageData(
    conversationId,
    senderId,
    'recall-event',
    MessageCategory.messageRecall,
    base64Encode(utf8.encode(jsonEncode(RecallMessage(messageId)))),
    MessageStatus.delivered,
    sentAt,
    sentAt,
    '',
    null,
    null,
    sessionId,
    0,
  );
  await worker.process(
    FloodMessage(
      messageId: data.messageId,
      data: jsonEncode(data),
      createdAt: sentAt,
    ),
  );
}

class _OfflineDependencies implements Client, Sender, AttachmentUtil {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
