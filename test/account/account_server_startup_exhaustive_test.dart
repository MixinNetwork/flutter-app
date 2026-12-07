@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show IsolateNameServer;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/blaze/blaze.dart';
import 'package:flutter_app/crypto/crypto_key_value.dart';
import 'package:flutter_app/crypto/privacy_key_value.dart';
import 'package:flutter_app/crypto/signal/signal_database.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/ui/provider/multi_auth_provider.dart';
import 'package:flutter_app/ui/provider/setting_provider.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/utils/hive_key_values.dart';
import 'package:flutter_app/utils/local_state_storage.dart';
import 'package:flutter_app/workers/isolate_event.dart';
import 'package:flutter_app/workers/message_worker_isolate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:stream_channel/isolate_channel.dart';

import 'account_server_logout_test.dart'
    show AccountServerTestFixture, initializeAccountServerTestPlatform;

const _depth = 4;
const _deadline = Duration(minutes: 3);
const _ioWatchdog = Duration(seconds: 15);
final _witnessOnly =
    !const bool.fromEnvironment('CLOCK_VERIFY_FULL') &&
    Platform.environment['CLOCK_VERIFY_FULL'] != '1';
const _openssl = String.fromEnvironment('CLOCK_VERIFY_OPENSSL');
const _identity = '123';
const _session = 'session';
final _privateKey = base64Encode(List.filled(64, 1));

// The worklist merges equal control states before branching on the next
// response. The key keeps the response depth, active call, inline retry vs.
// backoff, the current recovery action, and the observable startup state.
// It ignores key bytes across fresh accounts; each replay checks wire equality.
// An interleaved replay has one extra action at an observed boundary, with
// accept forever after its specified prefix. Stop also gets one post-stop tap.
// During Continue's in-flight upload the extra action can be a completed /me
// 401, with or without server time, before the upload response is released.
// A clock or Retry state has a no-tap observation, then a recovery branch.
// After the prefix, there is at most one recovery tap with accept available.
// CI runs the witnesses. Set CLOCK_VERIFY_FULL=1 to explore all depth-four words.
void main() {
  initializeAccountServerTestPlatform();
  late Directory directory;
  late Directory reportDirectory;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('clock-storage-');
    reportDirectory = await Directory.systemTemp.createTemp('clock-results-');
    mixinDocumentsDirectory = directory;
    await LocalStateStorage.init(directory.path);
    if (_openssl.isNotEmpty) _useOpenSslX25519(_openssl);
  });

  tearDownAll(() async {
    Curve.keyPairGenerator = null;
    await clearKeyValues();
    await SignalDatabase.get.close();
    await directory.delete(recursive: true);
  });

  test('bounded AccountServer startup and Continue invariants', () async {
    final results = _Results(reportDirectory);
    final stopwatch = Stopwatch()..start();
    final work = Queue<_Scenario>();
    final scheduled = <String>{};
    final representative = <_BranchState, List<_Reply>>{};
    final nextState = <String, _BranchState?>{};
    void enqueue(_Scenario scenario) {
      if (scheduled.add(scenario.name)) work.add(scenario);
    }

    _witnesses().forEach(enqueue);
    try {
      while (work.isNotEmpty) {
        final scenario = work.removeFirst();
        final run = await _replay(scenario, results);
        if (_witnessOnly || scenario.isProbe || scenario.action != null) {
          continue;
        }
        final branch = run.branch;
        nextState[_replyKey(scenario.prefix)] = branch;
        if (branch != null && !representative.containsKey(branch)) {
          representative[branch] = scenario.prefix;
          for (final kind in _Reply.values) {
            enqueue(_Scenario([...scenario.prefix, kind]));
          }
        }
        for (final point in run.actionPoints) {
          for (final action in _Action.values) {
            if (action.isConcurrent401 &&
                !run.continueUploads.contains(point)) {
              continue;
            }
            enqueue(_Scenario(scenario.prefix, action: (point, action)));
          }
        }
      }
      if (!_witnessOnly) {
        void countWords(int length, _BranchState? branch) {
          results.wordsByLength[length]++;
          if (length == _depth) return;
          for (final kind in _Reply.values) {
            _BranchState? next;
            if (branch != null) {
              final key = _replyKey([...representative[branch]!, kind]);
              expect(nextState, contains(key), reason: 'unexplored edge $key');
              next = nextState[key];
            } else {
              results.unreadSuffixes++;
            }
            countWords(length + 1, next);
          }
        }

        countWords(0, nextState['']);
        expect(results.wordsByLength, [1, 15, 225, 3375, 50625]);
      }
    } finally {
      await results.finish(stopwatch.elapsed, representative.length);
    }
    expect(results.counts, isEmpty, reason: results.summary);
  }, timeout: const Timeout(Duration(hours: 2)));
}

