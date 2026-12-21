import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import 'toast.dart';

final Set<String> _clearingConversationIds = {};

typedef DeleteConversationMessagesFn = Future<void> Function(
  String conversationId, {
  void Function(int deleted, int total)? onProgress,
});

/// Runs conversation message deletion with a progress dialog, error toast,
/// mounted checks, and a per-conversation re-entry lock.
Future<bool> clearChatWithProgress(
  BuildContext context,
  String conversationId, {
  FutureOr<void> Function()? onDbDeleted,
  FutureOr<void> Function()? onDeleted,
  DeleteConversationMessagesFn? deleteMessages,
  void Function(Object error)? onError,
}) async {
  if (!_clearingConversationIds.add(conversationId)) {
    return false;
  }

  final progress = ValueNotifier<({int deleted, int total})?>(null);
  NavigatorState? navigator;
  Route<void>? dialogRoute;
  var dialogOpen = false;

  void closeDialog() {
    if (!dialogOpen) return;
    dialogOpen = false;
    final route = dialogRoute;
    dialogRoute = null;
    final currentNavigator = navigator;
    if (route != null &&
        currentNavigator != null &&
        currentNavigator.mounted &&
        route.isActive) {
      currentNavigator.removeRoute(route);
    }
  }

  try {
    if (context.mounted) {
      navigator = Navigator.of(context, rootNavigator: true);
      dialogOpen = true;
      final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope(
          canPop: false,
          child: ValueListenableBuilder<({int deleted, int total})?>(
            valueListenable: progress,
            builder: (context, value, _) {
              final text = value == null
                  ? context.l10n.loading
                  : '${value.deleted} / ${value.total}';
              return ToastWidget(
                icon: const CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation(Colors.white),
                  strokeWidth: 3,
                ),
                text: text,
                ignoring: false,
              );
            },
          ),
        ),
      );
      dialogRoute = route;
      unawaited(
        navigator.push(route).whenComplete(() {
          if (identical(dialogRoute, route)) {
            dialogOpen = false;
            dialogRoute = null;
          }
        }),
      );
    }

    final delete =
        deleteMessages ?? context.accountServer.deleteMessagesByConversationId;
    await delete(
      conversationId,
      onProgress: (deleted, total) {
        progress.value = (deleted: deleted, total: total);
      },
    );

    closeDialog();
    if (onDbDeleted != null) {
      await onDbDeleted();
    }
    if (context.mounted && onDeleted != null) {
      await onDeleted();
    }
    return true;
  } catch (error, stackTrace) {
    closeDialog();
    e('clearChatWithProgress error: $error, $stackTrace');
    if (onError != null) {
      onError(error);
    } else if (context.mounted) {
      showToastFailed(error, context: context);
    } else {
      showToastFailed(error);
    }
    return false;
  } finally {
    progress.dispose();
    _clearingConversationIds.remove(conversationId);
  }
}
