import 'package:equatable/equatable.dart';

class MiniNotificationMessage with Equatable {
  new({
    required this.conversationId,
    required this.messageId,
    required this.type,
    this.senderId,
    this.createdAt,
  });

  final String conversationId;
  final String messageId;
  final String? senderId;
  final DateTime? createdAt;
  final String type;

  @override
  List<Object?> get props => [
    conversationId,
    messageId,
    senderId,
    createdAt,
    type,
  ];
}

class MiniSticker with Equatable {
  new({this.stickerId, this.albumId});

  final String? stickerId;
  final String? albumId;

  @override
  List<Object?> get props => [stickerId, albumId];
}

class MiniTranscriptMessage with Equatable {
  new({required this.transcriptId, this.messageId});

  final String transcriptId;
  final String? messageId;

  @override
  List<Object?> get props => [transcriptId, messageId];
}
