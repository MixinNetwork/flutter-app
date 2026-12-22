import 'dart:async';

import 'package:drift/drift.dart' show CouldNotRollBackException;
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:overlay_support/overlay_support.dart';
import 'package:sqlite3/sqlite3.dart' show SqlError, SqliteException;
import 'package:vector_graphics/vector_graphics_compat.dart'
    show RenderingStrategy;

import '../constants/resources.dart';
import '../utils/extension/extension.dart';
import '../utils/logger.dart';

class Toast {
  factory() => _singleton;

  new _internal();

  static final Toast _singleton = Toast._internal();

  static const shortDuration = Duration(seconds: 1);
  static const longDuration = Duration(seconds: 2);

  static OverlaySupportEntry? _entry;

  static void createView({
    required WidgetBuilder builder,
    Duration? duration = Toast.shortDuration,
    BuildContext? context,
  }) {
    dismiss();
    _entry = showOverlay(
      context: context,
      (context, progress) =>
          Opacity(opacity: progress, child: builder(context)),
      duration: duration ?? Duration.zero,
    );
  }

  static void dismiss() {
    _entry?.dismiss();
    _entry = null;
  }
}

class ToastWidget extends StatelessWidget {
  const new({
    required this.text,
    super.key,
    this.barrierColor = const Color(0x80000000),
    this.icon,
    this.ignoring = true,
    this.action,
  });

  final Color barrierColor;
  final Widget? icon;
  final String text;
  final bool ignoring;
  final Widget? action;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: ignoring,
    child: Material(
      color: Colors.transparent,
      child: Container(
        color: barrierColor,
        alignment: Alignment.center,
        child: Container(
          constraints: const BoxConstraints(minWidth: 130),
          decoration: const BoxDecoration(
            borderRadius: BorderRadius.all(Radius.circular(8)),
            color: Color.fromRGBO(62, 65, 72, 0.7),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 20),
              if (icon != null) SizedBox(height: 30, width: 30, child: icon),
              if (icon != null) const SizedBox(height: 12),
              Text(
                text,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
              if (action != null) ...[const SizedBox(height: 8), action!],
              SizedBox(height: action == null ? 20 : 8),
            ],
          ),
        ),
      ),
    ),
  );
}

void showToastSuccessful({BuildContext? context}) => Toast.createView(
  context: context,
  builder: (context) => ToastWidget(
    barrierColor: Colors.transparent,
    icon: const _Successful(),
    text: context.l10n.successful,
  ),
);

class ToastError extends Error {
  factory(String message) => ToastError._internal(message: message);

  factory builder(String Function(BuildContext context)? builder) =>
      ToastError._internal(messageBuilder: builder);

  new _internal({this.message, this.messageBuilder});

  static String errorToString(BuildContext context, Object? error) {
    if (error is ToastError) {
      if (error.message != null) {
        return error.message!;
      } else if (error.messageBuilder != null) {
        return error.messageBuilder!(context);
      } else {
        return context.l10n.failed;
      }
    } else if (error is MixinApiError) {
      return (error.error! as MixinError).toDisplayString(context);
    } else if (error is MixinError) {
      return error.toDisplayString(context);
    } else if (error is DriftRemoteException) {
      return errorToString(context, error.remoteCause);
    } else if (error is CouldNotRollBackException) {
      return errorToString(context, error.cause);
    } else if (error is SqliteException) {
      return switch (error.resultCode) {
        SqlError.SQLITE_FULL => context.l10n.diskFull,
        SqlError.SQLITE_BUSY ||
        SqlError.SQLITE_LOCKED => context.l10n.compressDatabaseBusy,
        // toString() has the SQL and its parameters.
        _ => '${error.message} (${error.extendedResultCode})',
      };
    } else if (error is String) {
      return error;
    } else {
      return error?.toString() ?? context.l10n.failed;
    }
  }

  final String? message;
  final String Function(BuildContext)? messageBuilder;
}

void showToastFailed(Object? error, {BuildContext? context}) =>
    Toast.createView(
      context: context,
      builder: (context) => ToastWidget(
        barrierColor: Colors.transparent,
        icon: const _Failed(),
        text: ToastError.errorToString(context, error),
      ),
    );

void showToast(String message, {BuildContext? context}) => Toast.createView(
  context: context,
  builder: (context) =>
      ToastWidget(barrierColor: Colors.transparent, text: message),
);

void showToastLoading({BuildContext? context}) => Toast.createView(
  context: context,
  builder: (context) => ToastWidget(
    icon: const _Loading(),
    text: context.l10n.loading,
    ignoring: false,
  ),
  duration: null,
);

class _Loading extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) => const CircularProgressIndicator(
    valueColor: AlwaysStoppedAnimation(Colors.white),
    strokeWidth: 3,
  );
}

class _Failed extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) => SvgPicture.asset(
    Resources.assetsImagesFailedSvg,
    renderingStrategy: RenderingStrategy.raster,
  );
}

class _Successful extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) => SvgPicture.asset(
    Resources.assetsImagesSuccessfulSvg,
    renderingStrategy: RenderingStrategy.raster,
  );
}

Future<bool> runFutureWithToast(Future<dynamic> future) async {
  showToastLoading();
  try {
    await future;
  } catch (error, s) {
    e("runFutureWithToast's error: $error, $s");
    showToastFailed(error);
    return false;
  }
  showToastSuccessful();

  return true;
}

Future<bool> runWithToast(FutureOr<void> Function() function) async {
  showToastLoading();
  try {
    await function();
  } catch (error, s) {
    e("runFutureWithToast's error: $error, $s");
    showToastFailed(error);
    return false;
  }
  showToastSuccessful();

  return true;
}

Future<void> runWithLoading(Future<void> Function() function) async {
  showToastLoading();
  try {
    await function();
    Toast.dismiss();
  } catch (error, s) {
    e("runWithLoading's error: $error, $s");
    showToastFailed(error);
  }
}
