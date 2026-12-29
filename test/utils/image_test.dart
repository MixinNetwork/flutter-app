import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter/services.dart';
import 'package:flutter_app/utils/image.dart';
import 'package:flutter_app/utils/remote_image_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:image/image.dart' as img;

Matcher _throwsStateError(String message) => throwsA(
  isA<StateError>().having(
    (error) => error.message,
    'message',
    contains(message),
  ),
);

void main() {
  setUpAll(() {
    // A proxy of the machine that runs the tests must not change them.
    imageEnvironment = {};
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    // The test binding replaces HttpClient; these tests use a local server.
    HttpOverrides.global = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => Directory.systemTemp.path,
    );
  });

  for (final (name, download) in [
    ('downloadImageFile', downloadImageFile),
    ('downloadImageBytes', downloadImageBytes),
  ]) {
    test('$name does not request a local address', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      var requests = 0;
      final subscription = server.listen((request) async {
        requests++;
        await request.response.close();
      });
      addTearDown(subscription.cancel);

      await expectLater(
        download('http://${server.address.host}:${server.port}'),
        _throwsStateError('address is not allowed'),
      );
      expect(requests, 0);
    });

    test('$name rejects oversized streaming responses', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final subscription = server.listen((request) async {
        request.response.add([1, 2]);
        request.response.add([3, 4]);
        await request.response.close();
      });
      addTearDown(subscription.cancel);
      final client = IOClient();
      addTearDown(client.close);

      await expectLater(
        download(
          'http://${server.address.host}:${server.port}',
          maxBytes: 3,
          send: (uri, {proxyConfig}) =>
              sendImageRequest(uri, isAllowed: (_) => true, client: client),
        ),
        _throwsStateError('too large'),
      );
    });
  }

  test('compressImage normalizes short animated GIF frame durations', () {
    final encoded = _gifWithFrameDurations(10, 50);
    final result = compressImage(encoded);

    expect(result, isNotNull);

    final (bytes, type, _, _) = result!;
    final decoded = img.decodeGif(bytes);

    expect(type, ImageType.gif);
    expect(decoded, isNotNull);
    expect(decoded!.frames.map((frame) => frame.frameDuration), [100, 50]);
  });

  test('normalizeGifFrameDurations keeps normal animated GIF bytes', () {
    final encoded = _gifWithFrameDurations(20, 50);

    final normalized = normalizeGifFrameDurations(encoded);

    expect(identical(normalized, encoded), isTrue);
  });

  test('normalizeGifBytesIfNeeded normalizes GIF bytes', () {
    final encoded = _gifWithFrameDurations(10, 50);

    final normalized = normalizeGifBytesIfNeeded(encoded);
    final decoded = img.decodeGif(normalized);

    expect(decoded, isNotNull);
    expect(decoded!.frames.map((frame) => frame.frameDuration), [100, 50]);
  });

  test('normalizeGifBytesIfNeeded keeps non-GIF bytes', () {
    final encoded = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);

    final normalized = normalizeGifBytesIfNeeded(encoded);

    expect(identical(normalized, encoded), isTrue);
  });

  test('normalizeGifFileIfNeeded rewrites cached GIF files', () async {
    final file = File(
      '${Directory.systemTemp.path}/mixin-gif-${DateTime.now().microsecondsSinceEpoch}.gif',
    );
    await file.writeAsBytes(_gifWithFrameDurations(10, 50));

    try {
      await normalizeGifFileIfNeeded(file, ImageType.gif.mimeType);

      final decoded = img.decodeGif(await file.readAsBytes());

      expect(decoded, isNotNull);
      expect(decoded!.frames.map((frame) => frame.frameDuration), [100, 50]);
    } finally {
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
  });

  test('normalizeGifFileIfNeeded detects GIF bytes when mime type is missing', () async {
    final file = File(
      '${Directory.systemTemp.path}/mixin-gif-no-ext-${DateTime.now().microsecondsSinceEpoch}',
    );
    await file.writeAsBytes(_gifWithFrameDurations(10, 50));

    try {
      await normalizeGifFileIfNeeded(file, null);

      final decoded = img.decodeGif(await file.readAsBytes());

      expect(decoded, isNotNull);
      expect(decoded!.frames.map((frame) => frame.frameDuration), [100, 50]);
    } finally {
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
  });

  test('compressImage removes JPEG GPS EXIF and keeps orientation', () {
    final source = img.Image(width: 16, height: 8);
    img.fillRect(
      source,
      x1: 0,
      y1: 0,
      x2: 7,
      y2: 7,
      color: img.ColorRgb8(255, 255, 255),
    );
    source.exif.imageIfd.orientation = 6;
    for (final (tag, parts) in [
      (0x0002, [37, 45, 0]),
      (0x0004, [122, 25, 0]),
    ]) {
      source.exif.gpsIfd[tag] = img.IfdValueRational.list(
        parts
            .map((part) => img.IfdValueRational(part, 1).toRational())
            .toList(),
      );
    }
    source.exif.gpsIfd
      ..gpsLatitudeRef = 'N'
      ..gpsLongitudeRef = 'W';
    final encoded = img.encodeJpg(source);
    final inputExif = img.decodeJpgExif(encoded)!;
    expect(inputExif.gpsIfd.data.keys, containsAll([1, 2, 3, 4]));

    final result = compressImage(encoded);

    expect(result, isNotNull);
    final (bytes, type, width, height) = result!;
    expect(img.decodeJpgExif(bytes)?.gpsIfd.data ?? {}, isEmpty);
    expect(type, ImageType.jpeg);
    expect((width, height), (8, 16));
    final decoded = img.decodeJpg(bytes)!;
    expect((decoded.width, decoded.height), (8, 16));
    expect(decoded.getPixel(4, 2).r, greaterThan(240));
    expect(decoded.getPixel(4, 13).r, lessThan(15));
  });

  test('compressImage preserves transparency for alpha images', () {
    final source = img.Image(width: 2, height: 1, numChannels: 4)
      ..setPixelRgba(0, 0, 0, 0, 0, 0)
      ..setPixelRgba(1, 0, 255, 255, 255, 255);

    final encoded = Uint8List.fromList(img.encodePng(source));
    final result = compressImage(encoded);

    expect(result, isNotNull);

    final (bytes, type, _, _) = result!;
    final decoded = img.decodeImage(bytes);

    expect(type.mimeType, 'image/png');
    expect(decoded, isNotNull);
    expect(decoded!.getPixel(0, 0).a.toInt(), 0);
    expect(decoded.getPixel(1, 0).a.toInt(), 255);
  });

  test(
    'compressed transparent PNG keeps orientation and ICC but drops text',
    () {
      final source = img.Image(width: 4, height: 2, numChannels: 4)
        ..iccProfile = _testIccProfile();
      final base = img.encodePng(source);
      final input = _insertPngChunksAfterIhdr(base, [
        _pngChunk('eXIf', _tiff(_imageWithGpsAndOrientation().exif)),
        _pngChunk(
          'tEXt',
          Uint8List.fromList(
            ascii.encode('Raw profile type exif\x00GPS=37,45N'),
          ),
        ),
        _pngChunk('tEXt', Uint8List.fromList(ascii.encode('Title\x00camera'))),
      ]);

      final (output, type, width, height) = compressImage(input)!;

      expect((type, width, height), (ImageType.png, 4, 2));
      final chunks = _parsePngChunks(output);
      expect(
        chunks.where((c) => const ['tEXt', 'zTXt', 'iTXt'].contains(c.$1)),
        isEmpty,
      );
      final exif = img.ExifData.fromInputBuffer(
        img.InputBuffer(chunks.singleWhere((c) => c.$1 == 'eXIf').$2),
      );
      expect(exif.imageIfd.orientation, 6);
      expect(exif.imageIfd.data.keys, [0x0112]);
      expect(exif.gpsIfd.data, isEmpty);
      expect(
        img.decodePng(output)!.iccProfile!.decompressed(),
        _testIccProfile().data,
      );
      expect(img.decodePng(output)!.getBytes(), source.getBytes());
    },
  );

  test('compressImage sizes a large PNG using its EXIF orientation', () {
    final source = img.Image(width: 2000, height: 1000, numChannels: 4);
    img.fillRect(
      source,
      x1: 200,
      y1: 100,
      x2: 399,
      y2: 299,
      color: img.ColorRgba8(250, 40, 20, 255),
    );
    final input = _insertPngChunksAfterIhdr(img.encodePng(source), [
      _pngChunk('eXIf', _tiff(_imageWithGpsAndOrientation().exif)),
    ]);

    final (output, type, width, height) = compressImage(input)!;

    expect((type, width, height), (ImageType.png, 960, 1920));
    final decoded = img.decodePng(output)!;
    expect((decoded.width, decoded.height), (960, 1920));
    expect(decoded.getPixel(720, 250).toList(), [250, 40, 20, 255]);
    expect(decoded.getPixel(650, 250).a, 0);
    expect(decoded.getPixel(720, 400).a, 0);
  });

  test('compressImage clamps resized dimensions to at least 1 pixel', () {
    final rotatedStrip = img.Image(width: 1, height: 5000, numChannels: 4)
      ..setPixelRgba(0, 0, 250, 40, 20, 255);
    final rotatedInput = _insertPngChunksAfterIhdr(
      img.encodePng(rotatedStrip),
      [_pngChunk('eXIf', _tiff(_imageWithGpsAndOrientation().exif))],
    );
    final wideStrip = img.Image(width: 5000, height: 1, numChannels: 4)
      ..setPixelRgba(0, 0, 250, 40, 20, 255);
    final wideInput = img.encodePng(wideStrip);

    for (final input in [rotatedInput, wideInput]) {
      final (output, type, width, height) = compressImage(input)!;
      expect((type, width, height), (ImageType.png, 1920, 1));
      final decoded = img.decodePng(output)!;
      expect((decoded.width, decoded.height), (1920, 1));
    }
  });

  test('compressImage blends neighboring pixels when downscaling truecolor stripes', () {
    final source = img.Image(width: 3840, height: 20);
    for (var y = 0; y < source.height; y++) {
      for (var x = 0; x < source.width; x++) {
        final v = x.isEven ? 0 : 255;
        source.setPixelRgb(x, y, v, v, v);
      }
    }

    final (output, type, width, height) = compressImage(img.encodePng(source))!;

    expect((type, width, height), (ImageType.jpeg, 1920, 10));
    final pixel = img.decodeJpg(output)!.getPixel(960, 5);
    expect(pixel.r, inInclusiveRange(96, 160));
    expect(pixel.g, inInclusiveRange(96, 160));
    expect(pixel.b, inInclusiveRange(96, 160));
  });

  test(
    'compressImage blends neighboring pixels when downscaling palette stripes',
    () {
      final source = img.Image(
        width: 3840,
        height: 20,
        format: img.Format.uint4,
        withPalette: true,
      );
      source.palette!
        ..setRgb(0, 200, 30, 90)
        ..setRgb(1, 100, 130, 190);
      for (var y = 0; y < source.height; y++) {
        for (var x = 0; x < source.width; x++) {
          source.getPixel(x, y).index = x & 1;
        }
      }

      final encoded = img.encodePng(source);
      final decodedInput = img.decodePng(encoded)!;
      expect(decodedInput.hasPalette, isTrue);
      expect(decodedInput.format, img.Format.uint4);

      final (output, type, width, height) = compressImage(encoded)!;

      expect((type, width, height), (ImageType.jpeg, 1920, 10));
      final pixel = img.decodeJpg(output)!.getPixel(960, 5);
      expect(pixel.r, inInclusiveRange(144, 156));
      expect(pixel.g, inInclusiveRange(74, 86));
      expect(pixel.b, inInclusiveRange(134, 146));
    },
  );

  test('compressImage encodes opaque images at JPEG quality 95', () {
    final source = img.Image(width: 16, height: 16)
      ..clear(img.ColorRgb8(120, 180, 240));
    final (output, type, _, _) = compressImage(img.encodePng(source))!;
    expect(type, ImageType.jpeg);

    final dqt = Iterable<int>.generate(output.length - 5)
        .firstWhere((i) => output[i] == 0xff && output[i + 1] == 0xdb);
    expect(output[dqt + 5], 2);
  });

  group('stripImageMetadata metadata stripping', () {
    // Adapted from Kim's JpegDeleteMetadataBehindImageDataTest and
    // JpegDeleteMetadataKeepSetTest (Stefan Oltmann, Apache-2.0).
    test('testDeleteMetadataRemovesSegmentsBetweenProgressiveScans', () {
      final sos = _jpegSegment(0xda, [1, 1, 0, 0, 0x3f, 0]);
      final sentinel = ascii.encode('KIM_TEST_DATA');
      const firstScan = [0x11, 0xff, 0x00, 0xe1, 0xff, 0xd0, 0x22];
      const lastScan = [0x44, 0xff, 0xd7];
      final tables = [
        ..._jpegSegment(0xc4, [0, 1]),
        ..._jpegSegment(0xdb, [0, 2]),
        ..._jpegSegment(0xdd, [0, 3]),
      ];
      final input = Uint8List.fromList([
        0xff,
        0xd8,
        ...sos,
        ...firstScan,
        ..._jpegSegment(0xe1, sentinel),
        ..._jpegSegment(0xfe, sentinel),
        ...tables,
        ...sos,
        ...lastScan,
        ..._jpegSegment(0xe1, sentinel),
        ..._jpegSegment(0xfe, sentinel),
        0xff,
        0xd9,
        ...sentinel,
        0xff,
        0xd9,
      ]);

      expect(stripImageMetadata(input), [
        0xff,
        0xd8,
        ...sos,
        ...firstScan,
        ...tables,
        ...sos,
        ...lastScan,
        0xff,
        0xd9,
      ]);
    });

    test('testDeleteMetadataRemovesAppAndCommentSegmentsBetweenScans', () {
      final sos = _jpegSegment(0xda, [1, 1, 0, 0, 0x3f, 0]);
      final dht = _jpegSegment(0xc4, [0, 1]);
      final input = Uint8List.fromList([
        0xff,
        0xd8,
        ...sos,
        0x11,
        0x22,
        0x33,
        ..._jpegSegment(0xe0, ascii.encode('JFIF\x00')),
        ..._jpegSegment(0xed, ascii.encode('Photoshop 3.0')),
        ..._jpegSegment(0xe2, ascii.encode('ICC_PROFILE\x00\x01\x01FOREIGN')),
        ..._jpegSegment(0xee, ascii.encode('Adobe')),
        ..._jpegSegment(0xfe, ascii.encode('COMMENT')),
        ...dht,
        ...sos,
        0x44,
        0xff,
        0xd9,
      ]);

      expect(stripImageMetadata(input), [
        0xff,
        0xd8,
        ...sos,
        0x11,
        0x22,
        0x33,
        ...dht,
        ...sos,
        0x44,
        0xff,
        0xd9,
      ]);
    });

    test('JPEG resynchronizes after a stray header byte and removes GPS', () {
      final base = img.encodeJpg(_imageWithGpsAndOrientation());
      final firstApp1 = 4 + ByteData.sublistView(base).getUint16(4);
      expect(base.sublist(firstApp1, firstApp1 + 2), [0xff, 0xe1]);
      final input = Uint8List.fromList([
        ...base.take(firstApp1),
        0x7e,
        ...base.skip(firstApp1),
      ]);
      expect(img.decodeJpg(input), isNotNull);

      final output = stripImageMetadata(input);

      final exif = img.decodeJpgExif(output)!;
      expect(exif.gpsIfd.data, isEmpty);
      expect(exif.imageIfd.orientation, 6);
      expect(_jpegScanData(output), _jpegScanData(base));
    });

    for (final type in ['tEXt', 'zTXt', 'iTXt']) {
      test('PNG removes XMP from $type and clears the other text chunks', () {
        final base = img.encodePng(img.Image(width: 4, height: 4));
        final xmp = ascii.encode('<x:xmpmeta>secret-position</x:xmpmeta>');
        final input = _insertPngChunksAfterIhdr(base, [
          _pngChunk(
            type,
            Uint8List.fromList([
              ...ascii.encode('XML:com.adobe.xmp\x00'),
              if (type == 'tEXt')
                ...xmp
              else ...[
                if (type == 'iTXt') ...[1, 0, 0],
                0,
                ...zlib.encode(xmp),
              ],
            ]),
          ),
          _pngChunk(
            'tEXt',
            Uint8List.fromList(ascii.encode('Title\x00camera')),
          ),
        ]);

        final output = stripImageMetadata(input);

        expect(_parsePngChunks(output).map((c) => c.$1), [
          'IHDR',
          'IDAT',
          'IEND',
        ]);
        expect(
          img.decodePng(output)!.getBytes(),
          img.decodePng(base)!.getBytes(),
        );
        expect(stripImageMetadata(output), output);
      });
    }

    for (final endian in [Endian.big, Endian.little]) {
      test('JPEG keeps the first of multiple EXIF orientations ($endian)', () {
        final base = img.encodeJpg(img.Image(width: 4, height: 2));
        final exif = _imageWithGpsAndOrientation().exif;
        final thumbnail = img.encodeJpg(_imageWithGpsAndOrientation());
        exif.thumbnailIfd.orientation = 3;
        exif.thumbnailData = thumbnail;
        final tiff = endian == Endian.big
            ? _tiff(exif)
            : Uint8List.fromList([
                0x49, 0x49, 42, 0, 8, 0, 0, 0, // TIFF header
                1, 0, // One IFD entry
                0x12, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, // Orientation: SHORT, 6
                0, 0, 0, 0, // No next IFD
              ]);
        if (endian == Endian.big) {
          final parsed = img.ExifData.fromInputBuffer(img.InputBuffer(tiff));
          expect(
            img.decodeJpgExif(parsed.thumbnailData!)!.gpsIfd.data,
            isNotEmpty,
          );
        }
        final xmp = ascii.encode('<x:xmpmeta>extended GPS</x:xmpmeta>');
        final input = _insertJpegSegmentsAfterSoi(base, [
          _jpegSegment(0xe1, [...ascii.encode('Exif\x00\x00'), ...tiff]),
          _jpegSegment(0xe1, [
            ...ascii.encode('Exif\x00\x00'),
            ..._tiff(
              _imageWithGpsAndOrientation().exif..imageIfd.orientation = 8,
            ),
          ]),
          for (final offset in [0, 12])
            _jpegSegment(0xe1, [
              ...ascii.encode('http://ns.adobe.com/xmp/extension/\x00'),
              ...ascii.encode('0123456789ABCDEF0123456789ABCDEF'),
              0,
              0,
              0,
              xmp.length,
              0,
              0,
              0,
              offset,
              ...xmp.skip(offset).take(offset == 0 ? 12 : xmp.length),
            ]),
        ]);
        expect(
          tiff.take(2),
          endian == Endian.big ? [0x4d, 0x4d] : [0x49, 0x49],
        );

        final output = stripImageMetadata(input);

        expect(
          _parseJpegSegments(output).where((s) => s.$1 == 0xe1),
          hasLength(1),
        );
        final cleaned = img.decodeJpgExif(output)!;
        expect(cleaned.imageIfd.orientation, 6);
        expect(cleaned.imageIfd.data.keys, [0x0112]);
        expect(cleaned.gpsIfd.data, isEmpty);
        expect(cleaned.thumbnailIfd.data, isEmpty);
        expect(cleaned.thumbnailData, isNull);
        expect(_jpegScanData(output), _jpegScanData(base));
        expect(stripImageMetadata(output), output);
      });
    }

    test(
      'JPEG preserves fill bytes, split ICC, and restart markers in the scan',
      () {
        final base = img.encodeJpg(img.Image(width: 16, height: 8));
        final scan = _jpegScanData(base);
        final segments = [
          for (final index in [2, 1])
            _jpegSegment(0xe2, [
              ...ascii.encode('ICC_PROFILE\x00'),
              index,
              2,
              ...List.filled(40, index),
            ]),
        ];
        final input = Uint8List.fromList([
          ...base.take(2),
          0xff,
          0xff,
          ...segments[0],
          ...segments[1],
          ..._jpegSegment(0xfe, ascii.encode('camera comment')),
          ...base.skip(2).take(base.length - scan.length - 2),
          ..._jpegSegment(0xdd, [0, 1]),
          ...scan.take(scan.length - 2),
          0xff,
          0xd0,
          0xff,
          0xd9,
        ]);

        final output = stripImageMetadata(input);

        expect(
          output,
          Uint8List.fromList([
            ...base.take(2),
            0xff,
            0xff,
            ...segments[0],
            ...segments[1],
            ...base.skip(2).take(base.length - scan.length - 2),
            ..._jpegSegment(0xdd, [0, 1]),
            ...scan.take(scan.length - 2),
            0xff,
            0xd0,
            0xff,
            0xd9,
          ]),
        );
      },
    );

    test('a truncated JPEG metadata segment cannot pass through', () {
      final base = img.encodeJpg(img.Image(width: 4, height: 2));
      for (final offset in [2, base.length - 2]) {
        final input = Uint8List.fromList([
          ...base.take(offset),
          0xff,
          0xe1,
          0xff,
          0xff,
          ...ascii.encode('secret-gps'),
          ...base.skip(offset),
        ]);
        expect(() => stripImageMetadata(input), throwsException);
      }
    });

    test('PNG rejects an invalid chunk length that hides later text', () {
      final oversized = _pngChunk('pHYs', Uint8List(9));
      ByteData.sublistView(oversized).setUint32(0, 0xffffffff);
      final input = _insertPngChunksAfterIhdr(
        img.encodePng(img.Image(width: 4, height: 2)),
        [
          oversized,
          _pngChunk('tEXt', Uint8List.fromList(ascii.encode('Title\x00gps'))),
        ],
      );

      expect(() => stripImageMetadata(input), throwsException);
    });

    test('PNG drops an XMP chunk appended after IEND', () {
      final png = img.encodePng(img.Image(width: 4, height: 2));
      final input = Uint8List.fromList([
        ...png,
        ..._pngChunk(
          'tEXt',
          Uint8List.fromList(ascii.encode('XML:com.adobe.xmp\x00<x/>')),
        ),
      ]);

      expect(stripImageMetadata(input), png);
    });

    test('metadata-free JPEG, PNG, and WebP are byte-identical', () {
      final source = img.Image(width: 4, height: 2);
      for (final bytes in [
        img.encodeJpg(source),
        img.encodePng(source),
        img.encodeWebP(source),
      ]) {
        expect(stripImageMetadata(bytes), bytes);
      }
    });

    test(
      'PNG preserves EXIF orientation and ICC after removing trailing XMP',
      () {
        final source = _imageWithGpsAndOrientation()
          ..iccProfile = _testIccProfile();
        final png = img.encodePng(source);
        final input = _insertPngChunksAfterIhdr(
          Uint8List.fromList([
            ...png.take(png.length - 12),
            ..._pngChunk(
              'iTXt',
              Uint8List.fromList(
                ascii.encode('XML:com.adobe.xmp\x00\x00\x00\x00\x00<x/>'),
              ),
            ),
            ...png.skip(png.length - 12),
          ]),
          [_pngChunk('eXIf', _tiff(source.exif))],
        );

        final output = stripImageMetadata(input);

        final chunks = _parsePngChunks(output);
        expect(chunks.where((c) => c.$1 == 'iTXt'), isEmpty);
        final exif = img.ExifData.fromInputBuffer(
          img.InputBuffer(chunks.singleWhere((c) => c.$1 == 'eXIf').$2),
        );
        expect(exif.imageIfd.orientation, 6);
        expect(exif.gpsIfd.data, isEmpty);
        final decoded = img.decodePng(output)!;
        expect(decoded.iccProfile!.decompressed(), _testIccProfile().data);
        expect(decoded.getBytes(), source.getBytes());
        expect(stripImageMetadata(output), output);
      },
    );

    test('still PNG preserves color and pixel chunks byte-for-byte', () {
      final source = img.Image(width: 4, height: 2);
      final gamma = _pngChunk('gAMA', Uint8List.fromList([0, 0, 0xb1, 0x8f]));
      final chromaticities = img.OutputBuffer(bigEndian: true);
      [
        31270,
        32900,
        64000,
        33000,
        30000,
        60000,
        15000,
        6000,
      ].forEach(chromaticities.writeUint32);
      final chroma = _pngChunk('cHRM', chromaticities.getBytes());
      final srgb = _pngChunk('sRGB', Uint8List.fromList([0]));
      final text = _pngChunk(
        'tEXt',
        Uint8List.fromList(ascii.encode('Title\x00camera')),
      );
      for (final base in [
        _insertPngChunksAfterIhdr(img.encodePng(source), [gamma, chroma, srgb]),
        img.encodePng(source..iccProfile = _testIccProfile()),
      ]) {
        final input = _insertPngChunksAfterIhdr(base, [text]);
        expect(stripImageMetadata(input), base);
      }
    });

    test('lossy WebP keeps VP8 bytes and shrinks after XMP removal', () {
      // A 16×16 RGB gradient encoded as lossy WebP.
      final base = base64Decode(
        'UklGRkgAAABXRUJQVlA4IDwAAADwAQCdASoQABAAAkA4JbACdAEPDBLyyoAA'
        '/v0gSFszfoL7OJ8W3qD1gUipJgn/jFX/q5BZ/+hsP/9doAA=',
      );
      final input = _webpWithChunks([
        ('VP8X', Uint8List.fromList([0x04, 0, 0, 0, 15, 0, 0, 15, 0, 0])),
        ..._parseWebPChunks(base),
        ('XMP ', Uint8List.fromList(ascii.encode('<x>location</x>'))),
      ]);

      final original = Uint8List.fromList(input);
      final output = stripImageMetadata(input);
      final chunks = _parseWebPChunks(output);
      expect(input, original);
      expect(chunks.map((chunk) => chunk.$1), ['VP8X', 'VP8 ']);
      expect(chunks.first.$2[0], 0);
      expect(chunks.last.$2, _parseWebPChunks(base).single.$2);
      expect(output.length, lessThan(input.length));
      expect(
        img.decodeWebP(output)!.getBytes(),
        img.decodeWebP(input)!.getBytes(),
      );
    });

    test('WebP keeps ICC and orientation with JPEG-prefixed EXIF', () {
      final source = _imageWithGpsAndOrientation()
        ..iccProfile = _testIccProfile();
      final base = img.encodeWebP(source);
      final input = _replaceWebPExif(
        base,
        Uint8List.fromList([
          ...ascii.encode('Exif\x00\x00'),
          ..._tiff(source.exif),
        ]),
      );

      final output = stripImageMetadata(input);

      final decoded = img.decodeWebP(output)!;
      expect(decoded.exif.imageIfd.orientation, 6);
      expect(decoded.exif.gpsIfd.data, isEmpty);
      expect(decoded.iccProfile!.data, source.iccProfile!.data);
      expect(decoded.getBytes(), img.decodeWebP(input)!.getBytes());
      expect(stripImageMetadata(output), output);
    });

    test('animated WebP keeps both frames, timing, loop count, and ICC', () {
      final source = _imageWithGpsAndOrientation()
        ..iccProfile = _testIccProfile()
        ..loopCount = 3
        ..frameDuration = 55;
      source.addFrame(
        img.Image(
          width: source.width,
          height: source.height,
          frameDuration: 120,
        )..setPixelRgb(1, 0, 200, 120, 40),
      );
      final input = _appendWebPChunk(
        img.encodeWebP(source),
        _webpChunk('XMP ', Uint8List.fromList(ascii.encode('<x>xmp</x>'))),
        setVp8xFlags: 0x04,
      );

      final output = stripImageMetadata(input);

      final decoded = img.decodeWebP(output)!;
      final original = img.decodeWebP(input)!;
      expect(decoded.exif.imageIfd.orientation, 6);
      expect(decoded.exif.gpsIfd.data, isEmpty);
      expect(decoded.iccProfile!.data, source.iccProfile!.data);
      expect(_parseWebPChunks(output).where((c) => c.$1 == 'XMP '), isEmpty);
      expect(decoded.loopCount, 3);
      expect(decoded.frames.map((f) => f.frameDuration), [55, 120]);
      expect(
        decoded.frames.map((f) => f.getBytes()),
        original.frames.map((f) => f.getBytes()),
      );
      expect(stripImageMetadata(output), output);
    });

    test('an empty WebP XMP chunk cannot hide an earlier XMP chunk', () {
      final source = img.Image(width: 4, height: 2)
        ..iccProfile = _testIccProfile();
      final withXmp = _appendWebPChunk(
        img.encodeWebP(source),
        _webpChunk('XMP ', Uint8List.fromList(ascii.encode('<x>private</x>'))),
        setVp8xFlags: 0x04,
      );
      final input = _appendWebPChunk(withXmp, _webpChunk('XMP ', Uint8List(0)));

      final output = stripImageMetadata(input);

      expect(_parseWebPChunks(output).map((c) => c.$1), [
        'VP8X',
        'ICCP',
        'VP8L',
      ]);
      expect(img.decodeWebP(output)!.iccProfile!.data, source.iccProfile!.data);
      expect(
        img.decodeWebP(output)!.getBytes(),
        img.decodeWebP(input)!.getBytes(),
      );
    });

    test('WebP with two EXIF chunks keeps exactly one orientation', () {
      final source = _imageWithGpsAndOrientation();
      final input = _appendWebPChunk(
        img.encodeWebP(source),
        _webpChunk('EXIF', _tiff(source.exif)),
      );

      final output = stripImageMetadata(input);

      expect(
        _parseWebPChunks(output).where((c) => c.$1 == 'EXIF'),
        hasLength(1),
      );
      final decoded = img.decodeWebP(output)!;
      expect(decoded.exif.imageIfd.orientation, 6);
      expect(decoded.exif.gpsIfd.data, isEmpty);
    });

    test(
      'WebP metadata stripping does not require Dart WebPDecoder validation',
      () {
        final source = _imageWithGpsAndOrientation();
        source.addFrame(img.Image(width: source.width, height: source.height));
        var sawFrame = false;
        final base = _appendWebPChunk(
          _webpWithChunks(
            _parseWebPChunks(img.encodeWebP(source)).where((chunk) {
              if (chunk.$1 != 'ANMF') return true;
              if (sawFrame) return false;
              return sawFrame = true;
            }),
          ),
          _webpChunk('XMP ', Uint8List.fromList(ascii.encode('<x>gps</x>'))),
          setVp8xFlags: 0x04,
        );
        // Set a reserved VP8X byte that libwebp tolerates but package:image rejects.
        final input = Uint8List.fromList(base)..[21] = 1;
        expect(img.WebPDecoder().startDecode(input), isNull);

        final output = stripImageMetadata(input);

        final chunks = _parseWebPChunks(output);
        expect(chunks.map((c) => c.$1), ['VP8X', 'ANIM', 'ANMF', 'EXIF']);
        expect(chunks.first.$2[0] & 0x0c, 0x08);
        expect(
          ByteData.sublistView(output).getUint32(4, Endian.little),
          output.length - 8,
        );
        final exif = img.ExifData.fromInputBuffer(
          img.InputBuffer(chunks.last.$2),
        );
        expect(exif.imageIfd.orientation, 6);
        expect(exif.gpsIfd.data, isEmpty);
      },
    );

    test('single-frame animated WebP keeps EXIF orientation and the frame', () {
      final source = _imageWithGpsAndOrientation();
      source.addFrame(img.Image(width: source.width, height: source.height));
      var sawFrame = false;
      final input = _appendWebPChunk(
        _webpWithChunks(
          _parseWebPChunks(img.encodeWebP(source)).where((chunk) {
            if (chunk.$1 != 'ANMF') return true;
            if (sawFrame) return false;
            return sawFrame = true;
          }),
        ),
        _webpChunk('XMP ', Uint8List.fromList(ascii.encode('<x>location</x>'))),
        setVp8xFlags: 0x04,
      );
      final originalInput = Uint8List.fromList(input);
      final info = img.WebPDecoder().startDecode(input)!;
      expect(info.hasAnimation, isTrue);
      expect(info.numFrames, 1);
      expect(
        img.WebPDecoder()
            .startDecode(img.encodeWebP(img.decodeWebP(input)!))!
            .hasAnimation,
        isFalse,
      );

      final output = stripImageMetadata(input);
      final chunks = _parseWebPChunks(output);
      final decoded = img.decodeWebP(output)!;

      expect(decoded.exif.imageIfd.orientation, 6);
      expect(decoded.exif.imageIfd.data.keys, [0x0112]);
      expect(decoded.exif.gpsIfd.data, isEmpty);
      expect(input, originalInput);
      expect(chunks.map((chunk) => chunk.$1), ['VP8X', 'ANIM', 'ANMF', 'EXIF']);
      expect(chunks.first.$2[0], 0x0a);
      expect(
        ByteData.sublistView(output).getUint32(4, Endian.little),
        output.length - 8,
      );
      final originalAnimation = _parseWebPChunks(input)
          .where((c) => c.$1 == 'ANIM' || c.$1 == 'ANMF');
      expect(
        chunks.where((c) => c.$1 == 'ANIM' || c.$1 == 'ANMF').map((c) => c.$2),
        originalAnimation.map((c) => c.$2),
      );
      expect(img.WebPDecoder().startDecode(output)!.numFrames, 1);
      expect(
        img.decodeWebP(output)!.getBytes(),
        img.decodeWebP(input)!.getBytes(),
      );
    });

    test('APNG drops XMP and GPS without changing animation chunks', () {
      final source = img.Image(width: 4, height: 2, frameDuration: 12)
        ..addFrame(
          img.Image(width: 4, height: 2, frameDuration: 25)
            ..setPixelRgb(0, 0, 100, 50, 25),
        );
      final png = (img.PngEncoder()..repeat = 3).encode(source);
      final input = _insertPngChunksAfterIhdr(
        Uint8List.fromList([
          ...png.take(8),
          for (final (type, data) in _parsePngChunks(png))
            ..._pngChunk(
              type,
              type == 'fcTL'
                  ? (Uint8List.fromList(data)
                      ..[21] = 1
                      ..[22] = 0
                      ..[23] = 3)
                  : data,
            ),
        ]),
        [
          _pngChunk('eXIf', _tiff(_imageWithGpsAndOrientation().exif)),
          _pngChunk(
            'tEXt',
            Uint8List.fromList(
              ascii.encode('XML:com.adobe.xmp\x00<x>private</x>'),
            ),
          ),
        ],
      );
      final original = img.decodePng(input)!;
      expect(original.frames.map((f) => f.frameDuration), [333, 333]);

      final output = stripImageMetadata(input);
      final chunks = _parsePngChunks(output);
      expect(
        chunks.where((c) => const {'tEXt', 'zTXt', 'iTXt'}.contains(c.$1)),
        isEmpty,
      );
      final exif = img.ExifData.fromInputBuffer(
        img.InputBuffer(chunks.singleWhere((c) => c.$1 == 'eXIf').$2),
      );
      expect(exif.imageIfd.data.keys, [0x0112]);
      expect(exif.imageIfd.orientation, 6);
      expect(exif.gpsIfd.data, isEmpty);
      expect(
        chunks.where((c) => c.$1 != 'eXIf').map((c) => c.$2),
        _parsePngChunks(input)
            .where((c) => !const {'eXIf', 'tEXt'}.contains(c.$1))
            .map((c) => c.$2),
      );
      final decoded = img.decodePng(output)!;
      expect(
        decoded.frames.map((f) => f.getBytes()),
        original.frames.map((f) => f.getBytes()),
      );
      expect(decoded.frames.map((f) => f.frameDuration), [333, 333]);
    });
    test('JPEG with XMP GPS and IPTC removes XMP/IPTC, keeps orientation and scan data', () {
      final base = img.encodeJpg(_imageWithGpsAndOrientation());
      final xmpPayload = Uint8List.fromList([
        ...ascii.encode('http://ns.adobe.com/xap/1.0/\x00'),
        ...utf8.encode(
          '<x:xmpmeta><rdf:RDF exif:GPSLatitude="37,45N"/></rdf:RDF></x:xmpmeta>',
        ),
      ]);
      final extXmpPayload = Uint8List.fromList([
        ...ascii.encode('http://ns.adobe.com/xmp/extension/\x00'),
        ...utf8.encode('0123456789ABCDEF0123456789ABCDEFgps-ext'),
      ]);
      final iptcPayload = Uint8List.fromList([
        ...ascii.encode('Photoshop 3.0\x008BIM'),
        ...[0x04, 0x04, 0, 0, 0, 0, 0, 4, 0x49, 0x50, 0x54, 0x43],
      ]);
      final adobePayload = Uint8List.fromList([
        ...ascii.encode('Adobe'),
        0x00,
        0x64,
        0x00,
        0x00,
        0x00,
        0x00,
        0x01,
      ]);
      final input = _insertJpegSegmentsAfterSoi(base, [
        _jpegSegment(0xe1, xmpPayload),
        _jpegSegment(0xe1, extXmpPayload),
        _jpegSegment(0xed, iptcPayload),
        _jpegSegment(0xec, ascii.encode('Ducky')),
        _jpegSegment(0xfe, ascii.encode('camera comment')),
        _jpegSegment(0xee, adobePayload),
      ]);

      final output = stripImageMetadata(input);

      final markers = _parseJpegSegments(output);
      expect(
        markers.where((s) => s.$1 == 0xe1 && !_startsWithAscii(s.$2, 'Exif')),
        isEmpty,
      );
      expect(markers.where((s) => s.$1 == 0xed), isEmpty);
      expect(markers.where((s) => s.$1 == 0xec), isEmpty);
      expect(markers.where((s) => s.$1 == 0xfe), isEmpty);
      expect(
        markers.where((s) => s.$1 == 0xe0 && _startsWithAscii(s.$2, 'JFIF')),
        hasLength(1),
      );
      expect(
        markers.where((s) => s.$1 == 0xee && _startsWithAscii(s.$2, 'Adobe')),
        hasLength(1),
      );
      final exif = img.decodeJpgExif(output)!;
      expect(exif.imageIfd.sub.containsKey('gps'), isFalse);
      expect(exif.imageIfd.orientation, 6);
      expect(exif.imageIfd.data.keys, [0x0112]);
      expect(_jpegScanData(output), _jpegScanData(input));
      expect(
        img.decodeJpg(output)!.getBytes(),
        img.decodeJpg(input)!.getBytes(),
      );
    });

    test('JPEG with ICC keeps ICC_PROFILE byte-for-byte', () {
      final base = img.encodeJpg(img.Image(width: 8, height: 4));
      final iccPayload = Uint8List.fromList([
        ...ascii.encode('ICC_PROFILE\x00'),
        1,
        1,
        ...List.generate(32, (i) => i * 7 & 0xff),
      ]);
      final xmpPayload = Uint8List.fromList([
        ...ascii.encode('http://ns.adobe.com/xap/1.0/\x00'),
        ...utf8.encode('<x:xmpmeta>secret</x:xmpmeta>'),
      ]);
      final mpfPayload = Uint8List.fromList([
        ...ascii.encode('MPF\x00'),
        1,
        2,
        3,
        4,
      ]);
      final input = _insertJpegSegmentsAfterSoi(base, [
        _jpegSegment(0xe1, xmpPayload),
        _jpegSegment(0xe2, iccPayload),
        _jpegSegment(0xe2, mpfPayload),
      ]);

      final output = stripImageMetadata(input);

      final markers = _parseJpegSegments(output);
      expect(markers.where((s) => s.$1 == 0xe1), isEmpty);
      final app2 = markers.where((s) => s.$1 == 0xe2).toList();
      expect(app2, hasLength(1));
      expect(app2.single.$2, iccPayload);
      expect(_jpegScanData(output), _jpegScanData(input));
    });

    test('JPEG with corrupt Exif does not throw, drops Exif, keeps pixels identical', () {
      final base = img.encodeJpg(img.Image(width: 8, height: 4));
      // Corrupt TIFF: IFD0 orientation tag (0x0112) with SHORT count=0
      // triggers a RangeError inside ExifData orientation access.
      final corruptCountZeroExif = Uint8List.fromList([
        ...ascii.encode('Exif\x00\x00'),
        0x4d, 0x4d, 0x00, 0x2a, 0x00, 0x00, 0x00, 0x08, // TIFF header
        0x00, 0x01, // 1 IFD0 entry
        0x01, 0x12, // Orientation tag
        0x00, 0x03, // SHORT
        0x00, 0x00, 0x00, 0x00, // count = 0
        0x00, 0x00, 0x00, 0x00, // value
        0x00, 0x00, 0x00, 0x00, // next IFD
      ]);
      final garbageExif = Uint8List.fromList([
        ...ascii.encode('Exif\x00\x00'),
        0xde,
        0xad,
        0xbe,
        0xef,
      ]);

      for (final payload in [corruptCountZeroExif, garbageExif]) {
        final input = _insertJpegSegmentsAfterSoi(base, [
          _jpegSegment(0xe1, payload),
        ]);

        final output = stripImageMetadata(input);

        expect(img.decodeJpgExif(output), isNull);
        expect(_parseJpegSegments(output).where((s) => s.$1 == 0xe1), isEmpty);
        expect(_jpegScanData(output), _jpegScanData(input));
        expect(
          img.decodeJpg(output)!.getBytes(),
          img.decodeJpg(base)!.getBytes(),
        );
      }
    });

    test(
      'WebP with XMP removes XMP, updates VP8X flags, decodes identically',
      () {
        final base = img.encodeWebP(_imageWithGpsAndOrientation());
        final xmpChunk = _webpChunk(
          'XMP ',
          Uint8List.fromList(
            utf8.encode('<x:xmpmeta exif:GPSLatitude="37,45N"/>'),
          ),
        );
        // Case 1: WebP with XMP + valid EXIF -> XMP gone, XMP flag cleared, EXIF orientation kept, EXIF flag kept.
        final withExifAndXmp = _appendWebPChunk(
          base,
          xmpChunk,
          setVp8xFlags: 0x04,
        );
        final stripped1 = stripImageMetadata(withExifAndXmp);
        final chunks1 = _parseWebPChunks(stripped1);
        expect(chunks1.where((c) => c.$1 == 'XMP '), isEmpty);
        final vp8x1 = chunks1.firstWhere((c) => c.$1 == 'VP8X').$2;
        expect(vp8x1[0] & 0x04, 0); // XMP flag cleared
        expect(vp8x1[0] & 0x08, 0x08); // EXIF flag kept
        expect(
          ByteData.sublistView(stripped1).getUint32(4, Endian.little),
          stripped1.length - 8,
        );
        final decoded1 = img.decodeWebP(stripped1)!;
        expect(decoded1.exif.gpsIfd.data, isEmpty);
        expect(decoded1.exif.imageIfd.orientation, 6);
        expect(decoded1.getBytes(), img.decodeWebP(withExifAndXmp)!.getBytes());

        // Case 2: WebP with XMP + corrupt EXIF -> both dropped, both VP8X flags cleared, no throw.
        final corruptExifWebP = _replaceWebPExif(
          withExifAndXmp,
          Uint8List.fromList([0xde, 0xad, 0xbe, 0xef, 0x00, 0x00, 0x00, 0x00]),
        );
        final stripped2 = stripImageMetadata(corruptExifWebP);
        final chunks2 = _parseWebPChunks(stripped2);
        expect(chunks2.where((c) => c.$1 == 'XMP '), isEmpty);
        expect(chunks2.where((c) => c.$1 == 'EXIF'), isEmpty);
        final vp8x2 = chunks2.where((c) => c.$1 == 'VP8X').singleOrNull;
        expect((vp8x2?.$2[0] ?? 0) & 0x0c, 0);
        expect(
          img.decodeWebP(stripped2)!.getBytes(),
          img.decodeWebP(corruptExifWebP)!.getBytes(),
        );
      },
    );

    test('PNG with XMP iTXt and raw profile chunks removes metadata and keeps iCCP', () {
      final base = Uint8List.fromList(
        img.encodePng(img.Image(width: 4, height: 4)),
      );
      final iccpData = Uint8List.fromList([
        ...ascii.encode('sRGB\x00'),
        0,
        1,
        2,
        3,
        4,
      ]);
      final xmpItxt = _pngChunk(
        'iTXt',
        Uint8List.fromList([
          ...ascii.encode('XML:com.adobe.xmp\x00'),
          0,
          0,
          0,
          0,
          ...utf8.encode('<x:xmpmeta exif:GPSLatitude="37,45N"/>'),
        ]),
      );
      final rawExifText = _pngChunk(
        'tEXt',
        Uint8List.fromList(ascii.encode('Raw profile type exif\x00\nexif\n')),
      );
      final rawIptcZtxt = _pngChunk(
        'zTXt',
        Uint8List.fromList([
          ...ascii.encode('Raw profile type iptc\x00'),
          0,
          0x78,
          0x9c,
          0x03,
          0x00,
        ]),
      );
      final rawXmpItxt = _pngChunk(
        'iTXt',
        Uint8List.fromList([
          ...ascii.encode('Raw profile type xmp\x00'),
          0,
          0,
          0,
          0,
          ...ascii.encode('xmp'),
        ]),
      );
      final benignText = _pngChunk(
        'tEXt',
        Uint8List.fromList(ascii.encode('Title\x00keep-me')),
      );
      final iccpChunk = _pngChunk('iCCP', iccpData);
      final corruptExif = _pngChunk(
        'eXIf',
        Uint8List.fromList([0xde, 0xad, 0xbe, 0xef, 0x00, 0x00, 0x00, 0x00]),
      );

      final input = _insertPngChunksAfterIhdr(base, [
        iccpChunk,
        xmpItxt,
        rawExifText,
        rawIptcZtxt,
        rawXmpItxt,
        corruptExif,
        benignText,
      ]);

      final output = stripImageMetadata(input);

      final chunks = _parsePngChunks(output);
      expect(chunks.where((c) => c.$1 == 'iTXt'), isEmpty);
      expect(chunks.where((c) => c.$1 == 'zTXt'), isEmpty);
      expect(chunks.where((c) => c.$1 == 'eXIf'), isEmpty);
      expect(chunks.where((c) => c.$1 == 'tEXt'), isEmpty);
      final iccpChunks = chunks.where((c) => c.$1 == 'iCCP').toList();
      expect(iccpChunks, hasLength(1));
      expect(iccpChunks.single.$2, iccpData);
      expect(
        img.decodePng(output)!.getBytes(),
        img.decodePng(input)!.getBytes(),
      );
    });

    test('malformed containers return original bytes only when no metadata chunk was found', () {
      // Malformed PNG without metadata (truncated before IEND) -> original bytes.
      final cleanPng = Uint8List.fromList(
        img.encodePng(img.Image(width: 4, height: 4)),
      );
      final malformedCleanPng = Uint8List.sublistView(
        cleanPng,
        0,
        cleanPng.length - 6,
      );
      expect(stripImageMetadata(malformedCleanPng), malformedCleanPng);

      // Malformed PNG WITH XMP metadata (truncated trailing chunk after IDAT) -> fallback, no XMP, no throw.
      final xmpItxt = _pngChunk(
        'iTXt',
        Uint8List.fromList([
          ...ascii.encode('XML:com.adobe.xmp\x00'),
          0,
          0,
          0,
          0,
          ...utf8.encode('<x:xmpmeta>secret-gps</x:xmpmeta>'),
        ]),
      );
      final pngWithXmp = _insertPngChunksAfterIhdr(cleanPng, [xmpItxt]);
      final malformedXmpPng = Uint8List.sublistView(
        pngWithXmp,
        0,
        pngWithXmp.length - 6,
      );
      final fallbackPng = stripImageMetadata(malformedXmpPng);
      expect(
        utf8.decode(fallbackPng, allowMalformed: true),
        isNot(contains('secret-gps')),
      );
      expect(img.decodePng(fallbackPng), isNotNull);

      // Malformed JPEG without metadata (missing EOI) -> original bytes.
      final cleanJpeg = img.encodeJpg(img.Image(width: 8, height: 4));
      final malformedCleanJpeg = Uint8List.sublistView(
        cleanJpeg,
        0,
        cleanJpeg.length - 2,
      );
      expect(stripImageMetadata(malformedCleanJpeg), malformedCleanJpeg);

      // Malformed JPEG WITH XMP (missing EOI) -> fallback, no XMP, no throw.
      final jpegWithXmp = _insertJpegSegmentsAfterSoi(cleanJpeg, [
        _jpegSegment(
          0xe1,
          Uint8List.fromList([
            ...ascii.encode('http://ns.adobe.com/xap/1.0/\x00'),
            ...utf8.encode('<x:xmpmeta>secret-jpeg</x:xmpmeta>'),
          ]),
        ),
      ]);
      final malformedXmpJpeg = Uint8List.sublistView(
        jpegWithXmp,
        0,
        jpegWithXmp.length - 2,
      );
      final fallbackJpeg = stripImageMetadata(malformedXmpJpeg);
      expect(
        utf8.decode(fallbackJpeg, allowMalformed: true),
        isNot(contains('secret-jpeg')),
      );
      expect(img.decodeJpg(fallbackJpeg), isNotNull);

      // Malformed WebP without metadata (RIFF size too large) -> original bytes.
      final cleanWebP = img.encodeWebP(img.Image(width: 4, height: 4));
      final malformedCleanWebP = Uint8List.fromList(cleanWebP);
      ByteData.sublistView(malformedCleanWebP)
          .setUint32(4, cleanWebP.length + 100, Endian.little);
      expect(stripImageMetadata(malformedCleanWebP), malformedCleanWebP);

      // Malformed WebP WITH XMP (RIFF size too large) -> fallback, no XMP, no throw.
      final webPWithXmp = _appendWebPChunk(
        img.encodeWebP(_imageWithGpsAndOrientation()),
        _webpChunk(
          'XMP ',
          Uint8List.fromList(utf8.encode('<x:xmpmeta>secret-webp</x:xmpmeta>')),
        ),
        setVp8xFlags: 0x04,
      );
      final malformedXmpWebP = Uint8List.fromList(webPWithXmp);
      ByteData.sublistView(malformedXmpWebP)
          .setUint32(4, webPWithXmp.length + 100, Endian.little);
      final fallbackWebP = stripImageMetadata(malformedXmpWebP);
      expect(
        utf8.decode(fallbackWebP, allowMalformed: true),
        isNot(contains('secret-webp')),
      );
      expect(img.decodeWebP(fallbackWebP), isNotNull);
    });
  });
}

img.IccProfile _testIccProfile() => img.IccProfile(
  'Test',
  img.IccProfileCompression.none,
  Uint8List.fromList([1, 2, 3, 4]),
);

Uint8List _tiff(img.ExifData exif) {
  final output = img.OutputBuffer();
  exif.write(output);
  return output.getBytes();
}

img.Image _imageWithGpsAndOrientation() {
  final source = img.Image(width: 16, height: 8)
    ..setPixelRgb(0, 0, 250, 80, 20);
  source.exif.imageIfd.orientation = 6;
  source.exif.gpsIfd
    ..gpsLatitudeRef = 'N'
    ..[0x0002] = img.IfdValueRational.list([
      img.IfdValueRational(37, 1).toRational(),
      img.IfdValueRational(45, 1).toRational(),
      img.IfdValueRational(0, 1).toRational(),
    ]);
  return source;
}

Uint8List _jpegSegment(int marker, List<int> payload) {
  final out = img.OutputBuffer(bigEndian: true)
    ..writeByte(0xff)
    ..writeByte(marker)
    ..writeUint16(payload.length + 2)
    ..writeBytes(payload);
  return out.getBytes();
}

Uint8List _insertJpegSegmentsAfterSoi(
  Uint8List jpeg,
  List<Uint8List> segments,
) => Uint8List.fromList([
  jpeg[0],
  jpeg[1],
  for (final segment in segments) ...segment,
  ...jpeg.sublist(2),
]);

List<(int, Uint8List)> _parseJpegSegments(Uint8List jpeg) {
  final view = ByteData.sublistView(jpeg);
  final segments = <(int, Uint8List)>[];
  var offset = 2;
  while (offset + 2 <= jpeg.length && jpeg[offset] == 0xff) {
    final marker = jpeg[offset + 1];
    if (marker == 0xd9 || marker == 0xda) break;
    final length = view.getUint16(offset + 2);
    segments.add((marker, jpeg.sublist(offset + 4, offset + 2 + length)));
    offset += 2 + length;
  }
  return segments;
}

Uint8List _jpegScanData(Uint8List jpeg) {
  final view = ByteData.sublistView(jpeg);
  var offset = 2;
  while (offset + 2 <= jpeg.length && jpeg[offset] == 0xff) {
    final marker = jpeg[offset + 1];
    if (marker == 0xda) {
      return jpeg.sublist(offset);
    }
    final length = view.getUint16(offset + 2);
    offset += 2 + length;
  }
  throw StateError('No SOS marker in JPEG');
}

bool _startsWithAscii(Uint8List bytes, String prefix) {
  final codes = ascii.encode(prefix);
  if (bytes.length < codes.length) return false;
  for (var i = 0; i < codes.length; i++) {
    if (bytes[i] != codes[i]) return false;
  }
  return true;
}

Uint8List _webpChunk(String fourCC, Uint8List data) {
  final out = img.OutputBuffer()
    ..writeBytes(ascii.encode(fourCC))
    ..writeUint32(data.length)
    ..writeBytes(data);
  if (data.length.isOdd) out.writeByte(0);
  return out.getBytes();
}

Uint8List _appendWebPChunk(
  Uint8List webp,
  Uint8List chunk, {
  int setVp8xFlags = 0,
}) {
  final out = Uint8List.fromList([...webp, ...chunk]);
  ByteData.sublistView(out).setUint32(4, out.length - 8, Endian.little);
  if (setVp8xFlags != 0 && ascii.decode(out.sublist(12, 16)) == 'VP8X') {
    out[20] |= setVp8xFlags;
  }
  return out;
}

Uint8List _replaceWebPExif(Uint8List webp, Uint8List newExifData) =>
    _webpWithChunks([
      for (final (type, data) in _parseWebPChunks(webp))
        (type, type == 'EXIF' ? newExifData : data),
    ]);

Uint8List _webpWithChunks(Iterable<(String, Uint8List)> chunks) {
  final out = img.OutputBuffer()
    ..writeBytes(ascii.encode('RIFF'))
    ..writeUint32(0)
    ..writeBytes(ascii.encode('WEBP'));
  for (final (type, data) in chunks) {
    out.writeBytes(_webpChunk(type, data));
  }
  final bytes = out.getBytes();
  ByteData.sublistView(bytes).setUint32(4, bytes.length - 8, Endian.little);
  return bytes;
}

List<(String, Uint8List)> _parseWebPChunks(Uint8List webp) {
  final view = ByteData.sublistView(webp);
  final chunks = <(String, Uint8List)>[];
  var offset = 12;
  while (offset + 8 <= webp.length) {
    final fourCC = ascii.decode(webp.sublist(offset, offset + 4));
    final length = view.getUint32(offset + 4, Endian.little);
    chunks.add((fourCC, webp.sublist(offset + 8, offset + 8 + length)));
    offset += 8 + length + (length.isOdd ? 1 : 0);
  }
  return chunks;
}

Uint8List _pngChunk(String type, Uint8List data) {
  final out = img.OutputBuffer(bigEndian: true)
    ..writeUint32(data.length)
    ..writeBytes(ascii.encode(type))
    ..writeBytes(data);
  out.writeUint32(getCrc32(out.subset(4)));
  return out.getBytes();
}

Uint8List _insertPngChunksAfterIhdr(Uint8List png, List<Uint8List> chunks) =>
    Uint8List.fromList([
      ...png.take(33), // PNG signature + IHDR.
      for (final chunk in chunks) ...chunk,
      ...png.skip(33),
    ]);

List<(String, Uint8List)> _parsePngChunks(Uint8List png) {
  final view = ByteData.sublistView(png);
  final chunks = <(String, Uint8List)>[];
  var offset = 8;
  while (offset + 12 <= png.length) {
    final length = view.getUint32(offset);
    final type = ascii.decode(png.sublist(offset + 4, offset + 8));
    chunks.add((type, png.sublist(offset + 8, offset + 8 + length)));
    offset += 12 + length;
  }
  return chunks;
}

Uint8List _gifWithFrameDurations(int firstFrameMs, int secondFrameMs) {
  final first = img.Image(width: 1, height: 1, numChannels: 4)
    ..setPixelRgba(0, 0, 0, 0, 0, 255)
    ..frameDuration = firstFrameMs;
  final second = img.Image(width: 1, height: 1, numChannels: 4)
    ..setPixelRgba(0, 0, 255, 255, 255, 255)
    ..frameDuration = secondFrameMs;
  first.addFrame(second);
  return img.encodeGif(first);
}