Iterable<_Scenario> _witnesses() sync* {
  yield const _Scenario([]);
  for (final reply in _Reply.values) {
    yield _Scenario([reply]);
    yield _Scenario([reply], action: ((1, _Point.inFlight), _Action.stop));
  }
  for (final reply in [
    _Reply.unauthorized,
    _Reply.upgrade,
    _Reply.stale,
    ..._truncated401,
    ..._nonClockFailures,
  ]) {
    yield _Scenario([_Reply.skew, reply]);
  }
  for (final action in [_Action.meWithoutServerTime, _Action.meInSync]) {
    yield _Scenario(
      [_Reply.skew, _Reply.accept],
      action: ((2, _Point.inFlight), action),
    );
  }
  for (final reply in [
    _Reply.badData,
    _Reply.transport,
    _Reply.unauthorized,
    _Reply.upgrade,
    _Reply.skew,
  ]) {
    yield _Scenario([_Reply.badData, reply]);
  }
  yield const _Scenario(
    [_Reply.badData],
    action: ((1, _Point.settled), _Action.resume),
  );
  yield const _Scenario([_Reply.transport, _Reply.accept]);
  yield const _Scenario([_Reply.stale, _Reply.transport]);
  yield const _Scenario(
    [_Reply.transport],
    action: ((1, _Point.backoff), _Action.stop),
  );
  yield const _Scenario([], action: ((0, _Point.initCalled), _Action.stop));
  yield const _Scenario([], action: ((1, _Point.settled), _Action.stop));
  yield const _Scenario([], missingIdentity: true);
  yield const _Scenario([], repeat: _Reply.badData);
  yield const _Scenario([], repeat: _Reply.http400);
}

enum _Reply {
  accept,
  unauthorized,
  skew,
  noServerTime,
  stale,
  broken401Body,
  broken401BodySkew,
  broken401BodyInSync,
  transport,
  http500,
  http408,
  rateLimited,
  badData,
  http400,
  upgrade;

  ResponseBody response(RequestOptions options) => switch (this) {
    accept => _json(200, '{"data":null}'),
    unauthorized => _http401(offset: Duration.zero),
    skew => _http401(offset: const Duration(minutes: 2)),
    noServerTime => _http401(),
    stale => _stale401(options),
    broken401Body => _http401(truncated: true),
    broken401BodySkew => _http401(
      offset: const Duration(minutes: 2),
      truncated: true,
    ),
    broken401BodyInSync => _http401(offset: Duration.zero, truncated: true),
    transport => throw DioException.connectionError(
      requestOptions: options,
      reason: 'Connection lost',
    ),
    http500 => ResponseBody.fromString('Server error', 500),
    http408 => ResponseBody.fromString('Request timeout', 408),
    rateLimited => ResponseBody.fromString('Rate limited', 429),
    badData => _json(200, '{"error":{"status":400,"code":10002}}'),
    http400 => ResponseBody.fromString('Bad request', 400),
    upgrade => _json(202, '{"error":{"status":202,"code":$oldVersion}}'),
  };
}

const _transient = {
  _Reply.transport,
  _Reply.http500,
  _Reply.http408,
  _Reply.rateLimited,
};
const _truncated401 = {
  _Reply.broken401Body,
  _Reply.broken401BodySkew,
  _Reply.broken401BodyInSync,
};
const _inSync401 = {_Reply.unauthorized, _Reply.broken401BodyInSync};
const _permanent = {_Reply.badData, _Reply.http400};
const _nonClockFailures = {..._transient, ..._permanent};

enum _Operation { init, retry, resume }

enum _Point { initCalled, inFlight, backoff, settled }

enum _Action {
  resume,
  stop,
  meWithoutServerTime,
  meInSync;

  bool get isConcurrent401 => this == meWithoutServerTime || this == meInSync;
}

typedef _Boundary = (int, _Point);
typedef _Observation = ({
  AccountStartupState startup,
  ConnectedState? connection,
  bool signedOut,
  bool upgrade,
  bool uploaded,
  bool workerScheduled,
});
typedef _BranchState = ({
  int depth,
  bool initializationDone,
  bool inlineRetry,
  _Observation observation,
});

String _replyKey(List<_Reply> replies) =>
    replies.map((kind) => kind.name).join(',');

class _Scenario {
  const _Scenario(
    this.prefix, {
    this.action,
    this.missingIdentity = false,
    this.repeat,
  });

  final List<_Reply> prefix;
  final (_Boundary, _Action)? action;
  final bool missingIdentity;
  final _Reply? repeat;
  bool get isProbe => repeat != null || missingIdentity;

