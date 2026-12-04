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

const _kPngSignature = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
const _kPngIendChunk = [
  0x00, 0x00, 0x00, 0x00, // length 0
  0x49, 0x45, 0x4e, 0x44, // IEND
  0xae, 0x42, 0x60, 0x82, // CRC32('IEND')
];
const _kJfifSignature = [0x4a, 0x46, 0x49, 0x46, 0x00]; // JFIF\0
const _kExifSignature = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00]; // Exif\0\0
const _kIccProfileSignature = [
  0x49,
  0x43,
  0x43,
  0x5f,
  0x50,
  0x52,
  0x4f,
  0x46,
  0x49,
  0x4c,
  0x45,
  0x00,
]; // ICC_PROFILE\0
const _kAdobeSignature = [0x41, 0x64, 0x6f, 0x62, 0x65]; // Adobe

enum _ImageContainer { jpeg, png, webp }

Uint8List stripImageMetadata(Uint8List bytes) {
  if (_isJpeg(bytes)) return _stripJpegMetadata(bytes);
  if (_isPng(bytes)) return _stripPngMetadata(bytes);
  if (_isWebP(bytes)) return _stripWebPMetadata(bytes);
  return bytes;
}

Future<Uint8List> stripImageMetadataWithIsolate(Uint8List bytes) =>
    runLoadBalancer(stripImageMetadata, bytes);

ExifData _orientationExif(int? orientation) =>
    ExifData()..imageIfd.orientation = orientation;

bool _isJpeg(Uint8List bytes) =>
    bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xd8;

bool _isPng(Uint8List bytes) =>
    _matchesPrefix(bytes, 0, bytes.length, _kPngSignature);

bool _isWebP(Uint8List bytes) =>
    bytes.length >= 12 &&
    bytes[0] == 0x52 &&
    bytes[1] == 0x49 &&
    bytes[2] == 0x46 &&
    bytes[3] == 0x46 &&
    bytes[8] == 0x57 &&
    bytes[9] == 0x45 &&
    bytes[10] == 0x42 &&
    bytes[11] == 0x50;

bool _matchesPrefix(Uint8List bytes, int start, int end, List<int> prefix) {
  if (end - start < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[start + i] != prefix[i]) return false;
  }
  return true;
}

bool _bytesEqualRange(Uint8List bytes, int start, int end, Uint8List other) {
  if (end - start != other.length) return false;
  for (var i = 0; i < other.length; i++) {
    if (bytes[start + i] != other[i]) return false;
  }
  return true;
}

int? _parseExifOrientation(Uint8List tiffBytes) {
  if (tiffBytes.length < 8) return null;
  final view = ByteData.sublistView(tiffBytes);
  final byteOrder = view.getUint16(0);
  final Endian endian;
  if (byteOrder == 0x4949) {
    endian = Endian.little;
  } else if (byteOrder == 0x4d4d) {
    endian = Endian.big;
  } else {
    return null;
  }
  if (view.getUint16(2, endian) != 0x002a) return null;
  final ifdOffset = view.getUint32(4, endian);
  if (ifdOffset < 8 || ifdOffset >= tiffBytes.length) return null;
  try {
    final exif = ExifData.fromInputBuffer(InputBuffer(tiffBytes));
    if (!exif.directories.containsKey('ifd0')) return null;
    final orientation = exif.imageIfd.orientation;
    if (orientation == null || orientation < 1 || orientation > 8) return null;
    return orientation;
  } catch (_) {
    return null;
  }
}

Uint8List _encodeOrientationExifBytes(int orientation) {
  final clean = OutputBuffer();
  _orientationExif(orientation).write(clean);
  return clean.getBytes();
}

bool _isWhitelistedJpegStructuralMarker(int marker) =>
    (marker >= 0xc0 && marker <= 0xcf && marker != 0xc8) ||
    marker == 0xdb || // DQT
    marker == 0xdc || // DNL
    marker == 0xdd; // DRI

