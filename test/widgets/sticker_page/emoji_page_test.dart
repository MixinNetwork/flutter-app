import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app/account/account_key_value.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/constants/resources.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/widgets/hover_overlay.dart';
import 'package:flutter_app/widgets/sticker_page/emoji_page.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_portal/flutter_portal.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart' as provider;

void main() {
  setUpAll(() async {
    final directory = await Directory.systemTemp.createTemp('emoji_page');
    Hive.init(directory.path);
    AccountKeyValue.instance.box = await Hive.openBox('account_box');
  });

  testWidgets('the emoji grid draws images and inserts a tapped emoji', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    // Emoji images render while an animation runs.
    warmEmojiPage(3);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            Localization.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          home: BrightnessData(
            value: 0,
            brightnessThemeData: lightBrightnessThemeData,
            child: provider.ChangeNotifierProvider.value(
              value: controller,
              child: const Material(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(),
                    SizedBox(width: 400, height: 400, child: EmojiPage()),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // Scheduler tasks lay the emoji out, and the raster thread renders them.
    Future<void> renderImages() async {
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      await tester.pump();
    }

    await renderImages();

    expect(emojiImageReady('😀'), isTrue);
    // Images render a few at a time, so the raster thread is not held.
    expect(largestEmojiImageBatch, inInclusiveRange(1, 3));
    expect(find.semantics.byLabel('😀'), findsOne);

    tester.semantics.tap(find.semantics.byLabel('😀'));
    expect(controller.text, '😀');

    semantics.dispose();
    await tester.pumpWidget(const SizedBox());
    // The warm-up starts after 2 s.
    await tester.pump(const Duration(seconds: 3));
    await renderImages();
    // The warm-up also reads the icons of the sticker album bar, which this
    // page does not show.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    expect(
      svg.cache.evict(
        const SvgAssetLoader(Resources.assetsImagesGifStickerSvg)
            .cacheKey(null),
      ),
      isTrue,
    );
  });

  group('filterSupportedEmojis', () {
    test(
      'hides emoji matching missing-glyph metrics or wider than 1.25x good',
      () {
        const missingMetric = (width: 28.60, height: 31.00);
        const goodMetric = (width: 26.00, height: 34.00);
        const doubleMissingMetric = (width: 57.21, height: 31.00);
        const zwjFallbackMetric = (width: 52.00, height: 34.00);
        const slightlyWideGood = (width: 32.00, height: 34.00);

        final input = [
          '😀',
          '\u{1FAEB}', // missing single codepoint
          '\u{1FAF9}\u{1F3FB}', // missing base + skin tone (2x missing width)
          '😀\u200D🚀', // unsupported ZWJ (2x good width)
          '❤️', // supported, within 1.25x
        ];

        late List<String> measuredLines;
        final result = filterSupportedEmojis(
          input,
          measureLines: (lines) {
            measuredLines = lines;
            return [
              missingMetric, // U+10FFFF ref
              goodMetric, // U+1F600 ref
              goodMetric, // 😀
              missingMetric, // U+1FAEB
              doubleMissingMetric, // U+1FAF9 U+1F3FB
              zwjFallbackMetric, // 😀‍🚀
              slightlyWideGood, // ❤️
            ];
          },
        );

        expect(measuredLines, ['\u{10FFFF}', '😀', ...input]);
        expect(result, ['😀', '❤️']);
      },
    );

    test('keeps single-glyph emoji when missing ref matches good ref, but still hides too-wide emoji', () {
      const ahemMetric = (width: 26.0, height: 26.0);
      const wideMetric = (width: 52.0, height: 26.0);

      final result = filterSupportedEmojis([
        '😀',
        '😀\u200D🚀',
      ], measureLines: (_) => [ahemMetric, ahemMetric, ahemMetric, wideMetric]);

      expect(result, ['😀']);
    });

    test('returns empty list for empty input without measuring', () {
      var called = false;
      final result = filterSupportedEmojis(
        const [],
        measureLines: (_) {
          called = true;
          return const [];
        },
      );

      expect(result, isEmpty);
      expect(called, isFalse);
    });
  });

  group('skin-tone picker', () {
    List<EmojiLineMetric> macosLikeMetrics(List<String> lines) => [
      for (final line in lines)
        if (line == '\u{10FFFF}')
          (width: 28.60, height: 31.00)
        else
          (width: 26.00, height: 34.00),
    ];

    Widget buildEmojiPage(
      TextEditingController controller, {
      EmojiLineMeasurer? measureEmojiLines,
    }) => ProviderScope(
      child: MaterialApp(
        localizationsDelegates: const [
          Localization.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        home: BrightnessData(
          value: 0,
          brightnessThemeData: lightBrightnessThemeData,
          child: provider.ChangeNotifierProvider.value(
            value: controller,
            child: Material(
              child: SizedBox(
                width: 400,
                height: 400,
                child: EmojiPage(
                  measureEmojiLines: measureEmojiLines ?? macosLikeMetrics,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Offset semanticsGlobalCenter(WidgetTester tester, SemanticsNode node) {
      var rect = node.rect;
      SemanticsNode? current = node;
      while (current != null) {
        if (current.transform != null) {
          rect = MatrixUtils.transformRect(current.transform!, rect);
        }
        current = current.parent;
      }
      return rect.center / tester.view.devicePixelRatio;
    }

    Future<Offset> centerOfSemanticsLabel(
      WidgetTester tester,
      String label,
    ) async {
      final scrollable = find.byType(CustomScrollView);
      final target = find.semantics.byLabel(label);
      for (var i = 0; i < 30; i++) {
        final nodes = target.evaluate();
        if (nodes.isNotEmpty) {
          final center = semanticsGlobalCenter(tester, nodes.first);
          if (center.dy >= 80 && center.dy <= 360) {
            return center;
          }
        }
        await tester.drag(scrollable, const Offset(0, -200));
        await tester.pump();
      }
      fail('Could not scroll $label into visible viewport');
    }

    setUp(() {
      AccountKeyValue.instance.emojiSkinTones.clear();
      AccountKeyValue.instance.recentUsedEmoji.clear();
    });

    test('grid has no skin-tone modifier chars and contains base 👍', () {
      final allGrid = [for (final group in panelGroupedEmojis) ...group];
      final hasSkinTone = allGrid.where(
        (char) => char.runes.any((r) => r >= 0x1F3FB && r <= 0x1F3FF),
      );
      expect(hasSkinTone, isEmpty);
      expect(allGrid, contains('👍'));
    });

    test('skinToneVariantsFor returns uniform variants and drops unsupported', () {
      expect(
        skinToneVariantsFor('😀', measureLines: macosLikeMetrics),
        isEmpty,
      );
      expect(skinToneVariantsFor('👍', measureLines: macosLikeMetrics), [
        '👍',
        '👍🏻',
        '👍🏼',
        '👍🏽',
        '👍🏾',
        '👍🏿',
      ]);
      // Multi-person emoji offers base + 5 uniform tones only (no mixed tones).
      final coupleVariants = skinToneVariantsFor(
        '🧑‍🤝‍🧑',
        measureLines: macosLikeMetrics,
      );
      expect(coupleVariants, hasLength(6));
      for (final variant in coupleVariants.skip(1)) {
        final tones = variant.runes
            .where((r) => r >= 0x1F3FB && r <= 0x1F3FF)
            .toSet();
        expect(tones, hasLength(1));
      }

      // Inject line metrics where tone2 and tone5 are unsupported.
      const missing = (width: 28.60, height: 31.00);
      const good = (width: 26.00, height: 34.00);
      const wide = (width: 52.00, height: 34.00);
      final filtered = skinToneVariantsFor(
        '👍',
        measureLines: (lines) => [
          missing, // U+10FFFF
          good, // U+1F600
          good, // 👍
          good, // 👍🏻
          missing, // 👍🏼 unsupported
          good, // 👍🏽
          good, // 👍🏾
          wide, // 👍🏿 unsupported (too wide)
        ],
      );
      expect(filtered, ['👍', '👍🏻', '👍🏽', '👍🏾']);
    });

    testWidgets('remembered variant shows in the cell and tap inserts it', (
      tester,
    ) async {
      AccountKeyValue.instance.setEmojiSkinTone('👍', '👍🏽');
      final semantics = tester.ensureSemantics();
      final controller = TextEditingController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(buildEmojiPage(controller));
      final pos = await centerOfSemanticsLabel(tester, '👍🏽');
      await tester.tapAt(pos);
      await tester.pumpAndSettle();

      expect(controller.text, '👍🏽');
      expect(AccountKeyValue.instance.recentUsedEmoji.first, '👍🏽');
      semantics.dispose();
    });

    testWidgets(
      'falls back to base emoji when remembered skin tone is unsupported',
      (tester) async {
        AccountKeyValue.instance.setEmojiSkinTone('👍', '👍🏽');
        // All toned lines match the missing-glyph reference.
        List<EmojiLineMetric> unsupportedTones(List<String> lines) => [
          for (final line in lines)
            if (line == '\u{10FFFF}' ||
                line.runes.any((r) => r >= 0x1F3FB && r <= 0x1F3FF))
              (width: 28.60, height: 31.00)
            else
              (width: 26.00, height: 34.00),
        ];
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          buildEmojiPage(controller, measureEmojiLines: unsupportedTones),
        );
        await centerOfSemanticsLabel(tester, '👍');
        expect(find.semantics.byLabel('👍'), findsOneWidget);
        expect(find.semantics.byLabel('👍🏽'), findsNothing);
        await tester.pumpAndSettle();
        semantics.dispose();
      },
    );

    testWidgets(
      'right-click opens picker, Esc and outside tap close it, choosing saves/replaces/inserts',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(buildEmojiPage(controller));
        final thumbPos = await centerOfSemanticsLabel(tester, '👍');

        // Right-click opens picker.
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        expect(find.text('👍🏾'), findsOneWidget);

        // Esc closes picker.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);

        // Right-click again, then tap outside closes picker.
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);

        // Right-click again and choose 👍🏾.
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('👍🏾'));
        await tester.pumpAndSettle();

        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);
        expect(AccountKeyValue.instance.emojiSkinTones['👍'], '👍🏾');
        expect(
          (AccountKeyValue.instance.box.get('emojiSkinTones') as Map)['👍'],
          '👍🏾',
        );
        expect(controller.text, '👍🏾');
        expect(AccountKeyValue.instance.recentUsedEmoji.first, '👍🏾');
        expect(find.semantics.byLabel('👍🏾'), findsOneWidget);
        semantics.dispose();
      },
    );

    testWidgets('long-press opens picker on modifiable emoji', (tester) async {
      final semantics = tester.ensureSemantics();
      final controller = TextEditingController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(buildEmojiPage(controller));
      final thumbPos = await centerOfSemanticsLabel(tester, '👍');

      await tester.longPressAt(thumbPos);
      await tester.pumpAndSettle();

      expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
      expect(find.text('👍🏻'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets(
      'emoji without variants open no picker on right-click or long-press',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(buildEmojiPage(controller));
        final smileyPos = await centerOfSemanticsLabel(tester, '😀');

        await tester.tapAt(smileyPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);

        await tester.longPressAt(smileyPos);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);
        semantics.dispose();
      },
    );

    testWidgets(
      'scroll view meets divider directly and group jump aligns title to viewport top',
      (tester) async {
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(buildEmojiPage(controller));
        await tester.pumpAndSettle();

        final dividerBottom = tester.getBottomLeft(find.byType(Divider)).dy;
        final scrollTop = tester.getTopLeft(find.byType(CustomScrollView)).dy;
        // No 8 px dead clip strip between divider and scroll view.
        expect(scrollTop, closeTo(dividerBottom, 0.5));

        // Jump to Animals & Nature (tab index 2: 0=Recent, 1=Smileys, 2=Animals).
        final tabs = find.descendant(
          of: find.byType(TabBar),
          matching: find.byType(SvgPicture),
        );
        await tester.tap(tabs.at(2));
        await tester.pumpAndSettle();

        final l10n = Localization.of(
          tester.element(find.byType(CustomScrollView)),
        );
        final titleBox = find.ancestor(
          of: find.text(l10n.animalsAndNature),
          matching: find.byType(SizedBox),
        );
        final titleTop = tester.getTopLeft(titleBox.first).dy;
        expect(titleTop, closeTo(scrollTop, 1.0));
      },
    );

    testWidgets(
      'skin-tone picker inside HoverOverlay keeps panel open past close delay',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              localizationsDelegates: const [
                Localization.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
              ],
              home: Portal(
                child: BrightnessData(
                  value: 0,
                  brightnessThemeData: lightBrightnessThemeData,
                  child: provider.ChangeNotifierProvider.value(
                    value: controller,
                    child: Material(
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: HoverOverlay(
                          duration: const Duration(milliseconds: 200),
                          closeDuration: const Duration(milliseconds: 200),
                          closeWaitDuration: const Duration(milliseconds: 300),
                          portal: SizedBox(
                            width: 400,
                            height: 400,
                            child: EmojiPage(
                              measureEmojiLines: macosLikeMetrics,
                            ),
                          ),
                          child: const SizedBox(
                            width: 40,
                            height: 40,
                            child: Text('trigger'),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        expect(find.byType(EmojiPage), findsOneWidget);

        // Move into the panel and scroll 👍 into view.
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();
        final thumbPos = await centerOfSemanticsLabel(tester, '👍');

        // Right-click 👍 while hovering it, then wait 1 s (> 500 ms close delay).
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(find.byType(EmojiPage), findsOneWidget);
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        await tester.tap(find.text('👍🏾'));
        await tester.pumpAndSettle();

        expect(controller.text, '👍🏾');
        expect(AccountKeyValue.instance.emojiSkinTones['👍'], '👍🏾');
        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'Recents stays frozen while panel is open and updates on next open',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        // Sequence 1: empty Recents; two clicks 100 ms apart on 👍 insert 👍👍.
        await tester.pumpWidget(buildEmojiPage(controller));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await tester.tapAt(thumbPos);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(thumbPos);
        await tester.pumpAndSettle();
        expect(controller.text, '👍👍');

        // Closing and reopening shows 👍 in Recents.
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.pumpWidget(buildEmojiPage(controller));
        await tester.pumpAndSettle();
        expect(find.semantics.byLabel('👍'), findsOneWidget);

        // Sequence 2: Recents = [😂, 👍]; clicking 👍 twice in Recents inserts 👍👍.
        controller.clear();
        AccountKeyValue.instance.recentUsedEmoji
          ..clear()
          ..addAll(['😂', '👍']);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.pumpWidget(buildEmojiPage(controller));
        await tester.pumpAndSettle();

        final recentThumbPos = semanticsGlobalCenter(
          tester,
          find.semantics.byLabel('👍').evaluate().first,
        );
        await tester.tapAt(recentThumbPos);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(recentThumbPos);
        await tester.pumpAndSettle();
        expect(controller.text, '👍👍');
        semantics.dispose();
      },
    );

    testWidgets(
      'semantics exposes skin-tone long-press action only on modifiable emoji',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(buildEmojiPage(controller));
        await tester.pumpAndSettle();

        // Non-modifiable 😀 has no skin-tone long-press action.
        final smileyData = find.semantics
            .byLabel('😀')
            .evaluate()
            .first
            .getSemanticsData();
        expect(smileyData.hasAction(SemanticsAction.longPress), isFalse);

        // Modifiable 👍 exposes a long-press action that opens the picker.
        await centerOfSemanticsLabel(tester, '👍');
        final thumbNode = find.semantics.byLabel('👍').evaluate().first;
        final thumbData = thumbNode.getSemanticsData();
        expect(thumbData.hasAction(SemanticsAction.longPress), isTrue);

        tester.semantics.longPress(find.semantics.byLabel('👍'));
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        semantics.dispose();
      },
    );

    Widget buildOptionYHarness({
      required TextEditingController composerController,
      required FocusNode composerFocus,
      required FocusNode secondTabFocus,
      required VoidCallback onSend,
      required VoidCallback onClearQuote,
      required VoidCallback onSecondTabEsc,
      required void Function(TabController) onTabController,
      GlobalKey<NavigatorState>? navigatorKey,
    }) => ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: const [
          Localization.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        home: Portal(
          child: BrightnessData(
            value: 0,
            brightnessThemeData: lightBrightnessThemeData,
            child: provider.ChangeNotifierProvider.value(
              value: composerController,
              child: Material(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    HoverOverlay(
                      duration: const Duration(milliseconds: 200),
                      closeDuration: const Duration(milliseconds: 200),
                      closeWaitDuration: const Duration(milliseconds: 300),
                      portal: SizedBox(
                        width: 400,
                        height: 400,
                        child: DefaultTabController(
                          length: 2,
                          child: Builder(
                            builder: (context) {
                              onTabController(DefaultTabController.of(context));
                              return TabBarView(
                                physics: const NeverScrollableScrollPhysics(),
                                children: [
                                  _KeepAliveWrapper(
                                    child: EmojiPage(
                                      measureEmojiLines: macosLikeMetrics,
                                    ),
                                  ),
                                  CallbackShortcuts(
                                    bindings: {
                                      const SingleActivator(
                                        LogicalKeyboardKey.escape,
                                      ): onSecondTabEsc,
                                    },
                                    child: Center(
                                      child: TextField(
                                        key: const Key('second_tab_field'),
                                        focusNode: secondTabFocus,
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                      child: const SizedBox(
                        width: 40,
                        height: 40,
                        child: Text('trigger'),
                      ),
                    ),
                    const Spacer(),
                    CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.enter): onSend,
                        const SingleActivator(LogicalKeyboardKey.escape):
                            onClearQuote,
                      },
                      child: TextField(
                        key: const Key('composer_field'),
                        controller: composerController,
                        focusNode: composerFocus,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    // Covers HoverOverlay close-delay bug (root route barrier caused mouse exit).
    testWidgets(
      'Option Y 1: right-click 👍, wait > 500 ms, click 👍🏾 inserts & saves with panel mounted',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () {},
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(find.byType(EmojiPage), findsOneWidget);

        await tester.tap(find.text('👍🏾'));
        await tester.pumpAndSettle();

        expect(controller.text, '👍🏾');
        expect(AccountKeyValue.instance.emojiSkinTones['👍'], '👍🏾');
        expect(find.byType(EmojiPage), findsOneWidget);
        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    // Covers screen-reader BlockSemantics + per-tone semantics buttons.
    testWidgets(
      'Option Y 2: semantics long-press blocks grid, exposes 6 tone buttons, semantics tap inserts & restores grid',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () {},
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        await centerOfSemanticsLabel(tester, '👍');
        expect(find.semantics.byLabel('👎'), findsOneWidget);

        tester.semantics.longPress(find.semantics.byLabel('👍'));
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        expect(find.semantics.byLabel('👎'), findsNothing);
        for (final tone in const [
          '👍',
          '👍🏻',
          '👍🏼',
          '👍🏽',
          '👍🏾',
          '👍🏿',
        ]) {
          expect(find.semantics.byLabel(tone), findsOneWidget);
        }

        tester.semantics.tap(find.semantics.byLabel('👍🏽'));
        await tester.pumpAndSettle();

        expect(controller.text, '👍🏽');
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);
        expect(find.semantics.byLabel('👎'), findsOneWidget);
        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    // Covers desktop right-click unfocus + Esc precedence + Enter send.
    testWidgets(
      'Option Y 3: composer keeps focus on right-click, Esc closes picker without clearing quote, Enter sends',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });
        var sendCount = 0;
        var clearQuoteCount = 0;

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () => sendCount++,
            onClearQuote: () => clearQuoteCount++,
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        composerFocus.requestFocus();
        await tester.pump();
        expect(composerFocus.hasFocus, isTrue);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        expect(composerFocus.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);
        expect(clearQuoteCount, 0);
        expect(composerFocus.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(sendCount, 1);

        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    // Covers Tab-escape and Enter-repeat findings (picker never takes focus or handles Enter).
    testWidgets(
      'Option Y 4: Tab and held Enter never select a tone or move focus into the picker',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () {},
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        composerFocus.requestFocus();
        await tester.pump();

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        for (var i = 0; i < 6; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final primaryCtx = FocusManager.instance.primaryFocus?.context;
          if (primaryCtx != null) {
            expect(
              find.descendant(
                of: find.byKey(emojiSkinTonePickerKey),
                matching: find.byElementPredicate((e) => e == primaryCtx),
              ),
              findsNothing,
            );
          }
        }

        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(controller.text, isEmpty);
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    // Covers keep-alive tab switch + hidden picker focus/Esc leak.
    testWidgets(
      'Option Y 5: switching tab closes picker, Esc reaches second tab, tapping its TextField keeps focus',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });
        late TabController tabController;
        var secondTabEscCount = 0;

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () {},
            onSecondTabEsc: () => secondTabEscCount++,
            onTabController: (c) => tabController = c,
          ),
        );
        await tester.pumpAndSettle();

        composerFocus.requestFocus();
        await tester.pump();

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        tabController.index = 1;
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);

        await tester.tap(find.byKey(const Key('second_tab_field')));
        await tester.pumpAndSettle();
        expect(secondTabFocus.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(secondTabEscCount, 1);
        expect(secondTabFocus.hasFocus, isTrue);

        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    // Covers ModalRoute.isCurrent guard when a dialog is pushed above the picker.
    testWidgets(
      'Option Y 6: Esc closes dialog pushed above open picker instead of being swallowed by picker',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        final navigatorKey = GlobalKey<NavigatorState>();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () {},
            onSecondTabEsc: () {},
            onTabController: (_) {},
            navigatorKey: navigatorKey,
          ),
        );
        await tester.pumpAndSettle();

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        showDialog<void>(
          context: navigatorKey.currentContext!,
          builder: (_) => const AlertDialog(title: Text('Dialog Above')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Dialog Above'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Dialog Above'), findsNothing);

        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'Option Y 7: holding Escape closes picker without repeat clearing the quote',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });
        var clearQuoteCount = 0;

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () => clearQuoteCount++,
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        composerFocus.requestFocus();
        await tester.pump();
        expect(composerFocus.hasFocus, isTrue);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);
        expect(clearQuoteCount, 0);

        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'Option Y 8: Esc closes picker when focus is on route scope (after album-bar click)',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () {},
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        // Focus is on route scope (not on composer).
        composerFocus.unfocus();
        await tester.pump();
        expect(composerFocus.hasFocus, isFalse);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);

        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'Option Y 9: Esc (including repeats) closes picker without clearing focused search TextField',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final searchController = TextEditingController(text: 'hello');
        final searchFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          searchController.dispose();
          searchFocus.dispose();
        });
        var searchEscCount = 0;

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              localizationsDelegates: const [
                Localization.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
              ],
              home: Portal(
                child: BrightnessData(
                  value: 0,
                  brightnessThemeData: lightBrightnessThemeData,
                  child: provider.ChangeNotifierProvider.value(
                    value: controller,
                    child: Material(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          CallbackShortcuts(
                            bindings: {
                              const SingleActivator(
                                LogicalKeyboardKey.escape,
                              ): () {
                                searchEscCount++;
                                searchController.clear();
                              },
                            },
                            child: TextField(
                              controller: searchController,
                              focusNode: searchFocus,
                            ),
                          ),
                          SizedBox(
                            width: 400,
                            height: 400,
                            child: EmojiPage(
                              measureEmojiLines: macosLikeMetrics,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        searchFocus.requestFocus();
        await tester.pump();
        expect(searchFocus.hasFocus, isTrue);

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(find.byKey(emojiSkinTonePickerKey), findsNothing);
        expect(searchEscCount, 0);
        expect(searchController.text, 'hello');
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'Option Y 10: dialog on root Navigator above nested Navigator gets Esc while picker stays unaffected',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final rootNavKey = GlobalKey<NavigatorState>();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              navigatorKey: rootNavKey,
              localizationsDelegates: const [
                Localization.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
              ],
              home: Portal(
                child: BrightnessData(
                  value: 0,
                  brightnessThemeData: lightBrightnessThemeData,
                  child: provider.ChangeNotifierProvider.value(
                    value: controller,
                    child: Material(
                      child: Navigator(
                        onGenerateRoute: (_) => MaterialPageRoute<void>(
                          builder: (_) => SizedBox(
                            width: 400,
                            height: 400,
                            child: EmojiPage(
                              measureEmojiLines: macosLikeMetrics,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        showDialog<void>(
          context: rootNavKey.currentContext!,
          builder: (_) => const AlertDialog(title: Text('Root Dialog')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Root Dialog'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(find.text('Root Dialog'), findsNothing);
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );

    testWidgets(
      'Option Y 11: holding Esc while panel unmounts still swallows repeats, fresh Esc reaches composer',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        final composerFocus = FocusNode();
        final secondTabFocus = FocusNode();
        addTearDown(() {
          controller.dispose();
          composerFocus.dispose();
          secondTabFocus.dispose();
        });
        var clearQuoteCount = 0;

        await tester.pumpWidget(
          buildOptionYHarness(
            composerController: controller,
            composerFocus: composerFocus,
            secondTabFocus: secondTabFocus,
            onSend: () {},
            onClearQuote: () => clearQuoteCount++,
            onSecondTabEsc: () {},
            onTabController: (_) {},
          ),
        );
        await tester.pumpAndSettle();

        composerFocus.requestFocus();
        await tester.pump();
        expect(composerFocus.hasFocus, isTrue);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(20, 20));
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(200, 200));
        await tester.pumpAndSettle();

        final thumbPos = await centerOfSemanticsLabel(tester, '👍');
        await mouse.moveTo(thumbPos);
        await tester.pump();
        await tester.tapAt(thumbPos, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.byKey(emojiSkinTonePickerKey), findsOneWidget);

        // Press and hold Escape, then move pointer outside so HoverOverlay unmounts the panel.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await mouse.moveTo(const Offset(900, 700));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(find.byType(EmojiPage), findsNothing);

        // Escape repeats arriving after panel unmount must NOT clear the quote.
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(clearQuoteCount, 0);

        // A fresh Escape press after release reaches the composer normally.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(clearQuoteCount, 1);

        await mouse.removePointer();
        semantics.dispose();
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );
  });

  group('pixel fallback filter (Linux NotoColorEmoji)', () {
    test('resolveUnsupportedEmojiPixels skips pixel check when layout can distinguish missing', () async {
      var pixelCalled = false;
      final result = await resolveUnsupportedEmojiPixels(
        ['😀', '\u{1FAEB}'],
        measureLines: (lines) => [
          (width: 28.60, height: 34.00), // U+10FFFF
          (width: 26.00, height: 34.00), // U+1F600
        ],
        pixelCheck: (_) async {
          pixelCalled = true;
          return {'\u{1FAEB}'};
        },
      );
      expect(pixelCalled, isFalse);
      expect(result, isEmpty);
    });

    test('resolveUnsupportedEmojiPixels runs pixel check when layout metrics match', () async {
      late List<String> checked;
      final result = await resolveUnsupportedEmojiPixels(
        ['😀', '\u{1FAEB}'],
        measureLines: (lines) => [
          (width: 32.37, height: 30.00), // U+10FFFF
          (width: 32.37, height: 30.00), // U+1F600
        ],
        pixelCheck: (candidates) async {
          checked = candidates;
          return {'\u{1FAEB}'};
        },
      );
      expect(checked, ['😀', '\u{1FAEB}']);
      expect(result, {'\u{1FAEB}'});
    });

    test('resolveUnsupportedEmojiPixels splits large candidate lists into frame-budgeted batches', () async {
      final candidates = [
        for (var i = 0; i < 150; i++) String.fromCharCode(0x1F600 + i),
      ];
      final batchSizes = <int>[];
      var yields = 0;
      final result = await resolveUnsupportedEmojiPixels(
        candidates,
        measureLines: (lines) => const [
          (width: 32.37, height: 30.00),
          (width: 32.37, height: 30.00),
        ],
        yieldBatch: () async {
          yields++;
        },
        pixelCheck: (batch) async {
          batchSizes.add(batch.length);
          return {
            for (final emoji in batch)
              if (emoji == candidates[10] || emoji == candidates[140]) emoji,
          };
        },
      );

      expect(batchSizes.length, greaterThan(1));
      expect(yields, batchSizes.length - 1);
      expect(batchSizes.every((size) => size <= 64), isTrue);
      expect(batchSizes.reduce((a, b) => a + b), candidates.length);
      expect(result, {candidates[10], candidates[140]});
    });

    test('filterSupportedEmojis and skinToneVariantsFor drop pixel-unsupported emoji', () {
      const notoMetric = (width: 32.37, height: 30.00);
      List<EmojiLineMetric> notoMetrics(List<String> lines) =>
          List.filled(lines.length, notoMetric);

      final filtered = filterSupportedEmojis(
        ['😀', '\u{1FAEB}', '🎉'],
        measureLines: notoMetrics,
        unsupportedByPixels: {'\u{1FAEB}'},
      );
      expect(filtered, ['😀', '🎉']);

      final variants = skinToneVariantsFor(
        '👍',
        measureLines: notoMetrics,
        unsupportedByPixels: {'👍🏼', '👍🏿'},
      );
      expect(variants, ['👍', '👍🏻', '👍🏽', '👍🏾']);
    });

    testWidgets(
      'open panel updates when pixel check finishes and keeps visible row anchored',
      (tester) async {
        final completer = Completer<Set<String>>();
        setEmojiPixelCheckForTesting((_) => completer.future);
        addTearDown(() => setEmojiPixelCheckForTesting(null));

        final semantics = tester.ensureSemantics();
        final controller = TextEditingController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              localizationsDelegates: const [
                Localization.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
              ],
              home: BrightnessData(
                value: 0,
                brightnessThemeData: lightBrightnessThemeData,
                child: provider.ChangeNotifierProvider.value(
                  value: controller,
                  child: const Material(
                    child: SizedBox(
                      width: 400,
                      height: 400,
                      child: EmojiPage(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Jump to Animals & Nature (tab index 2) while pixel check is still pending.
        final tabs = find.descendant(
          of: find.byType(TabBar),
          matching: find.byType(SvgPicture),
        );
        await tester.tap(tabs.at(2));
        await tester.pumpAndSettle();

        final animalGroup = panelGroupedEmojis[1];
        final anchorEmoji = animalGroup[0];
        final removedAnimalEmoji = animalGroup[1];

        double topOfSemantics(String label) {
          final node = find.semantics.byLabel(label).evaluate().first;
          var rect = node.rect;
          SemanticsNode? current = node;
          while (current != null) {
            if (current.transform != null) {
              rect = MatrixUtils.transformRect(current.transform!, rect);
            }
            current = current.parent;
          }
          return rect.top / tester.view.devicePixelRatio;
        }

        expect(find.semantics.byLabel(removedAnimalEmoji), findsOneWidget);
        final anchorTopBefore = topOfSemantics(anchorEmoji);

        // Complete the pixel check: drop 10 emojis from Smileys (shrinks rows above)
        // plus one visible emoji in Animals & Nature.
        completer.complete({
          ...panelGroupedEmojis[0].take(10),
          removedAnimalEmoji,
        });
        await tester.pumpAndSettle();

        expect(find.semantics.byLabel(removedAnimalEmoji), findsNothing);
        expect(find.semantics.byLabel(anchorEmoji), findsOneWidget);
        expect(topOfSemantics(anchorEmoji), closeTo(anchorTopBefore, 1.0));
        semantics.dispose();
      },
    );
  });
}

class _KeepAliveWrapper extends StatefulWidget {
  const new({required this.child});

  final Widget child;

  @override
  State<_KeepAliveWrapper> createState() => _KeepAliveWrapperState();
}

class _KeepAliveWrapperState extends State<_KeepAliveWrapper>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
