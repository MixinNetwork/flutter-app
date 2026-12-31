import '../utils/extension/extension.dart';
import '../widgets/toast.dart';

/// Lets one cleanup run at a time: clear chat, delete chat or space
/// reclamation. A second one fails at once instead of waiting, because messages
/// that arrive while it waits would count as old.
class DestructiveOperationLock {
  const new _();

  static bool _held = false;

  static Future<T> runLocked<T>(Future<T> Function() action) async {
    if (_held) {
      throw ToastError.builder((context) => context.l10n.cleanupRunning);
    }
    _held = true;
    try {
      return await action();
    } finally {
      _held = false;
    }
  }
}
