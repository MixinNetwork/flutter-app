import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/provider/account_server_provider.dart';
import 'package:flutter_app/widgets/avatar_view/avatar_view.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/widgets/toast.dart';
import 'package:flutter_app/widgets/user/user_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:overlay_support/overlay_support.dart' hide Toast;

const _selfUserId = '00000000-0000-0000-0000-000000000000';
const _userId = '11111111-1111-1111-1111-111111111111';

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
  Future<List<User>?> refreshUsers(
    List<String> ids, {
    bool force = false,
  }) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'alt-clicking avatar copies user link even if Alt is released before pointer up and shows toast',
    (tester) async {
      final mixinDb = MixinDatabase(NativeDatabase.memory());
      final ftsDb = FtsDatabase(NativeDatabase.memory());
      final database = Database(mixinDb, ftsDb);
      addTearDown(database.dispose);

      await mixinDb
          .into(mixinDb.users)
          .insert(
            const User(
              userId: _userId,
              identityNumber: '10001',
              fullName: 'Alice',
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
        ProviderScope(
          overrides: [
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
                home: const Scaffold(
                  body: UserDialog(userId: _userId, refreshUser: false),
                ),
              ),
            ),
          ),
        ),
      );

      for (
        var i = 0;
        i < 10 && find.byType(AvatarWidget).evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(AvatarWidget), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(AvatarWidget)),
      );
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(copied, 'mixin://users/$_userId');
      expect(find.text('Successful'), findsOneWidget);

      Toast.dismiss();
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets('clicking avatar without Alt does not copy or show toast', (
    tester,
  ) async {
    final mixinDb = MixinDatabase(NativeDatabase.memory());
    final ftsDb = FtsDatabase(NativeDatabase.memory());
    final database = Database(mixinDb, ftsDb);
    addTearDown(database.dispose);

    await mixinDb
        .into(mixinDb.users)
        .insert(
          const User(
            userId: _userId,
            identityNumber: '10001',
            fullName: 'Alice',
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
      ProviderScope(
        overrides: [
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
              home: const Scaffold(
                body: UserDialog(userId: _userId, refreshUser: false),
              ),
            ),
          ),
        ),
      ),
    );

    for (
      var i = 0;
      i < 10 && find.byType(AvatarWidget).evaluate().isEmpty;
      i++
    ) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(AvatarWidget), findsOneWidget);

    await tester.tap(find.byType(AvatarWidget));
    await tester.pump();

    expect(copied, isNull);
    expect(find.text('Successful'), findsNothing);
  });
}
