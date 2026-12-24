import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Future<List<String>> _schema(MixinDatabase db) => db
    .customSelect(
      "SELECT type || ' ' || name || ' ' || IFNULL(sql, '') AS s "
      "FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name",
    )
    .map((row) => row.read<String>('s'))
    .get();

const _fullQuoteIndex =
    'CREATE INDEX index_messages_conversation_id_quote_message_id '
    'ON messages (conversation_id, quote_message_id)';

void main() {
  // Version 30 is main with tokens_extra; 31 to 33 add what is undone here.
  const downToV30 = [
    'DROP TRIGGER trigger_messages_delete_clear_chat_cutoff',
    'DROP TRIGGER trigger_messages_insert_fts_pending',
    'DROP TABLE clear_chat_operations',
    'DROP TABLE fts_pending_mutations',
    'DROP INDEX index_messages_conversation_id_quote_message_id',
    _fullQuoteIndex,
  ];

  for (final (version, more) in [
    (29, ['DROP TABLE tokens_extra']),
    (30, <String>[]),
  ]) {
    test('upgrade from v$version keeps the messages and gives the schema of '
        'a new database', () async {
      final dir = Directory.systemTemp.createTempSync('upgrade_v$version');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File(p.join(dir.path, 'mixin.db'));

      final before = MixinDatabase(NativeDatabase(file));
      await before.customStatement(
        'INSERT INTO messages (message_id, conversation_id, user_id, '
        'category, content, status, created_at) '
        "VALUES ('m1', 'c1', 'u1', 'PLAIN_TEXT', 'hello', 'READ', 1)",
      );
      for (final sql in [
        ...downToV30,
        ...more,
        'PRAGMA user_version = $version',
      ]) {
        await before.customStatement(sql);
      }
      await before.close();

      final after = MixinDatabase(NativeDatabase(file));
      addTearDown(after.close);
      final fresh = MixinDatabase(NativeDatabase.memory());
      addTearDown(fresh.close);

      expect(await _schema(after), await _schema(fresh));
      final message = await after.messageDao.findMessageByMessageId('m1');
      expect(message?.content, 'hello');
    });
  }
}
