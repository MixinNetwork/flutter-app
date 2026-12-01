// Run with: flutter test integration_test/clipboard_paste_test.dart -d macos
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/utils/system/clipboard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:super_native_extensions/raw_clipboard.dart' as raw;

Future<T> _bounded<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 10));

Future<List<File>> _paste(Map<String, Uint8List> representations) async {
  final tempDir = await _bounded(getTemporaryDirectory());
  final item = DataWriterItem()
    ..add(
      EncodedData([
        for (final entry in representations.entries)
          raw.DataRepresentation.simple(format: entry.key, data: entry.value),
      ]),
    );
  await _bounded(SystemClipboard.instance!.write([item]));
  final files = (await _bounded(getClipboardFiles())).toList();
  for (final file in files) {
    if (file.parent.path == tempDir.path &&
        file.uri.pathSegments.last.startsWith(
          '${TempFileType.pasteboardImage.prefix}_',
        )) {
      addTearDown(() => _bounded(file.delete()));
    }
  }
  return files;
}

Future<File> _fixture(String name, Uint8List bytes) async {
  final directory = await _bounded(Directory.systemTemp.createTemp());
  addTearDown(() => _bounded(directory.delete(recursive: true)));
  return _bounded(File('${directory.path}/$name').writeAsBytes(bytes));
}

Uint8List _localhostUrl(File file) =>
    utf8.encode('file://localhost${Uri.file(file.path).path}');

Uint8List _png() => img.encodePng(img.Image(width: 1, height: 1));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final skip = !Platform.isMacOS;

  testWidgets(
    'localhost PNG file URL takes precedence over PNG data',
    (_) async {
      final png = _png();
      final original = await _fixture('paste.png', png);
      final files = await _paste({
        'public.file-url': _localhostUrl(original),
        'public.png': png,
      });

      expect(files, hasLength(1));
      expect(files.single.path, original.path);
      expect(files.single.existsSync(), isTrue);
    },
    skip: skip,
  );

  testWidgets(
    'localhost GIF file URL is normalized without image data',
    (_) async {
      final original = await _fixture(
        'paste.gif',
        img.encodeGif(img.Image(width: 1, height: 1)),
      );
      final files = await _paste({'public.file-url': _localhostUrl(original)});

      expect(files, hasLength(1));
      expect(files.single.path, original.path);
    },
    skip: skip,
  );

  testWidgets(
    'non-local file URL falls back to PNG data',
    (_) async {
      final png = _png();
      final files = await _paste({
        'public.file-url': utf8.encode('file://otherhost/x.png'),
        'public.png': png,
      });

      expect(files, hasLength(1));
      expect(await _bounded(files.single.readAsBytes()), orderedEquals(png));
    },
    skip: skip,
  );

  testWidgets(
    'animated GIF data is preserved byte for byte',
    (_) async {
      final image = img.Image(width: 1, height: 1)..frameDuration = 100;
      final secondFrame = img.Image(width: 1, height: 1)
        ..frameDuration = 100
        ..setPixelRgb(0, 0, 255, 0, 0);
      image.addFrame(secondFrame);
      final gif = img.encodeGif(image);
      expect(img.GifDecoder().startDecode(gif)?.numFrames, 2);

      // macOS registers GIF as com.compuserve.gif.
      final files = await _paste({'com.compuserve.gif': gif});

      expect(files, hasLength(1));
      expect(files.single.path, endsWith('.gif'));
      expect(await _bounded(files.single.readAsBytes()), orderedEquals(gif));
    },
    skip: skip,
  );
}
