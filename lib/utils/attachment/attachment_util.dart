import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:dio_smart_retry/dio_smart_retry.dart';
import 'package:flutter/foundation.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:path/path.dart' as p;
import 'package:rhttp/rhttp.dart' as rhttp;

import '../../db/dao/message_dao.dart';
import '../../db/dao/transcript_message_dao.dart';
import '../../db/database.dart';
import '../../db/mixin_database.dart';
import '../../db/util/util.dart';
import '../../enum/media_status.dart';
import '../../widgets/message/send_message_dialog/attachment_extra.dart';
import '../../widgets/toast.dart';
import '../crypto_util.dart';
import '../extension/extension.dart';
import '../file.dart';
import '../image.dart';
import '../load_balancer_utils.dart';
import '../logger.dart';
import '../property/setting_property.dart';
import '../proxy.dart';
import 'download_key_value.dart';

part 'attachment_download_job.dart';

part 'attachment_upload_job.dart';

final _dio = (() {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(milliseconds: 150 * 1000),
      receiveTimeout: const Duration(milliseconds: 150 * 1000),
    ),
  );

  dio.interceptors.add(
    RetryInterceptor(
      dio: dio,
      logPrint: i,
      retryDelays: const [
        Duration(seconds: 1),
        Duration(seconds: 2),
        Duration(seconds: 3),
      ],
    ),
  );
  return dio;
})();

// isolate kill message
const _killMessage = 'kill';

abstract class _AttachmentJobBase {
  int total = 0;
  int current = 0;

  void cancel();

  void updateProgress(int current, int total) {
    this.current = current;
    this.total = total;
  }

  double get progress {
    if (total == 0) return 0;
    return min(current / total, 1);
  }
}

class _AttachmentDownloadReservation {
  bool invalidated = false;
}

class AttachmentUtilBase {
  new(this.mediaPath) : transcriptPath = p.join(mediaPath, 'Transcripts') {
    Directory(transcriptPath).create(recursive: true);
  }

  factory of(String identityNumber) {
    final mediaPath = p.join(
      mixinDocumentsDirectory.path,
      identityNumber,
      'Media',
    );
    return AttachmentUtilBase(mediaPath);
  }

  final String transcriptPath;
  final String mediaPath;

  String convertAbsolutePath({
    required String? fileName,
    String? category,
    String? conversationId,
    String? messageId,
    bool isTranscript = false,
  }) {
    if (fileName?.trim().isEmpty ?? true) return '';
    if (isTranscript) {
      if (p.isAbsolute(fileName!)) return fileName;
      return p.join(transcriptPath, fileName);
    }
    if (fileName?.startsWith(mixinDocumentsDirectory.path) == true) {
      return fileName!;
    }
    assert(conversationId != null);
    assert(category != null);
    return p.join(
      getAttachmentDirectoryPath(category!, conversationId!),
      fileName,
    );
  }

  // Migration metadata is remote input; normal local attachment reads also
  // support legacy absolute paths and must not define this write boundary.
  String convertTransferAttachmentPath({
    required String? fileName,
    required String category,
    String? conversationId,
    bool isTranscript = false,
  }) {
    final path = convertAbsolutePath(
      fileName: fileName,
      category: category,
      conversationId: conversationId,
      isTranscript: isTranscript,
    );
    if (path.isEmpty) return '';
    final root = p.normalize(p.absolute(mediaPath));
    final target = p.normalize(p.absolute(path));
    if (!p.isWithin(root, target)) return '';
    // Existing links must not redirect a contained path outside Media.
    var current = target;
    while (true) {
      if (FileSystemEntity.typeSync(current, followLinks: false) ==
          FileSystemEntityType.link) {
        return '';
      }
      if (current == root) break;
      current = p.dirname(current);
    }
    return target;
  }

  String getAttachmentDirectoryPath(String category, String conversationId) {
    assert(category.isAttachment);
    String path;
    if (category.isImage) {
      path = getImagesPath(conversationId);
    } else if (category.isVideo) {
      path = getVideosPath(conversationId);
    } else if (category.isAudio) {
      path = getAudiosPath(conversationId);
    } else {
      path = getFilesPath(conversationId);
    }
    return path;
  }

