import 'dao/message_dao.dart';

/// Logical key used to page search results deterministically.
class SearchCursorKey {
  const new({required this.createdAtMillis, required this.messageId});

  final int createdAtMillis;
  final String messageId;
}

/// Opaque cursor storing the logical key for the next search page.
class SearchCursor {
  const new({this.logicalKey});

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
  const new({required this.messageId, required this.createdAtMillis});

  final String messageId;
  final int createdAtMillis;

  SearchCursorKey get key =>
      SearchCursorKey(createdAtMillis: createdAtMillis, messageId: messageId);
}

class FtsSearchPage {
  const new({required this.rows, required this.exhausted});

  final List<FtsSearchCandidate> rows;
  final bool exhausted;
}
