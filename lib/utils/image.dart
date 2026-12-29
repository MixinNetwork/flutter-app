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

  var orientation = _readOrientation(() => image!.exif.imageIfd.orientation);
  if (decoder is WebPDecoder && orientation == null) {
    orientation = _webPOrientation(decoder.info?.exif ?? '');
  }
  if (decoder is PngDecoder) {
    for (final (start, end, type) in _pngChunks(data)) {
      if (type == 'eXIf' && end <= data.length) {
        orientation ??= _tiffOrientation(
          Uint8List.sublistView(data, start + 8, end - 4),
        );
        if (orientation != null) break;
      }
    }
  }
  image.exif = _orientationExif(orientation);

  final (width, height) = orientation != null && orientation >= 5
      ? (image.height, image.width)
      : (image.width, image.height);
  if (max(width, height) > _kMaxDimension) {
    if (width / height < 1 / 3) {
      image = bakeOrientation(image);
    } else {
      if (image.hasPalette || image.bitsPerChannel < 8) {
        image = image.convert(
          format: Format.uint8,
          numChannels: image.palette?.numChannels ?? image.numChannels,
        );
      }
      image = switch (width / height) {
        > 1 => copyResize(
          image,
          width: _kMaxDimension,
          height: max(1, (_kMaxDimension * height / width).round()),
          interpolation: Interpolation.average,
        ),
        _ => copyResize(
          image,
          width: max(1, (_kMaxDimension * width / height).round()),
          height: _kMaxDimension,
          interpolation: Interpolation.average,
        ),
      };
    }
  }

  final maxChannelValue = image.maxChannelValue;
  final hasTransparency = image.any((pixel) => pixel.a < maxChannelValue);

  if (hasTransparency) {
    for (final frame in image.frames) {
      frame.textData = null;
    }
    return (
      _withPngOrientation(encodePng(image), image.exif.imageIfd.orientation),
      ImageType.png,
      image.width,
      image.height,
    );
  }

  return (
    JpegEncoder(quality: _kQuality).encode(image),
    ImageType.jpeg,
    image.width,
    image.height,
  );
}

Uint8List stripImageMetadata(Uint8List bytes) {
  if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xd8) {
    return _stripJpegMetadata(bytes);
  }
  if (PngDecoder().isValidFile(bytes)) return _stripPngMetadata(bytes);
  return _stripWebPMetadata(bytes);
}

Future<Uint8List> stripImageMetadataWithIsolate(Uint8List bytes) =>
    runLoadBalancer(stripImageMetadata, bytes);

int? _readOrientation(int? Function() read) {
  try {
    final value = read();
    return value != null && value >= 1 && value <= 8 ? value : null;
  } catch (_) {
    return null;
  }
}

ExifData _orientationExif(int? orientation) =>
    ExifData()..imageIfd.orientation = orientation;

int? _tiffOrientation(List<int> tiff) => _readOrientation(
  () => ExifData.fromInputBuffer(InputBuffer(tiff)).imageIfd.orientation,
);

bool _isJpegAppOrComment(int marker) =>
    (marker >= 0xe0 && marker <= 0xef) || marker == 0xfe;

Uint8List _stripJpegMetadata(Uint8List bytes) {
  const signatures = {0xe0: 'JFIF\x00', 0xe2: 'ICC_PROFILE\x00', 0xee: 'Adobe'};
  final view = ByteData.sublistView(bytes);
  final clean = BytesBuilder(copy: false)
    ..add(Uint8List.sublistView(bytes, 0, 2));
  var removedMetadata = false;
  var sawScan = false;
  int? scanStart;
  var offset = 2;
  while (offset < bytes.length) {
    // JPEG decoders resynchronize at the next marker after stray header bytes.
    final start = bytes.indexOf(0xff, offset);
    if (start == -1) break;
    var code = start + 1;
    while (code < bytes.length && bytes[code] == 0xff) {
      code++;
    }
    if (code == bytes.length) break;
    final marker = bytes[code];
    if (scanStart != null) {
      if (marker == 0 || (marker >= 0xd0 && marker <= 0xd7)) {
        offset = code + 1;
        continue;
      }
      clean.add(Uint8List.sublistView(bytes, scanStart, start));
      scanStart = null;
    }
    if (marker == 0xd9 && sawScan) {
      if (!removedMetadata && code + 1 == bytes.length) return bytes;
      return (clean..add(Uint8List.sublistView(bytes, start, code + 1)))
          .takeBytes();
    }

    offset = start;
    final payload = code + 3;
    if (marker == 0 || (marker >= 0xd0 && marker <= 0xd9)) break;
    if (marker != 1 && payload > bytes.length) break;
    final end = marker == 1 ? code + 1 : code + 1 + view.getUint16(code + 1);
    if ((marker != 1 && end < payload) || end > bytes.length) break;
    if (marker == 0xda) {
      if (!sawScan && removedMetadata) {
        final originalHeader = Uint8List.sublistView(bytes, 0, start);
        final orientation = _readOrientation(
          () => decodeJpgExif(originalHeader)?.imageIfd.orientation,
        );
        final header = clean.takeBytes();
        clean.add(
          orientation == null
              ? header
              : injectJpgExif(header, _orientationExif(orientation)) ?? header,
        );
      }
      sawScan = true;
      scanStart = end;
    }
    final signature = sawScan ? null : signatures[marker];
    final structural =
        marker == 1 ||
        (marker >= 0xc0 && marker <= 0xcf && marker != 0xc8) ||
        (marker >= 0xda && marker <= 0xdf);
    if (structural ||
        (signature != null &&
            String.fromCharCodes(
                  bytes,
                  payload,
                  min(end, payload + signature.length),
                ) ==
                signature)) {
      clean.add(Uint8List.sublistView(bytes, start, end));
    } else {
      removedMetadata = true;
    }
    offset = end;
  }

  if (scanStart != null) {
    if (!removedMetadata) return bytes;
    return (clean..add(Uint8List.sublistView(bytes, scanStart))).takeBytes();
  }
  // An invalid segment length can hide the marker of a later APP or COM segment.
  for (var i = offset; !removedMetadata && i + 1 < bytes.length; i++) {
    removedMetadata = bytes[i] == 0xff && _isJpegAppOrComment(bytes[i + 1]);
  }
  if (removedMetadata) throw Exception('compress failed');
  return bytes;
}

