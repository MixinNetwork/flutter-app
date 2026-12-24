// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'circle_dao.dart';

// ignore_for_file: type=lint
mixin _$CircleDaoMixin on DatabaseAccessor<MixinDatabase> {
  Circles get circles => attachedDatabase.circles;
  CircleConversations get circleConversations =>
      attachedDatabase.circleConversations;
  Conversations get conversations => attachedDatabase.conversations;
  Users get users => attachedDatabase.users;
  Addresses get addresses => attachedDatabase.addresses;
  Apps get apps => attachedDatabase.apps;
  Assets get assets => attachedDatabase.assets;
  FloodMessages get floodMessages => attachedDatabase.floodMessages;
  Hyperlinks get hyperlinks => attachedDatabase.hyperlinks;
  Jobs get jobs => attachedDatabase.jobs;
  MessageMentions get messageMentions => attachedDatabase.messageMentions;
  Messages get messages => attachedDatabase.messages;
  MessagesHistory get messagesHistory => attachedDatabase.messagesHistory;
  Offsets get offsets => attachedDatabase.offsets;
  ParticipantSession get participantSession =>
      attachedDatabase.participantSession;
  Participants get participants => attachedDatabase.participants;
  ResendSessionMessages get resendSessionMessages =>
      attachedDatabase.resendSessionMessages;
  SentSessionSenderKeys get sentSessionSenderKeys =>
      attachedDatabase.sentSessionSenderKeys;
  Snapshots get snapshots => attachedDatabase.snapshots;
  StickerAlbums get stickerAlbums => attachedDatabase.stickerAlbums;
  StickerRelationships get stickerRelationships =>
      attachedDatabase.stickerRelationships;
  Stickers get stickers => attachedDatabase.stickers;
  TranscriptMessages get transcriptMessages =>
      attachedDatabase.transcriptMessages;
  PinMessages get pinMessages => attachedDatabase.pinMessages;
  Fiats get fiats => attachedDatabase.fiats;
  FavoriteApps get favoriteApps => attachedDatabase.favoriteApps;
  ExpiredMessages get expiredMessages => attachedDatabase.expiredMessages;
  Chains get chains => attachedDatabase.chains;
  Properties get properties => attachedDatabase.properties;
  SafeSnapshots get safeSnapshots => attachedDatabase.safeSnapshots;
  Tokens get tokens => attachedDatabase.tokens;
  InscriptionCollections get inscriptionCollections =>
      attachedDatabase.inscriptionCollections;
  InscriptionItems get inscriptionItems => attachedDatabase.inscriptionItems;
  TokensExtra get tokensExtra => attachedDatabase.tokensExtra;
  FtsPendingMutations get ftsPendingMutations =>
      attachedDatabase.ftsPendingMutations;
  ClearChatOperations get clearChatOperations =>
      attachedDatabase.clearChatOperations;
  Selectable<ConversationCircleItem> allCircles() {
    return customSelect(
      'SELECT ci.circle_id, ci.name, ci.created_at, ci.ordered_at, COUNT(c.conversation_id) AS count, IFNULL(SUM(CASE WHEN IFNULL(c.unseen_message_count, 0) > 0 THEN 1 ELSE 0 END), 0) AS unseen_conversation_count, IFNULL(SUM(CASE WHEN(CASE WHEN c.category = \'GROUP\' THEN c.mute_until ELSE owner.mute_until END)>=(strftime(\'%s\', \'now\') * 1000)AND IFNULL(c.unseen_message_count, 0) > 0 THEN 1 ELSE 0 END), 0) AS unseen_muted_conversation_count FROM circles AS ci LEFT JOIN circle_conversations AS cc ON ci.circle_id = cc.circle_id LEFT JOIN conversations AS c ON c.conversation_id = cc.conversation_id LEFT JOIN users AS owner ON owner.user_id = c.owner_id GROUP BY ci.circle_id ORDER BY ci.ordered_at ASC, ci.created_at ASC',
      variables: [],
      readsFrom: {
        this.circles,
        this.conversations,
        this.users,
        this.circleConversations,
      },
    ).map(
      (QueryRow row) => ConversationCircleItem(
        circleId: row.read<String>('circle_id'),
        name: row.read<String>('name'),
        createdAt: Circles.$convertercreatedAt.fromSql(
          row.read<int>('created_at'),
        ),
        orderedAt: NullAwareTypeConverter.wrapFromSql(
          Circles.$converterorderedAt,
          row.readNullable<int>('ordered_at'),
        ),
        count: row.read<int>('count'),
        unseenConversationCount: row.read<int>('unseen_conversation_count'),
        unseenMutedConversationCount: row.read<int>(
          'unseen_muted_conversation_count',
        ),
      ),
    );
  }

  Selectable<ConversationCircleManagerItem> circleByConversationId(
    String? conversationId,
  ) {
    return customSelect(
      'SELECT ci.circle_id, ci.name, COUNT(c.conversation_id) AS count FROM circles AS ci LEFT JOIN circle_conversations AS cc ON ci.circle_id = cc.circle_id LEFT JOIN conversations AS c ON c.conversation_id = cc.conversation_id WHERE ci.circle_id IN (SELECT cir.circle_id FROM circles AS cir LEFT JOIN circle_conversations AS ccr ON cir.circle_id = ccr.circle_id WHERE ccr.conversation_id = ?1) GROUP BY ci.circle_id ORDER BY ci.ordered_at ASC, ci.created_at ASC',
      variables: [Variable<String>(conversationId)],
      readsFrom: {this.circles, this.conversations, this.circleConversations},
    ).map(
      (QueryRow row) => ConversationCircleManagerItem(
        circleId: row.read<String>('circle_id'),
        name: row.read<String>('name'),
        count: row.read<int>('count'),
      ),
    );
  }

  Selectable<ConversationCircleManagerItem> otherCircleByConversationId(
    String? conversationId,
  ) {
    return customSelect(
      'SELECT ci.circle_id, ci.name, COUNT(c.conversation_id) AS count FROM circles AS ci LEFT JOIN circle_conversations AS cc ON ci.circle_id = cc.circle_id LEFT JOIN conversations AS c ON c.conversation_id = cc.conversation_id WHERE ci.circle_id NOT IN (SELECT cir.circle_id FROM circles AS cir LEFT JOIN circle_conversations AS ccr ON cir.circle_id = ccr.circle_id WHERE ccr.conversation_id = ?1) GROUP BY ci.circle_id ORDER BY ci.ordered_at ASC, ci.created_at ASC',
      variables: [Variable<String>(conversationId)],
      readsFrom: {this.circles, this.conversations, this.circleConversations},
    ).map(
      (QueryRow row) => ConversationCircleManagerItem(
        circleId: row.read<String>('circle_id'),
        name: row.read<String>('name'),
        count: row.read<int>('count'),
      ),
    );
  }

  CircleDaoManager get managers => CircleDaoManager(this);
}

