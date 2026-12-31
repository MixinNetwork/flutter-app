const systemUser = '00000000-0000-0000-0000-000000000000';

const scp =
    'PROFILE:READ PROFILE:WRITE PHONE:READ CONTACTS:READ CONTACTS:WRITE MESSAGES:READ MESSAGES:WRITE ASSETS:READ ASSETS:ENTRIES:READ SNAPSHOTS:READ COLLECTIBLES:READ CIRCLES:READ CIRCLES:WRITE STICKERS:READ STICKERS:WRITE';
const scpFull = 'FULL';

const kAcknowledgeMessageReceipt = 'ACKNOWLEDGE_MESSAGE_RECEIPT';
const kAcknowledgeMessageReceipts = 'ACKNOWLEDGE_MESSAGE_RECEIPTS';
const kDeviceTransfer = 'DEVICE_TRANSFER';
const kSendingMessage = 'SENDING_MESSAGE';
const kRecallMessage = 'RECALL_MESSAGE';
const kPinMessage = 'PIN_MESSAGE';
const kResendMessages = 'RESEND_MESSAGES';
const kCreateMessage = 'CREATE_MESSAGE';
const kCreateCall = 'CREATE_CALL';
const kCreateKraken = 'CREATE_KRAKEN';
const kListPendingMessage = 'LIST_PENDING_MESSAGES';
const kResendKey = 'RESEND_KEY';
const kNoKey = 'NO_KEY';
const kErrorAction = 'ERROR';
const kConsumeSessionSignalKeys = 'CONSUME_SESSION_SIGNAL_KEYS';
const kCreateSignalKeyMessages = 'CREATE_SIGNAL_KEY_MESSAGES';
const kCountSignalKeys = 'COUNT_SIGNAL_KEYS';
const kSyncSignalKeys = 'SYNC_SIGNAL_KEYS';

// Only from local.
const kUpdateAsset = 'LOCAL_UPDATE_ASSET';
const kUpdateSticker = 'LOCAL_UPDATE_STICKER';
const kMigrateFts = 'LOCAL_MIGRATE_FTS';
const kCleanupQuoteContent = 'LOCAL_CLEANUP_QUOTE_CONTENT';
const kUpdateToken = 'LOCAL_UPDATE_TOKEN';
const kSyncInscriptionMessage = 'LOCAL_SYNC_INSCRIPTION_MESSAGE';

const kTeamMixinUserId = '773e5e77-4107-45c2-b648-8fc722ed77f5';

const mixinScheme = 'mixin';
const mixinHost = 'mixin.one';

enum MixinSchemeHost {
  codes,
  pay,
  users,
  transfer,
  device,
  send,
  address,
  withdrawal,
  apps,
  snapshots,
  conversations,
  multisigs,
  swap,
  markets,
  membership,
  trade,
  info,
}

const int hour1 = 1000 * 60 * 60;
const int hours24 = hour1 * 24;

const statusOffset = 'messages_status_offset';

const kMarkLimit = 999;
const kDbDeleteLimit = 1000;
const kMaxGroupParticipants = 1024;

const kMaxTextLength = 64 * 1024;
const kDefaultTextInputLimit = 200;

const mixinDisappearingMessageHelpUrl =
    'https://support.mixin.one/en/article/how-to-enable-disappearing-messages-2nzaz8/';

const giphyApiKey = String.fromEnvironment('MIXIN_GIPHY_KEY');

const kRecaptchaKey = String.fromEnvironment('MIXIN_RECAPTCHA_KEY');
const hCaptchaKey = String.fromEnvironment('MIXIN_HCAPTCHA_KEY');

const kDbFileName = 'mixin';
