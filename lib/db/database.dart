import 'dart:async';
import 'dart:io';

import '../constants/constants.dart';
import '../ui/provider/slide_category_provider.dart';
import '../utils/extension/extension.dart';
import '../utils/logger.dart';
import '../utils/property/setting_property.dart';
import 'dao/app_dao.dart';
import 'dao/asset_dao.dart';
import 'dao/chain_dao.dart';
import 'dao/circle_conversation_dao.dart';
import 'dao/circle_dao.dart';
import 'dao/conversation_dao.dart';
import 'dao/expired_message_dao.dart';
import 'dao/favorite_app_dao.dart';
import 'dao/fiat_dao.dart';
import 'dao/flood_message_dao.dart';
import 'dao/inscription_collection_dao.dart';
import 'dao/inscription_item_dao.dart';
import 'dao/job_dao.dart';
import 'dao/message_dao.dart';
import 'dao/message_history_dao.dart';
import 'dao/message_mention_dao.dart';
import 'dao/offset_dao.dart';
import 'dao/participant_dao.dart';
import 'dao/participant_session_dao.dart';
import 'dao/pin_message_dao.dart';
import 'dao/resend_session_message_dao.dart';
import 'dao/safe_snapshot_dao.dart';
import 'dao/snapshot_dao.dart';
import 'dao/sticker_album_dao.dart';
import 'dao/sticker_dao.dart';
import 'dao/sticker_relationship_dao.dart';
import 'dao/token_dao.dart';
import 'dao/transcript_message_dao.dart';
import 'dao/user_dao.dart';
import 'database_space_reclaimer.dart';
import 'fts_database.dart';
import 'fts_mutation_owner.dart';
import 'mixin_database.dart';
import 'search_message_page.dart';

class Database {
  new(
    this.mixinDatabase,
    this.ftsDatabase, {
    FtsMutationOwner? ftsMutationOwner,
  }) : ftsMutationOwner =
           ftsMutationOwner ??
           FtsMutationOwner(
             mixinDatabase: mixinDatabase,
             ftsDatabase: ftsDatabase,
           ) {
    settingProperties = SettingPropertyStorage(mixinDatabase.propertyDao);
  }

  final MixinDatabase mixinDatabase;

  final FtsDatabase ftsDatabase;

  final FtsMutationOwner ftsMutationOwner;

  AppDao get appDao => mixinDatabase.appDao;

  AssetDao get assetDao => mixinDatabase.assetDao;

  ChainDao get chainDao => mixinDatabase.chainDao;

  TokenDao get tokenDao => mixinDatabase.tokenDao;

  MessageDao get messageDao => mixinDatabase.messageDao;

  MessageHistoryDao get messageHistoryDao => mixinDatabase.messageHistoryDao;

  MessageMentionDao get messageMentionDao => mixinDatabase.messageMentionDao;

  ConversationDao get conversationDao => mixinDatabase.conversationDao;

  CircleDao get circleDao => mixinDatabase.circleDao;

  CircleConversationDao get circleConversationDao =>
      mixinDatabase.circleConversationDao;

  FloodMessageDao get floodMessageDao => mixinDatabase.floodMessageDao;

  JobDao get jobDao => mixinDatabase.jobDao;

  OffsetDao get offsetDao => mixinDatabase.offsetDao;

  ParticipantDao get participantDao => mixinDatabase.participantDao;

  ParticipantSessionDao get participantSessionDao =>
      mixinDatabase.participantSessionDao;

  ResendSessionMessageDao get resendSessionMessageDao =>
      mixinDatabase.resendSessionMessageDao;

  SnapshotDao get snapshotDao => mixinDatabase.snapshotDao;

  SafeSnapshotDao get safeSnapshotDao => mixinDatabase.safeSnapshotDao;

  StickerDao get stickerDao => mixinDatabase.stickerDao;

  StickerAlbumDao get stickerAlbumDao => mixinDatabase.stickerAlbumDao;

  StickerRelationshipDao get stickerRelationshipDao =>
      mixinDatabase.stickerRelationshipDao;

