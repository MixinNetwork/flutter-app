import 'package:json_annotation/json_annotation.dart';

part 'blaze_message_param_session.g.dart';

@JsonSerializable()
class BlazeMessageParamSession {
  new({required this.userId, required this.sessionId});

  factory fromJson(Map<String, dynamic> json) =>
      _$BlazeMessageParamSessionFromJson(json);

  @JsonKey(name: 'user_id')
  String userId;
  @JsonKey(name: 'session_id')
  String sessionId;

  Map<String, dynamic> toJson() => _$BlazeMessageParamSessionToJson(this);
}

@JsonSerializable()
class BlazeMessageParamOffset {
  new({required this.offset});

  factory fromJson(Map<String, dynamic> json) =>
      _$BlazeMessageParamOffsetFromJson(json);

  @JsonKey(name: 'offset')
  String? offset;

  Map<String, dynamic> toJson() => _$BlazeMessageParamOffsetToJson(this);
}
