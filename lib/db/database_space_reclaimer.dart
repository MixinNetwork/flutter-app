import 'dart:io';

import 'package:path/path.dart' as p;

import '../utils/logger.dart';
import 'destructive_operation_lock.dart';
import 'fts_database.dart';
import 'mixin_database.dart';

enum ReclaimSpaceResult {
  completed,
  skippedInsufficientSpace,
  skippedOperationInProgress,
  skippedFtsInsufficientSpace,
  checkpointBusy,
}

typedef FreeBytesProvider = Future<int> Function(Directory directory);

/// Handles two-phase database space reclamation:
/// 1. One-time conversion to `auto_vacuum = INCREMENTAL` via `VACUUM` (gated on
///    2.5x `mixin.db + mixin.db-wal` free space on both DB and temp volumes).
/// 2. Normal reclamation via `PRAGMA incremental_vacuum` and bounded retries of
///    `PRAGMA wal_checkpoint(TRUNCATE)` without rerunning `VACUUM`.
class DatabaseSpaceReclaimer {
  const new _();

  static Future<int> defaultFreeBytes(Directory directory) async {
    if (Platform.isWindows) {
      final drive = p.rootPrefix(directory.path);
      final result = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "(Get-PSDrive -Name '${drive.replaceAll(':', '').replaceAll(r'\', '')}').Free",
      ]);
      if (result.exitCode != 0) {
        throw StateError('Failed to query free disk space: ${result.stderr}');
      }
      return int.parse((result.stdout as String).trim());
    }
    final result = await Process.run('df', ['-k', directory.path]);
    if (result.exitCode != 0) {
      throw StateError('Failed to query free disk space: ${result.stderr}');
    }
    final lines = (result.stdout as String)
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.length < 2) {
      throw StateError('Unexpected df output: ${result.stdout}');
    }
    final columns = lines.last.split(RegExp(r'\s+'));
    final availKiB = int.parse(columns[3]);
    return availKiB * 1024;
  }

  static Future<int> _fileSize(File file) =>
      file.existsSync() ? file.length() : Future.syncValue(0);

  static Future<ReclaimSpaceResult> reclaim({
    required MixinDatabase mixinDatabase,
    required FtsDatabase ftsDatabase,
    required File dbFile,
    File? ftsDbFile,
    Directory? tempDir,
    FreeBytesProvider freeBytesProvider = defaultFreeBytes,
    int maxCheckpointRetries = 5,
    Duration retryDelay = const Duration(milliseconds: 200),
    void Function(int attempt, int busy)? onCheckpointAttempt,
    void Function()? onVacuum,
  }) => DestructiveOperationLock.runLocked(() async {
    final activeClears = await mixinDatabase.messageDao
        .getActiveClearConversationIds();
    if (activeClears.isNotEmpty) {
      w('skip space reclamation: active clear operations $activeClears');
      return ReclaimSpaceResult.skippedOperationInProgress;
    }

    final autoVacuumRow = await mixinDatabase
        .customSelect('PRAGMA auto_vacuum')
        .getSingle();
    final autoVacuumMode = autoVacuumRow.data.values.first as int? ?? 0;

    // 2 == INCREMENTAL
    if (autoVacuumMode != 2) {
      final dbSize = await _fileSize(dbFile);
      final walSize = await _fileSize(File('${dbFile.path}-wal'));
      final required = (2.5 * (dbSize + walSize)).ceil();
      final dbDir = dbFile.parent;
      final tmpDir = tempDir ?? Directory.systemTemp;

      final dbFree = await freeBytesProvider(dbDir);
      final tmpFree = await freeBytesProvider(tmpDir);
      if (dbFree <= required || tmpFree <= required) {
        w(
          'skip VACUUM conversion: required=$required dbFree=$dbFree tmpFree=$tmpFree',
        );
        return ReclaimSpaceResult.skippedInsufficientSpace;
      }

      onVacuum?.call();
      await mixinDatabase.customStatement('PRAGMA auto_vacuum = INCREMENTAL');
      await mixinDatabase.customStatement('VACUUM');
    }

    await mixinDatabase.customStatement('PRAGMA incremental_vacuum');
    for (var attempt = 1; attempt <= maxCheckpointRetries; attempt++) {
      final row = await mixinDatabase
          .customSelect('PRAGMA wal_checkpoint(TRUNCATE)')
          .getSingle();
      final busy = row.read<int>('busy');
      onCheckpointAttempt?.call(attempt, busy);
      if (busy == 0) {
        if (await ftsDatabase.hasLegacyTables()) {
          w('skip FTS VACUUM: legacy tables still exist (rebuild in progress)');
          return ReclaimSpaceResult.completed;
        }
        if (ftsDbFile != null) {
          final ftsSize = await _fileSize(ftsDbFile);
          final ftsWalSize = await _fileSize(File('${ftsDbFile.path}-wal'));
          final ftsRequired = 2 * (ftsSize + ftsWalSize);
          final tmpDir = tempDir ?? Directory.systemTemp;
          final ftsDbFree = await freeBytesProvider(ftsDbFile.parent);
          final ftsTmpFree = await freeBytesProvider(tmpDir);
          if (ftsDbFree <= ftsRequired || ftsTmpFree <= ftsRequired) {
            w(
              'skip FTS VACUUM: required=$ftsRequired '
              'dbFree=$ftsDbFree tmpFree=$ftsTmpFree',
            );
            return ReclaimSpaceResult.skippedFtsInsufficientSpace;
          }
        }
        await vacuumFtsDatabase(ftsDatabase);
        return ReclaimSpaceResult.completed;
      }
      if (attempt < maxCheckpointRetries && retryDelay > Duration.zero) {
        await Future<void>.delayed(retryDelay);
      }
    }
    return ReclaimSpaceResult.checkpointBusy;
  });

  /// Single entry point to reclaim disk space inside `fts.db` (used by the
  /// manual free-space action and reusable for automatic post-rebuild cleanup).
  static Future<void> vacuumFtsDatabase(FtsDatabase ftsDatabase) async {
    await ftsDatabase.customStatement('VACUUM');
    await ftsDatabase.customSelect('PRAGMA wal_checkpoint(TRUNCATE)').get();
  }
}
