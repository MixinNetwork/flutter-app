@TestOn('linux || mac-os')
library;

import 'package:drift/native.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/core/conversation/conversation_list_store.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/ui/provider/chat_navigation_intent_provider.dart';
import 'package:flutter_app/ui/provider/conversation_provider.dart';
import 'package:flutter_app/ui/provider/major_navigation_provider.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus;

class _AccountServer extends Fake implements AccountServer {
  new(this.database);

  @override
  final Database database;

  @override
  late final conversationListStore = ConversationListStore(
    database.mixinDatabase,
  );

  @override
  String get userId => 'me';

  @override
  void selectConversation(String? conversationId) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(EventBus.initialize);

  test('only the deletion of the selected chat unselects it', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    addTearDown(database.dispose);
    final db = database.mixinDatabase;
    await db
        .into(db.users)
        .insert(const User(userId: 'owner', identityNumber: '1'));
    for (final id in ['a', 'b']) {
      await db
          .into(db.conversations)
          .insert(
            Conversation(
              conversationId: id,
              ownerId: 'owner',
              category: ConversationCategory.group,
              createdAt: DateTime.utc(2026),
              lastMessageCreatedAt: DateTime.utc(2026),
              status: ConversationStatus.success,
            ),
          );
    }
    final server = _AccountServer(database);
    addTearDown(server.conversationListStore.close);
    await server.conversationListStore.start();
    expect(server.conversationListStore.items, hasLength(2));
    final navigation = MajorNavigationNotifier();
    final chats = ConversationStateNotifier(
      accountServer: server,
      majorNavigationNotifier: navigation,
      chatNavigationIntentNotifier: ChatNavigationIntentNotifier(),
    )..focus(const ConversationState(conversationId: 'a', refreshKey: 1));
    addTearDown(chats.dispose);
    String? selected;
    chats.addListener((state) => selected = state?.conversationId);
    navigation.open(MajorNavigationDestination.dataAndStorageUsagePage);

    await db.conversationDao.deleteEmptyConversation('b');
    await pumpEventQueue();
    expect(server.conversationListStore.items, hasLength(1));
    expect(selected, 'a');

    await db.conversationDao.deleteEmptyConversation('a');
    await pumpEventQueue();
    expect(selected, isNull);
    expect(navigation.state.entries.map((entry) => entry.destination), [
      MajorNavigationDestination.dataAndStorageUsagePage,
    ]);
  });
}
