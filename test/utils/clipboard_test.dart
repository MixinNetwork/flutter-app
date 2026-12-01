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
}