  Future<void> deleteMediaOfMessages(
    String conversationId,
    List<({String messageId, String category, String? mediaUrl})> messages,
  ) async {
    for (final message in messages) {
      final mediaUrl = message.mediaUrl;
      if (!message.category.isAttachment || (mediaUrl?.isEmpty ?? true)) {
        continue;
      }
      await _tryDelete(
        File(
          p.join(
            getAttachmentDirectoryPath(message.category, conversationId),
            p.basename(mediaUrl!),
          ),
        ),
      );
    }
  }

  Future<void> deleteMediaOfConversation(String conversationId) async {
    for (final path in [
      getImagesPath(conversationId),
      getVideosPath(conversationId),
      getAudiosPath(conversationId),
      getFilesPath(conversationId),
    ]) {
      await _tryDelete(Directory(path));
    }
  }

  // Windows refuses to delete a file that a viewer or player holds open.
  Future<void> _tryDelete(FileSystemEntity entity) async {
    try {
      if (entity.existsSync()) await entity.delete(recursive: true);
    } on FileSystemException catch (error) {
      w('failed to delete media: $error');
    }
  }

  String getImagesPath(String conversationId) =>
      p.join(mediaPath, 'Images', conversationId);

  String getVideosPath(String conversationId) =>
      p.join(mediaPath, 'Videos', conversationId);

  String getAudiosPath(String conversationId) =>
      p.join(mediaPath, 'Audios', conversationId);

  String getFilesPath(String conversationId) =>
      p.join(mediaPath, 'Files', conversationId);
}

class AttachmentUtil extends AttachmentUtilBase with ChangeNotifier {
  new(
    this._client,
    this._messageDao,
    this._transcriptMessageDao,
    this._settingProperties,
    super.mediaPath,
  ) {
    final httpClientAdapter = _dio.httpClientAdapter;
    if (httpClientAdapter is IOHttpClientAdapter) {
      httpClientAdapter.createHttpClient = () =>
          HttpClient()..badCertificateCallback = (cert, host, port) => true;
    } else {
      w('httpClientAdapter is not IOHttpClientAdapter');
    }
    Directory(transcriptPath).create(recursive: true);
  }

  final MessageDao _messageDao;
  final TranscriptMessageDao _transcriptMessageDao;
  final Client _client;
  final SettingPropertyStorage _settingProperties;

  final _attachmentJob = <String, _AttachmentJobBase>{};
  final _attachmentDownloadKeys = <String, _AttachmentDownloadReservation>{};
  String _attachmentJobKey(String messageId, String? transcriptId) =>
      transcriptId == null ? messageId : '$transcriptId|$messageId';

  String _parentIdFromAttachmentJobKey(String key) {
    final separator = key.indexOf('|');
    return separator == -1 ? key : key.substring(0, separator);
  }

  /// check if the attachment is downloaded, if not, return false, otherwise sync it and  return true
  Future<bool> checkSyncMessageMedia(
    String messageId, {
    String? transcriptId,
  }) async {
    if (transcriptId != null) {
      if (_hasAttachmentJob(messageId, transcriptId: transcriptId)) {
        return false;
      }
      final transcriptMessage = await _transcriptMessageDao
          .transcriptMessageByIds(transcriptId, messageId)
          .getSingleOrNull();
      return transcriptMessage?.mediaStatus == MediaStatus.done;
    }

    if (!_hasAttachmentJob(messageId) &&
        (await _messageDao.messageHasMediaStatus(messageId, MediaStatus.done) ||
            await _messageDao.transcriptMessageHasMediaStatus(
              messageId,
              MediaStatus.done,
            ))) {
      await syncMessageMedia(messageId);
      await _updateTranscriptMessageStatus(messageId);
      return true;
    }
    return false;
  }

  Future<void> downloadAttachment({
    required String messageId,
    String? transcriptId,
  }) async {
    final key = _attachmentJobKey(messageId, transcriptId);
    if (_attachmentDownloadKeys.containsKey(key)) return;
    final token = _AttachmentDownloadReservation();
    _attachmentDownloadKeys[key] = token;
    try {
      await _downloadAttachment(
        messageId: messageId,
        transcriptId: transcriptId,
        reservation: token,
      );
    } finally {
      if (identical(_attachmentDownloadKeys[key], token)) {
        _attachmentDownloadKeys.remove(key);
      }
    }
  }