bool _isPotentiallyMetadataJpegMarker(
  int marker,
  Uint8List bytes,
  int payloadStart,
) {
  if (marker == 0xe1 ||
      (marker >= 0xe3 && marker <= 0xed) ||
      marker == 0xef ||
      marker == 0xfe) {
    return true;
  }
  if (marker == 0xe0) {
    return !_matchesPrefix(bytes, payloadStart, bytes.length, _kJfifSignature);
  }
  if (marker == 0xe2) {
    return !_matchesPrefix(
      bytes,
      payloadStart,
      bytes.length,
      _kIccProfileSignature,
    );
  }
  if (marker == 0xee) {
    return !_matchesPrefix(bytes, payloadStart, bytes.length, _kAdobeSignature);
  }
  return false;
}

Uint8List _buildJpegExifSegment(int orientation) {
  final exifBytes = _encodeOrientationExifBytes(orientation);
  final out = OutputBuffer(size: exifBytes.length + 10, bigEndian: true)
    ..writeByte(0xff)
    ..writeByte(0xe1)
    ..writeUint16(exifBytes.length + 8)
    ..writeBytes(_kExifSignature)
    ..writeBytes(exifBytes);
  return out.getBytes();
}

Uint8List _stripJpegMetadata(Uint8List bytes) {
  final view = ByteData.sublistView(bytes);
  BytesBuilder? output;
  var copiedUntil = 0;
  var offset = 2;
  var sawScan = false;
  var sawEoi = false;
  var malformed = false;
  var foundMetadata = false;
  var emittedExif = false;

  while (offset < bytes.length) {
    if (bytes[offset] != 0xff) {
      malformed = true;
      break;
    }
    var markerPos = offset + 1;
    while (markerPos < bytes.length && bytes[markerPos] == 0xff) {
      markerPos++;
    }
    if (markerPos >= bytes.length) {
      malformed = true;
      break;
    }
    final marker = bytes[markerPos];
    if (marker == 0x00 ||
        marker == 0xd8 ||
        (marker >= 0xd0 && marker <= 0xd7)) {
      malformed = true;
      break;
    }
    if (marker == 0xd9) {
      sawEoi = true;
      offset = markerPos + 1;
      break;
    }
    if (marker == 0x01) {
      foundMetadata = true;
      (output ??= BytesBuilder(copy: false)).add(
        Uint8List.sublistView(bytes, copiedUntil, offset),
      );
      copiedUntil = markerPos + 1;
      offset = markerPos + 1;
      continue;
    }

    if (markerPos + 3 > bytes.length) {
      if (_isPotentiallyMetadataJpegMarker(marker, bytes, bytes.length)) {
        foundMetadata = true;
      }
      malformed = true;
      break;
    }
    final length = view.getUint16(markerPos + 1);
    final payloadStart = markerPos + 3;
    final segmentEnd = markerPos + 1 + length;
    if (length < 2 || segmentEnd > bytes.length) {
      if (_isPotentiallyMetadataJpegMarker(marker, bytes, payloadStart)) {
        foundMetadata = true;
      }
      malformed = true;
      break;
    }

    if (marker == 0xda) {
      sawScan = true;
      var pos = segmentEnd;
      while (pos < bytes.length) {
        if (bytes[pos] != 0xff) {
          pos++;
          continue;
        }
        var nextMarkerPos = pos + 1;
        while (nextMarkerPos < bytes.length && bytes[nextMarkerPos] == 0xff) {
          nextMarkerPos++;
        }
        if (nextMarkerPos >= bytes.length) {
          malformed = true;
          pos = bytes.length;
          break;
        }
        final nextMarker = bytes[nextMarkerPos];
        if (nextMarker == 0x00 || (nextMarker >= 0xd0 && nextMarker <= 0xd7)) {
          pos = nextMarkerPos + 1;
          continue;
        }
        break;
      }
      if (pos >= bytes.length) {
        malformed = true;
        offset = bytes.length;
        break;
      }
      offset = pos;
      continue;
    }

    final keepVerbatim =
        _isWhitelistedJpegStructuralMarker(marker) ||
        (marker == 0xe0 &&
            _matchesPrefix(bytes, payloadStart, segmentEnd, _kJfifSignature)) ||
        (marker == 0xe2 &&
            _matchesPrefix(
              bytes,
              payloadStart,
              segmentEnd,
              _kIccProfileSignature,
            )) ||
        (marker == 0xee &&
            _matchesPrefix(bytes, payloadStart, segmentEnd, _kAdobeSignature));
    if (keepVerbatim) {
      offset = segmentEnd;
      continue;
    }

    foundMetadata = true;
    if (marker == 0xe1 &&
        _matchesPrefix(bytes, payloadStart, segmentEnd, _kExifSignature)) {
      final orientation = emittedExif
          ? null
          : _parseExifOrientation(
              Uint8List.sublistView(bytes, payloadStart + 6, segmentEnd),
            );
      if (orientation != null) {
        emittedExif = true;
        final rewritten = _buildJpegExifSegment(orientation);
        if (!_bytesEqualRange(bytes, offset, segmentEnd, rewritten)) {
          (output ??= BytesBuilder(copy: false))
            ..add(Uint8List.sublistView(bytes, copiedUntil, offset))
            ..add(rewritten);
          copiedUntil = segmentEnd;
        }
        offset = segmentEnd;
        continue;
      }
    }

    (output ??= BytesBuilder(copy: false)).add(
      Uint8List.sublistView(bytes, copiedUntil, offset),
    );
    copiedUntil = segmentEnd;
    offset = segmentEnd;
  }

  if (!sawScan || !sawEoi) {
    malformed = true;
  }

  if (malformed) {
    if (!foundMetadata) return bytes;
    final reencoded = _reencodeWithoutMetadata(bytes, _ImageContainer.jpeg);
    if (reencoded != null) return reencoded;
    final fallback = (output ?? BytesBuilder(copy: false))
      ..add(Uint8List.sublistView(bytes, copiedUntil, offset));
    if (sawScan && !sawEoi) {
      fallback.add(const [0xff, 0xd9]);
    }
    return fallback.takeBytes();
  }

  if (output == null && offset == bytes.length) return bytes;
  final result = (output ?? BytesBuilder(copy: false))
    ..add(Uint8List.sublistView(bytes, copiedUntil, offset));
  return result.takeBytes();
}

