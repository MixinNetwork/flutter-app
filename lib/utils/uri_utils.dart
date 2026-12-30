import 'package:flutter/widgets.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:url_launcher/url_launcher.dart';

import '../constants/constants.dart';
import '../crypto/uuid/uuid.dart';
import '../db/mixin_database.dart' hide User;
import '../enum/encrypt_category.dart';
import '../ui/home/conversation/conversation_focus.dart';
import '../widgets/app_info_dialog.dart';
import '../widgets/conversation/conversation_dialog.dart';
import '../widgets/dialog.dart';
import '../widgets/message/item/action_card/action_card_data.dart';
import '../widgets/message/item/transfer/transfer_page.dart';
import '../widgets/message/send_message_dialog/send_message_dialog.dart';
import '../widgets/payment/multisigs_payment_dialog.dart';
import '../widgets/toast.dart';
import '../widgets/unknown_mixin_url_dialog.dart';
import '../widgets/user/user_dialog.dart';
import 'extension/extension.dart';
import 'logger.dart';
import 'web_view/web_view_interface.dart';

// Try open url in app webview.
// fallback to launch system browser if WebView is not available.
Future<bool> openUriWithWebView(
  BuildContext context,
  String text, {
  String? title,
  String? conversationId,
  AppCardData? appCardData,
  String? appId,
}) => openUri(
  context,
  text,
  fallbackHandler: (uri) async {
    if (await MixinWebView.instance.isWebViewRuntimeAvailable()) {
      final app = appId == null
          ? null
          : await context.database.appDao.findAppById(appId);
      if (!context.mounted) return true;
      await MixinWebView.instance.openWebViewWindowWithUrl(
        context,
        uri.toString(),
        conversationId: conversationId,
        title: title,
        app: app,
        appCardData: appCardData,
      );
      return true;
    }
    return await launchUrl(uri);
  },
);

Future<bool> openUri(
  BuildContext context,
  String text, {
  Future<bool> Function(Uri uri) fallbackHandler = launchUrl,
  App? app,
  // The conversation the link was opened from, where a text send link
  // without a destination goes instead of the one the main window shows.
  String? conversationId,
  // For links a page may open without a click: messages are sent only once
  // confirmed.
  bool confirmSend = false,
}) async {
  final uri = Uri.parse(text);
  if (uri.scheme.isEmpty) return false;

  if (uri.isMixin) {
    if (uri.isInfo) {
      await showAppInfoDialog(context);
      return true;
    }

    final userId = uri.userId;
    if (userId != null && userId.trim().isNotEmpty) {
      await showUserDialog(context, userId);
      return true;
    }

    final code = uri.code;
    if (code != null && code.trim().isNotEmpty) {
      return await _showCodeDialog(context, code, uri);
    }

    final snapshotTraceId = uri.snapshotTraceId;
    if (snapshotTraceId != null && snapshotTraceId.trim().isNotEmpty) {
      return await _showTransferDialog(context, snapshotTraceId);
    }

    final conversationId = uri.conversationId;
    final startText = uri.startTextOfConversation;
    if (conversationId != null && conversationId.trim().isNotEmpty) {
      if (startText?.trim().isNotEmpty == true) {
        try {
          // Read before the first await: a tapped link's context goes away
          // when the other chat opens.
          final accountServer = context.accountServer;
          final database = context.database;
          final conversation = await database.conversationDao
              .conversationItem(conversationId)
              .getSingleOrNull();

          if (conversation == null) {
            showToastFailed(null);
            return false;
          }

          await ConversationFocus.selectConversation(
            context,
            conversation.conversationId,
            conversation: conversation,
          );

          if (confirmSend) {
            if (!context.mounted) return false;
            final event = await showConfirmMixinDialog(
              context,
              startText ?? '',
              positiveText: context.l10n.send,
            );
            if (event != DialogEvent.positive) return false;
          }

          // From the app stored at the send: an open chat keeps the app it was
          // opened with, and a dialog can stay open. A bot whose app is not
          // stored yet gets plain text.
          final encryptCategory = conversation.isGroupConversation
              ? EncryptCategory.signal
              : await database.conversationDao.getEncryptCategory(
                  conversation.ownerId!,
                  conversation.isBotConversation,
                );

          await accountServer.sendTextMessage(
            startText ?? '',
            encryptCategory,
            conversationId: conversationId,
          );

          return true;
        } catch (error) {
          showToastFailed(error);
          return false;
        }
      }

      return await _selectConversation(uri, context, conversationId);
    }

    if (uri.isSend) {
      return await showSendDialog(
        context,
        uri.categoryOfSend,
        uri.conversationIdOfSend,
        uri.dataOfSend,
        app,
        uri.userOfSend,
        sourceConversationId: conversationId,
        confirm: confirmSend,
      );
    }

    if (uri.isPay ||
        uri.isMultisigs ||
        uri.isSwap ||
        uri.isMarkets ||
        uri.isMembership ||
        uri.isTrade) {
      await showUnknownMixinUrlDialog(context, uri);
      return false;
    }

    if (uri.appId != null) {
      if (uri.actionIsOpen) {
        App? app;

        try {
          showToastLoading();

          await context.accountServer.refreshUsers([uri.appId!]);
          app = await context.database.appDao.findAppById(uri.appId!);
        } finally {
          Toast.dismiss();
        }

        var homeUri = Uri.tryParse(app?.homeUri ?? '');

        if (app == null || homeUri == null) {
          showToastFailed(ToastError(context.l10n.botNotFound));
          return true;
        }

        final queryParameters = ({...homeUri.queryParameters})
          ..addAll(({...uri.queryParameters})..remove('action'));

        homeUri = homeUri.replace(queryParameters: queryParameters);
        if (await MixinWebView.instance.isWebViewRuntimeAvailable()) {
          await MixinWebView.instance.openWebViewWindowWithUrl(
            context,
            homeUri.toString(),
            conversationId: conversationId,
            app: app,
          );
          return true;
        }
        return await fallbackHandler(homeUri);
      } else {
        await showUserDialog(context, uri.appId);
        return true;
      }
    }

    if (uri.isMixinScheme) {
      Toast.dismiss();
      await showUnknownMixinUrlDialog(context, uri);
      return false;
    }
  }

  return await fallbackHandler(uri);
}

