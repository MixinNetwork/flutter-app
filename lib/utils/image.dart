import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:image/image.dart';

import 'file.dart';
import 'load_balancer_utils.dart';
import 'proxy.dart';
import 'remote_image_request.dart';

const _kMaxDimension = 1920;
const _kQuality = 85;
const _kMinGifFrameDelayCentiseconds = 2;
const _kDefaultGifFrameDelayCentiseconds = 10;
// ponytail: remote images above this are too risky to decode in memory.
const maxDownloadedImageBytes = 32 * 1024 * 1024;

enum ImageType { gif, jpeg, png }

extension ImageTypeExtension on ImageType {
  String get mimeType => switch (this) {
    ImageType.gif => 'image/gif',
    ImageType.jpeg => 'image/jpeg',
    ImageType.png => 'image/png',
  };

  String get extension => switch (this) {
    ImageType.gif => 'gif',
    ImageType.jpeg => 'jpg',
    ImageType.png => 'png',
  };
}

(Uint8List, ImageType, int, int)? compressImage(Uint8List data) {
  final decoder = findDecoderForData(data);

  var image = decoder?.decode(data);
  if (image == null) return null;

  if (decoder is GifDecoder) {
    return (
      normalizeGifFrameDurations(data),
      ImageType.gif,
      image.width,
      image.height,
    );
  }

  if (image.width > _kMaxDimension || image.height > _kMaxDimension) {
    final aspectRatio = image.width / image.height;
    int targetWidth;
    int targetHeight;

    if (aspectRatio < 1 / 3) {
      targetHeight = image.height;
      targetWidth = image.width;
    } else if (aspectRatio > 1) {
      // landscape
      targetWidth = _kMaxDimension;
      targetHeight = (targetWidth / aspectRatio).round();
    } else {
      // portrait or square
      targetHeight = _kMaxDimension;
      targetWidth = (targetHeight * aspectRatio).round();
    }

    image = copyResize(image, width: targetWidth, height: targetHeight);
  }

  final maxChannelValue = image.maxChannelValue;
  final hasTransparency = image.any((pixel) => pixel.a < maxChannelValue);

  if (hasTransparency) {
    return (
      Uint8List.fromList(encodePng(image)),
      ImageType.png,
      image.width,
      image.height,
    );
  }

  // Preserve display orientation for formats that leave it in EXIF.
  image.exif = ExifData()
    ..imageIfd.orientation = image.exif.imageIfd.orientation;

  return (
    JpegEncoder(quality: _kQuality).encode(image),
    ImageType.jpeg,
    image.width,
    image.height,
  );
}

Uint8List stripImageExif(Uint8List bytes) {
  if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xd8) {
    final exif = decodeJpgExif(bytes);
    if (exif == null) return bytes;

    return injectJpgExif(bytes, _orientationExif(exif.imageIfd.orientation)) ??
        (throw const FormatException('Could not rewrite JPEG EXIF'));
  }

  final isPng = PngDecoder().isValidFile(bytes);
  if (!isPng && !WebPDecoder().isValidFile(bytes)) return bytes;
  return _rewriteExifChunks(bytes, isPng: isPng);
}

ExifData _orientationExif(int? orientation) =>
    ExifData()..imageIfd.orientation = orientation;

Uint8List _rewriteExifChunks(Uint8List bytes, {required bool isPng}) {
  const pngExif = 0x65584966; // eXIf
  const webpExif = 0x45584946; // EXIF
  const pngEnd = 0x49454e44; // IEND
  final view = ByteData.sublistView(bytes);
  final endian = isPng ? Endian.big : Endian.little;
  final limit = isPng
      ? bytes.length
      : min(bytes.length, 8 + view.getUint32(4, endian));

  BytesBuilder? output;
  var copiedUntil = 0;
  var offset = isPng ? 8 : 12;
  while (offset + 8 <= limit) {
    // PNG stores length, type, data, CRC. WebP stores type, length, data, padding.
    final typeOffset = isPng ? offset + 4 : offset;
    final type = view.getUint32(typeOffset);
    if (isPng && type == pngEnd) break;
    final length = view.getUint32(isPng ? offset : offset + 4, endian);
    final dataStart = offset + 8;
    final dataEnd = dataStart + length;
    final next =
        dataEnd +
        (isPng
            ? 4
            : length.isOdd
            ? 1
            : 0);
    final isExif = type == (isPng ? pngExif : webpExif);
    if (next > limit) {
      if (isExif) throw const FormatException('Truncated EXIF chunk');
      break;
    }
    if (isExif) {
      var tiffStart = dataStart;
      // Some WebP encoders include the JPEG EXIF signature before the TIFF data.
      if (!isPng &&
          length >= 6 &&
          view.getUint32(dataStart) == 0x45786966 &&
          view.getUint16(dataStart + 4) == 0) {
        tiffStart += 6;
      }
      final orientation = dataEnd - tiffStart < 8
          ? null
          : ExifData.fromInputBuffer(
              InputBuffer(Uint8List.sublistView(bytes, tiffStart, dataEnd)),
            ).imageIfd.orientation;
      final clean = OutputBuffer();
      _orientationExif(orientation).write(clean);
      final chunk = OutputBuffer(size: clean.length + 12, bigEndian: isPng);
      if (isPng) chunk.writeUint32(clean.length);
      chunk.writeBytes(
        Uint8List.sublistView(bytes, typeOffset, typeOffset + 4),
      );
      if (!isPng) chunk.writeUint32(clean.length);
      chunk.writeBytes(clean.getBytes());
      if (isPng) chunk.writeUint32(getCrc32(chunk.subset(4)));

      (output ??= BytesBuilder(copy: false))
        ..add(Uint8List.sublistView(bytes, copiedUntil, offset))
        ..add(chunk.getBytes());
      copiedUntil = next;
    }
    offset = next;
  }

  if (output == null) return bytes;
  output.add(Uint8List.sublistView(bytes, copiedUntil));
  final rewritten = output.takeBytes();
  if (!isPng) {
    final riffSize = limit - 8 + (rewritten.length - bytes.length);
    ByteData.sublistView(rewritten).setUint32(4, riffSize, endian);
  }
  return rewritten;
}

