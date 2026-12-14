import 'dart:typed_data';

import 'package:flutter_app/utils/system/clipboard.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('clipboardFilePath', () {
    test('file uri with localhost authority', () {
      expect(
        clipboardFilePath(
          Uri.parse('file://localhost/tmp/a.png'),
          windows: false,
        ),
        '/tmp/a.png',
      );
    });

    test('file uri with case-insensitive scheme and host', () {
      expect(
        clipboardFilePath(
          Uri.parse('FILE://LOCALHOST/tmp/a.png'),
          windows: false,
        ),
        '/tmp/a.png',
      );
    });

    test('file uri without authority', () {
      expect(
        clipboardFilePath(Uri.parse('file:///tmp/a.png'), windows: false),
        '/tmp/a.png',
      );
    });

    test('file uri with other host returns null on non-windows', () {
      expect(
        clipboardFilePath(Uri.parse('file://host/share/a.png'), windows: false),
        isNull,
      );
    });

    test('file uri with host is a UNC path on windows', () {
      expect(
        clipboardFilePath(Uri.parse('file://host/share/a.png'), windows: true),
        r'\\host\share\a.png',
      );
    });

    test('non-file scheme returns null', () {
      expect(
        clipboardFilePath(
          Uri.parse('https://example.com/a.png'),
          windows: false,
        ),
        isNull,
      );
    });
  });

  group('pastedImageData', () {
    Future<Uint8List?> failIfInvoked(Uint8List bytes) async =>
        throw StateError('conversion must not run for pass-through formats');

    Uint8List bytes(List<int> magic) =>
        Uint8List.fromList([...magic, ...List.filled(32, 0)]);

    test('GIF bytes are kept with a .gif extension', () async {
      final gif = bytes([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]);
      final result = await pastedImageData(
        gif,
        windows: true,
        convertToPng: failIfInvoked,
      );
      expect(result!.$1, same(gif));
      expect(result.$2, '.gif');
    });

    test('WebP bytes are kept with a .webp extension', () async {
      final webp = bytes([
        0x52,
        0x49,
        0x46,
        0x46,
        0,
        0,
        0,
        0,
        0x57,
        0x45,
        0x42,
        0x50,
      ]);
      final result = await pastedImageData(
        webp,
        windows: true,
        convertToPng: failIfInvoked,
      );
      expect(result!.$1, same(webp));
      expect(result.$2, '.webp');
    });

    test('JPEG bytes are kept with a .jpg extension', () async {
      final jpeg = bytes([0xff, 0xd8, 0xff, 0xe0]);
      final result = await pastedImageData(
        jpeg,
        windows: true,
        convertToPng: failIfInvoked,
      );
      expect(result!.$1, same(jpeg));
      expect(result.$2, '.jpg');
    });

    test('PNG bytes are kept with a .png extension', () async {
      final png = bytes([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
      final result = await pastedImageData(
        png,
        windows: true,
        convertToPng: failIfInvoked,
      );
      expect(result!.$1, same(png));
      expect(result.$2, '.png');
    });

    test('BMP bytes are converted to PNG on Windows', () async {
      final bmp = bytes([0x42, 0x4d]);
      final converted = Uint8List.fromList([1, 2, 3]);
      var convertCalled = false;
      final result = await pastedImageData(
        bmp,
        windows: true,
        convertToPng: (bytes) async {
          convertCalled = true;
          return converted;
        },
      );
      expect(convertCalled, isTrue);
      expect(result!.$1, same(converted));
      expect(result.$2, '.png');
    });

    test('BMP bytes pass through as .bmp off Windows', () async {
      final bmp = bytes([0x42, 0x4d]);
      final result = await pastedImageData(
        bmp,
        windows: false,
        convertToPng: failIfInvoked,
      );
      expect(result!.$1, same(bmp));
      expect(result.$2, '.bmp');
    });

    test('unrecognized PDF bytes return null when decoding fails', () async {
      final pdf = bytes([0x25, 0x50, 0x44, 0x46]);
      var convertCalled = false;
      final result = await pastedImageData(
        pdf,
        windows: true,
        convertToPng: (data) async {
          convertCalled = true;
          return null;
        },
      );
      expect(convertCalled, isTrue);
      expect(result, isNull);
    });

    test('unrecognized decodable bytes are converted to PNG', () async {
      final tiff = bytes([0x49, 0x49, 0x2a, 0x00]);
      final converted = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);
      Uint8List? received;
      final result = await pastedImageData(
        tiff,
        windows: false,
        convertToPng: (data) async {
          received = data;
          return converted;
        },
      );
      expect(received, same(tiff));
      expect(result!.$1, same(converted));
      expect(result.$2, '.png');
    });

    test('throwing converter returns null', () async {
      final pdf = bytes([0x25, 0x50, 0x44, 0x46]);
      final result = await pastedImageData(
        pdf,
        windows: true,
        convertToPng: (data) async => throw Exception('Invalid image data'),
      );
      expect(result, isNull);
    });

    test('conversion failure drops the image', () async {
      final bmp = bytes([0x42, 0x4d]);
      final result = await pastedImageData(
        bmp,
        windows: true,
        convertToPng: (bytes) async => null,
      );
      expect(result, isNull);
    });
  });
}