  UserDao get userDao => mixinDatabase.userDao;

  TranscriptMessageDao get transcriptMessageDao =>
      mixinDatabase.transcriptMessageDao;

  PinMessageDao get pinMessageDao => mixinDatabase.pinMessageDao;

  FiatDao get fiatDao => mixinDatabase.fiatDao;

  FavoriteAppDao get favoriteAppDao => mixinDatabase.favoriteAppDao;

  ExpiredMessageDao get expiredMessageDao => mixinDatabase.expiredMessageDao;

  InscriptionCollectionDao get inscriptionCollectionDao =>
      mixinDatabase.inscriptionCollectionDao;

  InscriptionItemDao get inscriptionItemDao => mixinDatabase.inscriptionItemDao;

  late final SettingPropertyStorage settingProperties;

  Future<void> dispose() async {
    await mixinDatabase.close();
    await ftsDatabase.close();
    // dispose stream, https://github.com/simolus3/moor/issues/290
  }

  Future<T> transaction<T>(Future<T> Function() action) =>
      mixinDatabase.transaction<T>(action);

  Future<bool> needsCompress() => DatabaseSpaceReclaimer.needsCompress(
    mixinDatabase: mixinDatabase,
    ftsDatabase: ftsDatabase,
  );

  Future<ReclaimSpaceResult> reclaimSpace({
    required File dbFile,
    required File ftsDbFile,
    Directory? tempDir,
    FreeBytesProvider freeBytesProvider =
        DatabaseSpaceReclaimer.defaultFreeBytes,
    int maxCheckpointRetries = 5,
    Duration retryDelay = const Duration(milliseconds: 200),
    void Function(int attempt, int busy)? onCheckpointAttempt,
    void Function()? onVacuum,
  }) => DatabaseSpaceReclaimer.reclaim(
    mixinDatabase: mixinDatabase,
    ftsDatabase: ftsDatabase,
    dbFile: dbFile,
    ftsDbFile: ftsDbFile,
    tempDir: tempDir,
    freeBytesProvider: freeBytesProvider,
    maxCheckpointRetries: maxCheckpointRetries,
    retryDelay: retryDelay,
    onCheckpointAttempt: onCheckpointAttempt,
    onVacuum: onVacuum,
  );

  Future<void> recallMessage(
    String conversationId,
    String messageId, {
    required String actorUserId,
    required String currentUserId,
  }) async {
    await messageMentionDao.deleteMessageMention(
      MessageMention(messageId: messageId, conversationId: conversationId),
    );
    await transaction(() async {
      // If the app quits before the delete below, the next start does it.
      await ftsMutationOwner.enqueueDeletes([messageId]);
      await messageDao.recallMessage(
        conversationId,
        messageId,
        actorUserId: actorUserId,
        currentUserId: currentUserId,
      );
    });
    // A separate reader can handle the DAO events before the commit.
    messageDao.notifyRecalled(conversationId, messageId);
    final quoteMessage = await messageDao.findMessageItemById(
      conversationId,
      messageId,
    );
    if (quoteMessage != null) {
      await messageDao.updateQuoteContentByQuoteId(
        conversationId,
        messageId,
        quoteMessage.toJson(),
      );
    }
    await ftsMutationOwner.deleteMessageId(messageId);
  }

