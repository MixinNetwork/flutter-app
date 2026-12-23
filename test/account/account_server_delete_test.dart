@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/ui/provider/multi_auth_provider.dart';
import 'package:flutter_app/ui/provider/setting_provider.dart';
import 'package:flutter_app/utils/attachment/attachment_util.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;

class _Auth extends Fake implements MultiAuthStateNotifier;

class _Settings extends Fake implements SettingChangeNotifier;

class _Fts extends FtsDatabase {
  new(super.e);

  Future<void> Function()? beforeDelete;

  @override
  Future<void> deleteByMessageIds(
    List<String> messageIds, {
    Future<Set<String>> Function(List<String> messageIds)? existing,
  }) async {
    await beforeDelete?.call();
    await super.deleteByMessageIds(messageIds, existing: existing);
  }
}

class _Attachments extends AttachmentUtilBase implements AttachmentUtil {
  new(super.mediaPath);

  @override
  Future<void> removeAttachmentJobsByParentId(String parentId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(EventBus.initialize);

  late Database database;
  late AccountServer server;
  late _Fts fts;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('account_delete_');
    addTearDown(() => dir.deleteSync(recursive: true));
    database = Database(
      MixinDatabase(NativeDatabase.memory()),
      fts = _Fts(NativeDatabase.memory()),
    );
    addTearDown(database.dispose);
    server =
        AccountServer(
            multiAuthNotifier: _Auth(),
            settingChangeNotifier: _Settings(),
            database: database,
            currentConversationId: () => null,
          )
          ..userId = 'me'
          ..attachmentUtil = _Attachments(dir.path);

    final db = database.mixinDatabase;
    await db
        .into(db.conversations)
        .insert(
          Conversation(
            conversationId: 'chat',
            category: ConversationCategory.group,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
        );
    for (final id in ['a', 'b']) {
      final message = Message(
        messageId: id,
        conversationId: 'chat',
        userId: 'user',
        category: MessageCategory.plainText,
        content: 'hello',
        status: MessageStatus.read,
        createdAt: DateTime.utc(2026),
      );
      await db.into(db.messages).insert(message);
      await database.ftsDatabase.insertFts(message);
    }
  });

  Future<List<String>> indexed() async => [
    for (final meta
        in await database.ftsDatabase
            .select(database.ftsDatabase.messagesMetas)
            .get())
      meta.messageId,
  ];

  Future<int> conversations() async =>
      (await database.mixinDatabase
              .select(database.mixinDatabase.conversations)
              .get())
          .length;

  test('deleting a message removes its index row', () async {
    await server.deleteMessage('a');
    expect(await indexed(), ['b']);
  });

  test('a deleted message that arrives again keeps its index row', () async {
    final db = database.mixinDatabase;
    final message = await database.messageDao.findMessageByMessageId('a');
    fts.beforeDelete = () async {
      await db.into(db.messages).insert(message!);
      await database.ftsMutationOwner.insertMessage(message);
    };
    await server.deleteMessage('a');
    expect(await indexed(), unorderedEquals(['a', 'b']));
  });

  for (final deleteConversation in [false, true]) {
    test('clearChat(deleteConversation: $deleteConversation)', () async {
      final progress = <(int, int)>[];
      await server.clearChat(
        'chat',
        deleteConversation: deleteConversation,
        onProgress: (deleted, total) => progress.add((deleted, total)),
      );
      expect(await indexed(), isEmpty);
      expect(await conversations(), deleteConversation ? 0 : 1);
      expect(progress, [(2, 2)]);
    });
  }
}
