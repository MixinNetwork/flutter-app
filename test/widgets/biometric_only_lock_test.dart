import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/account/security_key_value.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/provider/account_server_provider.dart';
import 'package:flutter_app/ui/setting/security_page.dart';
import 'package:flutter_app/utils/app_lifecycle.dart';
import 'package:flutter_app/utils/event_bus.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/widgets/auth.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/widgets/window/menus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:local_auth_platform_interface/local_auth_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

void main() {
  EventBus.initialize();
  final security = SecurityKeyValue.instance;
  final originalLocalAuth = LocalAuthPlatform.instance;

  Future<void> runWithSecurity(
    WidgetTester tester,
    Future<void> Function() body, {
    bool closeHive = true,
  }) async {
    late Directory directory;
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp('biolock_test');
      mixinDocumentsDirectory = directory;
      await security.init('1000');
    });
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
      appActiveListener.value = true;
      LocalAuthPlatform.instance = originalLocalAuth;
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        if (closeHive) {
          await security.delete();
          await Hive.close();
        }
        await directory.delete(recursive: true);
      });
    }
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
    await runWithSecurity(tester, () async {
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
    });
  });

  testWidgets('turning biometric-only off disables lock and resets duration', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.runAsync(() async {
        security
          ..biometric = true
          ..lockDuration = const Duration(minutes: 5);
      });
      expect(security.isAppLockEnabled, isTrue);
      expect(security.lockDuration, const Duration(minutes: 5));

      await tester.runAsync(() async {
        security.biometric = false;
        expect(await security.watchIsAppLockEnabled().first, isFalse);
      });

      expect(security.lockMode, const LockNone());
      expect(security.isAppLockEnabled, isFalse);
      expect(security.lockDuration, const Duration(minutes: 1));

      await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
      await tester.pumpAndSettle();

      expect(appLocked.value, isFalse);
      expect(find.text(Localization.current.useBiometric), findsNothing);
    });
  });

  testWidgets('watchLockMode emits updates after box changes', (tester) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      final emitted = <LockMode>[];
      late StreamSubscription<LockMode> subscription;
      await tester.runAsync(() async {
        subscription = security.watchLockMode().listen(emitted.add);
        await pumpEventQueue();
        security.biometric = true;
        await pumpEventQueue();
        security.biometric = false;
        await pumpEventQueue();
        await subscription.cancel();
      });

      expect(emitted, [
        const LockNone(),
        const LockBiometricOnly(),
        const LockNone(),
      ]);
    });
  });

  testWidgets(
    'macOS SecurityPage hides PIN for new users and keeps existing PIN',
    (tester) async {
      await runWithSecurity(tester, () async {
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
        expect(find.text(Localization.current.minute(1, 1)), findsOneWidget);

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
      });
    },
  );

  testWidgets(
    'Windows and Linux keep PIN flow and offer no biometric-only mode',
    (tester) async {
      await runWithSecurity(tester, () async {
        for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
          debugDefaultTargetPlatformOverride = platform;
          await tester.runAsync(() async {
            security.biometric = true;
          });

          expect(security.lockMode, const LockNone());
          expect(security.isAppLockEnabled, isFalse);

          await tester.pumpWidget(wrapWithApp(const SecurityPage()));
          await tester.pumpAndSettle();

          expect(
            find.text(Localization.current.screenPasscode),
            findsOneWidget,
          );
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
      });
    },
  );

  testWidgets('Touch ID cancel stays locked without unhandled exception', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.runAsync(() async {
        security.biometric = true;
      });

      final fakeAuth = _FakeLocalAuthPlatform()
        ..onAuthenticate = (_) async {
          throw const LocalAuthException(
            code: LocalAuthExceptionCode.userCanceled,
          );
        };
      LocalAuthPlatform.instance = fakeAuth;

      await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
      await tester.pumpAndSettle();
      expect(appLocked.value, isTrue);

      await tester.tap(find.text(Localization.current.useBiometric));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(appLocked.value, isTrue);

      // Button remains usable after a canceled attempt.
      fakeAuth.onAuthenticate = (_) async => true;
      await tester.tap(find.text(Localization.current.useBiometric));
      await tester.pumpAndSettle();
      expect(appLocked.value, isFalse);
    });
  });

  testWidgets('unmounting while biometric auth is pending does not throw', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.runAsync(() async {
        security.biometric = true;
      });

      final authCompleter = Completer<bool>();
      final fakeAuth = _FakeLocalAuthPlatform()
        ..onAuthenticate = (_) => authCompleter.future;
      LocalAuthPlatform.instance = fakeAuth;

      await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
      await tester.pumpAndSettle();
      expect(appLocked.value, isTrue);

      await tester.tap(find.text(Localization.current.useBiometric));
      await tester.pump();

      await tester.pumpWidget(const SizedBox());
      authCompleter.complete(true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('LockEvent.lock is ignored when lock mode is LockNone', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
      await tester.pumpAndSettle();
      expect(appLocked.value, isFalse);

      EventBus.instance.fire(LockEvent.lock);
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(appLocked.value, isFalse);
    });
  });

  testWidgets(
    'biometricOnly flag differs for biometric-only vs PIN+biometric',
    (tester) async {
      await runWithSecurity(tester, () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

        final recorded = <bool>[];
        final fakeAuth = _FakeLocalAuthPlatform()
          ..onAuthenticate = (options) async {
            recorded.add(options.biometricOnly);
            return true;
          };
        LocalAuthPlatform.instance = fakeAuth;

        await tester.runAsync(() async {
          security.biometric = true;
        });
        await tester.pumpWidget(
          wrapWithApp(const AuthGuard(child: SizedBox())),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(Localization.current.useBiometric));
        await tester.pumpAndSettle();
        expect(appLocked.value, isFalse);

        await tester.runAsync(() async {
          await security.setPasscode('739142');
        });
        EventBus.instance.fire(LockEvent.lock);
        await tester.runAsync(pumpEventQueue);
        await tester.pumpAndSettle();
        expect(appLocked.value, isTrue);

        await tester.tap(find.text(Localization.current.useBiometric));
        await tester.pumpAndSettle();
        expect(appLocked.value, isFalse);
        expect(recorded, [false, true]);
      });
    },
  );

  testWidgets('disabling lock mode while mounted unlocks the lock screen', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.runAsync(() async {
        security.biometric = true;
      });

      await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
      await tester.pumpAndSettle();
      expect(appLocked.value, isTrue);

      await tester.runAsync(() async {
        security.biometric = false;
        await pumpEventQueue();
      });
      await tester.pumpAndSettle();
      expect(appLocked.value, isFalse);
    });
  });

  testWidgets('auto-lock timer locks biometric-only user when inactive', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.runAsync(() async {
        security
          ..biometric = true
          ..lockDuration = const Duration(minutes: 1);
      });

      await tester.pumpWidget(wrapWithApp(const AuthGuard(child: SizedBox())));
      await tester.pumpAndSettle();
      expect(appLocked.value, isTrue);

      EventBus.instance.fire(LockEvent.unlock);
      await tester.runAsync(pumpEventQueue);
      await tester.pumpAndSettle();
      expect(appLocked.value, isFalse);

      appActiveListener.value = false;
      await tester.pump(const Duration(seconds: 30));
      expect(appLocked.value, isFalse);

      await tester.pump(const Duration(seconds: 31));
      expect(appLocked.value, isTrue);
    });
  });

  testWidgets('SecurityPage shows auto-lock duration on the very first frame', (
    tester,
  ) async {
    await runWithSecurity(tester, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.runAsync(() async {
        security.biometric = true;
      });

      await tester.pumpWidget(wrapWithApp(const SecurityPage()));
      expect(find.text(Localization.current.minute(1, 1)), findsOneWidget);
      expect(find.text(Localization.current.disabled), findsNothing);
    });
  });

  testWidgets(
    'MacosMenuBar enables Lock for biometric-only user and disables for LockNone',
    (tester) async {
      await runWithSecurity(tester, () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        Object? lastMenus;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.menu,
          (call) async {
            if (call.method == 'Menu.setMenus') {
              lastMenus = call.arguments;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.menu,
            null,
          ),
        );

        bool? findLockEnabled(Object? node) {
          if (node is Map) {
            if (node['label'] == Localization.current.lock) {
              return node['enabled'] as bool?;
            }
            for (final value in node.values) {
              final found = findLockEnabled(value);
              if (found != null) return found;
            }
          } else if (node is List) {
            for (final item in node) {
              final found = findLockEnabled(item);
              if (found != null) return found;
            }
          }
          return null;
        }

        await tester.pumpWidget(
          wrapWithApp(const MacosMenuBar(child: SizedBox())),
        );
        await tester.pumpAndSettle();
        expect(findLockEnabled(lastMenus), isFalse);

        await tester.runAsync(() async {
          security.biometric = true;
          await pumpEventQueue();
        });
        await tester.pumpAndSettle();
        expect(findLockEnabled(lastMenus), isTrue);
      });
    },
    skip: !Platform.isMacOS,
  );

  // Kept last: tapping CupertinoSwitch triggers Hive box.put inside FakeAsync,
  // whose write lock blocks subsequent Hive.close/deleteFromDisk in runAsync.
  testWidgets('macOS SecurityPage biometric switch enables biometric-only', (
    tester,
  ) async {
    await runWithSecurity(tester, closeHive: false, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final fakeAuth = _FakeLocalAuthPlatform()..available = true;
      LocalAuthPlatform.instance = fakeAuth;

      await tester.pumpWidget(wrapWithApp(const SecurityPage()));
      await tester.pumpAndSettle();

      expect(find.text(Localization.current.screenPasscode), findsNothing);
      expect(find.text(Localization.current.biometricUnlock), findsOneWidget);
      expect(find.text(Localization.current.autoLock), findsNothing);

      await tester.tap(find.byType(CupertinoSwitch));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(security.biometric, isTrue);
      expect(find.text(Localization.current.autoLock), findsOneWidget);
      expect(find.text(Localization.current.minute(1, 1)), findsOneWidget);
    });
  });
}

class _FakeLocalAuthPlatform extends LocalAuthPlatform
    with MockPlatformInterfaceMixin {
  bool available = false;
  Future<bool> Function(AuthenticationOptions options)? onAuthenticate;

  @override
  Future<bool> deviceSupportsBiometrics() async => available;

  @override
  Future<bool> isDeviceSupported() async => available;

  @override
  Future<List<BiometricType>> getEnrolledBiometrics() async =>
      available ? const [BiometricType.fingerprint] : const [];

  @override
  Future<bool> authenticate({
    required String localizedReason,
    required Iterable<AuthMessages> authMessages,
    AuthenticationOptions options = const AuthenticationOptions(),
  }) {
    final handler = onAuthenticate;
    if (handler != null) return handler(options);
    return Future.syncValue(false);
  }

  @override
  Future<bool> stopAuthentication() async => true;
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
