import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:emojis/emoji.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart' hide useTabController;
import 'package:flutter_svg/svg.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_hooks/material_hooks.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_graphics/vector_graphics_compat.dart'
    show RenderingStrategy;

import '../../account/account_key_value.dart';
import '../../constants/resources.dart';
import '../../utils/emoji.dart';
import '../../utils/extension/extension.dart';
import '../interactive_decorated_box.dart';

final _emojiScrollOffsetProvider = StateProvider<double>((ref) => 0);

const emojiGroups = [
  [EmojiGroup.smileysEmotion, EmojiGroup.peopleBody],
  [EmojiGroup.animalsNature],
  [EmojiGroup.foodDrink],
  [EmojiGroup.travelPlaces],
  [EmojiGroup.activities],
  [EmojiGroup.objects],
  [EmojiGroup.symbols],
  [EmojiGroup.flags],
];

final _emojiStyle = TextStyle(
  fontSize: 26,
  fontFamily: kEmojiFontFamily,
  inherit: false,
);

typedef EmojiLineMetric = ({double width, double height});
typedef EmojiLineMeasurer = List<EmojiLineMetric> Function(List<String> lines);
typedef EmojiPixelCheck = Future<Set<String>> Function(List<String> candidates);

const _missingEmojiRef = '\u{10FFFF}';
const _goodEmojiRef = '😀';
const _metricEpsilon = 0.01;
const _maxSingleEmojiWidthFactor = 1.25;

const _scrollTopPadding = 8.0;

// Skin-tone picker motion constants.
const _pickerEnterDuration = Duration(milliseconds: 180);
const _pickerExitDuration = Duration(milliseconds: 120);
const _pickerEnterCurve = Curves.easeOutCubic;
const _pickerEnterSurfaceOpacityInterval = Interval(
  0,
  0.30,
  curve: Curves.easeOut,
);
const _pickerEnterContentInterval = Interval(0.35, 1, curve: Curves.easeOut);
const _pickerExitContentInterval = Interval(0.65, 1, curve: Curves.easeOut);
const _pickerExitSurfaceInterval = Interval(0, 0.65, curve: Curves.easeIn);
const _pickerStartScale = 0.85;
const _pickerSlideOffset = 6.0;

List<EmojiLineMetric> _measureEmojiLines(List<String> lines) {
  final builder =
      ui.ParagraphBuilder(
          ui.ParagraphStyle(textDirection: ui.TextDirection.ltr),
        )
        ..pushStyle(
          ui.TextStyle(
            fontSize: _emojiStyle.fontSize,
            fontFamily: _emojiStyle.fontFamily,
          ),
        )
        ..addText(lines.join('\n'));
  final paragraph = builder.build()
    ..layout(const ui.ParagraphConstraints(width: double.infinity));
  final metrics = [
    for (final line in paragraph.computeLineMetrics())
      (width: line.width, height: line.height),
  ];
  paragraph.dispose();
  return metrics;
}

bool _canDistinguishMissingByLayout({EmojiLineMeasurer? measureLines}) {
  final metrics = (measureLines ?? _measureEmojiLines)(const [
    _missingEmojiRef,
    _goodEmojiRef,
  ]);
  if (metrics.length != 2) return false;
  return (metrics[0].width - metrics[1].width).abs() >= _metricEpsilon ||
      (metrics[0].height - metrics[1].height).abs() >= _metricEpsilon;
}

/// Renders [candidates] twice into one clipped 24x24 atlas: top half in black
/// text color, bottom half in white text color. A color emoji glyph ignores
/// text color so both halves match and have non-empty pixels; a .notdef box or
/// monochrome fallback takes the text color so they differ (or renders blank).
/// Fails open if U+1F600 itself does not render as a color glyph (e.g. Ahem).
Future<Set<String>> _findUnsupportedEmojiPixels(List<String> candidates) async {
  if (candidates.isEmpty) return const {};
  const cell = 24;
  const cols = 48;
  final total = candidates.length + 1;
  final rows = (total + cols - 1) ~/ cols;
  const imgW = cols * cell;
  final halfH = rows * cell;
  final imgH = halfH * 2;

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);

  void drawCell(int idx, String text, Color color, double yOffset) {
    final x = (idx % cols) * cell.toDouble();
    final y = (idx ~/ cols) * cell.toDouble() + yOffset;
    final builder =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(textDirection: ui.TextDirection.ltr),
          )
          ..pushStyle(
            ui.TextStyle(
              fontSize: 14,
              fontFamily: _emojiStyle.fontFamily,
              color: color,
            ),
          )
          ..addText(text);
    final p = builder.build()
      ..layout(const ui.ParagraphConstraints(width: double.infinity));
    canvas
      ..save()
      ..clipRect(Rect.fromLTWH(x, y, cell.toDouble(), cell.toDouble()))
      ..drawParagraph(p, Offset(x, y))
      ..restore();
    p.dispose();
  }

  void drawPass(Color color, double yOffset) {
    drawCell(0, _goodEmojiRef, color, yOffset);
    for (var i = 0; i < candidates.length; i++) {
      drawCell(i + 1, candidates[i], color, yOffset);
    }
  }

  drawPass(const Color(0xFF000000), 0);
  drawPass(const Color(0xFFFFFFFF), halfH.toDouble());

  final picture = recorder.endRecording();
  final image = await picture.toImage(imgW, imgH);
  picture.dispose();
  final byteData = await image.toByteData();
  image.dispose();
  if (byteData == null) return const {};
  final bytes = byteData.buffer.asUint8List();
  const stride = imgW * 4;

  bool isColorGlyph(int idx) {
    final cx = (idx % cols) * cell;
    final cy = (idx ~/ cols) * cell;
    var hasVisiblePixel = false;
    for (var dy = 0; dy < cell; dy++) {
      final blackRow = (cy + dy) * stride + cx * 4;
      final whiteRow = (cy + halfH + dy) * stride + cx * 4;
      for (var dx = 0; dx < cell * 4; dx += 4) {
        final bR = bytes[blackRow + dx];
        final bG = bytes[blackRow + dx + 1];
        final bB = bytes[blackRow + dx + 2];
        final bA = bytes[blackRow + dx + 3];
        if (bA != 0) hasVisiblePixel = true;
        if (bR != bytes[whiteRow + dx] ||
            bG != bytes[whiteRow + dx + 1] ||
            bB != bytes[whiteRow + dx + 2] ||
            bA != bytes[whiteRow + dx + 3]) {
          return false;
        }
      }
    }
    return hasVisiblePixel;
  }

  if (!isColorGlyph(0)) return const {};

  return {
    for (var i = 0; i < candidates.length; i++)
      if (!isColorGlyph(i + 1)) candidates[i],
  };
}

const _pixelCheckBatchSize = 64;

Future<void> _yieldPixelBatch() {
  final completer = Completer<void>();
  SchedulerBinding.instance.scheduleTask(
    completer.complete,
    Priority.animation,
  );
  return completer.future;
}

