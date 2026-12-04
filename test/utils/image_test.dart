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

  test(
    'normalizeGifFileIfNeeded detects GIF bytes when mime type is missing',
    () async {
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
    },
  );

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

  group('stripImageMetadata metadata stripping', () {
    test(
      'JPEG with XMP GPS and IPTC removes XMP/IPTC, keeps orientation and scan data',
      () {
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
      },
    );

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

    test(
      'JPEG with corrupt Exif does not throw, drops Exif, keeps pixels identical',
      () {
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
          expect(
            _parseJpegSegments(output).where((s) => s.$1 == 0xe1),
            isEmpty,
          );
          expect(_jpegScanData(output), _jpegScanData(input));
          expect(
            img.decodeJpg(output)!.getBytes(),
            img.decodeJpg(base)!.getBytes(),
          );
        }
      },
    );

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
        final vp8x2 = chunks2.firstWhere((c) => c.$1 == 'VP8X').$2;
        expect(vp8x2[0] & 0x04, 0); // XMP flag cleared
        expect(vp8x2[0] & 0x08, 0); // EXIF flag cleared
        expect(
          img.decodeWebP(stripped2)!.getBytes(),
          img.decodeWebP(corruptExifWebP)!.getBytes(),
        );
      },
    );

    test(
      'PNG with XMP iTXt and raw profile chunks removes metadata and keeps iCCP',
      () {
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
          Uint8List.fromList(
            ascii.encode('Raw profile type exif\x00\nexif\n'),
          ),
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
        final textChunks = chunks.where((c) => c.$1 == 'tEXt').toList();
        expect(textChunks, hasLength(1));
        expect(ascii.decode(textChunks.single.$2), 'Title\x00keep-me');
        final iccpChunks = chunks.where((c) => c.$1 == 'iCCP').toList();
        expect(iccpChunks, hasLength(1));
        expect(iccpChunks.single.$2, iccpData);
        expect(
          img.decodePng(output)!.getBytes(),
          img.decodePng(input)!.getBytes(),
        );
      },
    );

    test(
      'malformed containers return original bytes only when no metadata chunk was found',
      () {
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
        ByteData.sublistView(
          malformedCleanWebP,
        ).setUint32(4, cleanWebP.length + 100, Endian.little);
        expect(stripImageMetadata(malformedCleanWebP), malformedCleanWebP);

        // Malformed WebP WITH XMP (RIFF size too large) -> fallback, no XMP, no throw.
        final webPWithXmp = _appendWebPChunk(
          img.encodeWebP(_imageWithGpsAndOrientation()),
          _webpChunk(
            'XMP ',
            Uint8List.fromList(
              utf8.encode('<x:xmpmeta>secret-webp</x:xmpmeta>'),
            ),
          ),
          setVp8xFlags: 0x04,
        );
        final malformedXmpWebP = Uint8List.fromList(webPWithXmp);
        ByteData.sublistView(
          malformedXmpWebP,
        ).setUint32(4, webPWithXmp.length + 100, Endian.little);
        final fallbackWebP = stripImageMetadata(malformedXmpWebP);
        expect(
          utf8.decode(fallbackWebP, allowMalformed: true),
          isNot(contains('secret-webp')),
        );
        expect(img.decodeWebP(fallbackWebP), isNotNull);
      },
    );
  });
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

Uint8List _replaceWebPExif(Uint8List webp, Uint8List newExifData) {
  final chunks = _parseWebPChunks(webp);
  final out = img.OutputBuffer()
    ..writeBytes(ascii.encode('RIFF'))
    ..writeUint32(0)
    ..writeBytes(ascii.encode('WEBP'));
  for (final (fourCC, data) in chunks) {
    out.writeBytes(_webpChunk(fourCC, fourCC == 'EXIF' ? newExifData : data));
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
