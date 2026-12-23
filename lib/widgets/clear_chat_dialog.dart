import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import 'dialog.dart';
import 'toast.dart';

typedef DeleteConversationMessagesFn = Future<void> Function(
  String conversationId, {
  bool deleteConversation,
  void Function(int deleted, int total)? onProgress,
});

typedef _Progress = ValueNotifier<({int deleted, int total})?>;

typedef _RunningClear = ({
  bool deleteConversation,
  _Progress progress,
  Future<void> done,
});

final Map<String, _RunningClear> _runningClears = {};

/// Clears a chat and shows its progress. The user can dismiss the dialog; the
/// clear goes on, and another call for the same chat shows it again.
Future<bool> clearChatWithProgress(
  BuildContext context,
  String conversationId, {
  bool deleteConversation = false,
  FutureOr<void> Function()? onDeleted,
  DeleteConversationMessagesFn? deleteMessages,
  void Function(Object error)? onError,
}) async {
  try {
    final delete = deleteMessages ?? context.accountServer.clearChat;
    final running = _runningClears[conversationId];
    // A running "clear chat" does not do what "delete chat" asks for.
    final clear =
        running != null && (running.deleteConversation || !deleteConversation)
        ? running
        : _startClear(
            delete,
            conversationId,
            deleteConversation: deleteConversation,
          );
    final closeDialog = _showProgress(context, clear.progress);
    try {
      await clear.done;
    } finally {
      closeDialog();
    }
    if (context.mounted && onDeleted != null) {
      await onDeleted();
    }
    return true;
  } catch (error, stackTrace) {
    e('clearChatWithProgress error: $error, $stackTrace');
    if (onError != null) {
      onError(error);
    } else if (context.mounted) {
      showToastFailed(error, context: context);
    } else {
      showToastFailed(error);
    }
    return false;
  }
}

_RunningClear _startClear(
  DeleteConversationMessagesFn delete,
  String conversationId, {
  required bool deleteConversation,
}) {
  final progress = _Progress(null);
  final clear = (
    deleteConversation: deleteConversation,
    progress: progress,
    done:
        Future.sync(
          () => delete(
            conversationId,
            deleteConversation: deleteConversation,
            onProgress: (deleted, total) =>
                progress.value = (deleted: deleted, total: total),
          ),
        ).whenComplete(() {
          if (_runningClears[conversationId]?.progress == progress) {
            _runningClears.remove(conversationId);
          }
        }),
  );
  _runningClears.putIfAbsent(conversationId, () => clear);
  return clear;
}

/// Returns a callback that closes the dialog if it is still open.
VoidCallback _showProgress(BuildContext context, _Progress progress) {
  if (!context.mounted) return () {};
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierColor: const Color(0x80000000),
    // Without tight constraints the toast is as small as its content, so a
    // click outside reaches the barrier.
    builder: (_) => UnconstrainedBox(
      child: ValueListenableBuilder(
        valueListenable: progress,
        builder: (context, value, _) => ToastWidget(
          barrierColor: Colors.transparent,
          icon: const CircularProgressIndicator(
            valueColor: AlwaysStoppedAnimation(Colors.white),
            strokeWidth: 3,
          ),
          text: value == null || value.deleted >= value.total
              ? context.l10n.loading
              : '${value.deleted} / ${value.total}',
          ignoring: false,
          action: MixinButton<void>(
            backgroundTransparent: true,
            child: Text(context.l10n.minimize),
          ),
        ),
      ),
    ),
  );
  navigator.push(route);
  return () {
    if (navigator.mounted && route.isActive) navigator.removeRoute(route);
  };
}
