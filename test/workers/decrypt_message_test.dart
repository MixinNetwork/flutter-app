@TestOn('linux || mac-os')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_app/blaze/blaze_message.dart';
import 'package:flutter_app/blaze/vo/message_result.dart';
import 'package:flutter_app/blaze/vo/plain_json_message.dart';
import 'package:flutter_app/constants/constants.dart';
import 'package:flutter_app/crypto/signal/ratchet_status.dart';
import 'package:flutter_app/crypto/signal/signal_database.dart';
import 'package:flutter_app/crypto/signal/signal_key_util.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/utils/extension/extension.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/workers/decrypt_message.dart';
import 'package:flutter_app/workers/job/ack_job.dart';
import 'package:flutter_app/workers/job/sending_job.dart';
import 'package:flutter_app/workers/job/sync_inscription_message_job.dart';
import 'package:flutter_app/workers/job/update_asset_job.dart';
import 'package:flutter_app/workers/job/update_sticker_job.dart';
import 'package:flutter_app/workers/job/update_token_job.dart';
import 'package:flutter_app/workers/sender.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' hide Conversation;

void main() {
  const accountId = 'self';
  const accountSessionId = '00000000-0000-4000-8000-000000000001';
  const conversationId = 'conversation';
  const peerUserId = 'peer';
  const peerSessionId = '11111111-1111-4111-8111-111111111111';
  const otherPeerSessionId = '22222222-2222-4222-8222-222222222222';

  late Directory signalDir;
  late Database database;

  setUpAll(() {
    EventBus.initialize();
    signalDir = Directory.systemTemp.createTempSync('decrypt-message-test-');
    mixinDocumentsDirectory = signalDir;
  });

  tearDownAll(() async {
    await SignalDatabase.get.close();
    if (signalDir.existsSync()) {
      await signalDir.delete(recursive: true);
    }
  });

  setUp(() async {
    await SignalDatabase.get.delete(SignalDatabase.get.ratchetSenderKeys).go();
    database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    await database.mixinDatabase
        .into(database.mixinDatabase.conversations)
        .insert(
          Conversation(
            conversationId: conversationId,
            ownerId: peerUserId,
            category: ConversationCategory.group,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
        );
  });

  tearDown(() async {
    await Future<void>.delayed(Duration.zero);
    await database.dispose();
  });

  DecryptMessage createWorker({
    required SignalProtocol signalProtocol,
    required Sender sender,
  }) {
    final offline = _OfflineClient();
    final privateKey = ed.generateKey().privateKey;
    return DecryptMessage(
      accountId,
      database,
      signalProtocol,
      sender,
      offline,
      accountSessionId,
      privateKey,
      (_, [_]) {},
      '1',
      AckJob(database: database, client: offline)..stop(),
      SendingJob(
        database: database,
        sender: sender,
        userId: accountId,
        sessionId: accountSessionId,
        privateKey: privateKey,
        signalProtocol: signalProtocol,
        deleteAttachment: (_) {},
      )..stop(),
      UpdateStickerJob(database: database, client: offline)..stop(),
      UpdateAssetJob(database: database, client: offline)..stop(),
      null,
      UpdateTokenJob(database: database, client: offline)..stop(),
      SyncInscriptionMessageJob(database: database, client: offline)..stop(),
    );
  }

  test(
    'NO_KEY plain message deletes the requesting ratchet sender key',
    () async {
      final targetAddress = SignalProtocolAddress(
        peerUserId,
        peerSessionId.getDeviceId(),
      ).toString();
      final otherAddress = SignalProtocolAddress(
        peerUserId,
        otherPeerSessionId.getDeviceId(),
      ).toString();
      final now = DateTime.utc(2026);

      await SignalDatabase.get.ratchetSenderKeyDao.insertSenderKey(
        RatchetSenderKeysCompanion.insert(
          groupId: conversationId,
          senderId: targetAddress,
          status: RatchetStatus.requesting.name,
          createdAt: now.millisecondsSinceEpoch.toString(),
        ),
      );
      await SignalDatabase.get.ratchetSenderKeyDao.insertSenderKey(
        RatchetSenderKeysCompanion.insert(
          groupId: conversationId,
          senderId: otherAddress,
          status: RatchetStatus.requesting.name,
          createdAt: now.millisecondsSinceEpoch.toString(),
        ),
      );

      final worker = createWorker(
        signalProtocol: SignalProtocol(accountId),
        sender: _FakeSender(),
      );
      final data = BlazeMessageData(
        conversationId,
        peerUserId,
        'no-key-message',
        MessageCategory.plainJson,
        base64Encode(
          utf8.encode(
            jsonEncode(PlainJsonMessage(kNoKey, null, null, null, null, null)),
          ),
        ),
        MessageStatus.delivered,
        now,
        now,
        '',
        null,
        null,
        peerSessionId,
        0,
      );

      await worker.process(
        FloodMessage(
          messageId: data.messageId,
          data: jsonEncode(data),
          createdAt: now,
        ),
      );

      expect(
        await SignalDatabase.get.ratchetSenderKeyDao.getRatchetSenderKey(
          conversationId,
          targetAddress,
        ),
        isNull,
      );
      expect(
        (await SignalDatabase.get.ratchetSenderKeyDao.getRatchetSenderKey(
          conversationId,
          otherAddress,
        ))?.status,
        RatchetStatus.requesting.name,
      );
      expect(
        await database.messageHistoryDao.findMessageHistoryById(data.messageId),
        isNotNull,
      );
    },
  );

  test('signalTranscript and signalLive decryption failures create FAILED messages', () async {
    final signalProtocol = _FailingSignalProtocol(accountId);
    final worker = createWorker(
      signalProtocol: signalProtocol,
      sender: _FakeSender(),
    );
    final cipherData = signalProtocol.encodeMessageData(
      ComposeMessageData(
        CiphertextMessage.senderKeyType,
        Uint8List.fromList(const [1, 2, 3]),
      ),
    );
    final transcriptCreatedAt = DateTime.utc(2026);
    final liveCreatedAt = DateTime.utc(2026, 1, 1, 0, 1);

    final transcriptData = BlazeMessageData(
      conversationId,
      peerUserId,
      'failed-transcript',
      MessageCategory.signalTranscript,
      cipherData,
      MessageStatus.delivered,
      transcriptCreatedAt,
      transcriptCreatedAt,
      '',
      null,
      null,
      peerSessionId,
      0,
    );
    final liveData = BlazeMessageData(
      conversationId,
      peerUserId,
      'failed-live',
      MessageCategory.signalLive,
      cipherData,
      MessageStatus.delivered,
      liveCreatedAt,
      liveCreatedAt,
      '',
      null,
      null,
      peerSessionId,
      0,
    );

    await worker.process(
      FloodMessage(
        messageId: transcriptData.messageId,
        data: jsonEncode(transcriptData),
        createdAt: transcriptCreatedAt,
      ),
    );
    await worker.process(
      FloodMessage(
        messageId: liveData.messageId,
        data: jsonEncode(liveData),
        createdAt: liveCreatedAt,
      ),
    );

    final transcriptMessage = await database.messageDao.findMessageByMessageId(
      transcriptData.messageId,
    );
    final liveMessage = await database.messageDao.findMessageByMessageId(
      liveData.messageId,
    );
    expect(transcriptMessage?.status, MessageStatus.failed);
    expect(transcriptMessage?.category, MessageCategory.signalTranscript);
    expect(liveMessage?.status, MessageStatus.failed);
    expect(liveMessage?.category, MessageCategory.signalLive);

    final failedIds = await database.messageDao.findFailedMessages(
      conversationId,
      peerUserId,
    );
    expect(failedIds, [liveData.messageId, transcriptData.messageId]);
  });
}

class _FailingSignalProtocol extends SignalProtocol {
  new(super.accountId);

  @override
  Future<void> decrypt(
    String groupId,
    String senderId,
    int dataType,
    Uint8List cipherText,
    String category,
    String? sessionId,
    DecryptionCallback callback,
  ) => Future.error(NoSessionException('missing sender key'));
}

class _FakeSender implements Sender {
  @override
  Future<MessageResult> deliver(BlazeMessage blazeMessage) async =>
      MessageResult(true, false);

  @override
  Future<BlazeMessage?> signalKeysChannel(BlazeMessage blazeMessage) async =>
      BlazeMessage(
        id: blazeMessage.id,
        action: blazeMessage.action,
        data: SignalKeyCount(preKeyCount: preKeyMinNum).toJson(),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OfflineClient implements Client {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
