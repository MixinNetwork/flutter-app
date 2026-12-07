import 'package:drift/drift.dart';

import '../signal_database.dart';

part 'signed_pre_key_dao.g.dart';

@DriftAccessor()
class SignedPreKeyDao extends DatabaseAccessor<SignalDatabase>
    with _$SignedPreKeyDaoMixin {
  new(super.db);

  Future<SignedPrekey?> getSignedPreKey(int signedPreKeyId) => (select(
    db.signedPrekeys,
  )..where((tbl) => tbl.prekeyId.equals(signedPreKeyId))).getSingleOrNull();

  Future<List<SignedPrekey>> getSignedPreKeyList() =>
      select(db.signedPrekeys).get();

  Future<int> deleteByPreKeyId(int signedPreKeyId) => (delete(
    db.signedPrekeys,
  )..where((tbl) => tbl.prekeyId.equals(signedPreKeyId))).go();

  Future insert(SignedPrekeysCompanion signedPreKey) =>
      into(db.signedPrekeys)
          .insert(signedPreKey, mode: InsertMode.insertOrReplace);
}
