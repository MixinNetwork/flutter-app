import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/db/dao/conversation_dao.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/home/chat/chat_bar.dart';
import 'package:flutter_app/ui/home/chat_slide_page/chat_info_page.dart';
import 'package:flutter_app/ui/provider/account_server_provider.dart';
import 'package:flutter_app/ui/provider/conversation_provider.dart';
import 'package:flutter_app/ui/provider/database_provider.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/widgets/toast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    hide Conversation, User;
import 'package:overlay_support/overlay_support.dart' hide Toast;

const _selfUserId = '00000000-0000-0000-0000-000000000000';
const _userId = '11111111-1111-1111-1111-111111111111';
const _singleConvId = '22222222-2222-2222-2222-222222222222';
const _groupConvId = '33333333-3333-3333-3333-333333333333';

class _ReadyDatabase extends DatabaseOpener {
  new(Database database) {
    state = AsyncValue.data(database);
  }
}

class _ReadyAccountServer extends AccountServerOpener {
  new(AccountServer server) {
    state = AsyncValue.data(server);
  }
}

class _FakeAccountServer implements AccountServer {
  new(this.database);

  @override
  final Database database;

  @override
  String get userId => _selfUserId;

  @override
  Future<void> refreshConversation(
    String conversationId, {
    bool checkCurrentUserExist = false,
  }) async {}

  @override
  Future<List<User>?> refreshUsers(
    List<String> ids, {
    bool force = false,
  }) async => const [];

  @override
  Future<void> loadFavoriteApps(String userId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrapPage(Database database, ConversationState state) => ProviderScope(
  overrides: [
    databaseProvider.overrideWith((_) => _ReadyDatabase(database)),
    accountServerProvider.overrideWith(
      (_) => _ReadyAccountServer(_FakeAccountServer(database)),
    ),
  ],
  child: OverlaySupport.global(
    child: BrightnessData(
      value: 0,
      brightnessThemeData: lightBrightnessThemeData,
      child: MaterialApp(
        localizationsDelegates: const [Localization.delegate],
        supportedLocales: Localization.delegate.supportedLocales,
        home: ChatInfoPage(state),
      ),
    ),
  ),
);

void main() {
  setUpAll(() async {
    await initializeDateFormatting();
  });

  testWidgets(
    'alt-clicking avatar in single chat copies user link and shows toast',
    (tester) async {
      final mixinDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      final database = Database(mixinDb, ftsDb);
      addTearDown(database.dispose);

      const user = User(
        userId: _userId,
        identityNumber: '10001',
        fullName: 'Alice',
        biography: '',
      );
      await mixinDb.into(mixinDb.users).insert(user);
      await mixinDb
          .into(mixinDb.conversations)
          .insert(
            Conversation(
              conversationId: _singleConvId,
              ownerId: _userId,
              category: ConversationCategory.contact,
              announcement: '',
              createdAt: DateTime.utc(2026),
              status: ConversationStatus.success,
            ),
          );

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        _wrapPage(
          database,
          const ConversationState(
            conversationId: _singleConvId,
            refreshKey: 0,
            userId: _userId,
            user: user,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ConversationAvatar), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      await tester.tap(find.byType(ConversationAvatar));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();

      expect(copied, 'mixin://users/$_userId');
      expect(find.text('Successful'), findsOneWidget);

      Toast.dismiss();
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'alt-clicking avatar in group chat copies conversation link and shows toast',
    (tester) async {
      final mixinDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      final database = Database(mixinDb, ftsDb);
      addTearDown(database.dispose);

      final groupItem = ConversationItem(
        conversationId: _groupConvId,
        category: ConversationCategory.group,
        groupName: 'Group',
        status: ConversationStatus.success,
        ownerVerified: false,
        ownerIdentityNumber: '0',
        createdAt: DateTime.utc(2026),
        mentionCount: 0,
      );
      await mixinDb
          .into(mixinDb.conversations)
          .insert(
            Conversation(
              conversationId: _groupConvId,
              ownerId: _selfUserId,
              category: ConversationCategory.group,
              name: 'Group',
              announcement: '',
              createdAt: DateTime.utc(2026),
              status: ConversationStatus.success,
            ),
          );

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        _wrapPage(
          database,
          ConversationState(
            conversationId: _groupConvId,
            refreshKey: 0,
            conversation: groupItem,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ConversationAvatar), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(ConversationAvatar)),
      );
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(copied, 'mixin://conversations/$_groupConvId');
      expect(find.text('Successful'), findsOneWidget);

      Toast.dismiss();
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'clicking avatar in chat info without Alt does not copy or show toast',
    (tester) async {
      final mixinDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      final database = Database(mixinDb, ftsDb);
      addTearDown(database.dispose);

      const user = User(
        userId: _userId,
        identityNumber: '10001',
        fullName: 'Alice',
        biography: '',
      );
      await mixinDb.into(mixinDb.users).insert(user);
      await mixinDb
          .into(mixinDb.conversations)
          .insert(
            Conversation(
              conversationId: _singleConvId,
              ownerId: _userId,
              category: ConversationCategory.contact,
              announcement: '',
              createdAt: DateTime.utc(2026),
              status: ConversationStatus.success,
            ),
          );

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        _wrapPage(
          database,
          const ConversationState(
            conversationId: _singleConvId,
            refreshKey: 0,
            userId: _userId,
            user: user,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ConversationAvatar), findsOneWidget);

      await tester.tap(find.byType(ConversationAvatar));
      await tester.pump();

      expect(copied, isNull);
      expect(find.text('Successful'), findsNothing);
    },
  );
}
