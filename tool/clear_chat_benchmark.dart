// Standalone latency benchmark for clear-chat batch sizes.
// Run with: dart run tool/clear_chat_benchmark.dart
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const int _totalMessages = 500000;
const List<int> _batchSizes = [5000, 2500, 1000];
const int _runsPerBatch = 3;

double _percentile(List<double> sorted, double pct) {
  if (sorted.isEmpty) return 0;
  final idx = ((sorted.length - 1) * pct).ceil().clamp(0, sorted.length - 1);
  return sorted[idx];
}

void _writerMain((String, int, int, SendPort, SendPort, SendPort) args) {
  final (mainPath, batchSize, run, initSend, readySend, resultSend) = args;
  final cmdPort = ReceivePort();
  initSend.send(cmdPort.sendPort);
  final db = sqlite3.open(mainPath)
    ..execute('PRAGMA journal_mode = WAL;')
    ..execute('PRAGMA synchronous = NORMAL;')
    ..execute('PRAGMA busy_timeout = 5000;');
  final stmt = db.prepare(
    'INSERT INTO messages (message_id, conversation_id, content, created_at) '
    'VALUES (?, ?, ?, ?)',
  );
  var stopped = false;
  final latenciesMs = <double>[];
  var seq = 0;

  void schedule() {
    Timer(const Duration(milliseconds: 20), () {
      if (stopped) {
        stmt.close();
        db.close();
        cmdPort.close();
        resultSend.send(latenciesMs);
        return;
      }
      final sw = Stopwatch()..start();
      stmt.execute([
        'incoming-$batchSize-$run-${seq++}',
        'conv-other',
        'incoming payload $seq',
        DateTime.now().millisecondsSinceEpoch,
      ]);
      sw.stop();
      latenciesMs.add(sw.elapsedMicroseconds / 1000.0);
      schedule();
    });
  }

  cmdPort.listen((msg) {
    if (msg == 'stop') stopped = true;
  });
  readySend.send(true);
  schedule();
}

Future<List<double>> _runOnce(
  String templateMain,
  String templateFts,
  int batchSize,
  int run,
) async {
  final tempDir = await Directory.systemTemp.createTemp('clear_bench_500k_');
  try {
    final mainPath = p.join(tempDir.path, 'mixin.db');
    final ftsPath = p.join(tempDir.path, 'fts.db');
    await File(templateMain).copy(mainPath);
    await File(templateFts).copy(ftsPath);

    final mainDb = sqlite3.open(mainPath)
      ..execute('PRAGMA journal_mode = WAL;')
      ..execute('PRAGMA synchronous = NORMAL;')
      ..execute('PRAGMA busy_timeout = 5000;');
    final ftsDb = sqlite3.open(ftsPath)
      ..execute('PRAGMA journal_mode = WAL;')
      ..execute('PRAGMA synchronous = NORMAL;')
      ..execute('PRAGMA busy_timeout = 5000;');

    final readyPort = ReceivePort();
    final resultPort = ReceivePort();
    final initPort = ReceivePort();
    final readySend = readyPort.sendPort;
    final resultSend = resultPort.sendPort;
    final initSendPort = initPort.sendPort;

    await Isolate.spawn(_writerMain, (
      mainPath,
      batchSize,
      run,
      initSendPort,
      readySend,
      resultSend,
    ));

    final writerCmd = await initPort.first as SendPort;
    await readyPort.first;

    final bounds = mainDb
        .select(
          'SELECT MIN(rowid) AS min_id, MAX(rowid) AS max_id '
          "FROM messages WHERE conversation_id = 'conv-clear'",
        )
        .first;
    final cutoff = bounds['max_id'] as int;
    var nextRowid = bounds['min_id'] as int;

    while (true) {
      mainDb.execute('BEGIN IMMEDIATE');
      final rows = mainDb.select(
        'SELECT rowid, message_id FROM messages '
        "WHERE conversation_id = 'conv-clear' "
        'AND rowid >= ? AND rowid < ? ORDER BY rowid ASC LIMIT ?',
        [nextRowid, cutoff, batchSize],
      );
      if (rows.isEmpty) {
        mainDb.execute('COMMIT');
        break;
      }
      final ids = [for (final r in rows) r['message_id'] as String];
      final lastRowid = rows.last['rowid'] as int;
      final placeholders = List.filled(ids.length, '?').join(',');
      mainDb
        ..execute(
          'DELETE FROM messages WHERE message_id IN ($placeholders)',
          ids,
        )
        ..execute('COMMIT');
      nextRowid = lastRowid + 1;

      ftsDb
        ..execute('BEGIN IMMEDIATE')
        ..execute(
          'DELETE FROM messages_fts WHERE rowid IN ( '
          'SELECT doc_id FROM messages_metas WHERE message_id IN ($placeholders)'
          ' )',
          ids,
        )
        ..execute(
          'DELETE FROM messages_metas WHERE message_id IN ($placeholders)',
          ids,
        )
        ..execute('COMMIT');
    }

    mainDb.execute('BEGIN IMMEDIATE');
    final finalRows = mainDb.select(
      'SELECT message_id FROM messages '
      "WHERE conversation_id = 'conv-clear' AND rowid = ?",
      [cutoff],
    );
    if (finalRows.isNotEmpty) {
      final id = finalRows.first['message_id'] as String;
      mainDb
        ..execute('DELETE FROM messages WHERE message_id = ?', [id])
        ..execute('COMMIT');
      ftsDb
        ..execute('BEGIN IMMEDIATE')
        ..execute(
          'DELETE FROM messages_fts WHERE rowid IN ( '
          'SELECT doc_id FROM messages_metas WHERE message_id = ?)',
          [id],
        )
        ..execute('DELETE FROM messages_metas WHERE message_id = ?', [id])
        ..execute('COMMIT');
    } else {
      mainDb.execute('COMMIT');
    }

    writerCmd.send('stop');
    final latencies = (await resultPort.first as List).cast<double>();

    readyPort.close();
    resultPort.close();
    initPort.close();
    mainDb.close();
    ftsDb.close();
    return latencies;
  } finally {
    await tempDir.delete(recursive: true);
  }
}

