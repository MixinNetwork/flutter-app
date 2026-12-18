import 'package:flutter/services.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/provider/multi_auth_provider.dart';
import 'package:flutter_app/utils/reg_exp_utils.dart';
import 'package:flutter_app/utils/uri_utils.dart';
import 'package:flutter_app/widgets/app_info_dialog.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:overlay_support/overlay_support.dart';
import 'package:package_info_plus/package_info_plus.dart';

Account _buildAccount({required String phone, bool hasSafe = true}) => Account(
  userId: 'user-1',
  identityNumber: '10001',
  phone: phone,
  biography: '',
  relationship: null,
  muteUntil: '',
  createdAt: DateTime.utc(2024),
  isVerified: false,
  isScam: false,
  sessionId: 'session-1',
  pinTokenBase64: '',
  codeId: '',
  codeUrl: '',
  deviceStatus: 'normal',
  hasSafe: hasSafe,
  hasPin: true,
  hasEmergencyContact: false,
  receiveMessageSource: 'EVERYBODY',
  acceptConversationSource: 'EVERYBODY',
  acceptSearchSource: 'EVERYBODY',
  fiatCurrency: 'USD',
  transferNotificationThreshold: 0,
  transferConfirmationThreshold: 100,
  tipCounter: 0,
  tipKeyBase64: '',
);

void main() {
  test('isInfo matches mixin://info case-insensitively only', () {
    for (final url in [
      'mixin://info',
      'Mixin://info',
      'MIXIN://INFO',
      'mixin://info/',
      'mixin://info?foo=bar',
    ]) {
      expect(Uri.parse(url).isInfo, isTrue, reason: url);
      expect(uriRegExp.stringMatch(url), url, reason: url);
    }

    for (final url in [
      'mixin://information',
      'mixin://users/123',
      'https://mixin.one/info',
      'https://example.com/info',
    ]) {
      expect(Uri.parse(url).isInfo, isFalse, reason: url);
    }

    expect(Uri.parse('https://mixin.one/info').isMixinActionUrl, isFalse);
  });

  test('formatAppInfo formats phone, anonymous, and signed-out states', () {
    final packageInfo = PackageInfo(
      appName: 'Mixin',
      packageName: 'one.mixin.messenger',
      version: '7.1.6',
      buildNumber: '637',
    );

    final withPhone = formatAppInfo(
      packageInfo: packageInfo,
      deviceId: 'device-1',
      platform: 'macos',
      locale: 'en_US',
      userAgent: 'Mixin/7.1.6 (Flutter macOS 15.6; en_US)',
      deviceEntries: const [MapEntry('Model', 'MacBook Pro (Mac16,1)')],
      account: _buildAccount(phone: '+1234567890'),
    );
    expect(withPhone, contains('App Version: 7.1.6(637)'));
    expect(withPhone, contains('App ID: one.mixin.messenger'));
    expect(withPhone, contains('Device ID: device-1'));
    expect(withPhone, contains('Model: MacBook Pro (Mac16,1)'));
    expect(withPhone, contains('User ID: user-1'));
    expect(withPhone, contains('Is Anonymous: false'));
    expect(withPhone, contains('Has Phone: true'));
    expect(withPhone, contains('Has Safe: true'));
    expect(withPhone, isNot(contains('+1234567890')));

    final anonymous = formatAppInfo(
      packageInfo: packageInfo,
      deviceId: 'device-1',
      platform: 'macos',
      locale: 'en_US',
      account: _buildAccount(phone: '+XIN12345', hasSafe: false),
    );
    expect(anonymous, contains('Is Anonymous: true'));
    expect(anonymous, contains('Has Phone: false'));
    expect(anonymous, contains('Has Safe: false'));

    final signedOut = formatAppInfo(
      packageInfo: packageInfo,
      deviceId: 'device-1',
      platform: 'linux',
      locale: 'en_US',
    );
    expect(signedOut, contains('App Version: 7.1.6(637)'));
    expect(signedOut, isNot(contains('User ID:')));
  });

  testWidgets(
    'openUri opens app info dialog for Mixin://info and copies text',
    (tester) async {
      PackageInfo.setMockInitialValues(
        appName: 'Mixin',
        packageName: 'one.mixin.messenger',
        version: '7.1.6',
        buildNumber: '637',
        buildSignature: '',
      );
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText =
                (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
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

      late BuildContext capturedContext;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            multiAuthStateNotifierProvider.overrideWith(
              (_) => MultiAuthStateNotifier(
                MultiAuthState(
                  auths: {
                    AuthState(
                      account: _buildAccount(phone: '+1234567890'),
                      privateKey: 'private-key',
                    ),
                  },
                ),
              ),
            ),
          ],
          child: BrightnessData(
            value: 0,
            brightnessThemeData: lightBrightnessThemeData,
            child: OverlaySupport.global(
              child: MaterialApp(
                localizationsDelegates: const [Localization.delegate],
                supportedLocales: Localization.delegate.supportedLocales,
                home: Builder(
                  builder: (context) {
                    capturedContext = context;
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      var handled = false;
      await tester.runAsync(() async {
        final openFuture = openUri(capturedContext, 'Mixin://info');
        // Wait for async platform info collection before pumping the dialog.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();

        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Close'), findsOneWidget);

        await tester.tap(find.text('Copy'));
        await tester.pumpAndSettle();

        handled = await openFuture;
      });

      expect(handled, isTrue);
      expect(copiedText, isNotNull);
      expect(copiedText, contains('App Version:'));
      expect(copiedText, contains('App ID:'));
      expect(copiedText, contains('Device ID:'));
      expect(copiedText, contains('User ID: user-1'));
      expect(copiedText, contains('Identity Number: 10001'));
      expect(copiedText, contains('Is Anonymous: false'));
      expect(copiedText, contains('Has Phone: true'));
      expect(copiedText, contains('Has Safe: true'));
      expect(find.text('Copy'), findsNothing);
      // Let the toast dismiss timer settle.
      await tester.pump(const Duration(seconds: 2));
    },
  );
}