  Future<void> _downloadAttachment({
    required String messageId,
    required _AttachmentDownloadReservation reservation,
    String? transcriptId,
  }) async {
    if (_hasAttachmentJob(messageId, transcriptId: transcriptId)) return;

    if (await checkSyncMessageMedia(messageId, transcriptId: transcriptId)) {
      return;
    }

    await _messageDao.updateMediaStatus(
      messageId,
      MediaStatus.pending,
      transcriptId: transcriptId,
    );

    AttachmentMessage? attachmentMessage;
    Message? message;
    TranscriptMessage? transcriptMessage;
    if (transcriptId == null) {
      final list = await Future.wait([
        _messageDao.findMessageByMessageId(messageId),
        _transcriptMessageDao
            .transcriptMessageByMessageId(messageId)
            .getSingleOrNull(),
      ]);
      message = list.first as Message?;
      transcriptMessage = list[1] as TranscriptMessage?;
    } else {
      transcriptMessage = await _transcriptMessageDao
          .transcriptMessageByIds(transcriptId, messageId)
          .getSingleOrNull();
    }

    if (message != null) {
      attachmentMessage = AttachmentMessage(
        message.mediaKey,
        message.mediaDigest,
        message.content ?? '',
        message.mediaMimeType ?? '',
        message.mediaSize ?? 0,
        message.name,
        message.mediaWidth,
        message.mediaHeight,
        message.thumbImage,
        int.tryParse(message.mediaDuration ?? '0'),
        message.mediaWaveform,
        null,
        null,
      );
    }

    if (transcriptMessage != null && attachmentMessage == null) {
      attachmentMessage = AttachmentMessage(
        transcriptMessage.mediaKey,
        transcriptMessage.mediaDigest,
        transcriptMessage.content ?? '',
        transcriptMessage.mediaMimeType ?? '',
        transcriptMessage.mediaSize ?? 0,
        transcriptMessage.userFullName,
        transcriptMessage.mediaWidth,
        transcriptMessage.mediaHeight,
        transcriptMessage.thumbImage,
        int.tryParse(transcriptMessage.mediaDuration ?? '0'),
        transcriptMessage.mediaWaveform,
        null,
        null,
      );
    }

    final content = message?.content ?? transcriptMessage?.content;
    final category = message?.category ?? transcriptMessage?.category;
    final conversationId = message?.conversationId;

    if (category == null || content == null) {
      await cancelProgressAttachmentJob(messageId, transcriptId: transcriptId);
      return;
    }

    String attachmentId;
    bool? shareable;

    try {
      final json = await jsonDecodeWithIsolate(content);
      final attachmentExtra = AttachmentExtra.fromJson(
        json as Map<String, dynamic>,
      );
      attachmentId = attachmentExtra.attachmentId;
      shareable = attachmentExtra.shareable;
    } catch (_) {
      attachmentId = content;
    }

    final mediaMimeType =
        attachmentMessage?.mimeType ??
        message?.mediaMimeType ??
        transcriptMessage?.mediaMimeType;
    final file = getAttachmentFile(
      category,
      conversationId,
      messageId,
      message?.name ?? transcriptMessage?.mediaName,
      mimeType: mediaMimeType,
      isTranscript: transcriptId != null || message == null,
      transcriptId: transcriptId,
    );
    final path = file.absolute.path;
    if (file.existsSync()) await file.delete();

    try {
      final response = await _client.attachmentApi.getAttachment(attachmentId);
      d('download ${response.data.viewUrl}');

      if (await isNotPending(messageId, transcriptId: transcriptId)) return;

      if (response.data.viewUrl != null) {
        String? mediaKey;
        String? mediaDigest;

        void setKeyAndDigestInvalid(String? _mediaKey, String? _mediaDigest) {
          mediaKey = _mediaKey?.trim().isEmpty ?? true ? null : _mediaKey;
          mediaDigest = _mediaDigest?.trim().isEmpty ?? true
              ? null
              : _mediaDigest;
        }

        setKeyAndDigestInvalid(
          attachmentMessage?.key as String?,
          attachmentMessage?.digest as String?,
        );

        if ((mediaKey == null || mediaDigest == null) && message != null) {
          setKeyAndDigestInvalid(message.mediaKey, message.mediaDigest);
        }

        if ((mediaKey == null || mediaDigest == null) &&
            transcriptMessage != null) {
          setKeyAndDigestInvalid(
            transcriptMessage.mediaKey,
            transcriptMessage.mediaDigest,
          );
        }

        final attachmentDownloadJob = _AttachmentDownloadJob(
          path: path,
          url: response.data.viewUrl!,
          keys: mediaKey != null
              ? await base64DecodeWithIsolate(mediaKey!)
              : null,
          digest: mediaDigest != null
              ? await base64DecodeWithIsolate(mediaDigest!)
              : null,
        );

        final currentReservation =
            _attachmentDownloadKeys[_attachmentJobKey(messageId, transcriptId)];
        if (!identical(currentReservation, reservation) ||
            reservation.invalidated) {
          return;
        }

        _setAttachmentJob(
          messageId,
          attachmentDownloadJob,
          transcriptId: transcriptId,
        );

        await attachmentDownloadJob.download(
          _settingProperties.activatedProxy,
          (count, total) => notifyListeners(),
        );

        await normalizeGifFileIfNeeded(file, mediaMimeType);
        final fileSize = await file.length();

        if (attachmentMessage != null && transcriptId == null) {
          final content = await jsonEncodeWithIsolate(
            AttachmentExtra(
              attachmentId: response.data.attachmentId,
              messageId: messageId,
              createdAt: response.data.createdAt,
              shareable: shareable,
            ).toJson(),
          );

          await _messageDao.updateMessageContent(messageId, content);
        }

        if (message != null && transcriptMessage != null) {
          final transcriptPath = convertAbsolutePath(
            category: message.category,
            fileName: file.pathBasename,
            messageId: messageId,
            isTranscript: true,
          );

          await file.copy(transcriptPath);
        }

        await _messageDao.updateMedia(
          messageId: messageId,
          path: file.path,
          mediaSize: fileSize,
          mediaStatus: MediaStatus.done,
          transcriptId: transcriptId,
        );

        await _updateMessageQuotedContent(messageId, conversationId);
        await _updateTranscriptMessageStatus(
          messageId,
          transcriptId: transcriptId,
        );
      }
    } catch (er) {
      e(er.toString());
      if (file.existsSync()) await file.delete();
      await _messageDao.updateMediaStatus(
        messageId,
        MediaStatus.canceled,
        transcriptId: transcriptId,
      );
    } finally {
      await removeAttachmentJob(messageId, transcriptId: transcriptId);
    }
  }