Future<bool> _showCodeDialog(BuildContext context, String code, Uri uri) async {
  showToastLoading();
  try {
    final mixinResponse = await context.accountServer.client.accountApi.code(
      code,
    );
    final data = mixinResponse.data;
    Toast.dismiss();
    if (data is User) {
      await showUserDialog(context, data.userId);
      return true;
    } else if (data is ConversationResponse) {
      await showConversationDialog(context, data, code);
      return true;
    } else if (data is PaymentCodeResponse) {
      final asset = await context.accountServer.checkAsset(
        assetId: data.assetId,
      );
      if (asset == null) {
        await showUnknownMixinUrlDialog(context, uri);
        return false;
      }
      await showMultisigsPaymentDialog(
        context,
        item: MultisigsPaymentItem(
          senders: [context.accountServer.userId],
          receivers: data.receivers,
          threshold: data.threshold,
          asset: asset,
          amount: data.amount,
          state: data.status,
          uri: uri,
        ),
      );
      return true;
    } else if (data is MultisigsResponse) {
      debugPrint('PaymentCodeResponse: ${data.toJson()}');
      final asset = await context.accountServer.checkAsset(
        assetId: data.assetId,
      );
      if (asset == null) {
        await showUnknownMixinUrlDialog(context, uri);
        return false;
      }
      await showMultisigsPaymentDialog(
        context,
        item: Multi2MultiItem(
          senders: data.senders,
          receivers: data.receivers,
          threshold: data.threshold,
          asset: asset,
          amount: data.amount,
          state: data.state,
          action: data.action,
          uri: uri,
        ),
      );
      return true;
    }
    await showUnknownMixinUrlDialog(context, uri);
    return false;
  } catch (error) {
    e('open code: $error');
    showToastFailed(error);
    return false;
  }
}

Future<bool> _showTransferDialog(
  BuildContext context,
  String snapshotTraceId,
) async {
  try {
    showToastLoading();

    final snapshotId = await context.database.snapshotDao
        .snapshotIdByTraceId(snapshotTraceId)
        .getSingleOrNull();

    if (snapshotId != null && snapshotId.trim().isNotEmpty) {
      Toast.dismiss();
      await showTransferDialog(context, snapshotId);
      return true;
    }

    final snapshot = await context.accountServer.updateSnapshotByTraceId(
      traceId: snapshotTraceId,
    );

    Toast.dismiss();
    await showTransferDialog(context, snapshot.snapshotId);
    return true;
  } catch (error) {
    e('get snapshot by traceId: $error');
    showToastFailed(error);
    return false;
  }
}

