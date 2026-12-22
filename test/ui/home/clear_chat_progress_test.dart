@TestOn('linux || mac-os')
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/widgets/clear_chat_dialog.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    hide GlobalCupertinoLocalizations, GlobalMaterialLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:overlay_support/overlay_support.dart';

void main() {
  Widget wrapApp(Widget child) => OverlaySupport.global(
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

  testWidgets('clear chat rejects same-conversation reentry', (tester) async {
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

    final completer = Completer<void>();
    var deleteCalls = 0;

    final first = clearChatWithProgress(
      capturedContext,
      'conv-reentry',
      deleteMessages:
          (conversationId, {deleteConversation = false, onProgress}) {
            deleteCalls++;
            return completer.future;
          },
    );
    await tester.pump();

    final second = await clearChatWithProgress(
      capturedContext,
      'conv-reentry',
      deleteMessages:
          (conversationId, {deleteConversation = false, onProgress}) async {
            deleteCalls++;
          },
    );

    expect(second, isFalse);
    expect(deleteCalls, 1);

    completer.complete();
    expect(await first, isTrue);
    await tester.pump();
  });
}
