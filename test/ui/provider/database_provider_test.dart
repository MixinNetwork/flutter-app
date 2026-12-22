@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/ui/provider/database_provider.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus, MessageStatus;
import 'package:path/path.dart' as p;

void main() {
  setUpAll(EventBus.initialize);

  test('opening the database drops an interrupted delete chat', () async {
    final documents = Directory.systemTemp.createTempSync('database_opener_');
    mixinDocumentsDirectory = documents;
    final account = Directory(p.join(documents.path, '10000'))..createSync();
    final media = File(
      p.join(account.path, 'Media', 'Images', 'chat', 'old.jpg'),
    )..createSync(recursive: true);

    final main = MixinDatabase(
      NativeDatabase(File(p.join(account.path, 'mixin.db'))),
    );
    final fts = FtsDatabase(
      NativeDatabase(File(p.join(account.path, 'fts.db'))),
    );
    await main
        .into(main.conversations)
        .insert(
          Conversation(
            conversationId: 'chat',
            category: ConversationCategory.group,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
        );
    final message = Message(
      messageId: 'old',
      conversationId: 'chat',
      userId: 'user',
      category: MessageCategory.plainImage,
      content: '',
      mediaUrl: 'old.jpg',
      status: MessageStatus.read,
      createdAt: DateTime.utc(2026),
    );
    await main.into(main.messages).insert(message);
    await fts.insertFts(message, 'caption');
    await fts.insertFts(message.copyWith(messageId: 'deleted'), 'caption');
    await main.customStatement(
      "INSERT INTO fts_pending_mutations VALUES ('deleted', 'delete', NULL)",
    );
    await main.customStatement(
      "INSERT INTO clear_chat_operations VALUES ('chat', 1)",
    );
    await main.close();
    await fts.close();

    final opener = DatabaseOpener.open('10000');
    addTearDown(opener.close);
    for (var i = 0; i < 500 && !opener.state.hasValue; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final db = opener.state.value!;
    final mixin = db.mixinDatabase;
    for (var i = 0; i < 500; i++) {
      final indexed = await db.ftsDatabase
          .select(db.ftsDatabase.messagesMetas)
          .get();
      final clears = await mixin.select(mixin.clearChatOperations).get();
      if (indexed.length == 1 && clears.isEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(await mixin.select(mixin.clearChatOperations).get(), isEmpty);
    expect(await mixin.select(mixin.messages).get(), hasLength(1));
    expect(await mixin.select(mixin.conversations).get(), hasLength(1));
    expect(media.existsSync(), isTrue);
    final index = db.ftsDatabase;
    expect(
      (await index.select(index.messagesMetas).get()).single.messageId,
      'old',
    );
  });
}
