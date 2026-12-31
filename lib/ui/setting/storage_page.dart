import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:filesize/filesize.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../constants/constants.dart';
import '../../db/database_space_reclaimer.dart';
import '../../utils/extension/extension.dart';
import '../../utils/file.dart';
import '../../utils/logger.dart';
import '../../widgets/app_bar.dart';
import '../../widgets/cell.dart';
import '../../widgets/toast.dart';
import '../provider/major_navigation_provider.dart';
import '../provider/setting_provider.dart';

class StoragePage extends HookConsumerWidget {
  const new({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final reclaiming = useState(false);
    final showCompress = useState(false);

    Future<void> refreshCompressVisibility() async {
      try {
        final needs = await context.database.needsCompress();
        if (context.mounted) {
          showCompress.value = needs;
        }
      } catch (error, stackTrace) {
        e('failed to check auto_vacuum: $error, $stackTrace');
        if (context.mounted) {
          showCompress.value = true;
        }
      }
    }

    useEffect(() {
      unawaited(refreshCompressVisibility());
      return null;
    }, const []);
    final (photoAutoDownload, videoAutoDownload, fileAutoDownload) = ref.watch(
      settingProvider.select(
        (value) => (
          value.photoAutoDownload,
          value.videoAutoDownload,
          value.fileAutoDownload,
        ),
      ),
    );

    return Scaffold(
      backgroundColor: context.theme.background,
      appBar: MixinAppBar(title: Text(context.l10n.dataAndStorageUsage)),
      body: SingleChildScrollView(
        child: Container(
          alignment: Alignment.topCenter,
          padding: const EdgeInsets.only(top: 40),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CellGroup(
                cellBackgroundColor: context.theme.settingCellBackgroundColor,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CellItem(
                      title: Text(context.l10n.photos),
                      trailing: Transform.scale(
                        scale: 0.7,
                        child: CupertinoSwitch(
                          activeTrackColor: context.theme.accent,
                          value: photoAutoDownload,
                          onChanged: (value) =>
                              context.settingChangeNotifier.photoAutoDownload =
                                  value,
                        ),
                      ),
                    ),
                    CellItem(
                      title: Text(context.l10n.videos),
                      trailing: Transform.scale(
                        scale: 0.7,
                        child: CupertinoSwitch(
                          activeTrackColor: context.theme.accent,
                          value: videoAutoDownload,
                          onChanged: (value) =>
                              context.settingChangeNotifier.videoAutoDownload =
                                  value,
                        ),
                      ),
                    ),
                    CellItem(
                      title: Text(context.l10n.files),
                      trailing: Transform.scale(
                        scale: 0.7,
                        child: CupertinoSwitch(
                          activeTrackColor: context.theme.accent,
                          value: fileAutoDownload,
                          onChanged: (value) =>
                              context.settingChangeNotifier.fileAutoDownload =
                                  value,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 20, bottom: 14, top: 10),
                child: Text(
                  context.l10n.storageAutoDownloadDescription,
                  style: TextStyle(
                    color: context.theme.secondaryText,
                    fontSize: 14,
                  ),
                ),
              ),
              CellGroup(
                cellBackgroundColor: context.theme.settingCellBackgroundColor,
                child: CellItem(
                  title: Text(context.l10n.storageUsage),
                  onTap: () => ref
                      .read(majorNavigationProvider.notifier)
                      .open(MajorNavigationDestination.storageUsage),
                ),
              ),
              if (showCompress.value) ...[
                const SizedBox(height: 10),
                CellGroup(
                  cellBackgroundColor: context.theme.settingCellBackgroundColor,
                  child: CellItem(
                    title: Text(context.l10n.compressDatabase),
                    trailing: reclaiming.value
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              valueColor: AlwaysStoppedAnimation(
                                context.theme.accent,
                              ),
                            ),
                          )
                        : null,
                    onTap: reclaiming.value
                        ? null
                        : () async {
                            reclaiming.value = true;
                            try {
                              final dbFile = File(
                                p.join(
                                  mixinDocumentsDirectory.path,
                                  context.accountServer.identityNumber,
                                  '$kDbFileName.db',
                                ),
                              );
                              final ftsDbFile = File(
                                p.join(
                                  mixinDocumentsDirectory.path,
                                  context.accountServer.identityNumber,
                                  'fts.db',
                                ),
                              );
                              final result = await context.database
                                  .reclaimSpace(
                                    dbFile: dbFile,
                                    ftsDbFile: ftsDbFile,
                                  );
                              if (!context.mounted) return;
                              _showReclaimResult(context, result);
                              await refreshCompressVisibility();
                            } catch (error) {
                              if (context.mounted) {
                                showToastFailed(error, context: context);
                              }
                            } finally {
                              if (context.mounted) {
                                reclaiming.value = false;
                              }
                            }
                          },
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Success only when a file shrank and nothing is left to do.
void _showReclaimResult(BuildContext context, ReclaimSpaceResult result) {
  final l10n = context.l10n;
  final outcomes = [result.main, result.fts];
  final missingBytes = outcomes.whereType<ReclaimNeedsSpace>().fold(
    0,
    (missing, outcome) => max(missing, outcome.missingBytes),
  );
  final failed = outcomes.whereType<ReclaimFailed>().firstOrNull;
  if (failed != null) {
    showToastFailed(failed.error, context: context);
  } else if (missingBytes > 0) {
    showToastFailed(
      l10n.compressDatabaseInsufficientSpace(filesize(missingBytes)),
      context: context,
    );
  } else if (outcomes.any((outcome) => outcome is ReclaimBusy)) {
    showToastFailed(l10n.compressDatabaseBusy, context: context);
  } else if (outcomes.any((outcome) => outcome is ReclaimIndexRebuilding)) {
    showToast(l10n.compressDatabaseIndexRebuilding, context: context);
  } else if (outcomes.whereType<Reclaimed>().every((o) => o.freedBytes == 0)) {
    showToast(l10n.compressDatabaseNoSpace, context: context);
  } else {
    showToastSuccessful(context: context);
  }
}
