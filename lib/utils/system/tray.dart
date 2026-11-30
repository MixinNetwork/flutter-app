import 'dart:io';

import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi;
import 'package:path/path.dart' as p;

import '../../constants/resources.dart';
import '../extension/extension.dart';
import '../logger.dart';
import 'main_window.dart';

final _enableTray = Platform.isWindows;

nativeapi.TrayIcon? _trayIcon;
nativeapi.MenuItem? _showMenuItem;
nativeapi.MenuItem? _exitMenuItem;

class SystemTrayWidget extends HookConsumerWidget {
  const SystemTrayWidget({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final show = context.l10n.show;
    final exitStr = context.l10n.exit;

    useMemoized(() {
      if (!_enableTray) {
        return;
      }
      _initSystemTray(showLabel: show, exitLabel: exitStr);
    });

    useEffect(() {
      if (!_enableTray) {
        return null;
      }
      _showMenuItem?.label = show;
      _exitMenuItem?.label = exitStr;
      return null;
    }, [show, exitStr]);

    return child;
  }
}

void _initSystemTray({required String showLabel, required String exitLabel}) {
  if (_trayIcon != null) {
    return;
  }

  final trayIcon = nativeapi.TrayIcon.create();
  if (trayIcon == null) {
    w('Failed to create system tray icon');
    return;
  }

  final assetsDir = p.join(
    p.dirname(Platform.resolvedExecutable),
    'data',
    'flutter_assets',
  );
  final icoPath = p.join(assetsDir, Resources.assetsImagesNotifyIconIco);
  final pngPath = p.join(assetsDir, Resources.assetsIconsWindowsAppIconPng);
  final icon =
      nativeapi.Image.fromFile(icoPath) ?? nativeapi.Image.fromFile(pngPath);
  if (icon != null) {
    trayIcon.icon = icon;
  } else {
    w('Failed to load tray icon from $icoPath or $pngPath');
  }

  final menu = nativeapi.Menu.create();
  if (menu != null) {
    final showItem = nativeapi.MenuItem.createWithLabelAndType(
      showLabel,
      nativeapi.MenuItemType.normal,
    );
    showItem?.addListener((event) {
      if (event is nativeapi.MenuItemClickedEvent) {
        showMainWindow();
      }
    });

    final exitItem = nativeapi.MenuItem.createWithLabelAndType(
      exitLabel,
      nativeapi.MenuItemType.normal,
    );
    exitItem?.addListener((event) {
      if (event is nativeapi.MenuItemClickedEvent) {
        exit(0);
      }
    });

    if (showItem != null) {
      menu.addItem(showItem);
    }
    menu.addSeparator();
    if (exitItem != null) {
      menu.addItem(exitItem);
    }

    trayIcon
      ..setContextMenu(menu)
      ..setContextMenuTrigger(nativeapi.ContextMenuTrigger.rightClicked);

    _showMenuItem = showItem;
    _exitMenuItem = exitItem;
  }

  trayIcon
    ..setTooltip('Mixin')
    ..addListener((event) {
      d('tray icon event: $event');
      if (event is nativeapi.TrayIconClickedEvent) {
        showMainWindow();
      }
    })
    ..setVisible(true);

  _trayIcon = trayIcon;
}
