@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate' show RemoteError;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cross_file/cross_file.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/account/send_message_helper.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/encrypt_category.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/attachment/attachment_util.dart';
import 'package:flutter_app/utils/load_balancer_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:isolate/isolate.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart'
    show ConversationCategory, ConversationStatus;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SendMessageHelper sender;
  late _CapturingAttachmentUtil attachments;
  late Database database;
  late List<Job> queuedJobs;
  late int preparationFailures;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp();
    database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    addTearDown(() async {
      await database.dispose();
      await directory.delete(recursive: true);
    });
    await database.mixinDatabase
        .into(database.mixinDatabase.users)
        .insert(
          const User(userId: 'sender', identityNumber: '1', fullName: 'Sender'),
        );
    await database.mixinDatabase
        .into(database.mixinDatabase.conversations)
        .insert(
          Conversation(
            conversationId: 'conversation',
            ownerId: 'sender',
            category: ConversationCategory.contact,
            createdAt: DateTime.utc(2026),
            status: ConversationStatus.success,
          ),
        );
    attachments = _CapturingAttachmentUtil(directory);
    queuedJobs = [];
    preparationFailures = 0;
    sender = SendMessageHelper(
      database,
      attachments,
      queuedJobs.add,
      onImagePreparationFailed: () => preparationFailures++,
    );
  });

  test('a send job does not wait for a long write in fts.db', () async {
    final gate = Completer<void>();
    final started = Completer<void>();
    final longWrite = database.ftsDatabase.transaction(() async {
      started.complete();
      await gate.future;
    });
    await started.future;

    await sender
        .sendTextMessage(
          'conversation',
          'sender',
          EncryptCategory.plain,
          'hello',
        )
        .timeout(const Duration(seconds: 5));
    expect(queuedJobs, hasLength(1));

    gate.complete();
    await longWrite;
    await pumpEventQueue();
    final page = await database.ftsDatabase.fuzzySearchPage(
      query: 'hello',
      limit: 1,
      conversationIds: const [],
    );
    expect(page.rows, hasLength(1));
  });

  test(
    'uncompressed JPEG upload keeps orientation and pixels without GPS',
    () async {
      final input = img.encodeJpg(_imageWithGps());
      expect(img.decodeJpgExif(input)!.gpsIfd.data, isNotEmpty);

      await sender.sendImageMessage(
        conversationId: 'conversation',
        senderId: 'sender',
        category: MessageCategory.plainImage,
        bytes: input,
      );

      final output = attachments.uploaded!;
      final exif = img.decodeJpgExif(output)!;
      expect(exif.imageIfd.sub.containsKey('gps'), isFalse);
      expect(exif.imageIfd.orientation, 6);
      expect(exif.imageIfd.data.keys, [0x0112]);
      expect(
        img.decodeJpg(output)!.getBytes(),
        img.decodeJpg(input)!.getBytes(),
      );

      attachments.uploaded = null;
      await sender.sendImageMessage(
        conversationId: 'conversation',
        senderId: 'sender',
        category: MessageCategory.plainImage,
        file: XFile.fromData(input, name: 'photo.jpg', mimeType: 'image/jpeg'),
        attachmentResult: AttachmentResult('old', null, null, null),
      );

      expect(attachments.uploaded, output);
    },
  );

  for (final (name, encode, readExif) in [
    ('PNG', _encodePngWithExif, _readPngExif),
    ('WebP', img.encodeWebP, (Uint8List bytes) => img.decodeWebP(bytes)!.exif),
  ]) {
    test(
      'uncompressed $name upload keeps orientation and pixels without GPS',
      () async {
        final input = encode(_imageWithGps());
        expect(readExif(input).gpsIfd.data, isNotEmpty);

        await sender.sendImageMessage(
          conversationId: 'conversation',
          senderId: 'sender',
          category: MessageCategory.plainImage,
          bytes: input,
        );

        final output = attachments.uploaded!;
        final exif = readExif(output);
        expect(exif.imageIfd.sub.containsKey('gps'), isFalse);
        expect(exif.imageIfd.orientation, 6);
        expect(exif.imageIfd.data.keys, [0x0112]);
        expect(
          img.decodeImage(output)!.getBytes(),
          img.decodeImage(input)!.getBytes(),
        );
      },
    );
  }

  test('unrecoverable WebP metadata aborts the send before upload', () async {
    final base = img.encodeWebP(_imageWithGps());
    // Truncate the trailing EXIF chunk so metadata cannot be safely stripped
    // while the leading VP8X and VP8L chunks remain readable to the descriptor.
    final input = Uint8List.fromList(base.sublist(0, base.length - 4));
    final previous = loadBalancer;
    final worker = await LoadBalancer.create(1, IsolateRunner.spawn);
    loadBalancer = worker;
    addTearDown(() async {
      loadBalancer = previous;
      await worker.close();
    });

    await expectLater(
      sender.sendImageMessage(
        conversationId: 'conversation',
        senderId: 'sender',
        category: MessageCategory.plainImage,
        bytes: input,
      ),
      throwsA(
        isA<RemoteError>().having(
          (error) => error.toString(),
          'message',
          'Exception: compress failed',
        ),
      ),
    );

    expect(preparationFailures, 1);
    expect(attachments.uploaded, isNull);
    expect(attachments.directory.listSync(), isEmpty);
    expect(
      await database.mixinDatabase
          .select(database.mixinDatabase.messages)
          .get(),
      isEmpty,
    );
    expect(queuedJobs, isEmpty);
  });

  test('uncompressed PNG without EXIF uploads the original bytes', () async {
    final input = img.encodePng(img.Image(width: 2, height: 1));

    await sender.sendImageMessage(
      conversationId: 'conversation',
      senderId: 'sender',
      category: MessageCategory.plainImage,
      bytes: input,
    );

    expect(attachments.uploaded, input);
  });

  test('uncompressed image metadata stripping runs via loadBalancer', () async {
    final previous = loadBalancer;
    final recording = _RecordingLoadBalancer();
    loadBalancer = recording;
    addTearDown(() => loadBalancer = previous);

    final input = img.encodeJpg(_imageWithGps());
    await sender.sendImageMessage(
      conversationId: 'conversation',
      senderId: 'sender',
      category: MessageCategory.plainImage,
      bytes: input,
    );

    expect(recording.imageStripCalls, 1);
  });
}

