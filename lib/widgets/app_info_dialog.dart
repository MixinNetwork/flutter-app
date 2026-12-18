import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import '../utils/platform.dart';
import '../utils/system/package_info.dart';
import 'dialog.dart';
import 'high_light_text.dart';
import 'toast.dart';

Future<void> showAppInfoDialog(BuildContext context) async {
  final account = context.account;
  final content = await buildAppInfoText(account: account);
  if (!context.mounted) return;
  await showMixinDialog<void>(
    context: context,
    child: _AppInfoDialog(content: content),
  );
}

Future<String> buildAppInfoText({Account? account}) async {
  final (packageInfo, deviceId, userAgent, deviceEntries) = await (
    getPackageInfo(),
    getDeviceId(),
    generateUserAgent(),
    _getDeviceEntries(),
  ).wait;

  return formatAppInfo(
    packageInfo: packageInfo,
    deviceId: deviceId,
    platform: Platform.operatingSystem,
    locale: Platform.localeName,
    userAgent: userAgent,
    deviceEntries: deviceEntries,
    account: account,
  );
}

@visibleForTesting
String formatAppInfo({
  required PackageInfo packageInfo,
  required String deviceId,
  required String platform,
  required String locale,
  String? userAgent,
  List<MapEntry<String, String>> deviceEntries = const [],
  Account? account,
}) {
  final phone = account?.phone.trim() ?? '';
  final hasPhone = phone.isNotEmpty && !phone.toUpperCase().startsWith('+XIN');

  final entries = <MapEntry<String, String>>[
    MapEntry('App Version', packageInfo.versionAndBuildNumber),
    MapEntry('App ID', packageInfo.packageName),
    MapEntry('Device ID', deviceId),
    MapEntry('Platform', platform),
    ...deviceEntries,
    MapEntry('Locale', locale),
    if (account != null) ...[
      MapEntry('User ID', account.userId),
      MapEntry('Identity Number', account.identityNumber),
      MapEntry('Session ID', account.sessionId),
      MapEntry('Is Anonymous', '${!hasPhone}'),
      MapEntry('Has Phone', '$hasPhone'),
      MapEntry('Has Safe', '${account.hasSafe}'),
      MapEntry('Has PIN', '${account.hasPin}'),
      MapEntry('Device Status', account.deviceStatus),
    ],
    if (userAgent != null && userAgent.isNotEmpty)
      MapEntry('User-agent', userAgent),
  ];

  return entries.map((entry) => '${entry.key}: ${entry.value}').join('\n');
}

Future<List<MapEntry<String, String>>> _getDeviceEntries() async {
  try {
    final deviceInfo = DeviceInfoPlugin();
    if (Platform.isMacOS) {
      final info = await deviceInfo.macOsInfo;
      final model = info.modelName.isNotEmpty && info.modelName != info.model
          ? '${info.modelName} (${info.model})'
          : info.model;
      return [
        MapEntry('Model', model),
        MapEntry('Arch', info.arch),
        MapEntry(
          'OS Version',
          '${info.majorVersion}.${info.minorVersion}.${info.patchVersion} (${info.osRelease})',
        ),
        MapEntry('Kernel', info.kernelVersion),
      ];
    }
    if (Platform.isWindows) {
      final info = await deviceInfo.windowsInfo;
      final displayVersion = info.displayVersion.isNotEmpty
          ? ' (${info.displayVersion})'
          : '';
      return [
        MapEntry('OS', info.productName),
        MapEntry(
          'OS Version',
          '${info.majorVersion}.${info.minorVersion}.${info.buildNumber}$displayVersion',
        ),
        if (info.editionId.isNotEmpty) MapEntry('Edition', info.editionId),
        if (info.buildLab.isNotEmpty) MapEntry('Build Lab', info.buildLab),
      ];
    }
    if (Platform.isLinux) {
      final info = await deviceInfo.linuxInfo;
      final version = info.version ?? info.versionId;
      return [
        MapEntry('OS', info.prettyName),
        MapEntry('ID', info.id),
        if (version != null && version.isNotEmpty) MapEntry('Version', version),
        MapEntry('OS Version', Platform.operatingSystemVersion),
      ];
    }
    if (Platform.isAndroid) {
      final info = await deviceInfo.androidInfo;
      return [
        MapEntry('Brand', info.brand),
        MapEntry('Model', info.model),
        MapEntry('ID', info.id),
        MapEntry('SDK', '${info.version.sdkInt}'),
        MapEntry('Incremental', info.version.incremental),
        MapEntry('Version Code', info.version.release),
      ];
    }
    if (Platform.isIOS) {
      final info = await deviceInfo.iosInfo;
      final model =
          info.modelName.isNotEmpty && info.modelName != info.utsname.machine
          ? '${info.modelName} (${info.utsname.machine})'
          : info.model;
      return [
        MapEntry('Model', model),
        MapEntry('OS Version', '${info.systemName} ${info.systemVersion}'),
      ];
    }
  } catch (error, stack) {
    e('failed to get device info. $error $stack');
  }
  return [MapEntry('OS Version', Platform.operatingSystemVersion)];
}

class _AppInfoDialog extends StatelessWidget {
  const new({required this.content});

  final String content;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    child: ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: 400,
        maxWidth: 520,
        maxHeight: MediaQuery.sizeOf(context).height * 0.75,
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: CustomSelectableText(
                  content,
                  textMatchers: const [],
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.5,
                    color: context.theme.text,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                MixinButton(
                  backgroundTransparent: true,
                  onTap: () => Navigator.pop(context),
                  child: Text(context.l10n.close),
                ),
                const SizedBox(width: 4),
                MixinButton(
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: content));
                    showToastSuccessful();
                    if (context.mounted) {
                      Navigator.pop(context);
                    }
                  },
                  child: Text(context.l10n.copy),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
