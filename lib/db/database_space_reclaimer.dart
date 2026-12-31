import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../utils/logger.dart';
import 'destructive_operation_lock.dart';
import 'fts_database.dart';
import 'mixin_database.dart';

/// What happened to one database file.
sealed class ReclaimOutcome {
  const new();
}

class Reclaimed extends ReclaimOutcome {
  const new(this.freedBytes);

  final int freedBytes;
}

class ReclaimNeedsSpace extends ReclaimOutcome {
  const new(this.missingBytes);

  final int missingBytes;
}

class ReclaimIndexRebuilding extends ReclaimOutcome {
  const new();
}

class ReclaimBusy extends ReclaimOutcome {
  const new();
}

class ReclaimFailed extends ReclaimOutcome {
  const new(this.error);

  final Object error;
}

typedef ReclaimSpaceResult = ({ReclaimOutcome main, ReclaimOutcome fts});

typedef FreeBytesProvider = Future<int> Function(Directory directory);

/// Returns free pages of `mixin.db` and `fts.db` to the disk. The files are
/// independent: one that cannot run does not stop the other.
///
/// Both `mixin.db` and `fts.db` are converted to `auto_vacuum = FULL` on first
/// run; subsequent runs only checkpoint.
class DatabaseSpaceReclaimer {
  const new _();

  static Future<int> _readAutoVacuum(GeneratedDatabase db) => db.transaction(
    () async =>
        (await db.customSelect('PRAGMA auto_vacuum').getSingle())
                .data
                .values
                .first!
            as int,
  );

  static Future<bool> needsCompress({
    required MixinDatabase mixinDatabase,
    required FtsDatabase ftsDatabase,
  }) async =>
      await _readAutoVacuum(mixinDatabase) != 1 ||
      await _readAutoVacuum(ftsDatabase) != 1;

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

  static int _fileSize(File file) => file.existsSync() ? file.lengthSync() : 0;

  static File _wal(File dbFile) => File('${dbFile.path}-wal');

  static int _diskSize(File dbFile) =>
      _fileSize(dbFile) + _fileSize(_wal(dbFile));

  static Future<ReclaimSpaceResult> reclaim({
    required MixinDatabase mixinDatabase,
    required FtsDatabase ftsDatabase,
    required File dbFile,
    required File ftsDbFile,
    Directory? tempDir,
    FreeBytesProvider freeBytesProvider = defaultFreeBytes,
    int maxCheckpointRetries = 5,
    Duration retryDelay = const Duration(milliseconds: 200),
    void Function(int attempt, int busy)? onCheckpointAttempt,
    void Function()? onVacuum,
  }) => DestructiveOperationLock.runLocked(() async {
    Future<int> missingBytes(int required, Directory directory) async =>
        max(0, required - await freeBytesProvider(directory));

    Future<ReclaimOutcome> shrink(GeneratedDatabase db, File file) async {
      final before = _diskSize(file);
      // A transaction runs on the write connection. A reader keeps the
      // auto_vacuum mode it saw when it opened the file.
      final (:autoVacuum, :liveBytes) = await db.transaction(() async {
        Future<int> pragma(String name) async =>
            (await db.customSelect('PRAGMA $name').getSingle())
                    .data
                    .values
                    .first!
                as int;
        return (
          autoVacuum: await pragma('auto_vacuum'),
          liveBytes:
              (await pragma('page_count') - await pragma('freelist_count')) *
              await pragma('page_size'),
        );
      });

      switch (autoVacuum) {
        case 2:
          await db.customStatement('PRAGMA incremental_vacuum');
          await db.customStatement('PRAGMA auto_vacuum = FULL');
        case 1:
          break;
        default:
          // VACUUM writes the live pages to a temporary file and then to the
          // WAL, which can be on one volume. The margin is 10%.
          final required = (liveBytes * 2 * 1.1).ceil() + _fileSize(_wal(file));
          final missing = max(
            await missingBytes(required, file.parent),
            await missingBytes(required, tempDir ?? Directory.systemTemp),
          );
          if (missing > 0) {
            w('skip VACUUM of ${p.basename(file.path)}: missing=$missing');
            return ReclaimNeedsSpace(missing);
          }
          onVacuum?.call();
          await db.customStatement('PRAGMA auto_vacuum = FULL');
          await db.customStatement('VACUUM');
      }

      for (var attempt = 1; attempt <= maxCheckpointRetries; attempt++) {
        final row = await db
            .customSelect('PRAGMA wal_checkpoint(TRUNCATE)')
            .getSingle();
        final busy = row.read<int>('busy');
        onCheckpointAttempt?.call(attempt, busy);
        if (busy == 0) return Reclaimed(max(0, before - _diskSize(file)));
        if (attempt < maxCheckpointRetries) {
          await Future<void>.delayed(retryDelay);
        }
      }
      return const ReclaimBusy();
    }

    Future<ReclaimOutcome> shrinkFts() async {
      if (!await ftsDatabase.hasLegacyTables()) {
        return await shrink(ftsDatabase, ftsDbFile);
      }
      final missing = await ftsDatabase.missingBytesForRebuild(
        dbDir: ftsDbFile.parent,
        freeBytesProvider: freeBytesProvider,
      );
      if (missing > 0) return ReclaimNeedsSpace(missing);
      // The rebuild at the start stops when space is short.
      unawaited(
        ftsDatabase
            .rebuildAll(
              dbDir: ftsDbFile.parent,
              freeBytesProvider: freeBytesProvider,
            )
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) =>
                  e('failed to run FTS v2 rebuild: $error, $stackTrace'),
            ),
      );
      return const ReclaimIndexRebuilding();
    }

    Future<ReclaimOutcome> guard(Future<ReclaimOutcome> Function() run) async {
      try {
        return await run();
      } catch (error, stackTrace) {
        e('space reclamation failed: $error, $stackTrace');
        return ReclaimFailed(error);
      }
    }

    return (
      main: await guard(() => shrink(mixinDatabase, dbFile)),
      fts: await guard(shrinkFts),
    );
  });
}
