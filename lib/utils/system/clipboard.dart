import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:drift/drift.dart';
import 'package:mime/mime.dart';
import 'package:mixin_logger/mixin_logger.dart';
import 'package:super_clipboard/super_clipboard.dart';

import '../../widgets/toast.dart';
import '../file.dart';

@visibleForTesting
String? clipboardFilePath(Uri uri, {required bool windows}) {
  if (!uri.isScheme('file')) return null;
  try {
    if (windows) {
      return uri.toFilePath(windows: true);
    }
    final host = uri.host;
    if (host.isEmpty || host.toLowerCase() == 'localhost') {
      return uri.replace(host: '').toFilePath(windows: false);
    }
    return null;
  } on FormatException {
    return null;
    // toFilePath throws UnsupportedError for a query, a fragment or a host.
    // ignore: avoid_catching_errors
  } on UnsupportedError {
    return null;
  }
}

bool _isBmp(Uint8List bytes) =>
    bytes.length > 2 && bytes[0] == 0x42 && bytes[1] == 0x4d;

// The Windows clipboard plugin already exposes DIB/DIBV5 as PNG.
@visibleForTesting
Future<(Uint8List, String)?> pastedImageData(
  Uint8List bytes, {
  required bool windows,
  required Future<Uint8List?> Function(Uint8List bytes) convertToPng,
}) async {
  if (_isBmp(bytes)) {
    if (!windows) return (bytes, '.bmp');
  } else {
    final mimeType = lookupMimeType('', headerBytes: bytes);
    // An image-advertised item can carry non-image bytes; only pass through
    // the extensions of formats the clipboard readers ask for.
    final extension = switch (mimeType) {
      'image/jpeg' ||
      'image/png' ||
      'image/gif' ||
      'image/webp' => extensionFromMime(mimeType!),
      _ => null,
    };
    if (extension != null) return (bytes, '.$extension');
  }

  try {
    final png = await convertToPng(bytes);
    if (png == null) return null;
    return (png, '.png');
  } catch (error, stackTrace) {
    w('decode pasted image failed: $error\n$stackTrace');
    return null;
  }
}

Future<Uint8List?> _decodeToPng(Uint8List bytes) async {
  final image = await decodeImageFromList(bytes);
  try {
    final data = await image.toByteData(format: ImageByteFormat.png);
    if (data == null) return null;
    return Uint8List.sublistView(data);
  } finally {
    image.dispose();
  }
}

Future<Iterable<File>> getClipboardFiles() async {
  final reader = await SystemClipboard.instance?.read();

  if (reader == null) {
    w('clipboard reader is null');
    return [];
  }

  final fileReaders = reader.items.where(
    (item) => item.canProvide(Formats.fileUri),
  );

  if (fileReaders.isNotEmpty) {
    try {
      final uris = await Future.wait(
        fileReaders.map((item) => item.readValue(Formats.fileUri)),
      );

      final files = uris.nonNulls
          .map((e) => clipboardFilePath(e, windows: Platform.isWindows))
          .nonNulls
          .map(File.new)
          .where((element) => element.existsSync());
      if (files.isNotEmpty) return files;
    } catch (error, stackTrace) {
      e('read clipboard files failed: $error\n$stackTrace');
    }
  }

  final list = await Future.wait(
    reader.items
        .map(
          (reader) => (
            reader,
            reader.getFormats([
              Formats.jpeg,
              Formats.png,
              Formats.gif,
              Formats.webp,
              Formats.bmp,
            ]).whereType<FileFormat>(),
          ),
        )
        .where((element) => element.$2.isNotEmpty)
        .map((item) async {
          final (reader, formats) = item;

          final imageBytes = await reader.readFile(formats.firstOrNull!);
          if (imageBytes == null) return null;

          final data = await pastedImageData(
            imageBytes,
            windows: Platform.isWindows,
            convertToPng: _decodeToPng,
          );
          if (data == null) return null;

          return await saveBytesToTempFile(
            data.$1,
            TempFileType.pasteboardImage,
            suffix: data.$2,
          );
        }),
  );

  return list.nonNulls;
}

Future<void> copyFile(String? filePath) async {
  if (filePath == null || filePath.isEmpty) {
    return showToastFailed(null);
  }
  try {
    final dataWriterItem = DataWriterItem()
      ..add(Formats.fileUri(Uri.file(filePath)));

    final clipboard = SystemClipboard.instance;
    if (clipboard == null) {
      return showToastFailed(null);
    }
    await clipboard.write([dataWriterItem]);
  } catch (error, stackTrace) {
    e('copy file failed: $error\n$stackTrace');
    showToastFailed(error);
    return;
  }
  showToastSuccessful();
}

extension _ReadValue on DataReader {
  Future<Uint8List?>? readFile(FileFormat format) {
    final c = Completer<Uint8List?>();
    final progress = getFile(
      format,
      (file) async {
        try {
          final all = await file.readAll();
          c.complete(all);
        } catch (e) {
          c.completeError(e);
        }
      },
      onError: c.completeError,
      synthesizeFilesFromURIs: false,
    );
    if (progress == null) {
      c.complete(null);
    }
    return c.future;
  }
}