class CircleDaoManager {
  final _$CircleDaoMixin _db;
  CircleDaoManager(this._db);
  $CirclesTableManager get circles =>
      $CirclesTableManager(_db.attachedDatabase, _db.circles);
  $CircleConversationsTableManager get circleConversations =>
      $CircleConversationsTableManager(
        _db.attachedDatabase,
        _db.circleConversations,
      );
  $ConversationsTableManager get conversations =>
      $ConversationsTableManager(_db.attachedDatabase, _db.conversations);
  $UsersTableManager get users =>
      $UsersTableManager(_db.attachedDatabase, _db.users);
  $AddressesTableManager get addresses =>
      $AddressesTableManager(_db.attachedDatabase, _db.addresses);
  $AppsTableManager get apps =>
      $AppsTableManager(_db.attachedDatabase, _db.apps);
  $AssetsTableManager get assets =>
      $AssetsTableManager(_db.attachedDatabase, _db.assets);
  $FloodMessagesTableManager get floodMessages =>
      $FloodMessagesTableManager(_db.attachedDatabase, _db.floodMessages);
  $HyperlinksTableManager get hyperlinks =>
      $HyperlinksTableManager(_db.attachedDatabase, _db.hyperlinks);
  $JobsTableManager get jobs =>
      $JobsTableManager(_db.attachedDatabase, _db.jobs);
  $MessageMentionsTableManager get messageMentions =>
      $MessageMentionsTableManager(_db.attachedDatabase, _db.messageMentions);
  $MessagesTableManager get messages =>
      $MessagesTableManager(_db.attachedDatabase, _db.messages);
  $MessagesHistoryTableManager get messagesHistory =>
      $MessagesHistoryTableManager(_db.attachedDatabase, _db.messagesHistory);
  $OffsetsTableManager get offsets =>
      $OffsetsTableManager(_db.attachedDatabase, _db.offsets);
  $ParticipantSessionTableManager get participantSession =>
      $ParticipantSessionTableManager(
        _db.attachedDatabase,
        _db.participantSession,
      );
  $ParticipantsTableManager get participants =>
      $ParticipantsTableManager(_db.attachedDatabase, _db.participants);
  $ResendSessionMessagesTableManager get resendSessionMessages =>
      $ResendSessionMessagesTableManager(
        _db.attachedDatabase,
        _db.resendSessionMessages,
      );
  $SentSessionSenderKeysTableManager get sentSessionSenderKeys =>
      $SentSessionSenderKeysTableManager(
        _db.attachedDatabase,
        _db.sentSessionSenderKeys,
      );
  $SnapshotsTableManager get snapshots =>
      $SnapshotsTableManager(_db.attachedDatabase, _db.snapshots);
  $StickerAlbumsTableManager get stickerAlbums =>
      $StickerAlbumsTableManager(_db.attachedDatabase, _db.stickerAlbums);
  $StickerRelationshipsTableManager get stickerRelationships =>
      $StickerRelationshipsTableManager(
        _db.attachedDatabase,
        _db.stickerRelationships,
      );
  $StickersTableManager get stickers =>
      $StickersTableManager(_db.attachedDatabase, _db.stickers);
  $TranscriptMessagesTableManager get transcriptMessages =>
      $TranscriptMessagesTableManager(
        _db.attachedDatabase,
        _db.transcriptMessages,
      );
  $PinMessagesTableManager get pinMessages =>
      $PinMessagesTableManager(_db.attachedDatabase, _db.pinMessages);
  $FiatsTableManager get fiats =>
      $FiatsTableManager(_db.attachedDatabase, _db.fiats);
  $FavoriteAppsTableManager get favoriteApps =>
      $FavoriteAppsTableManager(_db.attachedDatabase, _db.favoriteApps);
  $ExpiredMessagesTableManager get expiredMessages =>
      $ExpiredMessagesTableManager(_db.attachedDatabase, _db.expiredMessages);
  $ChainsTableManager get chains =>
      $ChainsTableManager(_db.attachedDatabase, _db.chains);
  $PropertiesTableManager get properties =>
      $PropertiesTableManager(_db.attachedDatabase, _db.properties);
  $SafeSnapshotsTableManager get safeSnapshots =>
      $SafeSnapshotsTableManager(_db.attachedDatabase, _db.safeSnapshots);
  $TokensTableManager get tokens =>
      $TokensTableManager(_db.attachedDatabase, _db.tokens);
  $InscriptionCollectionsTableManager get inscriptionCollections =>
      $InscriptionCollectionsTableManager(
        _db.attachedDatabase,
        _db.inscriptionCollections,
      );
  $InscriptionItemsTableManager get inscriptionItems =>
      $InscriptionItemsTableManager(_db.attachedDatabase, _db.inscriptionItems);
  $TokensExtraTableManager get tokensExtra =>
      $TokensExtraTableManager(_db.attachedDatabase, _db.tokensExtra);
  $FtsPendingMutationsTableManager get ftsPendingMutations =>
      $FtsPendingMutationsTableManager(
        _db.attachedDatabase,
        _db.ftsPendingMutations,
      );
  $ClearChatOperationsTableManager get clearChatOperations =>
      $ClearChatOperationsTableManager(
        _db.attachedDatabase,
        _db.clearChatOperations,
      );
}

