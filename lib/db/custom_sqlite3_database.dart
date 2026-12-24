import 'dart:ffi';
import 'dart:isolate';

import 'package:mixin_logger/mixin_logger.dart';
import 'package:sqlite3/sqlite3.dart';

class DatabaseProfiler extends Database {
  new(this.database, {this.logStatements = true, this.explain = false});

  final Database database;
  final bool logStatements;
  final bool explain;

  @override
  set userVersion(int value) => database.userVersion = value;

  @override
  int get userVersion => database.userVersion;

  @override
  ({int current, int highwater}) status(
    StatusParameter option, {
    bool reset = false,
  }) => database.status(option, reset: reset);

  @override
  void releaseMemory() => database.releaseMemory();

  @override
  Stream<double> backup(Database toDatabase, {int nPage = 5}) =>
      database.backup(toDatabase, nPage: nPage);

  @override
  void createAggregateFunction<V>({
    required String functionName,
    required AggregateFunction<V> function,
    AllowedArgumentCount argumentCount = const AllowedArgumentCount.any(),
    bool deterministic = false,
    bool directOnly = true,
    bool subtype = false,
  }) {
    database.createAggregateFunction(
      functionName: functionName,
      function: function,
      argumentCount: argumentCount,
      deterministic: deterministic,
      directOnly: directOnly,
      subtype: subtype,
    );
  }

  @override
  void createCollation({
    required String name,
    required CollatingFunction function,
  }) {
    database.createCollation(name: name, function: function);
  }

  @override
  void createFunction({
    required String functionName,
    required ScalarFunction function,
    AllowedArgumentCount argumentCount = const AllowedArgumentCount.any(),
    bool deterministic = false,
    bool directOnly = true,
    bool subtype = false,
  }) {
    database.createFunction(
      functionName: functionName,
      function: function,
      argumentCount: argumentCount,
      deterministic: deterministic,
      directOnly: directOnly,
      subtype: subtype,
    );
  }

  @override
  void dispose() => database.close();

  @override
  void close() => database.close();

  @override
  void execute(String sql, [List<Object?> parameters = const []]) =>
      logWrapper(() => database.execute(sql, parameters), sql, parameters);

  @override
  // ignore: deprecated_member_use
  int getUpdatedRows() => database.getUpdatedRows();

  @override
  Pointer<void> get handle => database.handle;

  @override
  int get lastInsertRowId => database.lastInsertRowId;

  @override
  PreparedStatement prepare(
    String sql, {
    bool persistent = false,
    bool vtab = true,
    bool checkNoTail = false,
  }) => _PreparedStatementWrapper(
    database.prepare(
      sql,
      persistent: persistent,
      vtab: vtab,
      checkNoTail: checkNoTail,
    ),
    logWrapper,
  );

  @override
  List<PreparedStatement> prepareMultiple(
    String sql, {
    bool persistent = false,
    bool vtab = true,
  }) => database.prepareMultiple(sql, persistent: persistent, vtab: vtab);

  @override
  ResultSet select(String sql, [List<Object?> parameters = const []]) =>
      logWrapper(() => database.select(sql, parameters), sql, parameters);

  @override
  Stream<SqliteUpdate> get updates => database.updates;

  @override
  Stream<SqliteUpdate> get updatesSync => database.updatesSync;

