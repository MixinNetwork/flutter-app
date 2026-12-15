import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../db/dao/message_dao.dart';
import '../../../db/database.dart';
import '../../../utils/extension/extension.dart';
import '../../../utils/logger.dart';
import '../../provider/slide_category_provider.dart';

class SearchMessageState with Equatable {
  const new(this.items, this.loading);

  final List<SearchMessageDetailItem> items;
  final bool loading;

  bool get initializing => items.isEmpty && loading;

  @override
  List<Object?> get props => [items, loading];
}

/// The rows one search page loads. The list lays out two screens beyond the
/// viewport, so a loaded page builds all its rows in one frame; a page sized
/// to the window took 9-14ms on Linux.
const kSearchMessagePageSize = 12;

abstract class SearchMessageController
    extends ValueNotifier<SearchMessageState> {
  new({required this.database, required this.keyword, required this.limit})
    : super(const SearchMessageState([], false)) {
    _load();
    itemPositionsListener.itemPositions.addListener(_onItemPosition);
  }

  factory conversation({
    required Database database,
    required String keyword,
    required String conversationId,
    required String? userId,
    required List<String>? categories,
    required int limit,
  }) => _ConversationSearchMessageController(
    database: database,
    keyword: keyword,
    conversationId: conversationId,
    userId: userId,
    categories: categories,
    limit: limit,
  );

  factory slideCategory({
    required Database database,
    required String keyword,
    required SlideCategoryState category,
    required bool unseenConversationOnly,
    required int limit,
  }) => _SlideCategorySearchMessageController(
    database: database,
    keyword: keyword,
    category: category,
    unseenConversationOnly: unseenConversationOnly,
    limit: limit,
  );

  final ItemPositionsListener itemPositionsListener =
      ItemPositionsListener.create();

  final Database database;
  final String keyword;
  final int limit;

  var _hasMore = true;
  var _disposed = false;

  SearchMessageState get state => value;

  void _setState(SearchMessageState state) {
    if (_disposed) {
      i('search message controller: disposed, ignore');
      return;
    }
    value = state;
  }

  Future<void> _load() async {
    if (state.loading) {
      w('search message controller: loading, ignore');
      return;
    }
    if (!_hasMore) {
      return;
    }
    final lastMessageId = state.items.lastOrNull?.messageId;
    _setState(SearchMessageState(state.items, true));
    try {
      final items = await _doFuzzySearch(lastMessageId);
      if (items.length < limit) {
        d('search message controller: no more data $lastMessageId');
        _hasMore = false;
      }
      _setState(SearchMessageState([...state.items, ...items], false));
    } catch (error, stacktrace) {
      e('search message controller: load error', error, stacktrace);
      _setState(SearchMessageState(state.items, false));
      _hasMore = false;
    }
  }

  Future<List<SearchMessageDetailItem>> _doFuzzySearch(String? anchorMessageId);

  void _onItemPosition() {
    final itemPositionValue = itemPositionsListener.itemPositions.value;
    if (itemPositionValue.isEmpty) {
      return;
    }
    final lastIndex = itemPositionValue
        .map((position) => position.index)
        .reduce((a, b) => a > b ? a : b);
    if (lastIndex >= state.items.length - 4) {
      _load();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    itemPositionsListener.itemPositions.removeListener(_onItemPosition);
    super.dispose();
  }
}

class _ConversationSearchMessageController extends SearchMessageController {
  new({
    required this.conversationId,
    required super.database,
    required super.keyword,
    required super.limit,
    this.userId,
    this.categories,
  });

  final String? userId;
  final List<String>? categories;
  final String conversationId;

  @override
  Future<List<SearchMessageDetailItem>> _doFuzzySearch(
    String? anchorMessageId,
  ) {
    if (keyword.isEmpty) {
      return _loadUserMessages(anchorMessageId);
    }
    return database.fuzzySearchMessage(
      query: keyword,
      limit: limit,
      conversationIds: [conversationId],
      userId: userId,
      categories: categories,
      anchorMessageId: anchorMessageId,
    );
  }

  Future<List<SearchMessageDetailItem>> _loadUserMessages(
    String? anchorMessageId,
  ) {
    if (userId == null) {
      return Future.syncValue([]);
    }
    return database.messageDao.messageByConversationAndUser(
      userId: userId!,
      limit: limit,
      anchorMessageId: anchorMessageId,
      conversationId: conversationId,
      categories: categories,
    );
  }
}

class _SlideCategorySearchMessageController extends SearchMessageController {
  new({
    required this.category,
    required this.unseenConversationOnly,
    required super.database,
    required super.keyword,
    required super.limit,
  });

  final SlideCategoryState category;
  final bool unseenConversationOnly;

  @override
  Future<List<SearchMessageDetailItem>> _doFuzzySearch(
    String? anchorMessageId,
  ) => database.fuzzySearchMessageByCategory(
    keyword,
    category: category,
    unseenConversationOnly: unseenConversationOnly,
    limit: limit,
    anchorMessageId: anchorMessageId,
  );
}