  Future<AttachmentResult?> uploadAttachment(
    File file,
    String messageId,
    String category, {
    String? transcriptId,
  }) async {
    assert(!_hasAttachmentJob(messageId, transcriptId: transcriptId));
    await _messageDao.updateMediaStatus(
      messageId,
      MediaStatus.pending,
      transcriptId: transcriptId,
    );

    try {
      final response = await _client.attachmentApi.postAttachment();
      if (response.data.uploadUrl == null) throw Error();
      if (transcriptId == null && await isNotPending(messageId)) return null;

      List<int>? keys;
      List<int>? iv;

      if (category.isSignal || category.isEncrypted) {
        keys = generateRandomKey(64);
        iv = generateRandomKey(16);
      }

      final attachmentUploadJob = _AttachmentUploadJob(
        path: file.absolute.path,
        url: response.data.uploadUrl!,
        keys: keys,
        iv: iv,
      );

      _setAttachmentJob(
        messageId,
        attachmentUploadJob,
        transcriptId: transcriptId,
      );

      final digest = await attachmentUploadJob.upload(
        _settingProperties.activatedProxy,
        (count, total) => notifyListeners(),
      );
      await _messageDao.updateMediaStatus(
        messageId,
        MediaStatus.done,
        transcriptId: transcriptId,
      );
      return AttachmentResult(
        response.data.attachmentId,
        category.isSignal || category.isEncrypted
            ? await base64EncodeWithIsolate(keys!)
            : null,
        category.isSignal || category.isEncrypted
            ? await base64EncodeWithIsolate(digest!)
            : null,
        response.data.createdAt,
      );
    } catch (error, s) {
      w('upload failed error: $error, $s');
      showToastFailed(
        ToastError.builder(
          (context) => context.l10n.errorUploadAttachmentFailed,
        ),
      );
      await _messageDao.updateMediaStatus(
        messageId,
        MediaStatus.canceled,
        transcriptId: transcriptId,
      );
      return null;
    } finally {
      await removeAttachmentJob(messageId, transcriptId: transcriptId);
    }
  }