  T logWrapper<T>(T Function() run, String sql, List<Object?>? parameters) {
    Stopwatch? stopwatch;
    if (logStatements) {
      stopwatch = Stopwatch()..start();
    }

    T result;
    try {
      result = run();
    } catch (error, s) {
      // SqliteException.toString() includes the bound parameters.
      final message = error is SqliteException
          ? 'SqliteException(${error.extendedResultCode}): ${error.message}'
          : error;
      e(
        'queryExecutor Error: $message\n$s\nsql: $sql, parameters: ${parameters?.length}',
      );
      rethrow;
    }
    stopwatch?.stop();

    if (stopwatch != null && stopwatch.elapsed.inMilliseconds > 25) {
      Iterable<String>? details;
      var needPrint = false;

      if (explain) {
        try {
          final list = database.select(
            'EXPLAIN QUERY PLAN $sql',
            parameters ?? [],
          );

          details = list.map((e) => e['detail']).whereType<String>();

          needPrint = details
              .where(
                (detail) =>
                    detail.startsWith('SCAN') ||
                    detail.startsWith('USE TEMP B-TREE'),
              )
              .isNotEmpty;
        } on SqliteException catch (_) {
          // The statement has run, so its plan can fail: the table that it
          // creates exists now, and the one that it drops is gone.
        }
      }

      w('''
sql execution time: ${stopwatch.elapsed.inMilliseconds} MS, Isolate_${Isolate.current.hashCode}(${Isolate.current.debugName})
sql: $sql
parameter count: ${parameters?.length}
''');
      if (needPrint && details != null) {
        w('EXPLAIN QUERY PLAN: \n${details.join('\n')}');
      }
    }

    return result;
  }

  @override
  DatabaseConfig get config => database.config;

  @override
  int get updatedRows => database.updatedRows;

  @override
  Pointer<void> leak() => database.leak();

  @override
  PreparedStatement statementFromPointer({
    required Pointer<void> statement,
    required String sql,
    bool borrowed = false,
  }) => database.statementFromPointer(
    statement: statement,
    sql: sql,
    borrowed: borrowed,
  );

  @override
  bool get autocommit => database.autocommit;

  @override
  VoidPredicate? get commitFilter => database.commitFilter;

  @override
  set commitFilter(VoidPredicate? commitFilter) {
    database.commitFilter = commitFilter;
  }

  @override
  set busyHandler(bool Function(int count)? handler) {
    database.busyHandler = handler;
  }

  @override
  Stream<void> get commits => database.commits;

  @override
  Stream<void> get rollbacks => database.rollbacks;
}

class _PreparedStatementWrapper implements PreparedStatement {
  new(this.stmt, this.logWrapper);

  final PreparedStatement stmt;
  final T Function<T>(T Function() run, String sql, List<Object?>? parameters)
  logWrapper;

  @override
  void dispose() => stmt.close();

  @override
  void close() => stmt.close();

  @override
  void execute([List<Object?> parameters = const <Object>[]]) =>
      logWrapper(() => stmt.execute(parameters), sql, parameters);

  @override
  void executeWith(StatementParameters parameters) {
    logWrapper(() => stmt.executeWith(parameters), sql, null);
  }

  @override
  Pointer<void> get handle => stmt.handle;

  @override
  IteratingCursor iterateWith(StatementParameters parameters) =>
      stmt.iterateWith(parameters);

  @override
  int get parameterCount => stmt.parameterCount;

  @override
  void reset() {
    stmt.reset();
  }

  @override
  ResultSet select([List<Object?> parameters = const <Object>[]]) =>
      logWrapper(() => stmt.select(parameters), sql, parameters);

  @override
  IteratingCursor selectCursor([List<Object?> parameters = const <Object>[]]) =>
      stmt.selectCursor(parameters);

  @override
  ResultSet selectWith(StatementParameters parameters) =>
      logWrapper(() => stmt.selectWith(parameters), sql, null);

  @override
  String get sql => stmt.sql;

  @override
  void executeMap(Map<String, Object?> parameters) {
    executeWith(StatementParameters.named(parameters));
  }

  @override
  ResultSet selectMap(Map<String, Object?> parameters) =>
      selectWith(StatementParameters.named(parameters));

  @override
  bool get isExplain => stmt.isExplain;

  @override
  bool get isReadOnly => stmt.isReadOnly;

  @override
  Pointer<void> leak() => stmt.leak();

  @override
  // ignore: experimental_member_use
  RawPreparedStatement get raw => stmt.raw;
}
