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
class MigrateFtsJob extends JobQueue<Job, List<Job>> {
  new({required super.database});

  MessageDao get messageDao => database.messageDao;

  TranscriptMessageDao get transcriptMessageDao =>
      database.transcriptMessageDao;

  FtsDatabase get ftsDatabase => database.ftsDatabase;

  @override
  Future<List<Job>> fetchJobs() =>
      database.jobDao.jobByAction(kMigrateFts).get();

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
        await Future<void>.delayed(const Duration(seconds: 1));
        continue;
      }
      final messages = batchResult.messages;
      try {
        lastMessageRowId = batchResult.nextRowId;

        final currentActiveClears = await messageDao
            .getActiveClearConversationIds();
        final transcriptMessageFtsContent = <String, String>{};
        for (final message in messages) {
          if (currentActiveClears.contains(message.conversationId)) {
            continue;
          }
          final stillExists = await messageDao.findMessageIdByMessageId(
            message.messageId,
          );
          if (stillExists == null) continue;
          if (message.category.isTranscript) {
            final transcripts = await transcriptMessageDao
                .transcriptMessageByTranscriptId(message.messageId)
                .get();
            if (transcripts.isEmpty) {
              e('transcriptMessageByMessageId empty ${message.messageId}');
              continue;
            }
            transcriptMessageFtsContent[message.messageId] =
                await transcriptMessageDao.generateTranscriptMessageFts5Content(
                  transcripts,
                );
          }
          await ftsDatabase.insertFts(
            message,
            transcriptMessageFtsContent[message.messageId],
          );
        }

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
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  @override
  bool isValid(List<Job> jobs) => jobs.isNotEmpty;
}