  String get name {
    final replies = _replyKey(prefix);
    final schedule = action == null
        ? ''
        : ' ${action!.$2.name}@${action!.$1.$2.name}${action!.$1.$1}';
    return '[$replies]$schedule'
        '${repeat == null ? '' : ' forever=${repeat!.name}'}'
        '${missingIdentity ? ' missing identity' : ''}';
  }
}

class _Results {
  _Results(this.directory)
    : records = File('${directory.path}/violations.jsonl').openWrite();

  final Directory directory;
  final IOSink records;
  final counts = <String, int>{};
  final shortest = <String, ({int length, String trace, String observation})>{};
  final p2Kinds = <String, int>{};
  final outcomes = <String, int>{};
  final wordsByLength = List.filled(_depth + 1, 0);
  int unreadSuffixes = 0;
  final witnessErrors = <String, Set<String>>{};
  int replays = 0;
  int requests = 0;
  int boundaries = 0;
  int interleavings = 0;
  final concurrent401s = <String, int>{};
  String summary = '';

  void record(
    _Scenario scenario,
    String property,
    List<String> trace,
    String observation,
  ) {
    final path = trace.join(' → ');
    counts.update(property, (count) => count + 1, ifAbsent: () => 1);
    witnessErrors.putIfAbsent(scenario.name, () => {}).add(property);
    final previous = shortest[property];
    if (previous == null || previous.length > trace.length) {
      shortest[property] = (
        length: trace.length,
        trace: path,
        observation: observation,
      );
    }
    records.writeln(
      jsonEncode({
        'property': property,
        'scenario': scenario.name,
        'trace': path,
        'observed': observation,
      }),
    );
  }

  Future<void> finish(Duration elapsed, int branchStates) async {
    await records.close();
    summary = jsonEncode({
      'replays': replays,
      'httpUploads': requests,
      'boundaryVisits': boundaries,
      'interleavings': interleavings,
      'concurrent401s': concurrent401s,
      'branchStates': branchStates,
      'wordsByLength': wordsByLength,
      'wordsWithUnreadSuffix': unreadSuffixes,
      'elapsedMs': elapsed.inMilliseconds,
      'violations': counts,
      'shortest': shortest.map(
        (key, value) => MapEntry(key, {
          'trace': value.trace,
          'observed': value.observation,
        }),
      ),
      'P2ByLastResponse': p2Kinds,
      'quiescentStates': outcomes,
      'records': '${directory.path}/violations.jsonl',
      if (_witnessOnly)
        'witnessErrors': witnessErrors.map(
          (key, value) => MapEntry(key, value.toList()..sort()),
        ),
    });
    // ignore: avoid_print
    print('CLOCK_VERIFY $summary');
  }
}

sealed class _Event {}

class _Upload extends _Event {
  _Upload(this.options, this.digest);

  final RequestOptions options;
  final Digest digest;
  final response = Completer<_Reply>();
}

class _Backoff extends _Event {
  _Backoff(this.delay);

  final Duration delay;
}

class _CallDone extends _Event {
  _CallDone(this.operation, this.error);

  final _Operation operation;
  final Object? error;
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.events);

  final StreamController<_Event> events;
  int uploads = 0;
  int logouts = 0;
  bool? meInSync;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/logout') {
      logouts++;
      return _json(200, '{"data":null}');
    }
    if (options.path == '/me' && options.method == 'GET' && meInSync != null) {
      return _http401(offset: meInSync! ? Duration.zero : null);
    }
    if (options.path == '/signal/keys/count' && options.method == 'GET') {
      return _json(200, '{"data":{"one_time_pre_keys_count":701}}');
    }
    if (options.path != '/signal/keys' || options.method != 'POST') {
      throw StateError(
        'Unexpected HTTP call ${options.method} ${options.path}',
      );
    }
    uploads++;
    final digest = await sha256.bind(requestStream!).single;
    final upload = _Upload(options, digest);
    events.add(upload);
    return (await upload.response.future).response(options);
  }

  @override
  void close({bool force = false}) {}
}

class _Replay {
  _BranchState? branch;
  final actionPoints = <_Boundary>{};
  final continueUploads = <_Boundary>{};
}

