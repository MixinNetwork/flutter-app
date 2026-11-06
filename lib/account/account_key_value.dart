import '../utils/extension/extension.dart';
import '../utils/hive_key_values.dart';

class AccountKeyValue extends HiveKeyValue {
  new _() : super(_hiveAccount);

  static AccountKeyValue? _instance;

  static AccountKeyValue get instance => _instance ??= AccountKeyValue._();

  static const _hiveAccount = 'account_box';
  static const _hasSyncCircle = 'has_sync_circle';
  static const _refreshStickerLastTime = 'refreshStickerLastTime';
  static const _primarySessionId = 'primarySessionId';
  static const _hasNewAlbum = 'hasNewAlbum';
  static const _keyRecentUsedEmoji = 'recentUsedEmoji';
  static const _keyEmojiSkinTones = 'emojiSkinTones';
  static const _deviceId = 'deviceId';
  static const _alreadyCleanupQuoteContent = 'alreadyCleanupQuoteContent';
  static const _safeSnapshotOffset = 'safeSnapshotOffset';

  String? get deviceId => box.get(_deviceId) as String?;

  Future<void> setDeviceId(String value) => box.put(_deviceId, value);

  bool get hasSyncCircle =>
      box.get(_hasSyncCircle, defaultValue: false) as bool;

  set hasSyncCircle(bool value) => box.put(_hasSyncCircle, value);

  int get refreshStickerLastTime =>
      box.get(_refreshStickerLastTime, defaultValue: 0) as int;

  set refreshStickerLastTime(int value) =>
      box.put(_refreshStickerLastTime, value);

  String? get primarySessionId =>
      box.get(_primarySessionId, defaultValue: null) as String?;

  set primarySessionId(String? value) => box.put(_primarySessionId, value);

  bool get hasNewAlbum => box.get(_hasNewAlbum, defaultValue: false) as bool;

  set hasNewAlbum(bool value) => box.put(_hasNewAlbum, value);

  List<String>? _recentUsedEmoji;

  List<String> get recentUsedEmoji => _recentUsedEmoji ??=
      (box.get(_keyRecentUsedEmoji, defaultValue: []) as List).cast<String>();

  Map<String, String>? _emojiSkinTones;

  Map<String, String> get emojiSkinTones =>
      _emojiSkinTones ??= Map<String, String>.from(
        box.get(_keyEmojiSkinTones, defaultValue: const <String, String>{})
            as Map,
      );

  void setEmojiSkinTone(String baseEmoji, String variant) {
    if (variant == baseEmoji) {
      if (emojiSkinTones.remove(baseEmoji) == null) return;
    } else {
      if (emojiSkinTones[baseEmoji] == variant) return;
      emojiSkinTones[baseEmoji] = variant;
    }
    box.put(_keyEmojiSkinTones, emojiSkinTones);
  }

  /// The created_at of the last snapshot that the wallet synced.
  String get safeSnapshotOffset =>
      box.get(_safeSnapshotOffset, defaultValue: '1970-01-01T00:00:00Z')
          as String;

  set safeSnapshotOffset(String value) => box.put(_safeSnapshotOffset, value);

  bool get alreadyCleanupQuoteContent =>
      box.get(_alreadyCleanupQuoteContent, defaultValue: false) as bool;

  set alreadyCleanupQuoteContent(bool value) =>
      box.put(_alreadyCleanupQuoteContent, value);

  void onEmojiUsed(String emoji) {
    if (recentUsedEmoji.firstOrNull == emoji) {
      return;
    }
    recentUsedEmoji
      ..remove(emoji)
      ..insert(0, emoji);

    while (recentUsedEmoji.length > 35) {
      recentUsedEmoji.removeLast();
    }
    box.put(_keyRecentUsedEmoji, recentUsedEmoji);
  }

  @override
  Future delete() {
    _recentUsedEmoji = null;
    _emojiSkinTones = null;
    return super.delete();
  }
}
