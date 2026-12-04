import 'dart:io';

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