  /// [conversationIds] empty to search all conversations.
  Future<SearchMessagePage> fuzzySearchMessage({
    required String query,
    required int limit,
    List<String> conversationIds = const [],
    String? userId,
    List<String>? categories,
    SearchCursor? cursor,
  }) async {
    var currentCursor = cursor?.logicalKey;
    var exhausted = false;

    final result = <SearchMessageDetailItem>[];
    final seen = <String>{};
    final missingIds = <String>{};

    while (result.length < limit && !exhausted) {
      final page = await ftsDatabase.fuzzySearchPage(
        query: query,
        limit: limit,
        conversationIds: conversationIds,
        userId: userId,
        categories: categories,
        cursor: currentCursor,
      );

      if (page.rows.isEmpty) {
        exhausted = true;
        break;
      }

      final candidateIds = page.rows.map((c) => c.messageId).toSet().toList();
      final messages = await mixinDatabase.messageDao
          .searchMessageByIds(candidateIds)
          .get();
      final messageById = {for (final m in messages) m.messageId: m};

      var consumedAll = true;
      var nextCursor = currentCursor;

      for (var i = 0; i < page.rows.length; i++) {
        final candidate = page.rows[i];
        nextCursor = candidate.key;

        if (!seen.add(candidate.messageId)) continue;

        final message = messageById[candidate.messageId];
        if (message != null) {
          result.add(message);
        } else {
          missingIds.add(candidate.messageId);
        }

        if (result.length == limit) {
          if (i + 1 < page.rows.length) {
            consumedAll = false;
          }
          break;
        }
      }

      currentCursor = nextCursor;
      exhausted = consumedAll && page.exhausted;
    }

    // A message can also be missing because its sender is not synced yet.
    for (final ids in missingIds.slices(kDbDeleteLimit)) {
      final existing = await messageDao.miniMessageByIds(ids).get();
      final staleIds = ids.toSet().difference({
        for (final message in existing) message.messageId,
      });
      if (staleIds.isEmpty) continue;
      e('fuzzySearchMessage: ${staleIds.length} messages not found');
      // Not awaited: a clear holds the write lock of fts.db for seconds. It can
      // fail when the database closes, and the next search finds them again.
      ftsMutationOwner.deleteStale(staleIds).ignore();
    }

    final hasMore = !exhausted;
    return SearchMessagePage(
      items: result,
      hasMore: hasMore,
      nextCursor: hasMore ? SearchCursor(logicalKey: currentCursor) : null,
    );
  }

  Future<SearchMessagePage> fuzzySearchMessageByCategory(
    String keyword, {
    required int limit,
    required SlideCategoryState category,
    bool unseenConversationOnly = false,
    SearchCursor? cursor,
  }) async {
    Future<List<String>> getConversationIds() =>
        conversationDao.conversationIdsByCategory(
          category.type,
          unseenOnly: unseenConversationOnly,
        );

    switch (category.type) {
      case SlideCategoryType.chats:
        if (!unseenConversationOnly) {
          return await fuzzySearchMessage(
            query: keyword,
            limit: limit,
            cursor: cursor,
          );
        }
        final conversationIds = await getConversationIds();
        if (conversationIds.isEmpty) {
          i(
            'fuzzySearchMessageByCategory $category $unseenConversationOnly no conversationIds',
          );
          return SearchMessagePage.empty;
        }
        return await fuzzySearchMessage(
          query: keyword,
          limit: limit,
          cursor: cursor,
          conversationIds: conversationIds,
        );
      case SlideCategoryType.groups:
      case SlideCategoryType.bots:
      case SlideCategoryType.strangers:
      case SlideCategoryType.contacts:
        final conversationIds = await getConversationIds();
        if (conversationIds.isEmpty) {
          i(
            'fuzzySearchMessageByCategory $category $unseenConversationOnly no conversationIds',
          );
          return SearchMessagePage.empty;
        }
        return await fuzzySearchMessage(
          query: keyword,
          limit: limit,
          cursor: cursor,
          conversationIds: conversationIds,
        );
      case SlideCategoryType.circle:
        final circleId = category.id!;
        final conversationIds = await conversationDao.conversationIdsByCircleId(
          circleId,
          unseenOnly: unseenConversationOnly,
        );
        if (conversationIds.isEmpty) {
          i(
            'fuzzySearchMessageByCategory $category $unseenConversationOnly no conversationIds',
          );
          return SearchMessagePage.empty;
        }
        return await fuzzySearchMessage(
          query: keyword,
          limit: limit,
          cursor: cursor,
          conversationIds: conversationIds,
        );
      case SlideCategoryType.setting:
      case SlideCategoryType.wallet:
        assert(false, 'should not search setting');
        return SearchMessagePage.empty;
    }
  }
}
