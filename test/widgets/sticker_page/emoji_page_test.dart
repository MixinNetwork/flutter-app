import 'dart:io';

import 'package:flutter_app/account/account_key_value.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/constants/resources.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/widgets/sticker_page/emoji_page.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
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
}