Future<_Replay> _replay(_Scenario scenario, _Results results) async {
  final replay = _Replay();
  final signal = SignalDatabase.get;
  await signal.delete(signal.prekeys).go();
  await signal.delete(signal.signedPrekeys).go();
  await signal.delete(signal.identities).go();
  if (!scenario.missingIdentity) await SignalProtocol.initSignal(null);
  await initKeyValues(_identity);
  await PrivacyKeyValue.instance.box.clear();
  final auth = MultiAuthStateNotifier(_loggedIn);
  final settings = SettingChangeNotifier();
  final database = Database(
    MixinDatabase(NativeDatabase.memory()),
    FtsDatabase(NativeDatabase.memory()),
  );
  final events = StreamController<_Event>();
  final iterator = StreamIterator(events.stream);
  final adapter = _Adapter(events);
  final workerExit = ReceivePort();
  expect(
    IsolateNameServer.registerPortWithName(workerExit.sendPort, _session),
    isTrue,
  );
  late final exitGate = workerExit.first.then((port) => port as SendPort);
  final server = AccountServerTestFixture(
    multiAuthNotifier: auth,
    settingChangeNotifier: settings,
    database: database,
    currentConversationId: () => null,
    adapter: adapter,
    workerEntryPoint: _worker,
  );
  final fake = FakeAsync(includeTimerStackTrace: false);
  final trace = ['initServer()'];
  final replies = <_Reply>[];
  final connectionEvents = <ConnectedState>[];
  final upgradeEvents = <bool>[];
  final connection = server.connectedStateStream.listen(connectionEvents.add);
  final upgrade = server.isUpdateRequired.listen(upgradeEvents.add);
  final failures = <String>{};
  Digest? firstPayload;
  (int, int)? firstKeyIds;
  var initializationDone = false;
  var actionTaken = false;
  var stopped = false;
  var deadlineReached = false;
  var retryFromTimer = false;
  var tailRecovery = false;
  var checkedRecovery = false;
  var workerExited = false;
  var activeCalls = 0;
  int? recoveryStartedAt;
  _Operation? recovery;
  Object? continueError;
  int? stopUploads;
  int? stopLogouts;
  int? stopConnectionEvents;
  int? stopUpgradeEvents;
  _Observation? stopObservation;
  _Reply? pendingTruncated401;
  _Action? concurrent401;

  bool getClockError() =>
      server.connectedStateStream.valueOrNull ==
      ConnectedState.hasLocalTimeError;
  bool getRetryRequired() =>
      server.startupState.value == AccountStartupState.retryRequired;
  bool getWorkerStarted() =>
      server.connectedStateStream.valueOrNull == ConnectedState.connecting;
  _Observation observe() => (
    startup: server.startupState.value,
    connection: server.connectedStateStream.valueOrNull,
    signedOut: auth.current == null,
    upgrade: server.isUpdateRequired.valueOrNull ?? false,
    uploaded:
        auth.current != null &&
        PrivacyKeyValue.instance.box.isOpen &&
        PrivacyKeyValue.instance.hasPushSignalKeys,
    workerScheduled: server.checkSignalKeyTimer != null,
  );

  void violation(String property, String observed) {
    if (failures.add('$property\n$observed')) {
      results.record(scenario, property, trace, observed);
    }
  }

  void checkTruncated401({required bool settled}) {
    final reply = pendingTruncated401;
    if (reply == null) return;
    pendingTruncated401 = null;
    final state = observe();
    final inSync = _inSync401.contains(reply);
    final expectedOutcome = inSync
        ? state.startup == AccountStartupState.signedOut && state.signedOut
        : state.startup == AccountStartupState.clockError &&
              getClockError() &&
              !state.signedOut;
    if (!settled || !expectedOutcome) {
      violation(
        'P9',
        '${reply.name} must decide from HTTP 401 headers before retrying; observed $state',
      );
    }
  }

  final removeAuthListener = auth.addListener((state) {
    if (state.current == null &&
        !scenario.missingIdentity &&
        adapter.meInSync != true &&
        !_inSync401.contains(replies.lastOrNull)) {
      violation('P1', 'session cleared after ${replies.lastOrNull?.name}');
    }
  }, fireImmediately: false);

  // Only the application backoff enters fake time. HTTP and SQLite futures
  // still get their real microtasks and I/O completions. The adapter never
  // sleeps and a held answer is released by the driver, not a wall timer.
  final appZone = Zone.current.fork(
    specification: ZoneSpecification(
      print: (_, _, _, _) {},
      createTimer: (self, parent, zone, delay, callback) {
        if (delay >= const Duration(seconds: 2) &&
            delay != const Duration(seconds: 10)) {
          events.add(_Backoff(delay));
          return fake.run((_) => Timer(delay, () => zone.runGuarded(callback)));
        }
        return parent.createTimer(zone, delay, callback);
      },
    ),
  );

  void call(Future<void> Function() body, _Operation operation) {
    activeCalls++;
    unawaited(
      appZone
          .run(body)
          .then(
            (_) => events.add(_CallDone(operation, null)),
            onError: (Object error, StackTrace stack) =>
                events.add(_CallDone(operation, error)),
          ),
    );
  }

  void resume({required bool extra}) {
    final retry = getRetryRequired();
    final operation = retry ? _Operation.retry : _Operation.resume;
    final name = retry ? 'retryInitialization()' : 'reconnectBlaze()';
    trace.add(extra ? '$name [interleaved]' : name);
    if (activeCalls == 0 && (retry || getClockError())) {
      recoveryStartedAt = replies.length;
      recovery = operation;
      tailRecovery = replies.length >= scenario.prefix.length;
    }
    call(retry ? server.retryInitialization : server.reconnectBlaze, operation);
  }

  Future<void> waitForWorker() async {
    if (getWorkerStarted()) return;
    await server.connectedStateStream
        .firstWhere((state) => state == ConnectedState.connecting)
        .timeout(_ioWatchdog);
  }

  Future<void> releaseWorkerExit() async {
    if (workerExited) return;
    final disconnected = server.connectedStateStream
        .firstWhere((state) => state == ConnectedState.disconnected)
        .timeout(_ioWatchdog);
    (await exitGate.timeout(_ioWatchdog)).send(null);
    await disconnected;
    workerExited = true;
  }

  Future<void> checkPoint(_Boundary point) async {
    results.boundaries++;
    final (attempt, phase) = point;
    final belongsToPrefix =
        attempt == scenario.prefix.length ||
        (scenario.prefix.length == _depth && attempt == _depth + 1);
    final continueUpload =
        phase == _Point.inFlight && recovery == _Operation.resume;
    if (scenario.action == null && belongsToPrefix && !stopped) {
      replay.actionPoints.add(point);
      if (continueUpload) replay.continueUploads.add(point);
    }
    if (actionTaken || scenario.action?.$1 != point) return;
    actionTaken = true;
    results.interleavings++;
    if (phase == _Point.inFlight) {
      trace.add('POST /signal/keys[$attempt] in flight');
    }
    final action = scenario.action!.$2;
    if (action == _Action.resume) {
      resume(extra: true);
    } else if (action.isConcurrent401) {
      if (!continueUpload) {
        violation('P10', 'expected Continue to own the in-flight upload');
        return;
      }
      final inSync = action == _Action.meInSync;
      concurrent401 = action;
      results.concurrent401s.update(
        action.name,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      trace.add('GET /me → ${action.name}');
      adapter.meInSync = inSync;
      try {
        await expectLater(
          appZone.run(server.client.accountApi.getMe).timeout(_ioWatchdog),
          throwsA(
            isA<DioException>().having(
              (error) => error.response?.statusCode,
              'status',
              401,
            ),
          ),
        );
      } finally {
        adapter.meInSync = null;
      }
      final expected = inSync
          ? AccountStartupState.signedOut
          : AccountStartupState.checkingClock;
      if (server.startupState.value != expected ||
          (auth.current == null) != inSync) {
        violation(
          'P10',
          '${action.name} during Continue expected $expected; observed ${observe()}',
        );
      }
    } else {
      trace.add('stop()');
      final started = getWorkerStarted();
      final retryWasVisible = getRetryRequired();
      await appZone.run(server.stop);
      stopped = true;
      stopUploads = adapter.uploads;
      stopLogouts = adapter.logouts;
      stopConnectionEvents = connectionEvents.length;
      stopUpgradeEvents = upgradeEvents.length;
      stopObservation = observe();
      if (retryWasVisible) {
        trace.add('retryInitialization() [after stop]');
        call(server.retryInitialization, _Operation.retry);
      } else {
        resume(extra: true);
      }
      if (started) await releaseWorkerExit();
    }
  }

  void checkEnd({required bool pending}) {
    final state = observe();
    final ends = state.startup == AccountStartupState.stopped
        ? ['stopped']
        : [
            if (getWorkerStarted()) 'workerStarted',
            if (getClockError()) 'clockError',
            if (getRetryRequired()) 'retryRequired',
            if (state.signedOut) 'signedOut',
            if (state.upgrade) 'upgradeRequired',
          ];
    if (pending && ends.isEmpty) ends.add('pendingRetry');
    final label = ends.isEmpty ? 'none' : ends.join('+');
    results.outcomes.update(label, (count) => count + 1, ifAbsent: () => 1);
    if (ends.length != 1) violation('P8', 'quiescence=$label');
    if (pending && !stopped && !state.signedOut && !state.upgrade) {
      final actionAvailable =
          getRetryRequired() ||
          (initializationDone && getClockError() && activeCalls == 0);
      if (!actionAvailable) {
        final kind = replies.lastOrNull?.name ?? 'beforeUpload';
        if (!initializationDone) {
          results.p2Kinds.update(kind, (count) => count + 1, ifAbsent: () => 1);
        }
        violation(
          'P2',
          'call pending at ${_deadline.inSeconds}s; $label (last=$kind)',
        );
      }
    }
    if (!stopped &&
        scenario.repeat == null &&
        ends.every((end) => end == 'pendingRetry')) {
      violation('P3', 'accept tail did not reach a startup outcome ($label)');
    }
  }

  try {
    call(
      () => server.initServer('user', _session, _identity, _privateKey),
      _Operation.init,
    );
    await checkPoint((0, _Point.initCalled));
    while (activeCalls > 0) {
      if (!await iterator.moveNext().timeout(_ioWatchdog)) {
        throw StateError('event stream ended during ${scenario.name}');
      }
      switch (iterator.current) {
        case final _Upload upload:
          checkTruncated401(settled: false);
          final attempt = replies.length + 1;
          results.requests++;
          if (firstPayload != null && upload.digest != firstPayload) {
            violation(
              'P6',
              'upload $attempt wire payload differs from upload 1',
            );
          }
          if (!stopped &&
              recoveryStartedAt != replies.length &&
              _permanent.contains(replies.lastOrNull)) {
            violation(
              'P5',
              'automatic upload $attempt followed ${replies.last.name}',
            );
          }
          final keys = CryptoKeyValue.instance;
          final keyIds = (keys.nextPreKeyId, keys.nextSignedPreKeyId);
          if (firstKeyIds != null && keyIds != firstKeyIds) {
            violation(
              'P6',
              'upload $attempt advanced the persisted prekey counters',
            );
          }
          firstKeyIds ??= keyIds;
          firstPayload ??= upload.digest;
          if (scenario.action == null &&
              !scenario.isProbe &&
              attempt == scenario.prefix.length + 1 &&
              attempt <= _depth) {
            replay.branch ??= (
              depth: replies.length,
              initializationDone: initializationDone,
              inlineRetry:
                  replies.isNotEmpty &&
                  !retryFromTimer &&
                  (!initializationDone ||
                      (recovery == _Operation.retry &&
                          recoveryStartedAt != replies.length)),
              observation: observe(),
            );
          }
          retryFromTimer = false;
          await checkPoint((attempt, _Point.inFlight));
          final reply = attempt <= scenario.prefix.length
              ? scenario.prefix[attempt - 1]
              : scenario.repeat ?? _Reply.accept;
          replies.add(reply);
          if (!stopped &&
              auth.current != null &&
              _truncated401.contains(reply)) {
            pendingTruncated401 = reply;
          }
          trace.add('POST /signal/keys → ${reply.name}');
          upload.response.complete(reply);
        case _Backoff(:final delay):
          checkTruncated401(settled: false);
          await checkPoint((replies.length, _Point.backoff));
          if (!stopped && _permanent.contains(replies.lastOrNull)) {
            violation(
              'P2',
              'permanent rejection queued backoff instead of showing Retry',
            );
            violation('P5', 'permanent rejection queued an automatic retry');
          }
          if (!stopped &&
              _transient.contains(replies.lastOrNull) &&
              (delay != const Duration(seconds: 2) ||
                  recovery == _Operation.resume)) {
            violation(
              'P2',
              'automatic backoff was ${delay.inSeconds}s during ${recovery ?? _Operation.init}',
            );
          }
          if (!stopped && fake.elapsed + delay > _deadline) {
            fake.elapse(_deadline - fake.elapsed);
            deadlineReached = true;
            checkEnd(pending: true);
            if (scenario.repeat != null &&
                !getClockError() &&
                !observe().upgrade &&
                auth.current != null) {
              violation(
                'P5',
                '${scenario.repeat!.name} repeated ${replies.length} times; next retry in ${delay.inSeconds}s; initServer pending, no screen',
              );
            }
            await appZone.run(server.stop);
            fake.elapse(delay);
          } else {
            retryFromTimer = true;
            fake.elapse(delay);
          }
        case _CallDone(:final operation, :final error):
          activeCalls--;
          if (operation == _Operation.init) initializationDone = true;
          if (operation != _Operation.resume) {
            if (!stopped &&
                _permanent.contains(replies.lastOrNull) &&
                !getRetryRequired()) {
              violation('P2', 'permanent rejection completed without Retry');
              violation('P5', 'permanent rejection did not end in Retry');
            }
            if (!stopped && _transient.contains(replies.lastOrNull)) {
              violation(
                'P2',
                'transient startup failure did not schedule an automatic retry',
              );
            }
          }
          if (operation == _Operation.resume && recovery == _Operation.resume) {
            continueError ??= error;
          } else if (error != null &&
              !(scenario.missingIdentity && error is InvalidKeyException)) {
            violation('P2', '$operation threw $error');
          }
          if (activeCalls > 0 || deadlineReached) continue;
          if (server.checkSignalKeyTimer?.isActive ?? false) {
            await waitForWorker();
          }
          checkTruncated401(settled: true);
          final concurrent = concurrent401;
          if (concurrent != null) {
            final state = observe();
            if (concurrent == _Action.meInSync &&
                (state.startup != AccountStartupState.signedOut ||
                    !state.signedOut ||
                    state.workerScheduled ||
                    state.uploaded)) {
              violation(
                'P10',
                'upload after a concurrent in-sync /me 401 restored startup; observed $state',
              );
            }
            if (concurrent == _Action.meWithoutServerTime &&
                replies.lastOrNull == _Reply.accept &&
                (!getWorkerStarted() || !state.uploaded || state.signedOut)) {
              violation(
                'P10',
                'accepted Continue upload after /me 401 did not finish startup; observed $state',
              );
            }
            concurrent401 = null;
          }
          final signedOutDuringContinue =
              concurrent == _Action.meInSync && auth.current == null;
          final startedAt = recoveryStartedAt;
          final noRecoveryUpload = startedAt == replies.length;
          if (startedAt != null && !stopped) {
            final uploads = replies.length - startedAt;
            if (recovery == _Operation.resume) {
              if (uploads != 1) {
                violation('P4', 'Continue made $uploads uploads');
              } else if (!signedOutDuringContinue) {
                final nonClockFailure = _nonClockFailures.contains(
                  replies.last,
                );
                if (nonClockFailure &&
                    (continueError is! DioException || !getClockError())) {
                  violation(
                    'P4',
                    'Continue after ${replies.last.name} did not surface the error with Continue available',
                  );
                } else if (!nonClockFailure && continueError != null) {
                  violation(
                    'P4',
                    'Continue surfaced a non-clock error after ${replies.last.name}',
                  );
                }
              }
            } else if (uploads == 0) {
              violation('P5', 'Retry did not resume initialization');
            }
            if (tailRecovery &&
                !getWorkerStarted() &&
                !signedOutDuringContinue) {
              violation('P3', 'one recovery tap with accept left ${observe()}');
            }
          }
          if (startedAt != null) {
            checkedRecovery = checkedRecovery || tailRecovery;
            recoveryStartedAt = null;
            recovery = null;
            continueError = null;
          }
          checkEnd(pending: false);
          await checkPoint((replies.length, _Point.settled));
          if (activeCalls == 0 &&
              !stopped &&
              !noRecoveryUpload &&
              scenario.repeat == null &&
              !observe().upgrade &&
              auth.current != null &&
              (getClockError() || getRetryRequired()) &&
              (replies.length < scenario.prefix.length || !checkedRecovery)) {
            resume(extra: false);
          }
      }
    }
    final before = stopObservation;
    if (before != null) {
      final after = observe();
      final lateConnectionEvents = connectionEvents.skip(stopConnectionEvents!);
      final onlyWorkerShutdown =
          lateConnectionEvents.isEmpty ||
          (before.workerScheduled &&
              lateConnectionEvents.singleOrNull == ConnectedState.disconnected);
      if (adapter.uploads != stopUploads ||
          adapter.logouts != stopLogouts ||
          upgradeEvents.length != stopUpgradeEvents ||
          after.startup != AccountStartupState.stopped ||
          after.signedOut != before.signedOut ||
          after.upgrade != before.upgrade ||
          after.uploaded != before.uploaded ||
          !onlyWorkerShutdown) {
        violation(
          'P7',
          'after stop: $before → $after; uploads $stopUploads → ${adapter.uploads}; logouts $stopLogouts → ${adapter.logouts}; late connection events $lateConnectionEvents',
        );
      }
    }
    results.replays++;
    return replay;
  } on TimeoutException catch (error) {
    throw StateError(
      'I/O watchdog in ${scenario.name}: ${trace.join(' → ')}: $error',
    );
  } finally {
    await appZone.run(server.stop);
    if (!workerExited && server.jobSubscribers.isNotEmpty) {
      await releaseWorkerExit();
    }
    await Future.wait(
      server.jobSubscribers.map((subscription) => subscription.cancel()),
    );
    await connection.cancel();
    await upgrade.cancel();
    removeAuthListener();
    await iterator.cancel();
    await events.close();
    IsolateNameServer.removePortNameMapping(_session);
    workerExit.close();
    if (server.adapterInstalled) server.client.dio.close(force: true);
    AccountServer.sid = null;
    await database.dispose();
    auth.dispose();
    settings.dispose();
  }
}

Future<void> _worker(IsolateInitParams params) async {
  final channel = IsolateChannel<Object?>.connectSend(params.sendPort);
  channel.sink.add(
    WorkerIsolateEventType.onBlazeConnectStateChanged.toEvent(
      ConnectedState.connecting,
    ),
  );
  await channel.stream.firstWhere(
    (event) =>
        event is MainIsolateEvent && event.type == MainIsolateEventType.exit,
  );
  final release = ReceivePort();
  IsolateNameServer.lookupPortByName(params.sessionId)!.send(release.sendPort);
  await release.first;
  Isolate.exit();
}

ResponseBody _json(int status, String body) => ResponseBody.fromString(
  body,
  status,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
  },
);