Future<(Uint8List, ImageType, int, int)?> compressWithIsolate(Uint8List data) =>
    runLoadBalancer(compressImage, data);

Future<(Uint8List, ImageType, int, int)?> compressFileWithIsolate(File file) =>
    runLoadBalancer((path) {
      final data = File(path).readAsBytesSync();
      return compressImage(data);
    }, file.path);

typedef ImageSender = Future<http.StreamedResponse> Function(
  Uri uri, {
  ProxyConfig? proxyConfig,
});

Future<File?> downloadImageFile(
  String url, {
  ProxyConfig? proxyConfig,
  int maxBytes = maxDownloadedImageBytes,
  @visibleForTesting ImageSender send = sendImageRequest,
}) async {
  final resolved = Uri.base.resolve(url);
  final response = await send(resolved, proxyConfig: proxyConfig);
  if (response.statusCode != HttpStatus.ok) return null;

  final file = File(await generateTempFilePath(TempFileType.networkImage));
  final sink = file.openWrite();
  try {
    final received = await _readImageStream(
      response,
      resolved,
      maxBytes,
      sink.add,
    );
    await sink.close();
    if (received == 0) {
      await file.delete();
      throw StateError('NetworkImage is an empty file: $resolved');
    }
  } catch (_) {
    try {
      await sink.close();
    } catch (_) {}
    if (file.existsSync()) await file.delete();
    rethrow;
  }

  return file;
}

Future<Uint8List> downloadImageBytes(
  String url, {
  ProxyConfig? proxyConfig,
  int maxBytes = maxDownloadedImageBytes,
  @visibleForTesting ImageSender send = sendImageRequest,
}) async {
  final resolved = Uri.base.resolve(url);
  final response = await send(resolved, proxyConfig: proxyConfig);
  if (response.statusCode != HttpStatus.ok) {
    throw HttpException(
      'NetworkImage HTTP ${response.statusCode}',
      uri: resolved,
    );
  }

  final builder = BytesBuilder(copy: false);
  final received = await _readImageStream(
    response,
    resolved,
    maxBytes,
    builder.add,
  );
  if (received == 0) {
    throw StateError('NetworkImage is an empty file: $resolved');
  }
  return builder.takeBytes();
}

Future<int> _readImageStream(
  http.StreamedResponse response,
  Uri resolved,
  int maxBytes,
  void Function(List<int> chunk) add,
) async {
  final contentLength = response.contentLength;
  if (contentLength != null && contentLength > maxBytes) {
    throw StateError('NetworkImage is too large: $resolved');
  }

  var received = 0;
  await for (final chunk in response.stream) {
    received += chunk.length;
    if (received > maxBytes) {
      throw StateError('NetworkImage is too large: $resolved');
    }
    add(chunk);
  }
  return received;
}

Uint8List normalizeGifBytesIfNeeded(Uint8List data) {
  if (!_isGifBytes(data)) return data;
  return normalizeGifFrameDurations(data);
}

Uint8List normalizeGifFrameDurations(Uint8List data) {
  if (!_isGifBytes(data)) return data;

  Uint8List? normalized;
  for (var index = 0; index <= data.length - 8; index++) {
    if (data[index] != 0x21 ||
        data[index + 1] != 0xF9 ||
        data[index + 2] != 0x04 ||
        data[index + 7] != 0x00) {
      continue;
    }

    final delay = data[index + 4] | (data[index + 5] << 8);
    if (delay >= _kMinGifFrameDelayCentiseconds) continue;

    normalized ??= Uint8List.fromList(data);
    normalized[index + 4] = _kDefaultGifFrameDelayCentiseconds;
    normalized[index + 5] = 0;
  }

  return normalized ?? data;
}

Future<void> normalizeGifFileIfNeeded(File file, String? mimeType) async {
  final normalizedMimeType = mimeType?.toLowerCase();
  if (normalizedMimeType != null &&
      normalizedMimeType != ImageType.gif.mimeType) {
    return;
  }
  if (!file.existsSync()) return;

  final opened = await file.open();
  late final Uint8List data;
  try {
    if (normalizedMimeType == null) {
      final header = await opened.read(6);
      if (!_isGifBytes(Uint8List.fromList(header))) return;
      await opened.setPosition(0);
    }
    data = await opened.read(await file.length());
  } finally {
    await opened.close();
  }

  final normalized = normalizeGifFrameDurations(data);
  if (!identical(normalized, data)) {
    await file.writeAsBytes(normalized, flush: true);
  }
}

bool _isGifBytes(Uint8List data) =>
    data.length >= 6 &&
    data[0] == 0x47 &&
    data[1] == 0x49 &&
    data[2] == 0x46 &&
    data[3] == 0x38 &&
    (data[4] == 0x37 || data[4] == 0x39) &&
    data[5] == 0x61;