  Future<bool> isNotPending(String messageId, {String? transcriptId}) async {
    if (transcriptId != null) {
      return !(await _messageDao.transcriptMessageHasMediaStatusById(
        transcriptId,
        messageId,
        MediaStatus.pending,
      ));
    }
    return await _messageDao.hasMediaStatus(
      messageId,
      MediaStatus.pending,
      true,
    );
  }

  File getAttachmentFile(
    String category,
    String? conversationId,
    String messageId,
    String? mediaName, {
    String? mimeType,
    bool isTranscript = false,
    String? transcriptId,
  }) {
    final path = isTranscript
        ? transcriptPath
        : getAttachmentDirectoryPath(category, conversationId!);
    String suffix;
    if (category.isImage) {
      if (_equalsIgnoreCase(mimeType, 'image/png')) {
        suffix = '.png';
      } else if (_equalsIgnoreCase(mimeType, 'image/gif')) {
        suffix = '.gif';
      } else if (_equalsIgnoreCase(mimeType, 'image/webp')) {
        suffix = '.webp';
      } else {
        suffix = '.jpg';
      }
    } else if (category.isVideo) {
      suffix = '.mp4';
    } else if (category.isAudio) {
      suffix = '.ogg';
    } else {
      suffix = mediaName?.fileExtension ?? '';
    }
    final name = isTranscript && transcriptId != null
        ? '$transcriptId-$messageId$suffix'
        : '$messageId$suffix';
    return File(p.join(path, name));
  }

  bool _equalsIgnoreCase(String? string1, String? string2) =>
      string1?.toLowerCase() == string2?.toLowerCase();

  static AttachmentUtil init(
    Client client,
    Database database,
    String identityNumber,
  ) {
    final documentDirectory = mixinDocumentsDirectory;
    final mediaDirectory = File(
      p.join(documentDirectory.path, identityNumber, 'Media'),
    );
    return AttachmentUtil(
      client,
      database.messageDao,
      database.transcriptMessageDao,
      database.settingProperties,
      mediaDirectory.path,
    );
  }

  bool _hasAttachmentJob(String messageId, {String? transcriptId}) =>
      _attachmentJob.containsKey(_attachmentJobKey(messageId, transcriptId));

  Iterable<String> get downloadingParentIds => {
    ..._attachmentJob.keys,
    ...DownloadKeyValue.instance.messageIds,
    ..._attachmentDownloadKeys.keys,
  }.map(_parentIdFromAttachmentJobKey).toSet();

  @override
  Future<void> deleteMediaOfMessages(
    String conversationId,
    List<({String messageId, String category, String? mediaUrl})> messages,
  ) async {
    final downloading = downloadingParentIds.toSet();
    for (final message in messages) {
      if (downloading.contains(message.messageId)) {
        await removeAttachmentJobsByParentId(message.messageId);
      }
    }
    await super.deleteMediaOfMessages(conversationId, messages);
  }

  Future<void> removeAttachmentJobsByParentId(String parentId) async {
    final keys = {
      ..._attachmentJob.keys,
      ...DownloadKeyValue.instance.messageIds,
      ..._attachmentDownloadKeys.keys,
    };
    final prefix = '$parentId|';
    for (final key in keys) {
      if (key != parentId && !key.startsWith(prefix)) continue;
      _attachmentDownloadKeys[key]?.invalidated = true;
      final separator = key.indexOf('|');
      await removeAttachmentJob(
        separator == -1 ? key : key.substring(separator + 1),
        transcriptId: separator == -1 ? null : key.substring(0, separator),
      );
    }
  }

  void _setAttachmentJob(
    String messageId,
    _AttachmentJobBase job, {
    String? transcriptId,
  }) {
    final key = _attachmentJobKey(messageId, transcriptId);
    _attachmentJob[key] = job;
    if (job is _AttachmentDownloadJob) {
      DownloadKeyValue.instance.addMessageId(key);
    }
  }