class ConversationCircleItem {
  final String circleId;
  final String name;
  final DateTime createdAt;
  final DateTime? orderedAt;
  final int count;
  final int unseenConversationCount;
  final int unseenMutedConversationCount;
  ConversationCircleItem({
    required this.circleId,
    required this.name,
    required this.createdAt,
    this.orderedAt,
    required this.count,
    required this.unseenConversationCount,
    required this.unseenMutedConversationCount,
  });
  @override
  int get hashCode => Object.hash(
    circleId,
    name,
    createdAt,
    orderedAt,
    count,
    unseenConversationCount,
    unseenMutedConversationCount,
  );
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ConversationCircleItem &&
          other.circleId == this.circleId &&
          other.name == this.name &&
          other.createdAt == this.createdAt &&
          other.orderedAt == this.orderedAt &&
          other.count == this.count &&
          other.unseenConversationCount == this.unseenConversationCount &&
          other.unseenMutedConversationCount ==
              this.unseenMutedConversationCount);
  @override
  String toString() {
    return (StringBuffer('ConversationCircleItem(')
          ..write('circleId: $circleId, ')
          ..write('name: $name, ')
          ..write('createdAt: $createdAt, ')
          ..write('orderedAt: $orderedAt, ')
          ..write('count: $count, ')
          ..write('unseenConversationCount: $unseenConversationCount, ')
          ..write('unseenMutedConversationCount: $unseenMutedConversationCount')
          ..write(')'))
        .toString();
  }
}

class ConversationCircleManagerItem {
  final String circleId;
  final String name;
  final int count;
  ConversationCircleManagerItem({
    required this.circleId,
    required this.name,
    required this.count,
  });
  @override
  int get hashCode => Object.hash(circleId, name, count);
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ConversationCircleManagerItem &&
          other.circleId == this.circleId &&
          other.name == this.name &&
          other.count == this.count);
  @override
  String toString() {
    return (StringBuffer('ConversationCircleManagerItem(')
          ..write('circleId: $circleId, ')
          ..write('name: $name, ')
          ..write('count: $count')
          ..write(')'))
        .toString();
  }
}