/// Runs the pixel check only when layout metrics cannot tell missing glyphs
/// from real emoji (e.g. Linux NotoColorEmoji where .notdef has the same
/// width and height as a real emoji). Splits work into small batches scheduled
/// between frames so the UI thread is not blocked.
@visibleForTesting
Future<Set<String>> resolveUnsupportedEmojiPixels(
  List<String> candidates, {
  EmojiLineMeasurer? measureLines,
  EmojiPixelCheck? pixelCheck,
  Future<void> Function()? yieldBatch,
}) async {
  if (candidates.isEmpty ||
      _canDistinguishMissingByLayout(measureLines: measureLines)) {
    return const {};
  }
  final check = pixelCheck ?? _findUnsupportedEmojiPixels;
  final yieldFn = yieldBatch ?? _yieldPixelBatch;
  final unsupported = <String>{};
  for (var i = 0; i < candidates.length; i += _pixelCheckBatchSize) {
    if (i > 0) await yieldFn();
    final end = math.min(i + _pixelCheckBatchSize, candidates.length);
    unsupported.addAll(await check(candidates.sublist(i, end)));
  }
  return unsupported;
}

final _pixelUnsupportedEmojis = ValueNotifier<Set<String>?>(null);
Future<void>? _pixelCheckFuture;
EmojiPixelCheck? _pixelCheckOverride;

Future<void> _warmUnsupportedEmojiPixels() => _pixelCheckFuture ??= () async {
  final candidates = <String>{
    for (final group in _groupedEmojis) ...group,
    ...AccountKeyValue.instance.recentUsedEmoji,
  }.toList();
  final override = _pixelCheckOverride;
  _pixelUnsupportedEmojis.value = override != null
      ? await override(candidates)
      : await resolveUnsupportedEmojiPixels(candidates);
}();

@visibleForTesting
Future<void> warmEmojiSupportForTesting() => _warmUnsupportedEmojiPixels();

@visibleForTesting
void setEmojiPixelCheckForTesting(EmojiPixelCheck? pixelCheck) {
  _pixelCheckOverride = pixelCheck;
  _pixelCheckFuture = null;
  _pixelUnsupportedEmojis.value = null;
}

/// Drops emoji the system emoji font cannot draw: those matching the U+10FFFF
/// missing-glyph metrics, laying out wider than a single emoji (e.g. an
/// unsupported ZWJ sequence or skin-tone pair), or found missing by the pixel
/// atlas check.
@visibleForTesting
List<String> filterSupportedEmojis(
  List<String> emojis, {
  EmojiLineMeasurer? measureLines,
  Set<String>? unsupportedByPixels,
}) {
  if (emojis.isEmpty) return const [];
  final lines = [_missingEmojiRef, _goodEmojiRef, ...emojis];
  final metrics = (measureLines ?? _measureEmojiLines)(lines);
  if (metrics.length != lines.length) return emojis;

  final missing = metrics[0];
  final good = metrics[1];
  final canMatchMissing =
      (missing.width - good.width).abs() >= _metricEpsilon ||
      (missing.height - good.height).abs() >= _metricEpsilon;
  final maxWidth = good.width * _maxSingleEmojiWidthFactor;

  return [
    for (var i = 0; i < emojis.length; i++)
      if ((unsupportedByPixels == null ||
              !unsupportedByPixels.contains(emojis[i])) &&
          !_isUnsupportedEmoji(
            metrics[i + 2],
            missing: missing,
            canMatchMissing: canMatchMissing,
            maxWidth: maxWidth,
          ))
        emojis[i],
  ];
}

bool _isUnsupportedEmoji(
  EmojiLineMetric metric, {
  required EmojiLineMetric missing,
  required bool canMatchMissing,
  required double maxWidth,
}) {
  if (metric.width > maxWidth) return true;
  if (!canMatchMissing) return false;
  return (metric.width - missing.width).abs() < _metricEpsilon &&
      (metric.height - missing.height).abs() < _metricEpsilon;
}

bool _isSkinToneCode(int rune) => rune >= 0x1F3FB && rune <= 0x1F3FF;

bool _hasSkinTone(String char) => char.runes.any(_isSkinToneCode);

String _skinToneBaseKey(String char) => String.fromCharCodes(
  char.runes.where(
    (rune) => !_isSkinToneCode(rune) && rune != Emoji.variationSelector16,
  ),
);

// Base emoji -> [base, tone1..tone5] (uniform tones only), derived from the
// emojis package dataset.
final _allSkinToneVariants = () {
  final baseByKey = <String, String>{};
  for (final emoji in Emoji.all()) {
    if (!_hasSkinTone(emoji.char)) {
      baseByKey[_skinToneBaseKey(emoji.char)] = emoji.char;
    }
  }
  final byBase = <String, Map<int, String>>{};
  for (final emoji in Emoji.all()) {
    final tones = emoji.char.runes.where(_isSkinToneCode).toSet();
    if (tones.length != 1) continue;
    final base = baseByKey[_skinToneBaseKey(emoji.char)];
    if (base != null) {
      byBase.putIfAbsent(base, () => {})[tones.first] = emoji.char;
    }
  }
  return {
    for (final entry in byBase.entries)
      entry.key: [
        entry.key,
        for (var tone = 0x1F3FB; tone <= 0x1F3FF; tone++) ?entry.value[tone],
      ],
  };
}();

@visibleForTesting
List<String> skinToneVariantsFor(
  String baseEmoji, {
  EmojiLineMeasurer? measureLines,
  Set<String>? unsupportedByPixels,
}) {
  final candidates = _allSkinToneVariants[baseEmoji];
  if (candidates == null) return const [];
  final supported = filterSupportedEmojis(
    candidates,
    measureLines: measureLines,
    unsupportedByPixels: unsupportedByPixels,
  );
  return supported.length > 1 ? supported : const [];
}

String _resolvedEmojiForBase(
  String base,
  Map<String, String> skinTones, {
  EmojiLineMeasurer? measureLines,
  Set<String>? unsupportedByPixels,
}) {
  final chosen = skinTones[base];
  if (chosen == null || chosen == base) return base;
  return skinToneVariantsFor(
        base,
        measureLines: measureLines,
        unsupportedByPixels: unsupportedByPixels,
      ).contains(chosen)
      ? chosen
      : base;
}

List<String> _groupEmojis(List<EmojiGroup> group) => group
    .expand(Emoji.byGroup)
    .where((e) => !_hasSkinTone(e.char))
    .map((emoji) => emoji.char)
    .toList();

// Each group filters thousands of emoji, so the panel computes them once.
final _groupedEmojis = () {
  final rawGroups = [for (final group in emojiGroups) _groupEmojis(group)];
  final supported = filterSupportedEmojis([
    for (final group in rawGroups) ...group,
  ]).toSet();
  return [
    for (final group in rawGroups)
      [
        for (final emoji in group)
          if (supported.contains(emoji)) emoji,
      ],
  ];
}();

