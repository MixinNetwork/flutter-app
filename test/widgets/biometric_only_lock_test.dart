import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/account/security_key_value.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/provider/account_server_provider.dart';
import 'package:flutter_app/ui/setting/security_page.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/widgets/auth.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  EventBus.initialize();
  final security = SecurityKeyValue.instance;

  Future<Directory> initSecurity(WidgetTester tester) async {
    late Directory directory;
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp('biolock_test');
      mixinDocumentsDirectory = directory;
      await security.init('1000');
    });
    return directory;
  }

  Future<void> disposeSecurity(WidgetTester tester, Directory directory) async {
    debugDefaultTargetPlatformOverride = null;
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await security.delete();
      await Hive.close();
      await directory.delete(recursive: true);
    });
  }

  Widget wrapWithApp(Widget child) => ProviderScope(
    overrides: [
      accountServerProvider.overrideWith((ref) => _ReadyAccountServer()),
    ],
    child: BrightnessData(
      value: 0,
      brightnessThemeData: lightBrightnessThemeData,
      child: MaterialApp(
        localizationsDelegates: const [Localization.delegate],
        home: child,
      ),
    ),
  );

  testWidgets('macOS biometric-only user enables lock and shows no PIN field', (
    tester,
  ) async {
    final directory = await initSecurity(tester);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await tester.runAsync(() async {
      security.biometric = true;
      expect(await security.watchIsAppLockEnabled().first, isTrue);
    });

    expect(security.lockMode, const LockBiometricOnly());
    expect(security.isAppLockEnabled, isTrue);

    await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
    await tester.pumpAndSettle();

    expect(appLocked.value, isTrue);
    expect(find.byType(EditableText), findsNothing);
    expect(find.text(Localization.current.useBiometric), findsOneWidget);
    expect(
      find.text(Localization.current.unlockMixinMessenger),
      findsOneWidget,
    );

    await disposeSecurity(tester, directory);
  });

  testWidgets('turning biometric-only off disables lock', (tester) async {
    final directory = await initSecurity(tester);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await tester.runAsync(() async {
      security
        ..biometric = true
        ..lockDuration = const Duration(minutes: 5);
    });
    expect(security.isAppLockEnabled, isTrue);

    await tester.runAsync(() async {
      security.biometric = false;
      expect(await security.watchIsAppLockEnabled().first, isFalse);
    });

    expect(security.lockMode, const LockNone());
    expect(security.isAppLockEnabled, isFalse);

    await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
    await tester.pumpAndSettle();

    expect(appLocked.value, isFalse);
    expect(find.text(Localization.current.useBiometric), findsNothing);

    await disposeSecurity(tester, directory);
  });

  testWidgets('macOS SecurityPage hides PIN for new users and keeps existing PIN', (
    tester,
  ) async {
    final directory = await initSecurity(tester);
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

    await tester.pumpWidget(wrapWithApp(const SecurityPage()));
    await tester.pumpAndSettle();

    expect(find.text(Localization.current.screenPasscode), findsNothing);
    expect(find.text(Localization.current.biometricUnlock), findsOneWidget);
    expect(find.text(Localization.current.autoLock), findsNothing);

    await tester.runAsync(() async {
      security.biometric = true;
    });
    await tester.pumpAndSettle();
    expect(find.text(Localization.current.autoLock), findsOneWidget);

    await tester.runAsync(() async {
      await security.setPasscode('739142');
    });
    await tester.pumpAndSettle();

    expect(security.lockMode, const LockPasscode(biometric: true));
    expect(find.text(Localization.current.screenPasscode), findsOneWidget);
    expect(find.text(Localization.current.biometric), findsOneWidget);
    expect(find.text(Localization.current.autoLock), findsOneWidget);

    // Turning PIN off on macOS does not allow setting a new PIN.
    await tester.runAsync(() async {
      await security.setPasscode(null);
    });
    await tester.pumpAndSettle();

    expect(security.lockMode, const LockNone());
    expect(find.text(Localization.current.screenPasscode), findsNothing);
    expect(find.text(Localization.current.biometricUnlock), findsOneWidget);

    await disposeSecurity(tester, directory);
  });

  testWidgets('Windows and Linux keep PIN flow and offer no biometric-only mode', (
    tester,
  ) async {
    final directory = await initSecurity(tester);
    for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
      debugDefaultTargetPlatformOverride = platform;
      await tester.runAsync(() async {
        security.biometric = true;
      });

      expect(security.lockMode, const LockNone());
      expect(security.isAppLockEnabled, isFalse);

      await tester.pumpWidget(wrapWithApp(const SecurityPage()));
      await tester.pumpAndSettle();

      expect(find.text(Localization.current.screenPasscode), findsOneWidget);
      expect(find.text(Localization.current.biometricUnlock), findsNothing);

      await tester.runAsync(() async {
        await security.setPasscode('739142');
      });
      await tester.pumpAndSettle();

      expect(security.lockMode, const LockPasscode(biometric: true));
      expect(security.isAppLockEnabled, isTrue);

      await tester.runAsync(() async {
        await security.setPasscode(null);
      });
      await tester.pumpWidget(const SizedBox());
    }
    await disposeSecurity(tester, directory);
  });
}

class _ReadyAccountServer extends AccountServerOpener {
  new() {
    state = AsyncValue.data(_FakeAccountServer());
  }
}

class _FakeAccountServer implements AccountServer {
  @override
  Future<void> stop() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