Uint8List _buildPngExifChunk(int orientation) {
  final clean = _encodeOrientationExifBytes(orientation);
  final chunk = OutputBuffer(size: clean.length + 12, bigEndian: true)
    ..writeUint32(clean.length)
    ..writeBytes(const [0x65, 0x58, 0x49, 0x66]) // eXIf
    ..writeBytes(clean);
  chunk.writeUint32(getCrc32(chunk.subset(4)));
  return chunk.getBytes();
}

bool _isMetadataPngTextChunk(
  int type,
  Uint8List bytes,
  int start,
  int end,
) {
  const pngText = 0x74455874; // tEXt
  const pngZtxt = 0x7a545874; // zTXt
  const pngItxt = 0x69545874; // iTXt
  if (type != pngText && type != pngZtxt && type != pngItxt) return false;
  var nul = start;
  while (nul < end && bytes[nul] != 0) {
    nul++;
  }
  if (nul == end) return false;
  final keyword = String.fromCharCodes(bytes, start, nul);
  if (type == pngItxt && keyword == 'XML:com.adobe.xmp') return true;
  final lower = keyword.toLowerCase();
  return lower == 'raw profile type exif' ||
      lower == 'raw profile type iptc' ||
      lower == 'raw profile type xmp';
}

Uint8List _stripPngMetadata(Uint8List bytes) {
  const pngExif = 0x65584966; // eXIf
  const pngEnd = 0x49454e44; // IEND
  final view = ByteData.sublistView(bytes);
  BytesBuilder? output;
  var copiedUntil = 0;
  var offset = 8;
  var sawIend = false;
  var malformed = false;
  var foundMetadata = false;
  var hasOutputExif = false;

  while (offset + 12 <= bytes.length) {
    final length = view.getUint32(offset);
    final type = view.getUint32(offset + 4);
    final dataStart = offset + 8;
    final truncated = length > bytes.length - dataStart - 4;
    final dataEnd = truncated ? bytes.length : dataStart + length;
    final next = truncated ? bytes.length : dataEnd + 4;

    if (type == pngExif) {
      foundMetadata = true;
      if (truncated) {
        malformed = true;
        break;
      }
      final orientation = hasOutputExif
          ? null
          : _parseExifOrientation(
              Uint8List.sublistView(bytes, dataStart, dataEnd),
            );
      if (orientation != null) {
        hasOutputExif = true;
        final rewritten = _buildPngExifChunk(orientation);
        if (!_bytesEqualRange(bytes, offset, next, rewritten)) {
          (output ??= BytesBuilder(copy: false))
            ..add(Uint8List.sublistView(bytes, copiedUntil, offset))
            ..add(rewritten);
          copiedUntil = next;
        }
      } else {
        (output ??= BytesBuilder(copy: false)).add(
          Uint8List.sublistView(bytes, copiedUntil, offset),
        );
        copiedUntil = next;
      }
    } else if (_isMetadataPngTextChunk(type, bytes, dataStart, dataEnd)) {
      foundMetadata = true;
      if (truncated) {
        malformed = true;
        break;
      }
      (output ??= BytesBuilder(copy: false)).add(
        Uint8List.sublistView(bytes, copiedUntil, offset),
      );
      copiedUntil = next;
    } else {
      if (truncated) {
        malformed = true;
        break;
      }
      if (type == pngEnd) {
        if (length != 0) {
          malformed = true;
        } else {
          sawIend = true;
          offset = next;
        }
        break;
      }
    }
    offset = next;
  }

  if (!sawIend) {
    malformed = true;
  }

  if (malformed) {
    if (!foundMetadata) return bytes;
    final reencoded = _reencodeWithoutMetadata(bytes, _ImageContainer.png);
    if (reencoded != null) return reencoded;
    final fallback = (output ?? BytesBuilder(copy: false))
      ..add(Uint8List.sublistView(bytes, copiedUntil, offset));
    if (!sawIend) {
      fallback.add(_kPngIendChunk);
    }
    return fallback.takeBytes();
  }

  if (output == null && offset == bytes.length) return bytes;
  final result = (output ?? BytesBuilder(copy: false))
    ..add(Uint8List.sublistView(bytes, copiedUntil, offset));
  return result.takeBytes();
}

