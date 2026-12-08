import 'package:drift/drift.dart';

import '../mixin_database.dart';

part 'resend_session_message_dao.g.dart';

@DriftAccessor()
class ResendSessionMessageDao extends DatabaseAccessor<MixinDatabase>
    with _$ResendSessionMessageDaoMixin {
  new(super.db);

  Future<int> insert(ResendSessionMessage resendSessionMessage) =>
      into(db.resendSessionMessages)
          .insertOnConflictUpdate(resendSessionMessage);

  Future<int> deleteResendSessionMessage(
    String messageId,
    String userId,
    String sessionId,
  ) =>
      (delete(db.resendSessionMessages)..where(
            (tbl) =>
                tbl.messageId.equals(messageId) &
                tbl.userId.equals(userId) &
                tbl.sessionId.equals(sessionId),
          ))
          .go();

  Future<ResendSessionMessage?> findResendMessage(
    String userId,
    String sessionId,
    String messageId,
  ) =>
      (select(db.resendSessionMessages)..where(
            (tbl) =>
                tbl.userId.equals(userId) &
                tbl.sessionId.equals(sessionId) &
                tbl.messageId.equals(messageId),
          ))
          .getSingleOrNull();
}