ResponseBody _http401({Duration? offset, bool truncated = false}) {
  final contentType = truncated ? Headers.jsonContentType : 'text/plain';
  final headers = {
    Headers.contentTypeHeader: [contentType],
    if (offset != null)
      'x-server-time': [
        '${DateTime.now().add(offset).microsecondsSinceEpoch * 1000}',
      ],
  };
  if (!truncated) {
    return ResponseBody.fromString('Unauthorized', 401, headers: headers);
  }

  Stream<Uint8List> body() async* {
    yield Uint8List.fromList(utf8.encode('{"error":'));
    throw ClientException('Interrupted response body');
  }

  return ResponseBody(body(), 401, headers: headers);
}

ResponseBody _stale401(RequestOptions options) {
  final parts = (options.headers['Authorization'] as String).split('.');
  final issuedAt =
      DateTime.now()
          .subtract(const Duration(minutes: 2))
          .millisecondsSinceEpoch ~/
      1000;
  parts[1] = base64Url.encode(utf8.encode('{"iat":$issuedAt}'));
  options.headers['Authorization'] = parts.join('.');
  return _http401(offset: Duration.zero);
}

final _loggedIn = MultiAuthState.fromMap({
  'auths': [
    AuthState(
      account: Account(
        userId: 'user',
        identityNumber: _identity,
        sessionId: _session,
        phone: '',
        biography: '',
        relationship: null,
        muteUntil: '',
        createdAt: DateTime.utc(2026),
        isVerified: false,
        isScam: false,
        pinToken: '',
        pinTokenBase64: '',
        codeId: '',
        codeUrl: '',
        deviceStatus: '',
        hasSafe: false,
        hasPin: false,
        hasEmergencyContact: false,
        receiveMessageSource: '',
        acceptConversationSource: '',
        acceptSearchSource: '',
        fiatCurrency: '',
        transferNotificationThreshold: 0,
        transferConfirmationThreshold: 0,
        tipCounter: 0,
        tipKeyBase64: '',
      ),
      privateKey: _privateKey,
    ).toMap(),
  ],
});