Uint8List _buildWebPExifChunk(int orientation) {
  final clean = _encodeOrientationExifBytes(orientation);
  final chunk =
      OutputBuffer(
          size: clean.length + 8 + (clean.length.isOdd ? 1 : 0),
        )
        ..writeBytes(const [0x45, 0x58, 0x49, 0x46]) // EXIF
        ..writeUint32(clean.length)
        ..writeBytes(clean);
  if (clean.length.isOdd) chunk.writeByte(0);
  return chunk.getBytes();
}

Uint8List _stripWebPMetadata(Uint8List bytes) {
  const webpVp8x = 0x56503858; // VP8X
  const webpExif = 0x45584946; // EXIF
  const webpXmp = 0x584d5020; // XMP
  const vp8xExifFlag = 0x08;
  const vp8xXmpFlag = 0x04;

  final view = ByteData.sublistView(bytes);
  final riffSize = view.getUint32(4, Endian.little);
  final riffEnd = 8 + riffSize;
  var malformed = riffSize < 4 || riffEnd > bytes.length;
  final scanLimit = riffSize < 4 ? bytes.length : min(bytes.length, riffEnd);

  BytesBuilder? output;
  var copiedUntil = 0;
  var offset = 12;
  var foundMetadata = false;
  var hasOutputExif = false;
  int? vp8xFlagsOutOffset;
  int? vp8xOriginalFlags;

  while (offset + 8 <= scanLimit) {
    final type = view.getUint32(offset);
    final length = view.getUint32(offset + 4, Endian.little);
    final dataStart = offset + 8;
    final paddedLength = length + (length.isOdd ? 1 : 0);
    final isExif = type == webpExif;
    final isXmp = type == webpXmp;
    if (isExif || isXmp) {
      foundMetadata = true;
    }
    if (paddedLength > scanLimit - dataStart) {
      malformed = true;
      break;
    }
    final dataEnd = dataStart + length;
    final next = dataStart + paddedLength;

    if (type == webpVp8x) {
      if (length != 10) {
        malformed = true;
        break;
      }
      vp8xFlagsOutOffset ??= (output?.length ?? 0) + (offset - copiedUntil) + 8;
      vp8xOriginalFlags ??= bytes[dataStart];
    } else if (isXmp) {
      (output ??= BytesBuilder(copy: false)).add(
        Uint8List.sublistView(bytes, copiedUntil, offset),
      );
      copiedUntil = next;
    } else if (isExif) {
      var tiffStart = dataStart;
      // Some WebP encoders include the JPEG EXIF signature before the TIFF data.
      if (length >= 6 &&
          _matchesPrefix(bytes, dataStart, dataEnd, _kExifSignature)) {
        tiffStart += 6;
      }
      final orientation = hasOutputExif
          ? null
          : _parseExifOrientation(
              Uint8List.sublistView(bytes, tiffStart, dataEnd),
            );
      if (orientation != null) {
        hasOutputExif = true;
        final rewritten = _buildWebPExifChunk(orientation);
        if (!_bytesEqualRange(bytes, offset, next, rewritten)) {
          (output ??= BytesBuilder(copy: false))
            ..add(Uint8List.sublistView(bytes, copiedUntil, offset))
            ..add(rewritten);
          copiedUntil = next;
        }
      } else {
        (output ??= BytesBuilder(copy: false)).add(
          Uint8List.sublistView(bytes, copiedUntil, offset),
        );
        copiedUntil = next;
      }
    }
    offset = next;
  }

  if (offset < scanLimit) {
    malformed = true;
  }

  Uint8List finalizeWebP() {
    final Uint8List rewritten;
    if (output == null) {
      rewritten = Uint8List.fromList(Uint8List.sublistView(bytes, 0, offset));
    } else {
      output.add(Uint8List.sublistView(bytes, copiedUntil, offset));
      rewritten = output.takeBytes();
    }
    if (vp8xFlagsOutOffset != null && vp8xFlagsOutOffset < rewritten.length) {
      final cleared =
          rewritten[vp8xFlagsOutOffset] & ~(vp8xExifFlag | vp8xXmpFlag);
      rewritten[vp8xFlagsOutOffset] =
          cleared | (hasOutputExif ? vp8xExifFlag : 0);
    }
    if (rewritten.length >= 8) {
      ByteData.sublistView(
        rewritten,
      ).setUint32(4, rewritten.length - 8, Endian.little);
    }
    return rewritten;
  }

  if (malformed) {
    if (!foundMetadata) return bytes;
    final reencoded = _reencodeWithoutMetadata(bytes, _ImageContainer.webp);
    if (reencoded != null) return reencoded;
    return finalizeWebP();
  }

  final flagsNeedUpdate =
      vp8xOriginalFlags != null &&
      ((vp8xOriginalFlags & ~(vp8xExifFlag | vp8xXmpFlag)) |
              (hasOutputExif ? vp8xExifFlag : 0)) !=
          vp8xOriginalFlags;
  if (output == null && !flagsNeedUpdate && offset == bytes.length) {
    return bytes;
  }
  return finalizeWebP();
}

Uint8List? _reencodeWithoutMetadata(
  Uint8List bytes,
  _ImageContainer container,
) {
  try {
    final image = switch (container) {
      _ImageContainer.jpeg => JpegDecoder().decode(bytes),
      _ImageContainer.png => PngDecoder().decode(bytes),
      _ImageContainer.webp => WebPDecoder().decode(bytes),
    };
    if (image == null) return null;
    image.textData = null;
    final orientation = image.exif.directories.containsKey('ifd0')
        ? image.exif.imageIfd.orientation
        : null;
    image.exif = orientation != null && orientation >= 1 && orientation <= 8
        ? _orientationExif(orientation)
        : ExifData();
    return switch (container) {
      _ImageContainer.jpeg => encodeJpg(image),
      _ImageContainer.png => Uint8List.fromList(encodePng(image)),
      _ImageContainer.webp => encodeWebP(image),
    };
  } catch (_) {
    return null;
  }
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
