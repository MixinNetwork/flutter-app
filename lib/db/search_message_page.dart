import 'dao/message_dao.dart';

/// Logical key used to page search results deterministically across databases.
class SearchCursorKey implements Comparable<SearchCursorKey> {
  const new({required this.createdAtMillis, required this.messageId});

  final int createdAtMillis;
  final String messageId;

  /// Descending order by `(created_at DESC, message_id DESC)`.
  @override
  int compareTo(SearchCursorKey other) {
    final timeCmp = other.createdAtMillis.compareTo(createdAtMillis);
    if (timeCmp != 0) return timeCmp;
    return other.messageId.compareTo(messageId);
  }
}

/// Opaque cursor storing per-source logical keys.
class SearchCursor {
  const new({this.oldKey, this.newKey, this.logicalKey});

  final SearchCursorKey? oldKey;
  final SearchCursorKey? newKey;
  final SearchCursorKey? logicalKey;
}

class SearchMessagePage {
  const new({required this.items, required this.hasMore, this.nextCursor});

  static const empty = SearchMessagePage(items: [], hasMore: false);

  final List<SearchMessageDetailItem> items;
  final bool hasMore;
  final SearchCursor? nextCursor;
}

class FtsSearchCandidate {
  const new({
    required this.messageId,
    required this.createdAtMillis,
    required this.isFromNew,
  });

  final String messageId;
  final int createdAtMillis;
  final bool isFromNew;

  SearchCursorKey get key =>
      SearchCursorKey(createdAtMillis: createdAtMillis, messageId: messageId);
}

class FtsSearchPage {
  const new({
    required this.rows,
    required this.exhausted,
    required this.lastKey,
  });

  final List<FtsSearchCandidate> rows;
  final bool exhausted;
  final SearchCursorKey? lastKey;
}
