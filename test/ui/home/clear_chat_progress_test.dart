@TestOn('linux || mac-os')
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/db/destructive_operation_lock.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/widgets/clear_chat_dialog.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    hide GlobalCupertinoLocalizations, GlobalMaterialLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:overlay_support/overlay_support.dart';

void main() {
  Widget wrapApp(Widget child) => OverlaySupport.global(
    child: BrightnessData(
      value: 0,
      brightnessThemeData: lightBrightnessThemeData,
      child: MaterialApp(
        localizationsDelegates: const [
          Localization.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: Localization.delegate.supportedLocales,
        home: Scaffold(body: child),
      ),
    ),
  );

  testWidgets('clear chat failure shows toast and unlocks conversation', (
    tester,
  ) async {
    late BuildContext capturedContext;
    await tester.pumpWidget(
      wrapApp(
        Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pump();

    var attempt = 0;
    final deletedBatches = <int>[];
    Object? toastedError;

    final firstOk = await clearChatWithProgress(
      capturedContext,
      'conv-fail',
      deleteMessages:
          (conversationId, {deleteConversation = false, onProgress}) async {
            attempt++;
            if (attempt == 1) {
              deletedBatches.add(1);
              onProgress?.call(1, 2);
              throw StateError('batch 2 failed');
            }
            onProgress?.call(2, 2);
          },
      onError: (error) => toastedError = error,
    );
    await tester.pump();

    expect(firstOk, isFalse);
    expect(deletedBatches, [1]);
    expect(toastedError, isA<StateError>());

    final secondOk = await clearChatWithProgress(
      capturedContext,
      'conv-fail',
      deleteMessages:
          (conversationId, {deleteConversation = false, onProgress}) async {
            attempt++;
            onProgress?.call(2, 2);
          },
      onError: (error) => toastedError = error,
    );
    await tester.pump();

    expect(secondOk, isTrue);
    expect(attempt, 2);
  });

  testWidgets('clear chat ignores callback after unmount', (tester) async {
    late BuildContext capturedContext;
    final showChild = ValueNotifier<bool>(true);
    await tester.pumpWidget(
      wrapApp(
        ValueListenableBuilder<bool>(
          valueListenable: showChild,
          builder: (context, show, _) {
            if (!show) return const SizedBox.shrink();
            return Builder(
              builder: (innerContext) {
                capturedContext = innerContext;
                return const SizedBox.shrink();
              },
            );
          },
        ),
      ),
    );
    await tester.pump();

    final completer = Completer<void>();
    var callbackCalled = false;

    final future = clearChatWithProgress(
      capturedContext,
      'conv-unmount',
      deleteMessages: (
        conversationId, {
        deleteConversation = false,
        onProgress,
      }) => completer.future,
      onDeleted: () async {
        callbackCalled = true;
      },
    );
    await tester.pump();

    showChild.value = false;
    await tester.pump();

    completer.complete();
    final result = await future;
    await tester.pump();

    expect(result, isTrue);
    expect(callbackCalled, isFalse);
  });

  Future<BuildContext> pumpContext(WidgetTester tester) async {
    await tester.pumpWidget(wrapApp(const SizedBox.shrink()));
    await tester.pump();
    return tester.element(find.byType(SizedBox).first);
  }

  for (final (name, dismiss) in <(String, Future<void> Function(WidgetTester))>[
    ('Esc', (tester) => tester.sendKeyEvent(LogicalKeyboardKey.escape)),
    ('a click outside', (tester) => tester.tapAt(const Offset(5, 5))),
    ('the button', (tester) => tester.tap(find.text('Minimize'))),
  ]) {
    testWidgets('$name hides the progress and the clear goes on', (
      tester,
    ) async {
      final context = await pumpContext(tester);
      final gate = Completer<void>();
      var starts = 0;
      var deleted = 0;
      late void Function(int deleted, int total) report;
      Future<bool> clear() => clearChatWithProgress(
        context,
        'conv-dismiss',
        deleteMessages: (_, {deleteConversation = false, onProgress}) {
          starts++;
          report = onProgress!;
          return gate.future;
        },
        onDeleted: () => deleted++,
      );

      final first = clear();
      await tester.pump();
      report(3, 9);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('3 / 9'), findsOneWidget);

      await dismiss(tester);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('3 / 9'), findsNothing);
      expect(Navigator.of(context).canPop(), isFalse);

      report(6, 9);
      final second = clear();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('6 / 9'), findsOneWidget);
      expect(starts, 1);

      gate.complete();
      expect(await first, isTrue);
      expect(await second, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('6 / 9'), findsNothing);
      expect(deleted, 2);
    });
  }

  testWidgets('delete chat is refused while the same chat is cleared', (
    tester,
  ) async {
    final context = await pumpContext(tester);
    final gate = Completer<void>();
    final runs = <bool>[];
    Future<bool> clear({required bool deleteConversation}) =>
        clearChatWithProgress(
          context,
          'conv-both',
          deleteConversation: deleteConversation,
          deleteMessages: (_, {deleteConversation = false, onProgress}) =>
              DestructiveOperationLock.runLocked(() {
                runs.add(deleteConversation);
                onProgress?.call(3, 9);
                return gate.future;
              }),
        );
    final first = clear(deleteConversation: false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Minimize'));
    await tester.pump(const Duration(seconds: 1));

    final delete = clear(deleteConversation: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      find.text('Another cleanup is running. Please try again later.'),
      findsOneWidget,
    );
    expect(await delete, isFalse);
    expect(Navigator.of(context).canPop(), isFalse);

    // The clear still shows its progress.
    final again = clear(deleteConversation: false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('3 / 9'), findsOneWidget);
    gate.complete();
    expect(await first, isTrue);
    expect(await again, isTrue);
    expect(runs, [false]);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a failure after the dialog is hidden shows a toast', (
    tester,
  ) async {
    final context = await pumpContext(tester);
    final gate = Completer<void>();
    final clear = clearChatWithProgress(
      context,
      'conv-hidden-failure',
      deleteMessages: (_, {deleteConversation = false, onProgress}) =>
          gate.future,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Minimize'));
    await tester.pump(const Duration(seconds: 1));

    gate.completeError('disk full');
    expect(await clear, isFalse);
    await tester.pump();
    expect(find.text('disk full'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 1));
  });
}
