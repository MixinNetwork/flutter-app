import 'dart:convert';

import 'package:json_annotation/json_annotation.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' show HexEncoder;
import 'package:uuid/uuid.dart';

part 'blaze_signal_key_message.g.dart';

@JsonSerializable()
class BlazeSignalKeyMessage {
  new(this.messageId, this.recipientId, this.dataBase64, this.sessionId);

  factory fromJson(Map<String, dynamic> json) =>
      _$BlazeSignalKeyMessageFromJson(json);

  @JsonKey(name: 'message_id')
  final String messageId;
  @JsonKey(name: 'recipient_id')
  final String recipientId;
  @JsonKey(name: 'data_base64')
  final String dataBase64;
  @JsonKey(name: 'session_id')
  final String? sessionId;

  Map<String, dynamic> toJson() => _$BlazeSignalKeyMessageToJson(this);
}

BlazeSignalKeyMessage createBlazeSignalKeyMessage(
  String recipientId,
  String data, {
  String? sessionId,
}) => BlazeSignalKeyMessage(
  const Uuid().v4(),
  recipientId,
  base64.decode(data).base64RawUrlEncode(),
  sessionId,
);
