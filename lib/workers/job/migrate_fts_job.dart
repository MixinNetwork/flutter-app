import 'package:mixin_logger/mixin_logger.dart';

import '../../constants/constants.dart';
import '../../db/dao/message_dao.dart';
import '../../db/dao/transcript_message_dao.dart';
import '../../db/extension/job.dart';
import '../../db/fts_database.dart';
import '../../db/mixin_database.dart';
import '../../utils/extension/extension.dart';
import '../job_queue.dart';

/// The `MigrateFtsJob` class is responsible for migrating the old `messages_fts`
/// table from the `mixinDatabase` to a new `fts.db` file.
///
/// The fist job is created by [MixinDatabase.migration].
///
class MigrateFtsJob extends JobQueue<Job, List<Job>> {
  new({required super.database})
    : messageDao = database.messageDao,
      ftsDatabase = database.ftsDatabase,
      transcriptMessageDao = database.transcriptMessageDao;

  final MessageDao messageDao;
  final FtsDatabase ftsDatabase;
  final TranscriptMessageDao transcriptMessageDao;

  @override
  Future<List<Job>> fetchJobs() async {
    final jobs = await database.jobDao.migrateFtsJobs().get();
    if (jobs.isEmpty || jobs.length == 1) {
      return jobs;
    }
    if (jobs.length != 1) {
      e(
        'MigrateFtsJob: ${jobs.length} jobs found, only first job will be executed',
      );
    }
    final first = jobs.first;

    final invalidJobs = jobs.skip(1).map((e) => e.jobId).toList();
    await database.jobDao.deleteJobs(invalidJobs);

    return [first];
  }

  @override
  Future<void> insertJob(Job job) async {
    assert(false, 'MigrateFtsJob should not insert job');
  }

  @override
  String get name => 'MigrateFtsJob';

  @override
  Future<void> run(List<Job> jobs) async {
    final Job job;

    // ensure there is only one job
    if (jobs.length > 1) {
      e(
        'MigrateFtsJob: ${jobs.length} jobs found, only latest job will be executed',
      );
      job = jobs.reduce(
        (value, element) =>
            value.createdAt.isAfter(element.createdAt) ? value : element,
      );
      // delete invalid jobs
      final invalidJobs = jobs
          .where((e) => e.jobId != job.jobId)
          .map((e) => e.jobId)
          .toList();
      await database.jobDao.deleteJobs(invalidJobs);
    } else if (jobs.length == 1) {
      job = jobs.first;
    } else {
      e('MigrateFtsJob: running no job found');
      return;
    }

    i('$name startMigrate anchor: ${job.blazeMessage}');

    final stopwatch = Stopwatch()..start();
    var lastMessageRowId = job.blazeMessage == null
        ? null
        : int.tryParse(job.blazeMessage!);
    while (true) {
      final batchResult = await database
          .transaction<
            ({bool hasActiveClear, int? nextRowId, List<Message> messages})
          >(() async {
            final activeClears = await messageDao
                .getActiveClearConversationIds();
            final messages = await messageDao.getMessages(
              lastMessageRowId,
              1000,
            );
            if (messages.isEmpty) {
              return (
                hasActiveClear: false,
                nextRowId: null,
                messages: const <Message>[],
              );
            }
            final eligible = messages
                .where((e) => !activeClears.contains(e.$2.conversationId))
                .map((e) => e.$2)
                .toList();
            return (
              hasActiveClear:
                  activeClears.isNotEmpty && eligible.length < messages.length,
              nextRowId: messages.last.$1,
              messages: eligible,
            );
          });
      if (batchResult.nextRowId == null) {
        d('migrateFtsDatabase done');
        await database.jobDao.deleteJobByAction(kMigrateFts);
        break;
      }
      if (batchResult.hasActiveClear) {
        // Defer cursor advance while a clear operation overlaps this batch.
        await Future<void>.delayed(const Duration(seconds: 1));
        continue;
      }
      final messages = batchResult.messages;
      try {
        lastMessageRowId = batchResult.nextRowId;

        // migration skip the messages already in ftsDatabase.
        final messagesToMigrate = (await Future.wait(
          messages.map((message) async {
            final exist = await ftsDatabase
                .checkMessageMetaExists(message.messageId)
                .getSingle();
            return exist ? null : message;
          }),
        )).nonNulls;

        final transcriptMessageFtsContent = <String, String>{};
        for (final message in messagesToMigrate) {
          if (!message.category.isTranscript) {
            continue;
          }
          final transcripts = await transcriptMessageDao
              .transcriptMessageByTranscriptId(message.messageId)
              .get();
          if (transcripts.isEmpty) {
            e('transcriptMessageByMessageId empty ${message.messageId}');
            continue;
          }
          final content = await transcriptMessageDao
              .generateTranscriptMessageFts5Content(transcripts);
          transcriptMessageFtsContent[message.messageId] = content;
        }

        // insert fts
        final messageMeta = <int, Message>{};
        for (final message in messagesToMigrate) {
          final rowId = await ftsDatabase.insertFtsOnly(
            message,
            transcriptMessageFtsContent[message.messageId],
          );
          if (rowId != null) {
            messageMeta[rowId] = message;
          }
        }

        // insert metas
        await ftsDatabase.batch((batch) {
          batch.insertAll(ftsDatabase.messagesMetas, [
            for (final MapEntry<int, Message> entry in messageMeta.entries)
              MessagesMeta(
                docId: entry.key,
                messageId: entry.value.messageId,
                conversationId: entry.value.conversationId,
                category: entry.value.category,
                userId: entry.value.userId,
                createdAt: entry.value.createdAt,
              ),
          ]);
        });

        await database.jobDao.transaction(() async {
          await database.jobDao.deleteJobByAction(kMigrateFts);
          await database.jobDao.insert(createMigrationFtsJob(lastMessageRowId));
        });

        i(
          'migrateFtsDatabase(${messages.length}) elapsed: ${stopwatch.elapsed} lastMessageRowId: $lastMessageRowId',
        );
        stopwatch.reset();
      } catch (error, stacktrace) {
        e('migrateFtsDatabase error $error $stacktrace');
        // delay 1s to avoid too much CPU usage.
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  @override
  bool isValid(List<Job> jobs) => jobs.isNotEmpty;
}
