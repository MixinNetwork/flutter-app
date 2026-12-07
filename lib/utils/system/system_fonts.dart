import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../emoji.dart';
import '../logger.dart';

bool _fallbackFontsLoaded = false;

String? loadedFallbackFonts;

/// The system CJK font family on Linux. Text whose fonts lack a character
/// falls back through fontconfig for every paragraph, which costs about 3 ms
/// per paragraph, so the theme lists the emoji family and a CJK family as
/// fallbacks. The emoji family is first: the CJK fonts also have black and
/// white glyphs for some emoji, for example U+1F17F.
///
/// It is not the main family: its Latin glyphs and punctuation differ from
/// the system UI font.
String? _linuxCjkFamily;

/// The first installed family of the Material fallbacks for Linux ('Ubuntu',
/// 'Cantarell', 'DejaVu Sans' and others), which drew Latin text while the
/// theme kept them. The theme fallbacks are replaced with the emoji and CJK
/// families, so the theme uses this family as the main family. It also
/// avoids the search for the missing 'Roboto' on first layout.
String? _linuxLatinFamily;

/// The system monospace font family on Linux, for code text. The usual code
/// font names are not installed on Linux, and each missing name costs a
/// fontconfig search on first use.
String? linuxMonospaceFamily;

Future<String?> _matchLinuxFamily(String pattern) async {
  try {
    final result = await Process.run('fc-match', [
      '-f',
      '%{family[0]}',
      pattern,
    ]);
    final family = (result.stdout as String).trim();
    if (result.exitCode == 0 && family.isNotEmpty) return family;
  } catch (error) {
    w('failed to match a font family for $pattern: $error');
  }
  return null;
}

Future<void> loadFallbackFonts() async {
  if (!Platform.isLinux) return;
  await _loadLinuxFonts();
  _warmLinuxFonts();
}

/// Lays out text once in each font weight the app uses, before the first
/// frame. The first layout of a family and weight searches fontconfig for
/// about 10 ms, which would otherwise stall the first chat or post that uses
/// it.
void _warmLinuxFonts() {
  final watch = Stopwatch()..start();
  final fallback = [kEmojiFontFamily, ?_linuxCjkFamily];
  final families = [
    loadedFallbackFonts ?? _linuxLatinFamily,
    ?linuxMonospaceFamily,
  ];
  for (final family in families) {
    for (final weight in const [
      FontWeight.w400,
      FontWeight.w500,
      FontWeight.w600,
      FontWeight.w700,
    ]) {
      TextPainter(
          text: TextSpan(
            text: 'a',
            style: TextStyle(
              fontFamily: family,
              fontFamilyFallback: fallback,
              fontWeight: weight,
            ),
          ),
          textDirection: TextDirection.ltr,
        )
        ..layout()
        ..dispose();
    }
  }
  i('warmed linux fonts in ${watch.elapsedMilliseconds} ms');
}

// TODO(BIN): remove this when https://github.com/flutter/flutter/issues/90951 has been fixed.
Future<void> _loadLinuxFonts() async {
  // Skip load fallback fonts if current system language is en.
  // See more: https://github.com/flutter/flutter/issues/90951
  final monospace = _matchLinuxFamily('monospace');
  final latinFallbacks = Typography.material2021(platform: TargetPlatform.linux)
      .black
      .bodyMedium
      ?.fontFamilyFallback;
  if (latinFallbacks != null) {
    _linuxLatinFamily = await _matchLinuxFamily(latinFallbacks.join(','));
  }
  if (PlatformDispatcher.instance.locale.languageCode == 'en') {
    _linuxCjkFamily = await _matchLinuxFamily(':lang=zh-cn');
    linuxMonospaceFamily = await monospace;
    return;
  }
  linuxMonospaceFamily = await monospace;
  if (_fallbackFontsLoaded) {
    return;
  }
  _fallbackFontsLoaded = true;

  // On some Linux systems(Ubuntu 20.04）, flutter can not render CJK fonts correctly when
  // current system language is not en.
  // https://github.com/flutter/flutter/issues/90951
  // We load the DroidSansFallbackFull font from the system and use it as a fallback.
  try {
    final matchedResult = Process.runSync('fc-match', ['-f', '%{family}']);
    if (matchedResult.exitCode != 0) {
      e('failed to get best match font family. error: ${matchedResult.stderr}');
      return;
    }
    final result = Process.runSync('fc-list', [
      '-f',
      '%{family}:%{file}\n',
      matchedResult.stdout as String,
    ]);
    final lines = const LineSplitter().convert(result.stdout as String);
    String? fontFamily;
    final fontPaths = <String>[];
    assert(lines.isNotEmpty);
    for (final line in lines) {
      // font config "family:file"
      final fontConfig = line.split(':');
      assert(
        fontConfig.length == 2,
        'font config do not match required format. $fontConfig',
      );
      if (fontFamily == null) {
        fontFamily = fontConfig.first;
        fontPaths.add(fontConfig[1]);
      } else if (fontFamily == fontConfig.first) {
        fontPaths.add(fontConfig[1]);
      } else {
        w(
          'font family not match. expect $fontFamily, but ${fontConfig.first}. line: $line',
        );
      }
    }
    if (fontPaths.isEmpty || fontFamily == null) {
      w('failed to retriver font config: $lines');
      return;
    }
    loadedFallbackFonts = fontFamily;
    for (final path in fontPaths) {
      d('load fallback fonts: $fontFamily $path');
      try {
        final file = File(path.trim());
        final bytes = file.readAsBytesSync();
        await loadFontFromList(bytes, fontFamily: fontFamily);
      } catch (e, stacktrace) {
        w('failed to load font $path, $e $stacktrace');
      }
    }
  } catch (error, stacktrace) {
    e('failed to load system fonts, error: $error, $stacktrace');
  }
}

extension ApplyFontsExtension on ThemeData {
  ThemeData withFallbackFonts() {
    final List<String> fallback;
    if (Platform.isWindows) {
      fallback = ['Microsoft Yahei', kEmojiFontFamily];
    } else if (Platform.isLinux) {
      fallback = [kEmojiFontFamily, ?_linuxCjkFamily];
    } else {
      return this;
    }
    final family = loadedFallbackFonts ?? _linuxLatinFamily;
    return copyWith(
      textTheme: textTheme.applyFonts(family, fallback),
      primaryTextTheme: primaryTextTheme.applyFonts(family, fallback),
    );
  }
}

extension _TextTheme on TextTheme {
  TextTheme applyFonts(String? fontFamily, List<String>? fontFamilyFallback) =>
      copyWith(
        displayLarge: displayLarge?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        displayMedium: displayMedium?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        displaySmall: displaySmall?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        headlineLarge: headlineLarge?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        headlineMedium: headlineMedium?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        headlineSmall: headlineSmall?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        titleLarge: titleLarge?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        titleMedium: titleMedium?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        titleSmall: titleSmall?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        bodyLarge: bodyLarge?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        bodyMedium: bodyMedium?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        bodySmall: bodySmall?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        labelLarge: labelLarge?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        labelMedium: labelMedium?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
        labelSmall: labelSmall?.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: fontFamilyFallback,
        ),
      );
}
