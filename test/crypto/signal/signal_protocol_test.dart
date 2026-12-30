@TestOn('linux || mac-os')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app/crypto/signal/signal_database.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/crypto/signal/storage/mixin_sender_key_store.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

class _SlowSenderKeyStore extends MixinSenderKeyStore {
  new(super.db, this._delay);

  final Duration _delay;

  @override
  Future<void> storeSenderKey(
    SenderKeyName senderKeyName,
    SenderKeyRecord record,
  ) async {
    await Future<void>.delayed(_delay);
    await super.storeSenderKey(senderKeyName, record);
  }
}

void main() {
  late Directory signalDir;

  setUpAll(() {
    signalDir = Directory.systemTemp.createTempSync('signal-protocol-test-');
    mixinDocumentsDirectory = signalDir;
  });

  tearDownAll(() async {
    await SignalDatabase.get.close();
    if (signalDir.existsSync()) {
      await signalDir.delete(recursive: true);
    }
  });

  test('decrypting group message immediately after SIGNAL_KEY succeeds even with slow senderKeyStore', () async {
    const groupId = 'group-1';
    const senderId = 'sender-1';
    const receiverId = 'receiver-1';

    await SignalProtocol.initSignal(null);
    final receiver = SignalProtocol(receiverId)..init();
    receiver.senderKeyStore = _SlowSenderKeyStore(
      receiver.db,
      const Duration(milliseconds: 50),
    );

    final receiverIdentity = await receiver.mixinSignalProtocolStore
        .getIdentityKeyPair();
    final receiverRegistrationId = await receiver.mixinSignalProtocolStore
        .getLocalRegistrationId();
    final preKey = PreKeyRecord(1, Curve.generateKeyPair());
    await receiver.mixinSignalProtocolStore.storePreKey(preKey.id, preKey);
    final signedPreKey = generateSignedPreKey(receiverIdentity, 1);
    await receiver.mixinSignalProtocolStore.storeSignedPreKey(
      signedPreKey.id,
      signedPreKey,
    );

    final preKeyBundle = PreKeyBundle(
      receiverRegistrationId,
      SignalProtocol.defaultDeviceId,
      preKey.id,
      preKey.getKeyPair().publicKey,
      signedPreKey.id,
      signedPreKey.getKeyPair().publicKey,
      signedPreKey.signature,
      receiverIdentity.getPublicKey(),
    );

    final senderIdentity = generateIdentityKeyPair();
    final senderRegistrationId = generateRegistrationId(false);
    final senderProtocolStore = InMemorySignalProtocolStore(
      senderIdentity,
      senderRegistrationId,
    );
    final senderKeyStore = InMemorySenderKeyStore();

    const receiverAddress = SignalProtocolAddress(
      receiverId,
      SignalProtocol.defaultDeviceId,
    );
    await SessionBuilder.fromSignalStore(
      senderProtocolStore,
      receiverAddress,
    ).processPreKeyBundle(preKeyBundle);

    const senderAddress = SignalProtocolAddress(
      senderId,
      SignalProtocol.defaultDeviceId,
    );
    const senderKeyName = SenderKeyName(groupId, senderAddress);
    final distributionMessage = await GroupSessionBuilder(senderKeyStore)
        .create(senderKeyName);
    final keyCipher = await SessionCipher.fromStore(
      senderProtocolStore,
      receiverAddress,
    ).encrypt(distributionMessage.serialize());

    final expectedPlaintext = Uint8List.fromList(utf8.encode('hello group'));
    final groupCipherText = await GroupCipher(
      senderKeyStore,
      senderKeyName,
    ).encrypt(expectedPlaintext);

    await receiver.decrypt(
      groupId,
      senderId,
      keyCipher.getType(),
      keyCipher.serialize(),
      MessageCategory.signalKey,
      null,
      (_) {},
    );

    Uint8List? decrypted;
    await receiver.decrypt(
      groupId,
      senderId,
      CiphertextMessage.senderKeyType,
      groupCipherText,
      MessageCategory.signalText,
      null,
      (plainText) {
        decrypted = plainText;
      },
    );

    expect(decrypted, expectedPlaintext);
  });
}
