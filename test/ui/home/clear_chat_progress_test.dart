@TestOn('linux || mac-os')
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/widgets/clear_chat_dialog.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    hide GlobalCupertinoLocalizations, GlobalMaterialLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show MessageStatus;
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

  test('clear chat reports committed progress', () async {
    final db = MixinDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    const conversationId = 'conv-1';
    final now = DateTime.utc(2026);
    await db.batch((batch) {
      batch.insertAll(db.messages, [
        for (var i = 1; i <= 3; i++)
          Message(
            messageId: 'msg-$i',
            conversationId: conversationId,
            userId: 'user-1',
            category: MessageCategory.plainText,
            content: 'hello $i',
            status: MessageStatus.read,
            createdAt: now.add(Duration(seconds: i)),
          ),
      ]);
    });

    final recorded = <(int, int)>[];
    await db.messageDao.deleteMessagesByConversationId(
      conversationId,
      batchSize: 1,
      onProgress: (deleted, total) => recorded.add((deleted, total)),
    );

    expect(recorded, [(1, 3), (2, 3), (3, 3)]);
    final remaining = await db.select(db.messages).get();
    expect(remaining, isEmpty);
  });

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
      deleteMessages: (conversationId, {onProgress}) async {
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
      deleteMessages: (conversationId, {onProgress}) async {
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
    var dbCleanupCalled = false;

    final future = clearChatWithProgress(
      capturedContext,
      'conv-unmount',
      deleteMessages: (conversationId, {onProgress}) => completer.future,
      onDbDeleted: () async {
        dbCleanupCalled = true;
      },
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
    expect(dbCleanupCalled, isTrue);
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
      deleteMessages: (conversationId, {onProgress}) {
        deleteCalls++;
        return completer.future;
      },
    );
    await tester.pump();

    final second = await clearChatWithProgress(
      capturedContext,
      'conv-reentry',
      deleteMessages: (conversationId, {onProgress}) async {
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