  Future<void> removeAttachmentJob(
    String messageId, {
    String? transcriptId,
  }) async {
    final key = _attachmentJobKey(messageId, transcriptId);
    await DownloadKeyValue.instance.removeMessageId(key);
    _attachmentJob[key]?.cancel();
    _attachmentJob.remove(key);
  }

  Future<bool> cancelProgressAttachmentJob(
    String messageId, {
    String? transcriptId,
  }) async {
    await _messageDao.updateMediaStatus(
      messageId,
      MediaStatus.canceled,
      transcriptId: transcriptId,
    );
    final hasJob = _hasAttachmentJob(messageId, transcriptId: transcriptId);
    final key = _attachmentJobKey(messageId, transcriptId);
    _attachmentDownloadKeys[key]?.invalidated = true;
    await removeAttachmentJob(messageId, transcriptId: transcriptId);
    if (!hasJob) {
      w('cancelProgressAttachmentJob: no job for $messageId');
      return false;
    }
    return true;
  }

  double getAttachmentProgress(String messageId, {String? transcriptId}) =>
      _attachmentJob[_attachmentJobKey(messageId, transcriptId)]?.progress ?? 0;

  Future<bool> syncMessageMedia(String messageId) async {
    Future<bool> fromMessage() async {
      if (await _messageDao.messageHasMediaStatus(
        messageId,
        MediaStatus.done,
      )) {
        final message = await _messageDao.findMessageByMessageId(messageId);
        final path = convertAbsolutePath(
          category: message!.category,
          fileName: message.mediaUrl,
          conversationId: message.conversationId,
          messageId: messageId,
        );
        final transcriptPath = convertAbsolutePath(
          category: message.category,
          fileName: message.mediaUrl,
          messageId: messageId,
          isTranscript: true,
        );

        await File(path).copy(transcriptPath);

        await _messageDao.syncMessageMedia(messageId);
        return true;
      }

      return false;
    }

    Future<bool> fromOtherTranscript() async {
      final done = _messageDao.transcriptMessageHasMediaStatus(
        messageId,
        MediaStatus.done,
      );
      final notDone = _messageDao.transcriptMessageHasMediaStatus(
        messageId,
        MediaStatus.done,
        true,
      );
      if (await done && await notDone) {
        await _messageDao.syncMessageMedia(messageId);
        return true;
      }

      return false;
    }

    final result = await Future.wait([fromMessage(), fromOtherTranscript()]);
    return result.any((result) => result);
  }

  Future _updateTranscriptMessageStatus(
    String messageId, {
    String? transcriptId,
  }) async {
    final transcriptIds = transcriptId != null
        ? [transcriptId]
        : (await _transcriptMessageDao
                  .transcriptMessageByMessageId(messageId, maxLimit)
                  .get())
              .map((e) => e.transcriptId);
    await Future.forEach<String>(transcriptIds, (transcriptId) async {
      final list = await _transcriptMessageDao
          .transcriptMessageByTranscriptId(transcriptId)
          .get();
      final attachmentList = list.where(
        (element) => element.category.isAttachment,
      );

      if (attachmentList.isEmpty) return;

      final status =
          attachmentList.every(
            (element) => element.mediaStatus == MediaStatus.done,
          )
          ? MediaStatus.done
          : MediaStatus.canceled;
      await _messageDao.updateMediaStatus(transcriptId, status);
    });
  }

  Future<void> _updateMessageQuotedContent(
    String messageId,
    String? conversationId,
  ) async {
    if (conversationId == null) {
      d('_updateMessageQuotedContent: conversationId is null');
      return;
    }
    if (await _messageDao.countMessageByQuoteId(
          conversationId,
          messageId,
          nullQuoteContentOnly: false,
        ) >
        0) {
      final messageItem = await _messageDao.findMessageItemById(
        conversationId,
        messageId,
      );
      if (messageItem != null) {
        await _messageDao.updateQuoteContentByQuoteId(
          conversationId,
          messageId,
          messageItem.toJson(),
        );
      }
    } else {
      d(
        '_updateMessageQuotedContent: no message quoted this message $conversationId $messageId',
      );
    }
  }
}

class AttachmentResult {
  new(this.attachmentId, this.keys, this.digest, this.createdAt);

  final String attachmentId;
  final String? keys;
  final String? digest;
  final String? createdAt;
}