@visibleForTesting
List<List<String>> get panelGroupedEmojis => _groupedEmojis;

@visibleForTesting
const emojiSkinTonePickerKey = Key('emoji_skin_tone_picker');

const _emojiGroupIcons = [
  Resources.assetsImagesEmojiRecentSvg,
  Resources.assetsImagesEmojiFaceSvg,
  Resources.assetsImagesEmojiAnimalSvg,
  Resources.assetsImagesEmojiFoodSvg,
  Resources.assetsImagesEmojiTravelSvg,
  Resources.assetsImagesEmojiSportsSvg,
  Resources.assetsImagesEmojiObjectsSvg,
  Resources.assetsImagesEmojiSymbolSvg,
  Resources.assetsImagesEmojiFlagsSvg,
];

// The icons of the emoji groups and of the sticker album bar. The engine
// reads an asset on the UI thread, so the first open of the panel opened a
// file for each icon.
const _panelIcons = [
  ..._emojiGroupIcons,
  Resources.assetsImagesStickerStoreSvg,
  Resources.assetsImagesStickerStoreRedDotSvg,
  Resources.assetsImagesEmojiStickerSvg,
  Resources.assetsImagesRecentStickerSvg,
  Resources.assetsImagesPersonalStickerSvg,
  Resources.assetsImagesGifStickerSvg,
];

/// Emoji drawn into images once, as the Telegram apps draw their emoji panels.
///
/// Laying out a color emoji costs about 0.1 ms, and the first time each one
/// is drawn its glyph goes into the raster thread's glyph atlas. A panel that
/// scrolls through hundreds of new emoji did both every frame. An image costs
/// that once, and the panel then only draws images.
class _EmojiImages extends ChangeNotifier {
  new _();

  static final instance = _EmojiImages._();

  // A batch leaves the rest of a 8.3 ms frame at 120 Hz to the frame.
  static const _batchBudget = Duration(milliseconds: 2);

  // The raster thread decodes the color glyph of each image, about 1 ms per
  // emoji on macOS, so a batch stays small and the next one waits for it.
  // Twenty images at once held the raster thread for 30 ms.
  static const _batchSize = 3;

  final _images = <String, ui.Image>{};
  final _pending = <String>{};
  final _rendering = <String>{};
  double _pixelRatio = 0;
  var _scheduled = false;
  var _largestBatch = 0;

  ui.Image? operator [](String emoji) => _images[emoji];

  /// Renders the images of [emojis] that are missing.
  void request(Iterable<String> emojis, double pixelRatio) {
    if (pixelRatio != _pixelRatio) {
      for (final image in _images.values) {
        image.dispose();
      }
      _images.clear();
      _pixelRatio = pixelRatio;
    }
    for (final emoji in emojis) {
      if (!_images.containsKey(emoji) && !_rendering.contains(emoji)) {
        _pending.add(emoji);
      }
    }
    _schedule();
  }

  // Animation priority: an idle task waits as long as any animation runs, and
  // the scheduler polls it on every event loop turn meanwhile. A batch is
  // short enough to run between frames.
  void _schedule() {
    if (_scheduled || _rendering.isNotEmpty || _pending.isEmpty) return;
    _scheduled = true;
    SchedulerBinding.instance.scheduleTask(() {
      _scheduled = false;
      _renderBatch();
    }, Priority.animation);
  }

  void _renderBatch() {
    final pixelRatio = _pixelRatio;
    final watch = Stopwatch()..start();
    final renders = <Future<void>>[];
    while (_pending.isNotEmpty &&
        renders.length < _batchSize &&
        watch.elapsed < _batchBudget) {
      final emoji = _pending.first;
      _pending.remove(emoji);
      _rendering.add(emoji);
      renders.add(_render(emoji, pixelRatio));
    }
    _largestBatch = math.max(_largestBatch, renders.length);
    unawaited(
      Future.wait(renders).then((_) {
        notifyListeners();
        _schedule();
      }),
    );
  }

  Future<void> _render(String emoji, double pixelRatio) async {
    final painter = TextPainter(
      text: TextSpan(text: emoji, style: _emojiStyle),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout();
    final size = painter.size;
    final recorder = ui.PictureRecorder();
    painter
      ..paint(Canvas(recorder)..scale(pixelRatio), Offset.zero)
      ..dispose();
    final picture = recorder.endRecording();
    try {
      final image = await picture.toImage(
        math.max(1, (size.width * pixelRatio).ceil()),
        math.max(1, (size.height * pixelRatio).ceil()),
      );
      if (pixelRatio == _pixelRatio) {
        _images[emoji] = image;
      } else {
        image.dispose();
      }
    } finally {
      picture.dispose();
      _rendering.remove(emoji);
    }
  }
}

@visibleForTesting
bool emojiImageReady(String emoji) => _EmojiImages.instance[emoji] != null;

@visibleForTesting
int get largestEmojiImageBatch => _EmojiImages.instance._largestBatch;

var _emojiPageWarmed = false;

/// Renders the images of the emoji that the panel shows first, so the first
/// open of the panel finds them ready. It starts a little later, after the
/// chat that mounted the composer has built its rows.
void warmEmojiPage(double pixelRatio) {
  if (_emojiPageWarmed) return;
  _emojiPageWarmed = true;
  Timer(const Duration(seconds: 2), () {
    for (final icon in _panelIcons) {
      unawaited(SvgAssetLoader(icon).loadBytes(null));
    }
    unawaited(
      _warmUnsupportedEmojiPixels().then((_) {
        final unsupported = _pixelUnsupportedEmojis.value;
        final skinTones = AccountKeyValue.instance.emojiSkinTones;
        _EmojiImages.instance.request(
          [
            ...filterSupportedEmojis(
              AccountKeyValue.instance.recentUsedEmoji,
              unsupportedByPixels: unsupported,
            ),
            for (final base in _groupedEmojis.first)
              if (unsupported == null || !unsupported.contains(base))
                _resolvedEmojiForBase(
                  base,
                  skinTones,
                  unsupportedByPixels: unsupported,
                ),
          ].take(100),
          pixelRatio,
        );
      }),
    );
  });
}

class EmojiPage extends StatelessWidget {
  const new({super.key, @visibleForTesting this.measureEmojiLines});

  final EmojiLineMeasurer? measureEmojiLines;