Future<bool> _selectConversation(
  Uri uri,
  BuildContext context,
  String conversationId,
) async {
  final userId = uri.queryParameters['user'];
  if (userId != null && userId.trim().isNotEmpty) {
    showToastLoading();
    await context.accountServer.refreshUsers([userId]);
    Toast.dismiss();

    if (conversationId !=
        generateConversationId(context.accountServer.userId, userId)) {
      showToastFailed(null);
      return false;
    } else {
      await ConversationFocus.selectUser(context, userId);
      return true;
    }
  }

  await ConversationFocus.selectConversation(
    context,
    conversationId,
    sync: true,
    checkCurrentUserExist: true,
  );
  return true;
}

extension MixinUriExt on Uri {
  bool get isInfo => _isTypeScheme(MixinSchemeHost.info);

  bool get isSendToUser => !userOfSend.isNullOrBlank();

  bool get isHttpsSendUrl => _isTypeHost(MixinSchemeHost.send);

  bool get isMixinActionUrl =>
      isMixin &&
      pathSegments.isNotEmpty &&
      MixinSchemeHost.values.any(
        (e) => e != MixinSchemeHost.info && e.name == pathSegments.first,
      );
}

extension _MixinUriExtension on Uri {
  bool get isMixinScheme => isScheme(mixinScheme);

  bool get _isMixinHost => host == mixinHost || host == 'www.$mixinHost';

  bool get isMixin => isMixinScheme || _isMixinHost;

  bool _isTypeScheme(MixinSchemeHost type) =>
      isMixinScheme && host == type.name;

  bool _isTypeHost(MixinSchemeHost type) =>
      _isMixinHost &&
      pathSegments.isNotEmpty &&
      pathSegments.first == type.name;

  String? _getValue(MixinSchemeHost type) {
    if (_isTypeScheme(type)) {
      return pathSegments.isNotEmpty ? pathSegments.single : null;
    }
    if (_isTypeHost(type)) {
      return pathSegments.isNotEmpty ? pathSegments[1] : null;
    }
    return null;
  }

  String? get appId => _getValue(MixinSchemeHost.apps);

  bool get actionIsOpen => queryParameters['action'] == 'open';

  String? get userId => _getValue(MixinSchemeHost.users);

  String? get code => _getValue(MixinSchemeHost.codes);

  String? get conversationId => _getValue(MixinSchemeHost.conversations);

  String? get snapshotTraceId {
    if (_isTypeScheme(MixinSchemeHost.snapshots)) {
      return queryParameters['trace'];
    }
  }

  bool get isSend =>
      _isTypeScheme(MixinSchemeHost.send) || _isTypeHost(MixinSchemeHost.send);

  bool get isPay => _isTypeHost(MixinSchemeHost.pay);

  bool get isMultisigs => _isTypeHost(MixinSchemeHost.multisigs);

  bool get isSwap =>
      _isTypeHost(MixinSchemeHost.swap) || _isTypeScheme(MixinSchemeHost.swap);

  bool get isMarkets =>
      _isTypeHost(MixinSchemeHost.markets) ||
      _isTypeScheme(MixinSchemeHost.markets);

  bool get isMembership => _isTypeHost(MixinSchemeHost.membership);

  bool get isTrade =>
      _isTypeHost(MixinSchemeHost.trade) ||
      _isTypeScheme(MixinSchemeHost.trade);

  String? get startTextOfConversation {
    if (!isMixin) return null;
    return queryParameters['start'];
  }

  String? get userOfSend {
    if (!isSend) {
      return null;
    }
    return queryParameters['user'];
  }

  String? get categoryOfSend {
    if (!isSend) return null;
    return queryParameters['category'];
  }

  String? get conversationIdOfSend {
    if (!isSend) return null;
    return queryParameters['conversation'];
  }

  String? get dataOfSend {
    if (!isSend) return null;
    return queryParameters['data'];
  }
}
