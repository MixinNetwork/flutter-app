import 'dart:convert';

import 'package:flutter_app/blaze/blaze_message.dart';
import 'package:flutter_app/blaze/blaze_message_param.dart';
import 'package:flutter_app/blaze/blaze_signal_key_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

void main() {
  test('CREATE_SIGNAL_KEY_MESSAGES entries carry data_base64 only', () {
    // encryptSenderKey returns standard base64; these bytes need + and /.
    const encrypted = '+/8=';
    final bm = createSignalKeyMessage(
      createSignalKeyMessageParam('chat', [
        createBlazeSignalKeyMessage('recipient', encrypted, sessionId: 's'),
      ], 'checksum'),
    );

    final wire = jsonDecode(jsonEncode(bm)) as Map<String, dynamic>;
    final entry =
        ((wire['params'] as Map<String, dynamic>)['messages'] as List).single
            as Map<String, dynamic>;

    expect(entry, isNot(contains('data')));
    expect(entry['data_base64'], base64.decode(encrypted).base64RawUrlEncode());
    expect(entry['data_base64'], '-_8');
    expect(entry['recipient_id'], 'recipient');
    expect(entry['session_id'], 's');
  });
}