// Optional real X25519 backend for a long run under the debug Flutter VM.
// Production still generates, signs, persists and uploads every key batch.
void _useOpenSslX25519(String path) {
  final library = DynamicLibrary.open(path);
  final create = library
      .lookupFunction<
        Pointer<Void> Function(
          Pointer<Void>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Uint8>,
          Size,
        ),
        Pointer<Void> Function(
          Pointer<Void>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Uint8>,
          int,
        )
      >('EVP_PKEY_new_raw_private_key_ex');
  final derive = library
      .lookupFunction<
        Int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>),
        int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>)
      >('EVP_PKEY_get_raw_public_key');
  final free = library
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('EVP_PKEY_free');
  final random = Random.secure();
  Curve.keyPairGenerator = () => using((arena) {
    final private = arena<Uint8>(32);
    final bytes = private.asTypedList(32);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = random.nextInt(256);
    }
    bytes[0] &= 248;
    bytes[31] = (bytes[31] & 127) | 64;
    final key = create(
      nullptr,
      'X25519'.toNativeUtf8(allocator: arena),
      nullptr,
      private,
      32,
    );
    if (key == nullptr) throw StateError('OpenSSL failed to load X25519 key');
    try {
      final public = arena<Uint8>(32);
      final size = arena<Size>()..value = 32;
      if (derive(key, public, size) != 1 || size.value != 32) {
        throw StateError('OpenSSL failed to derive X25519 public key');
      }
      return GeneratedKeyPair(
        Uint8List.fromList(bytes),
        Uint8List.fromList(public.asTypedList(32)),
      );
    } finally {
      free(key);
    }
  });
  final sample = Curve.keyPairGenerator!();
  expect(
    sample.public,
    Curve.generateKeyPairFromPrivate(sample.private.toList()).publicKey
        .serialize()
        .skip(1)
        .toList(),
  );
}
