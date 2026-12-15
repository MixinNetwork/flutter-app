@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_app/blaze/blaze.dart';
import 'package:flutter_app/blaze/blaze_message.dart';
import 'package:flutter_app/blaze/blaze_message_param.dart';
import 'package:flutter_app/blaze/vo/plain_json_message.dart';
import 'package:flutter_app/constants/constants.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/mixin_api_client.dart';
import 'package:flutter_app/workers/sender.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

void main() {
  test(
    'sendNoKeyMessage encodes a valid JSON payload with action NO_KEY',
    () async {
      final database = Database(
        MixinDatabase(NativeDatabase.memory()),
        FtsDatabase(NativeDatabase.memory()),
      );
      addTearDown(database.dispose);

      final blaze = _CapturingBlaze();
      final sender = Sender(
        SignalProtocol('account'),
        blaze,
        _OfflineClient(),
        '11111111-1111-4111-8111-111111111111',
        'account',
        database,
        upgradeGate: ApiUpgradeGate(),
      );

      await sender.sendNoKeyMessage('conversation', 'recipient');

      final message = await blaze.sent.future.timeout(
        const Duration(seconds: 2),
      );
      final params = message.params as BlazeMessageParam;
      expect(params.conversationId, 'conversation');
      expect(params.recipientId, 'recipient');
      expect(params.category, MessageCategory.plainJson);

      final decoded = jsonDecode(
        utf8.decode(base64.decode(base64.normalize(params.dataBase64!))),
      ) as Map<String, dynamic>;
      expect(decoded['action'], kNoKey);
      expect(PlainJsonMessage.fromJson(decoded).action, kNoKey);
    },
  );
}

class _CapturingBlaze implements Blaze {
  final Completer<BlazeMessage> sent = Completer<BlazeMessage>();

  @override
  Future<BlazeMessage?> sendMessage(BlazeMessage blazeMessage) async {
    if (!sent.isCompleted) {
      sent.complete(blazeMessage);
    }
    return BlazeMessage(id: blazeMessage.id, action: blazeMessage.action);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OfflineClient implements Client {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