  @override
  Widget build(BuildContext context) => TextFieldTapRegion(
    child: LayoutBuilder(
      builder: (context, constraints) => _EmojiPageBody(
        layoutWidth: constraints.maxWidth,
        measureEmojiLines: measureEmojiLines,
      ),
    ),
  );
}

double _anchoredOffsetAfterFilter({
  required double oldOffset,
  required List<List<String>> oldGroupedEmojis,
  required List<double> oldGroupOffset,
  required List<List<String>> newGroupedEmojis,
  required List<double> newGroupOffset,
  required int stride,
  required double itemSize,
}) {
  var groupIndex = 0;
  for (var i = oldGroupOffset.length - 1; i >= 0; i--) {
    if (oldGroupOffset[i] <= oldOffset) {
      groupIndex = i;
      break;
    }
  }
  final headerHeight = groupIndex == 0 ? _scrollTopPadding : 40.0;
  final oldRowsStart = oldGroupOffset[groupIndex] + headerHeight;
  final newRowsStart = newGroupOffset[groupIndex] + headerHeight;
  if (oldOffset < oldRowsStart) {
    return newGroupOffset[groupIndex] +
        (oldOffset - oldGroupOffset[groupIndex]);
  }
  final row = ((oldOffset - oldRowsStart) / itemSize).floor();
  final withinRow = (oldOffset - oldRowsStart) - row * itemSize;
  final oldGroup = oldGroupedEmojis[groupIndex];
  final newGroup = newGroupedEmojis[groupIndex];
  final newIndexByEmoji = <String, int>{
    for (var i = 0; i < newGroup.length; i++) newGroup[i]: i,
  };
  for (var i = row * stride; i < oldGroup.length; i++) {
    final newIdx = newIndexByEmoji[oldGroup[i]];
    if (newIdx != null) {
      return newRowsStart + (newIdx ~/ stride) * itemSize + withinRow;
    }
  }
  return newGroupOffset[groupIndex];
}

class _EmojiPageBody extends HookConsumerWidget {
  const new({required this.layoutWidth, this.measureEmojiLines});

  final double layoutWidth;
  final EmojiLineMeasurer? measureEmojiLines;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final offset = ref.watch(_emojiScrollOffsetProvider);

    final emojiLineStride = useRef(8);

    useEffect(() {
      for (var stride = 10; stride >= 8; stride--) {
        final emojiItemSize = (layoutWidth - 14 * 2) / stride;
        if (emojiItemSize >= 40) {
          emojiLineStride.value = stride;
          break;
        }
      }
    }, [layoutWidth]);

    final skinTones = useState<Map<String, String>>(
      Map.of(AccountKeyValue.instance.emojiSkinTones),
    );
    final initialRecents = useMemoized(
      () => List<String>.of(AccountKeyValue.instance.recentUsedEmoji),
    );

    useEffect(() {
      if (measureEmojiLines == null) {
        unawaited(_warmUnsupportedEmojiPixels());
      }
      return null;
    }, [measureEmojiLines]);
    final pixelUnsupported = useValueListenable(_pixelUnsupportedEmojis);
    final unsupportedByPixels = measureEmojiLines == null
        ? pixelUnsupported
        : null;

    final supportedBaseGroups = useMemoized(
      () => [
        for (final group in _groupedEmojis)
          if (unsupportedByPixels == null || unsupportedByPixels.isEmpty)
            group
          else
            [
              for (final base in group)
                if (!unsupportedByPixels.contains(base)) base,
            ],
      ],
      [unsupportedByPixels],
    );

    final recentUsedEmoji = useMemoized(
      () => filterSupportedEmojis(
        initialRecents,
        measureLines: measureEmojiLines,
        unsupportedByPixels: unsupportedByPixels,
      ),
      [initialRecents, measureEmojiLines, unsupportedByPixels],
    );

    final groupedEmojis = useMemoized(
      () => [
        recentUsedEmoji,
        for (final group in supportedBaseGroups)
          [
            for (final base in group)
              _resolvedEmojiForBase(
                base,
                skinTones.value,
                measureLines: measureEmojiLines,
                unsupportedByPixels: unsupportedByPixels,
              ),
          ],
      ],
      [
        recentUsedEmoji,
        supportedBaseGroups,
        skinTones.value,
        measureEmojiLines,
        unsupportedByPixels,
      ],
    );

    final groupedBaseEmojis = useMemoized<List<List<String>?>>(
      () => [null, ...supportedBaseGroups],
      [supportedBaseGroups],
    );

    final groupOffset = useMemoized(() {
      final array = List<double>.filled(groupedEmojis.length, 0);
      for (var i = 1; i < groupedEmojis.length; i++) {
        final emojiLineCount =
            (groupedEmojis[i - 1].length / emojiLineStride.value).ceil();
        final emojiItemSize = (layoutWidth - 14 * 2) / emojiLineStride.value;
        final headerHeight = i == 1 ? _scrollTopPadding : 40;
        array[i] = array[i - 1] + emojiLineCount * emojiItemSize + headerHeight;
      }
      return array;
    }, [emojiLineStride.value, layoutWidth, groupedEmojis]);

    final selectedIndex = useMemoized(() {
      for (var i = groupOffset.length - 1; i >= 0; i--) {
        if (groupOffset[i] <= offset) {
          return i;
        }
      }
      return 0;
    }, [offset, groupOffset]);

    final emojiOffsetController = useStreamController<double>();
    final emojiOffsetStream = useMemoized(() => emojiOffsetController.stream);
    final panelKey = useMemoized(GlobalKey.new);
    final activePicker = useState<_SkinTonePickerRequest?>(null);

    final prevPixelLayoutRef =
        useRef<
          ({
            Set<String>? unsupported,
            List<List<String>> groupedEmojis,
            List<double> groupOffset,
          })?
        >(null);
    useEffect(() {
      final prev = prevPixelLayoutRef.value;
      prevPixelLayoutRef.value = (
        unsupported: unsupportedByPixels,
        groupedEmojis: groupedEmojis,
        groupOffset: groupOffset,
      );
      if (prev == null ||
          prev.unsupported != null ||
          unsupportedByPixels == null ||
          unsupportedByPixels.isEmpty ||
          offset <= 0) {
        return null;
      }
      final newOffset = _anchoredOffsetAfterFilter(
        oldOffset: offset,
        oldGroupedEmojis: prev.groupedEmojis,
        oldGroupOffset: prev.groupOffset,
        newGroupedEmojis: groupedEmojis,
        newGroupOffset: groupOffset,
        stride: emojiLineStride.value,
        itemSize: (layoutWidth - 14 * 2) / emojiLineStride.value,
      );
      if ((newOffset - offset).abs() >= 0.5) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!emojiOffsetController.isClosed) {
            emojiOffsetController.add(newOffset);
          }
        });
      }
      return null;
    }, [unsupportedByPixels, groupedEmojis, groupOffset]);

    return Stack(
      key: panelKey,
      children: [
        Column(
          children: [
            _EmojiGroupHeader(
              selectedIndex: selectedIndex,
              icons: _emojiGroupIcons,
              onTap: (index) {
                ref.read(_emojiScrollOffsetProvider.notifier).state =
                    groupOffset[index];
                emojiOffsetController.add(groupOffset[index]);
              },
            ),
            Divider(color: context.theme.divider, height: 1),
            Expanded(
              child: _AllEmojisPage(
                initialOffset: offset,
                offsetStream: emojiOffsetStream,
                emojiLineStride: emojiLineStride.value,
                groupedEmojis: groupedEmojis,
                groupedBaseEmojis: groupedBaseEmojis,
                panelKey: panelKey,
                measureEmojiLines: measureEmojiLines,
                unsupportedByPixels: unsupportedByPixels,
                onOpenSkinTonePicker: (request) => activePicker.value = request,
                onSkinToneSelected: (baseEmoji, variant) {
                  AccountKeyValue.instance.setEmojiSkinTone(baseEmoji, variant);
                  skinTones.value = Map.of(
                    AccountKeyValue.instance.emojiSkinTones,
                  );
                  _insertEmoji(context, variant);
                },
              ),
            ),
          ],
        ),
        if (activePicker.value case final request?)
          _SkinTonePickerOverlay(
            key: ObjectKey(request),
            request: request,
            panelKey: panelKey,
            onDismissed: () {
              if (activePicker.value == request) {
                activePicker.value = null;
              }
              request.onDismissed();
            },
          ),
      ],
    );
  }
}

