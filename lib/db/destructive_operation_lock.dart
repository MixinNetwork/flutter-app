import 'package:synchronized/synchronized.dart';

/// Shared exclusion seam for destructive database operations (clear-chat,
/// space reclamation, and FTS rebuild batches) within an isolate.
/// Cross-isolate coordination additionally checks `clear_chat_operations`
/// inside main-database write transactions.
class DestructiveOperationLock {
  const new _();

  static final Lock _lock = Lock();

  static bool get isLocked => _lock.locked;

  static Future<T> runLocked<T>(Future<T> Function() action) =>
      _lock.synchronized(action);
}