img.Image _imageWithGps() {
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

Uint8List _encodePngWithExif(img.Image image) {
  final png = img.encodePng(image);
  final exif = img.OutputBuffer();
  image.exif.write(exif);
  final chunk = img.OutputBuffer(bigEndian: true)
    ..writeUint32(exif.length)
    ..writeBytes('eXIf'.codeUnits)
    ..writeBytes(exif.getBytes());
  chunk.writeUint32(getCrc32(chunk.subset(4)));
  return Uint8List.fromList([
    ...png.take(33), // PNG signature and IHDR.
    ...chunk.getBytes(),
    ...png.skip(33),
  ]);
}

img.ExifData _readPngExif(Uint8List bytes) {
  final length = ByteData.sublistView(bytes).getUint32(33);
  expect(String.fromCharCodes(bytes.sublist(37, 41)), 'eXIf');
  final end = 41 + length;
  expect(
    ByteData.sublistView(bytes).getUint32(end),
    getCrc32(bytes.sublist(37, end)),
  );
  return img.ExifData.fromInputBuffer(img.InputBuffer(bytes.sublist(41, end)));
}

class _CapturingAttachmentUtil extends Fake implements AttachmentUtil {
  new(this.directory);

  final Directory directory;
  Uint8List? uploaded;

  @override
  File getAttachmentFile(
    String category,
    String? conversationId,
    String messageId,
    String? mediaName, {
    String? mimeType,
    bool isTranscript = false,
    String? transcriptId,
  }) => File('${directory.path}/$messageId');

  @override
  Future<bool> isNotPending(String messageId, {String? transcriptId}) async =>
      false;

  @override
  Future<AttachmentResult> uploadAttachment(
    File file,
    String messageId,
    String category, {
    String? transcriptId,
  }) async {
    uploaded = await file.readAsBytes();
    return AttachmentResult('new', null, null, null);
  }
}

class _RecordingLoadBalancer extends Fake implements LoadBalancer {
  int imageStripCalls = 0;

  @override
  Future<R> run<R, P>(
    FutureOr<R> Function(P argument) function,
    P argument, {
    Duration? timeout,
    FutureOr<R> Function()? onTimeout,
    int load = 100,
  }) async {
    if (argument is Uint8List) {
      imageStripCalls++;
    }
    return await function(argument);
  }
}