class _EmojiGroupHeader extends HookConsumerWidget {
  const new({
    required this.icons,
    required this.onTap,
    required this.selectedIndex,
  });

  final List<String> icons;
  final void Function(int index) onTap;
  final int selectedIndex;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tabController = useTabController(initialLength: icons.length);
    useEffect(() {
      tabController.index = selectedIndex;
    }, [selectedIndex]);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: SizedBox(
        width: double.infinity,
        height: 48,
        child: TabBar(
          controller: tabController,
          isScrollable: true,
          labelPadding: EdgeInsets.zero,
          indicator: const BoxDecoration(color: Colors.transparent),
          dividerColor: Colors.transparent,
          tabAlignment: TabAlignment.start,
          tabs: List.generate(
            icons.length,
            (index) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: _EmojiGroupIcon(
                icon: icons[index],
                onTap: () => onTap(index),
                index: index,
                selectedIndex: selectedIndex,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmojiGroupIcon extends StatelessWidget {
  const new({
    required this.index,
    required this.onTap,
    required this.icon,
    required this.selectedIndex,
  });

  final int index;
  final VoidCallback onTap;
  final String icon;
  final int selectedIndex;

  @override
  Widget build(BuildContext context) => InteractiveDecoratedBox(
    onTap: onTap,
    hoveringDecoration: BoxDecoration(
      color: context.theme.sidebarSelected,
      borderRadius: const BorderRadius.all(Radius.circular(8)),
    ),
    child: Padding(
      padding: const EdgeInsets.all(4),
      child: SvgPicture.asset(
        icon,
        renderingStrategy: RenderingStrategy.raster,
        width: 24,
        height: 24,
        colorFilter: ColorFilter.mode(
          selectedIndex == index
              ? context.theme.accent
              : context.theme.secondaryText,
          BlendMode.srcIn,
        ),
      ),
    ),
  );
}

class _AllEmojisPage extends HookConsumerWidget {
  const new({
    required this.initialOffset,
    required this.offsetStream,
    required this.emojiLineStride,
    required this.groupedEmojis,
    required this.groupedBaseEmojis,
    required this.panelKey,
    required this.onOpenSkinTonePicker,
    required this.onSkinToneSelected,
    this.measureEmojiLines,
    this.unsupportedByPixels,
  });

  final double initialOffset;
  final Stream<double> offsetStream;
  final int emojiLineStride;
  final List<List<String>> groupedEmojis;
  final List<List<String>?> groupedBaseEmojis;
  final GlobalKey panelKey;
  final EmojiLineMeasurer? measureEmojiLines;
  final Set<String>? unsupportedByPixels;
  final void Function(_SkinTonePickerRequest request) onOpenSkinTonePicker;
  final void Function(String baseEmoji, String variant) onSkinToneSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = useMemoized(
      () => ScrollController(initialScrollOffset: initialOffset),
    );

    final groupTitles = [
      context.l10n.smileysAndPeople,
      context.l10n.animalsAndNature,
      context.l10n.foodAndDrink,
      context.l10n.travelAndPlaces,
      context.l10n.activity,
      context.l10n.objects,
      context.l10n.symbols,
      context.l10n.flags,
    ];

    useEffect(() {
      void onScroll() {
        ref.read(_emojiScrollOffsetProvider.notifier).state = controller.offset;
      }

      controller.addListener(onScroll);
      return () {
        controller.removeListener(onScroll);
      };
    }, [controller]);

    useEffect(
      () => offsetStream.listen((target) {
        if (!controller.hasClients) return;
        controller.jumpTo(
          target.clamp(0.0, controller.position.maxScrollExtent),
        );
      }).cancel,
      [offsetStream],
    );

    return CustomScrollView(
      controller: controller,
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: _scrollTopPadding)),
        for (var i = 0; i < groupedEmojis.length; i++) ...[
          if (i > 0)
            SliverToBoxAdapter(
              child: _EmojiGroupTitle(title: groupTitles[i - 1]),
            ),
          if (groupedEmojis[i].isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              sliver: SliverLayoutBuilder(
                builder: (context, constraints) => SliverFixedExtentList(
                  itemExtent: constraints.crossAxisExtent / emojiLineStride,
                  delegate: SliverChildBuilderDelegate(
                    (context, row) => _EmojiRow(
                      emojis: groupedEmojis[i]
                          .skip(row * emojiLineStride)
                          .take(emojiLineStride)
                          .toList(),
                      baseEmojis: groupedBaseEmojis[i]
                          ?.skip(row * emojiLineStride)
                          .take(emojiLineStride)
                          .toList(),
                      columns: emojiLineStride,
                      panelKey: panelKey,
                      measureEmojiLines: measureEmojiLines,
                      unsupportedByPixels: unsupportedByPixels,
                      onOpenSkinTonePicker: onOpenSkinTonePicker,
                      onSkinToneSelected: onSkinToneSelected,
                    ),
                    childCount: (groupedEmojis[i].length / emojiLineStride)
                        .ceil(),
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _EmojiGroupTitle extends StatelessWidget {
  const new({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 40,
    child: Padding(
      padding: const EdgeInsets.only(left: 20, top: 12),
      child: Text(
        title,
        style: TextStyle(fontSize: 14, color: context.theme.secondaryText),
      ),
    ),
  );
}

void _insertEmoji(BuildContext context, String emoji) {
  final textController = context.read<TextEditingController>();
  final textEditingValue = textController.value;
  final selection = textEditingValue.selection;
  if (!selection.isValid) {
    textController.text = '${textEditingValue.text}$emoji';
  } else {
    final int lastSelectionIndex = math.max(
      selection.baseOffset,
      selection.extentOffset,
    );
    final collapsedTextEditingValue = textEditingValue.copyWith(
      selection: TextSelection.collapsed(offset: lastSelectionIndex),
    );
    textController.value = collapsedTextEditingValue.replaced(selection, emoji);
  }
  AccountKeyValue.instance.onEmojiUsed(emoji);
}

class _SkinTonePickerRequest {
  const new({
    required this.cellRect,
    required this.variants,
    required this.onVariantPicked,
    required this.onDismissed,
  });

  final Rect cellRect;
  final List<String> variants;
  final void Function(String variant) onVariantPicked;
  final VoidCallback onDismissed;
}

class _SkinTonePickerOverlay extends StatefulWidget {
  const new({
    required this.request,
    required this.panelKey,
    required this.onDismissed,
    super.key,
  });

  final _SkinTonePickerRequest request;
  final GlobalKey panelKey;
  final VoidCallback onDismissed;

  @override
  State<_SkinTonePickerOverlay> createState() => _SkinTonePickerOverlayState();
}

class _SkinTonePickerOverlayState extends State<_SkinTonePickerOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _pickerEnterDuration,
    reverseDuration: _pickerExitDuration,
  )..forward();
  final _focusScopeNode = FocusScopeNode(debugLabel: 'emoji_skin_tone_picker');
  FocusNode? _previousFocus;
  var _focusAcquired = false;
  var _dismissing = false;

  @override
  void initState() {
    super.initState();
    _previousFocus = FocusManager.instance.primaryFocus;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_dismissing) {
        _focusScopeNode
          ..requestFocus()
          ..nextFocus();
        _focusAcquired = true;
      }
    });
  }

  void _restoreFocus() {
    final prev = _previousFocus;
    _previousFocus = null;
    if (prev != null && prev.context != null && prev.canRequestFocus) {
      prev.requestFocus();
    }
  }

  @override
  void dispose() {
    _restoreFocus();
    _focusScopeNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _dismiss() {
    if (_dismissing) return;
    _dismissing = true;
    _restoreFocus();
    unawaited(
      _controller.reverse().then((_) {
        if (mounted) widget.onDismissed();
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final panelBox =
        widget.panelKey.currentContext?.findRenderObject() as RenderBox?;
    final panelSize = panelBox?.size ?? MediaQuery.sizeOf(context);
    final cellRect = widget.request.cellRect;
    final variants = widget.request.variants;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final barrierLabel = MaterialLocalizations.of(context)
        .modalBarrierDismissLabel;
    final brightnessData = context.brightnessValue;
    final popupColor = context.dynamicColor(
      const Color.fromRGBO(255, 255, 255, 1),
      darkColor: const Color.fromRGBO(62, 65, 72, 1),
    );
    final hoverColor = context.dynamicColor(
      const Color.fromRGBO(229, 231, 235, 1),
      darkColor: const Color.fromRGBO(255, 255, 255, 0.06),
    );
    final borderColor = Color.lerp(
      Colors.transparent,
      const Color.fromRGBO(255, 255, 255, 0.08),
      brightnessData,
    )!;

    const itemSize = 40.0;
    const padding = 6.0;
    const margin = 8.0;
    final popupWidth = variants.length * itemSize + padding * 2;
    const popupHeight = itemSize + padding * 2;

    const minLeft = margin;
    final maxLeft = math.max(minLeft, panelSize.width - popupWidth - margin);
    final left = (cellRect.center.dx - popupWidth / 2).clamp(minLeft, maxLeft);
    const minTop = margin;
    final maxTop = math.max(minTop, panelSize.height - popupHeight - margin);
    final aboveTop = cellRect.top - popupHeight - 6;
    final opensAbove = aboveTop >= minTop;
    final top = (opensAbove ? aboveTop : cellRect.bottom + 6).clamp(
      minTop,
      maxTop,
    );
    final localOrigin = Offset(
      cellRect.center.dx - left,
      cellRect.center.dy - top,
    );
    final slideStart = opensAbove ? _pickerSlideOffset : -_pickerSlideOffset;

    return Positioned.fill(
      child: BlockSemantics(
        child: FocusScope(
          node: _focusScopeNode,
          autofocus: true,
          onFocusChange: (hasFocus) {
            if (hasFocus) {
              _focusAcquired = true;
            } else if (_focusAcquired && !_dismissing) {
              _dismiss();
            }
          },
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent) {
              if (event.logicalKey == LogicalKeyboardKey.escape) {
                _dismiss();
                return KeyEventResult.handled;
              }
              if (event.logicalKey == LogicalKeyboardKey.tab) {
                if (HardwareKeyboard.instance.isShiftPressed) {
                  _focusScopeNode.previousFocus();
                } else {
                  _focusScopeNode.nextFocus();
                }
                return KeyEventResult.handled;
              }
            }
            return KeyEventResult.ignored;
          },
          child: FocusTraversalGroup(
            policy: ReadingOrderTraversalPolicy(),
            child: Stack(
              children: [
                Positioned.fill(
                  child: Semantics(
                    label: barrierLabel,
                    button: true,
                    onTap: _dismiss,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _dismiss,
                    ),
                  ),
                ),
                Positioned(
                  left: left,
                  top: top,
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (context, _) {
                      final isExiting =
                          _controller.status == AnimationStatus.reverse ||
                          _controller.status == AnimationStatus.dismissed;

                      final double surfaceOpacity;
                      final double contentOpacity;
                      final double scale;
                      final double dy;

                      if (reduceMotion) {
                        surfaceOpacity = _controller.value;
                        contentOpacity = 1;
                        scale = 1;
                        dy = 0;
                      } else if (isExiting) {
                        contentOpacity = _pickerExitContentInterval.transform(
                          _controller.value,
                        );
                        final surfaceT = _pickerExitSurfaceInterval.transform(
                          _controller.value,
                        );
                        surfaceOpacity = surfaceT;
                        scale = ui.lerpDouble(_pickerStartScale, 1, surfaceT)!;
                        dy = ui.lerpDouble(slideStart, 0, surfaceT)!;
                      } else {
                        final t = _pickerEnterCurve.transform(
                          _controller.value,
                        );
                        surfaceOpacity = _pickerEnterSurfaceOpacityInterval
                            .transform(_controller.value);
                        contentOpacity = _pickerEnterContentInterval.transform(
                          _controller.value,
                        );
                        scale = ui.lerpDouble(_pickerStartScale, 1, t)!;
                        dy = ui.lerpDouble(slideStart, 0, t)!;
                      }

                      Widget popup = DecoratedBox(
                        key: emojiSkinTonePickerKey,
                        decoration: BoxDecoration(
                          borderRadius: const BorderRadius.all(
                            Radius.circular(11),
                          ),
                          border: Border.all(color: borderColor),
                          boxShadow: [
                            BoxShadow(
                              color: const Color.fromRGBO(0, 0, 0, 0.15),
                              offset: Offset(
                                0,
                                ui.lerpDouble(0, 2, brightnessData)!,
                              ),
                              blurRadius: ui.lerpDouble(
                                16,
                                40,
                                brightnessData,
                              )!,
                            ),
                            BoxShadow(
                              color: const Color.fromRGBO(0, 0, 0, 0.07),
                              offset: Offset(
                                0,
                                ui.lerpDouble(4, 0, brightnessData)!,
                              ),
                              blurRadius: ui.lerpDouble(6, 12, brightnessData)!,
                            ),
                          ],
                          color: popupColor,
                        ),
                        child: Material(
                          color: Colors.transparent,
                          child: Padding(
                            padding: const EdgeInsets.all(padding),
                            child: Opacity(
                              opacity: contentOpacity,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  for (final variant in variants)
                                    Focus(
                                      onKeyEvent: (_, event) {
                                        if (event is KeyDownEvent &&
                                            (event.logicalKey ==
                                                    LogicalKeyboardKey.enter ||
                                                event.logicalKey ==
                                                    LogicalKeyboardKey.space)) {
                                          if (!_dismissing) {
                                            widget.request.onVariantPicked(
                                              variant,
                                            );
                                            _dismiss();
                                          }
                                          return KeyEventResult.handled;
                                        }
                                        return KeyEventResult.ignored;
                                      },
                                      child: InteractiveDecoratedBox(
                                        onTap: () {
                                          if (_dismissing) return;
                                          widget.request.onVariantPicked(
                                            variant,
                                          );
                                          _dismiss();
                                        },
                                        hoveringDecoration: BoxDecoration(
                                          color: hoverColor,
                                          borderRadius: const BorderRadius.all(
                                            Radius.circular(8),
                                          ),
                                        ),
                                        child: SizedBox(
                                          width: itemSize,
                                          height: itemSize,
                                          child: Center(
                                            child: Text(
                                              variant,
                                              style: _emojiStyle,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );

                      if (!reduceMotion) {
                        popup = Transform.translate(
                          offset: Offset(0, dy),
                          child: Transform.scale(
                            scale: scale,
                            alignment: Alignment.topLeft,
                            origin: localOrigin,
                            child: popup,
                          ),
                        );
                      }

                      return Opacity(opacity: surfaceOpacity, child: popup);
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One line of the emoji grid, painted as one surface from emoji images.
class _EmojiRow extends StatefulWidget {
  const new({
    required this.emojis,
    required this.columns,
    this.baseEmojis,
    this.panelKey,
    this.measureEmojiLines,
    this.unsupportedByPixels,
    this.onOpenSkinTonePicker,
    this.onSkinToneSelected,
  });

  final List<String> emojis;
  final List<String>? baseEmojis;
  final int columns;
  final GlobalKey? panelKey;
  final EmojiLineMeasurer? measureEmojiLines;
  final Set<String>? unsupportedByPixels;
  final void Function(_SkinTonePickerRequest request)? onOpenSkinTonePicker;
  final void Function(String baseEmoji, String variant)? onSkinToneSelected;

  @override
  State<_EmojiRow> createState() => _EmojiRowState();
}

class _EmojiRowState extends State<_EmojiRow> with TickerProviderStateMixin {
  // The hover fades of InteractiveDecoratedBox, which each cell used.
  AnimationController? _fadeIn;
  AnimationController? _fadeOut;
  AnimationController? _crossFade;
  int? _hovered;
  int? _leaving;
  int? _pickerIndex;
  int? _crossFadeIndex;
  String? _crossFadeFrom;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _requestImages();
  }

  @override
  void didUpdateWidget(covariant _EmojiRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.emojis != widget.emojis) _requestImages();
  }

  void _requestImages() => _EmojiImages.instance.request(
    widget.emojis,
    MediaQuery.devicePixelRatioOf(context),
  );

  @override
  void dispose() {
    _fadeIn?.dispose();
    _fadeOut?.dispose();
    _crossFade?.dispose();
    super.dispose();
  }

  int? _cellAt(Offset position) {
    final index = position.dx * widget.columns ~/ context.size!.width;
    return index >= 0 && index < widget.emojis.length ? index : null;
  }

  void _hover(int? index) {
    if (index == _hovered) return;
    final fadeIn = _fadeIn ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 120),
    );
    final fadeOut = _fadeOut ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 60),
    );
    setState(() {
      if (_hovered != null) {
        _leaving = _hovered;
        fadeOut
          ..value = fadeIn.value
          ..reverse(from: fadeIn.value);
      }
      _hovered = index;
      if (index != null) fadeIn.forward(from: 0);
    });
  }

  bool _hasSkinToneVariants(int index) {
    final baseEmojis = widget.baseEmojis;
    if (baseEmojis == null || index >= baseEmojis.length) return false;
    final baseEmoji = baseEmojis[index];
    if (!_allSkinToneVariants.containsKey(baseEmoji)) return false;
    return skinToneVariantsFor(
      baseEmoji,
      measureLines: widget.measureEmojiLines,
      unsupportedByPixels: widget.unsupportedByPixels,
    ).isNotEmpty;
  }

  void _openSkinTonePicker(int index) {
    final baseEmojis = widget.baseEmojis;
    if (baseEmojis == null || index >= baseEmojis.length) return;
    final baseEmoji = baseEmojis[index];
    final variants = skinToneVariantsFor(
      baseEmoji,
      measureLines: widget.measureEmojiLines,
      unsupportedByPixels: widget.unsupportedByPixels,
    );
    if (variants.isEmpty) return;

    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    _EmojiImages.instance.request(variants, pixelRatio);

    final renderBox = context.findRenderObject()! as RenderBox;
    final panelBox =
        widget.panelKey?.currentContext?.findRenderObject() as RenderBox?;
    final cellWidth = renderBox.size.width / widget.columns;
    final cellTopLeft = renderBox.localToGlobal(
      Offset(cellWidth * index, 0),
      ancestor: panelBox,
    );
    final cellRect = cellTopLeft & Size(cellWidth, renderBox.size.height);
    final oldEmoji = widget.emojis[index];

    setState(() => _pickerIndex = index);

    void onVariantPicked(String variant) {
      if (!mounted) return;
      if (variant != oldEmoji) {
        final crossFade = _crossFade ??=
            AnimationController(vsync: this, duration: _pickerExitDuration)
              ..addStatusListener((status) {
                if (status == AnimationStatus.completed && mounted) {
                  setState(() {
                    _crossFadeIndex = null;
                    _crossFadeFrom = null;
                  });
                }
              });
        setState(() {
          _crossFadeIndex = index;
          _crossFadeFrom = oldEmoji;
        });
        crossFade.forward(from: 0);
      }
      widget.onSkinToneSelected?.call(baseEmoji, variant);
    }

    widget.onOpenSkinTonePicker?.call(
      _SkinTonePickerRequest(
        cellRect: cellRect,
        variants: variants,
        onVariantPicked: onVariantPicked,
        onDismissed: () {
          if (!mounted) return;
          setState(() {
            _pickerIndex = null;
            if (_hovered != index) {
              final fadeOut = _fadeOut ??= AnimationController(
                vsync: this,
                duration: const Duration(milliseconds: 60),
              );
              _leaving = index;
              fadeOut.reverse(from: 1);
            }
          });
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onHover: (event) => _hover(_cellAt(event.localPosition)),
    onExit: (_) => _hover(null),
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        final index = _cellAt(details.localPosition);
        if (index != null) _insertEmoji(context, widget.emojis[index]);
      },
      onSecondaryTapUp: (details) {
        final index = _cellAt(details.localPosition);
        if (index != null) _openSkinTonePicker(index);
      },
      onLongPressStart: (details) {
        final index = _cellAt(details.localPosition);
        if (index != null) _openSkinTonePicker(index);
      },
      child: CustomPaint(
        size: Size.infinite,
        painter: _EmojiRowPainter(
          emojis: widget.emojis,
          columns: widget.columns,
          pixelRatio: MediaQuery.devicePixelRatioOf(context),
          hoverColor: context.dynamicColor(
            const Color.fromRGBO(229, 231, 235, 1),
            darkColor: const Color.fromRGBO(255, 255, 255, 0.06),
          ),
          hovered: _hovered,
          leaving: _leaving,
          activeIndex: _pickerIndex,
          fadeIn: _fadeIn,
          fadeOut: _fadeOut,
          crossFadeIndex: _crossFadeIndex,
          crossFadeFrom: _crossFadeFrom,
          crossFade: _crossFade,
          baseEmojis: widget.baseEmojis,
          unsupportedByPixels: widget.unsupportedByPixels,
          skinToneLabel: context.l10n.skinTone,
          hasSkinToneVariants: _hasSkinToneVariants,
          onOpenSkinTonePicker: _openSkinTonePicker,
          onTap: (emoji) => _insertEmoji(context, emoji),
        ),
      ),
    ),
  );
}

class _EmojiRowPainter extends CustomPainter {
  new({
    required this.emojis,
    required this.columns,
    required this.pixelRatio,
    required this.hoverColor,
    required this.hovered,
    required this.leaving,
    required this.activeIndex,
    required this.fadeIn,
    required this.fadeOut,
    required this.crossFadeIndex,
    required this.crossFadeFrom,
    required this.crossFade,
    required this.baseEmojis,
    required this.unsupportedByPixels,
    required this.skinToneLabel,
    required this.hasSkinToneVariants,
    required this.onOpenSkinTonePicker,
    required this.onTap,
  }) : super(
         repaint: Listenable.merge([
           _EmojiImages.instance,
           fadeIn,
           fadeOut,
           crossFade,
         ]),
       );

  final List<String> emojis;
  final int columns;
  final double pixelRatio;
  final Color hoverColor;
  final int? hovered;
  final int? leaving;
  final int? activeIndex;
  final Animation<double>? fadeIn;
  final Animation<double>? fadeOut;
  final int? crossFadeIndex;
  final String? crossFadeFrom;
  final Animation<double>? crossFade;
  final List<String>? baseEmojis;
  final Set<String>? unsupportedByPixels;
  final String skinToneLabel;
  final bool Function(int index) hasSkinToneVariants;
  final void Function(int index) onOpenSkinTonePicker;
  final void Function(String emoji) onTap;

  Rect _cell(Size size, int index) {
    final width = size.width / columns;
    return Rect.fromLTWH(width * index, 0, width, size.height);
  }

  void _paintHover(Canvas canvas, Size size, int? index, double? opacity) {
    if (index == null || opacity == null || opacity <= 0) return;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        _cell(size, index).deflate(2),
        const Radius.circular(8),
      ),
      Paint()..color = hoverColor.withValues(alpha: hoverColor.a * opacity),
    );
  }

  void _paintEmojiImage(
    Canvas canvas,
    Rect cell,
    ui.Image image,
    double opacity,
  ) {
    if (opacity <= 0) return;
    final imageSize = Size(image.width / pixelRatio, image.height / pixelRatio);
    // A sequence the emoji font lacks draws as several glyphs; keep it in
    // its cell.
    final fitted = applyBoxFit(
      BoxFit.scaleDown,
      imageSize,
      cell.size,
    ).destination;
    final paint = Paint()
      ..filterQuality = FilterQuality.medium
      ..color = Color.fromRGBO(0, 0, 0, opacity);
    canvas.drawImageRect(
      image,
      Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
      Alignment.center.inscribe(fitted, cell),
      paint,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (leaving != activeIndex) {
      _paintHover(canvas, size, leaving, fadeOut?.value);
    }
    if (hovered != activeIndex) {
      _paintHover(canvas, size, hovered, fadeIn?.value);
    }
    _paintHover(canvas, size, activeIndex, 1);

    for (var i = 0; i < emojis.length; i++) {
      final cell = _cell(size, i);
      final isCrossFading =
          i == crossFadeIndex && crossFadeFrom != null && crossFade != null;
      if (isCrossFading) {
        final t = crossFade!.value;
        final oldImage = _EmojiImages.instance[crossFadeFrom!];
        final newImage = _EmojiImages.instance[emojis[i]];
        if (oldImage != null) {
          _paintEmojiImage(
            canvas,
            cell,
            oldImage,
            newImage == null ? 1 : 1 - t,
          );
        }
        if (newImage != null) {
          _paintEmojiImage(canvas, cell, newImage, t);
        }
        continue;
      }
      final image = _EmojiImages.instance[emojis[i]];
      if (image != null) {
        _paintEmojiImage(canvas, cell, image, 1);
      }
    }
  }

  @override
  SemanticsBuilderCallback get semanticsBuilder =>
      (size) => [
        for (var i = 0; i < emojis.length; i++)
          CustomPainterSemantics(
            rect: _cell(size, i),
            properties: SemanticsProperties(
              label: emojis[i],
              button: true,
              textDirection: TextDirection.ltr,
              onTap: () => onTap(emojis[i]),
              onLongPress: hasSkinToneVariants(i)
                  ? () => onOpenSkinTonePicker(i)
                  : null,
              hintOverrides: hasSkinToneVariants(i)
                  ? SemanticsHintOverrides(onLongPressHint: skinToneLabel)
                  : null,
            ),
          ),
      ];

  @override
  bool shouldRepaint(_EmojiRowPainter oldDelegate) =>
      oldDelegate.emojis != emojis ||
      oldDelegate.columns != columns ||
      oldDelegate.pixelRatio != pixelRatio ||
      oldDelegate.hoverColor != hoverColor ||
      oldDelegate.hovered != hovered ||
      oldDelegate.leaving != leaving ||
      oldDelegate.activeIndex != activeIndex ||
      oldDelegate.crossFadeIndex != crossFadeIndex ||
      oldDelegate.crossFadeFrom != crossFadeFrom;

  @override
  bool shouldRebuildSemantics(_EmojiRowPainter oldDelegate) =>
      oldDelegate.emojis != emojis ||
      oldDelegate.columns != columns ||
      oldDelegate.baseEmojis != baseEmojis ||
      oldDelegate.unsupportedByPixels != unsupportedByPixels ||
      oldDelegate.skinToneLabel != skinToneLabel;
}
