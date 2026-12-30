@TestOn('linux || mac-os')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app/crypto/signal/signal_database.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory signalDir;

  setUpAll(() {
    signalDir = Directory.systemTemp.createTempSync('signal-database-test-');
    mixinDocumentsDirectory = signalDir;
  });

  tearDownAll(() async {
    await SignalDatabase.get.close();
    if (signalDir.existsSync()) {
      await signalDir.delete(recursive: true);
    }
  });

  test(
    'clear deletes all rows across all 6 tables on file-backed db',
    () async {
      final db = SignalDatabase.get;

      await db
          .into(db.senderKeys)
          .insert(
            SenderKeysCompanion.insert(
              groupId: 'group-1',
              senderId: 'sender-1',
              record: Uint8List.fromList([1]),
            ),
          );
      await db
          .into(db.identities)
          .insert(
            IdentitiesCompanion.insert(
              address: '-1',
              publicKey: Uint8List.fromList([1]),
              timestamp: 1,
            ),
          );
      await db
          .into(db.prekeys)
          .insert(
            PrekeysCompanion.insert(
              prekeyId: 1,
              record: Uint8List.fromList([1]),
            ),
          );
      await db
          .into(db.signedPrekeys)
          .insert(
            SignedPrekeysCompanion.insert(
              prekeyId: 1,
              record: Uint8List.fromList([1]),
              timestamp: 1,
            ),
          );
      await db
          .into(db.sessions)
          .insert(
            SessionsCompanion.insert(
              address: 'addr-1',
              device: 1,
              record: Uint8List.fromList([1]),
              timestamp: 1,
            ),
          );
      await db
          .into(db.ratchetSenderKeys)
          .insert(
            RatchetSenderKeysCompanion.insert(
              groupId: 'group-1',
              senderId: 'sender-1',
              status: 'requesting',
              createdAt: '1',
            ),
          );

      await db.clear();

      for (final table in db.allTables) {
        expect(
          await db.select(table).get(),
          isEmpty,
          reason: table.actualTableName,
        );
      }
    },
  );
}