void main() async {
  final templateDir = await Directory.systemTemp.createTemp(
    'clear_bench_seed_',
  );
  try {
    final templateMain = p.join(templateDir.path, 'mixin.db');
    final templateFts = p.join(templateDir.path, 'fts.db');
    stdout.writeln('Seeding $_totalMessages messages into template WAL DBs...');
    final mainDb = sqlite3.open(templateMain)
      ..execute('PRAGMA journal_mode = WAL;')
      ..execute('PRAGMA synchronous = NORMAL;')
      ..execute('''
CREATE TABLE messages (
  message_id TEXT PRIMARY KEY,
  conversation_id TEXT NOT NULL,
  content TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX idx_messages_conv ON messages(conversation_id, created_at DESC);
''');
    final ftsDb = sqlite3.open(templateFts)
      ..execute('PRAGMA journal_mode = WAL;')
      ..execute('PRAGMA synchronous = NORMAL;')
      ..execute('''
CREATE VIRTUAL TABLE messages_fts USING FTS5(content, content='', contentless_delete=1);
CREATE TABLE messages_metas (
  doc_id INTEGER PRIMARY KEY,
  message_id TEXT NOT NULL UNIQUE,
  conversation_id TEXT NOT NULL
);
''');

    final mStmt = mainDb.prepare(
      'INSERT INTO messages (message_id, conversation_id, content, created_at) '
      'VALUES (?, ?, ?, ?)',
    );
    final metaStmt = ftsDb.prepare(
      'INSERT INTO messages_metas (doc_id, message_id, conversation_id) '
      'VALUES (?, ?, ?)',
    );
    final ftsStmt = ftsDb.prepare(
      'INSERT INTO messages_fts (rowid, content) VALUES (?, ?)',
    );

    const chunk = 25000;
    for (var start = 0; start < _totalMessages; start += chunk) {
      final end = (start + chunk).clamp(0, _totalMessages);
      mainDb.execute('BEGIN');
      ftsDb.execute('BEGIN');
      for (var i = start; i < end; i++) {
        final id = 'm-$i';
        final content = 'message payload $i hello benchmark world';
        mStmt.execute([id, 'conv-clear', content, i]);
        metaStmt.execute([i + 1, id, 'conv-clear']);
        ftsStmt.execute([i + 1, content]);
      }
      mainDb.execute('COMMIT');
      ftsDb.execute('COMMIT');
    }
    mStmt.close();
    metaStmt.close();
    ftsStmt.close();
    mainDb.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    ftsDb.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    mainDb.close();
    ftsDb.close();
    stdout.writeln('Seed complete.');

    for (final batchSize in _batchSizes) {
      final allLatencies = <double>[];
      for (var run = 1; run <= _runsPerBatch; run++) {
        final runLat = await _runOnce(
          templateMain,
          templateFts,
          batchSize,
          run,
        );
        allLatencies.addAll(runLat);
        final s = [...runLat]..sort();
        stdout.writeln(
          'batch=$batchSize run=$run n=${s.length} '
          'median=${_percentile(s, 0.5).toStringAsFixed(2)}ms '
          'range=${s.first.toStringAsFixed(2)}-${s.last.toStringAsFixed(2)}ms '
          'p95=${_percentile(s, 0.95).toStringAsFixed(2)}ms',
        );
      }
      allLatencies.sort();
      stdout.writeln(
        'batch=$batchSize AGGREGATE (3 runs, n=${allLatencies.length}) '
        'median=${_percentile(allLatencies, 0.5).toStringAsFixed(2)}ms '
        'range=${allLatencies.first.toStringAsFixed(2)}-${allLatencies.last.toStringAsFixed(2)}ms '
        'p95=${_percentile(allLatencies, 0.95).toStringAsFixed(2)}ms',
      );
    }
  } finally {
    await templateDir.delete(recursive: true);
  }
}