// image does not expose eXIf, zTXt, or iTXt from its PNG decoder.
Iterable<(int, int, String)> _pngChunks(Uint8List bytes) sync* {
  final view = ByteData.sublistView(bytes);
  for (var start = 8; start + 8 <= bytes.length;) {
    final end = start + 12 + view.getUint32(start);
    final type = String.fromCharCodes(bytes, start + 4, start + 8);
    yield (start, end, type);
    if (type == 'IEND' || end > bytes.length) break;
    start = end;
  }
}

Uint8List _withPngOrientation(Uint8List png, int? orientation) {
  const headerSize = 33; // PNG signature and IHDR chunk.
  if (orientation == null || png.length < headerSize) return png;
  final tiff = OutputBuffer();
  _orientationExif(orientation).write(tiff);
  final chunk = OutputBuffer(bigEndian: true)
    ..writeBytes('eXIf'.codeUnits)
    ..writeBytes(tiff.getBytes());
  final data = chunk.getBytes();
  return (OutputBuffer(bigEndian: true, size: png.length + data.length + 8)
        ..writeBytes(Uint8List.sublistView(png, 0, headerSize))
        ..writeUint32(data.length - 4)
        ..writeBytes(data)
        ..writeUint32(getCrc32(data))
        ..writeBytes(Uint8List.sublistView(png, headerSize)))
      .getBytes();
}

Uint8List _stripPngMetadata(Uint8List bytes) {
  final clean = BytesBuilder(copy: false);
  var copiedUntil = 0;
  var validEnd = 8;
  var hasEnd = false;
  var isAnimated = false;
  int? orientation;
  for (final (start, end, type) in _pngChunks(bytes)) {
    if (type == 'IEND' && end != start + 12) throw Exception('compress failed');
    if (end > bytes.length) {
      if (type == 'IEND') break;
      throw Exception('compress failed');
    }
    if (type == 'acTL') isAnimated = true;
    if (const {'eXIf', 'tEXt', 'zTXt', 'iTXt'}.contains(type)) {
      clean.add(Uint8List.sublistView(bytes, copiedUntil, start));
      copiedUntil = end;
      if (type == 'eXIf') {
        orientation ??= _tiffOrientation(
          Uint8List.sublistView(bytes, start + 8, end - 4),
        );
      }
    }
    validEnd = end;
    hasEnd = type == 'IEND';
  }
  if (copiedUntil == 0) {
    return hasEnd && validEnd < bytes.length
        ? Uint8List.sublistView(bytes, 0, validEnd)
        : bytes;
  }
  clean.add(Uint8List.sublistView(bytes, copiedUntil, validEnd));
  if (!hasEnd) {
    if (isAnimated) throw Exception('compress failed');
    clean.add(const [0, 0, 0, 0, 73, 69, 78, 68, 0xae, 0x42, 0x60, 0x82]);
  }
  return _withPngOrientation(clean.takeBytes(), orientation);
}

int? _webPOrientation(String exif) => exif.isEmpty
    ? null
    : _tiffOrientation(
        (exif.startsWith('Exif\x00\x00') ? exif.substring(6) : exif).codeUnits,
      );

Uint8List _stripWebPMetadata(Uint8List bytes) {
  if (!WebPDecoder().isValidFile(bytes)) return bytes;

  final view = ByteData.sublistView(bytes);
  final clean = BytesBuilder(copy: false);
  var copiedUntil = 0;
  int? flagsOffset;
  int? orientation;
  for (var offset = 12; offset < bytes.length;) {
    final payload = offset + 8;
    if (payload > bytes.length) throw Exception('compress failed');
    final size = view.getUint32(offset + 4, Endian.little);
    final end = payload + size + (size & 1);
    if (end > bytes.length) throw Exception('compress failed');
    final type = String.fromCharCodes(bytes, offset, offset + 4);
    if (type == 'VP8X' && offset == 12 && size == 10) flagsOffset = payload;
    if (type == 'EXIF' || type == 'XMP ') {
      clean.add(Uint8List.sublistView(bytes, copiedUntil, offset));
      copiedUntil = end;
      if (type == 'EXIF') {
        final exif = String.fromCharCodes(bytes, payload, payload + size);
        orientation = _webPOrientation(exif) ?? orientation;
      }
    }
    offset = end;
  }
  if (copiedUntil == 0) return bytes;
  clean.add(Uint8List.sublistView(bytes, copiedUntil));
  if (orientation != null) {
    if (flagsOffset == null) throw Exception('compress failed');
    final tiff = OutputBuffer();
    _orientationExif(orientation).write(tiff);
    final chunk = OutputBuffer()
      ..writeBytes('EXIF'.codeUnits)
      ..writeUint32(tiff.length)
      ..writeBytes(tiff.getBytes());
    if (tiff.length.isOdd) chunk.writeByte(0);
    clean.add(chunk.getBytes());
  }
  final output = clean.toBytes();
  if (flagsOffset != null) {
    output[flagsOffset] =
        (output[flagsOffset] & ~0x0c) | (orientation == null ? 0 : 0x08);
  }
  ByteData.sublistView(output).setUint32(4, output.length - 8, Endian.little);
  return output;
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
