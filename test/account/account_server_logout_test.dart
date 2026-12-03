@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/blaze/blaze.dart';
import 'package:flutter_app/crypto/privacy_key_value.dart';
import 'package:flutter_app/crypto/signal/signal_database.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart' hide Sticker;
import 'package:flutter_app/ui/provider/multi_auth_provider.dart';
import 'package:flutter_app/ui/provider/setting_provider.dart';
import 'package:flutter_app/utils/auth_token_utils.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/utils/hive_key_values.dart';
import 'package:flutter_app/utils/mixin_api_client.dart';
import 'package:flutter_app/workers/isolate_event.dart';
import 'package:flutter_app/workers/message_worker_isolate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart'
    show InvalidKeyException;
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:rhttp/src/rust/api/client.dart' as rust;
import 'package:rhttp/src/rust/frb_generated.dart';
import 'package:stream_channel/isolate_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PackageInfo.setMockInitialValues(
    appName: 'Mixin',
    packageName: 'mixin_desktop',
    version: '7.1.1',
    buildNumber: '632',
    buildSignature: '',
  );
  RustLib.initMock(api: _UnusedRustApi());
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('desktop_webview_window'),
        (_) async => null,
      );

  late _TestAccountServer server;
  late _AuthNotifier auth;
  late _RevokedSessionAdapter adapter;
  late Database database;
  late Directory directory;

  Future<void> initServer() => server.initServer(
    'user',
    'session',
    '123',
    base64Encode(List.filled(64, 1)),
  );

  Future<void> prepareSignalKeyUpload() async {
    server.uploadSignalKeys = true;
    await SignalProtocol.initSignal(null);
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('account-server-test-');
    mixinDocumentsDirectory = directory;
  });

  tearDownAll(() async {
    await SignalDatabase.get.close();
    await directory.delete(recursive: true);
  });

  setUp(() {
    database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    auth = _AuthNotifier();
    adapter = _RevokedSessionAdapter();
    server = _TestAccountServer(
      multiAuthNotifier: auth,
      settingChangeNotifier: _UnusedSettings(),
      database: database,
      currentConversationId: () => null,
      adapter: adapter,
    );
    addTearDown(() async {
      server.checkSignalKeyTimer?.cancel();
      server.client.dio.close(force: true);
      AccountServer.sid = null;
      await clearKeyValues();
      await database.dispose();
      auth.dispose();
    });
  });

  for (final (description, skew) in [
    ('without server time', null),
    ('with two minutes of clock skew', const Duration(minutes: 2)),
  ]) {
    test(
      'a startup 401 $description keeps login and shows a clock error',
      () async {
        await prepareSignalKeyUpload();
        adapter.serverTimeOffset = skew;

        await initServer();

        expect(adapter.signalKeyUploads, 1);
        expect(auth.current?.account.sessionId, 'session');
        expect(
          server.connectedStateStream.valueOrNull,
          ConnectedState.hasLocalTimeError,
        );
      },
    );
  }

  Future<void> expectWorkerStarted() async {
    expect(
      await server.connectedStateStream
          .firstWhere((state) => state == ConnectedState.connecting)
          .timeout(const Duration(seconds: 2)),
      ConnectedState.connecting,
    );
  }

  void stopWorkerAfterTest() {
    addTearDown(() async {
      final workerExited = server.jobSubscribers.isEmpty
          ? null
          : server.connectedStateStream
                .firstWhere((state) => state == ConnectedState.disconnected)
                .timeout(const Duration(seconds: 2));
      await server.stop();
      await workerExited;
      await Future.wait(server.jobSubscribers.map((s) => s.cancel()));
    });
  }

  test('Continue retries the Signal upload and starts the worker', () async {
    await prepareSignalKeyUpload();
    await initServer();
    stopWorkerAfterTest();
    adapter.acceptSignalKeys = true;

    await Future.wait([server.reconnectBlaze(), server.reconnectBlaze()]);

    await expectWorkerStarted();
    expect(adapter.signalKeyUploads, 2);
    expect(auth.current?.account.sessionId, 'session');
  });

  test('a stale-token startup 401 retries with a fresh token', () async {
    await prepareSignalKeyUpload();
    stopWorkerAfterTest();
    adapter
      ..respondWithHttp401 = true
      ..staleTokenRejections = 1
      ..acceptSignalKeys = true;

    await initServer();

    await expectWorkerStarted();
    expect(auth.current?.account.sessionId, 'session');
    expect(adapter.logoutRequests, 0);
    expect(adapter.signalKeyUploads, 2);
    expect(adapter.signalKeyAuthorizations.toSet(), hasLength(2));
    expect(isBearerTokenDelayed(adapter.signalKeyAuthorizations.last), isFalse);
  });

  test('repeated stale-token startup 401s leave Continue available', () async {
    await prepareSignalKeyUpload();
    stopWorkerAfterTest();
    adapter
      ..respondWithHttp401 = true
      ..staleTokenRejections = 2
      ..acceptSignalKeys = true;

    await initServer();

    expect(
      server.connectedStateStream.valueOrNull,
      ConnectedState.hasLocalTimeError,
    );
    expect(auth.current?.account.sessionId, 'session');
    expect(adapter.logoutRequests, 0);
    expect(adapter.signalKeyUploads, 2);

    await server.reconnectBlaze();

    await expectWorkerStarted();
    expect(adapter.signalKeyUploads, 3);
    expect(auth.current?.account.sessionId, 'session');
  });

  for (final (description, failUpload, failureType) in [
    ('Dio', _signalKeyConnectionError, DioExceptionType.connectionError),
    (
      'HTTP adapter',
      (RequestOptions _) => ClientException('Connection lost'),
      DioExceptionType.unknown,
    ),
    (
      'server error',
      (RequestOptions options) => DioException.badResponse(
        statusCode: 500,
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: 500),
      ),
      DioExceptionType.badResponse,
    ),
  ]) {
    test(
      'a request failure during initial startup clears login ($description)',
      () async {
        await initKeyValues('123');
        expect(PrivacyKeyValue.instance.hasPushSignalKeys, isFalse);
        await prepareSignalKeyUpload();
        adapter.failNextSignalKeyUpload = failUpload;

        DioExceptionType? failure;
        try {
          await initServer();
        } on DioException catch (error) {
          failure = error.type;
        }

        expect(adapter.signalKeyUploads, 1);
        expect(
          (
            sessionId: auth.current?.account.sessionId,
            logoutRequests: adapter.logoutRequests,
            connectedState: server.connectedStateStream.valueOrNull,
            failure: failure,
          ),
          (
            sessionId: null,
            logoutRequests: 1,
            connectedState: null,
            failure: failureType,
          ),
        );
      },
    );
  }

  test('a transport failure during Continue keeps the clock error', () async {
    await prepareSignalKeyUpload();
    await initServer();
    adapter.failNextSignalKeyUpload = _signalKeyConnectionError;

    await expectLater(
      server.reconnectBlaze(),
      throwsA(
        isA<DioException>().having(
          (error) => error.type,
          'type',
          DioExceptionType.connectionError,
        ),
      ),
    );

    expect(adapter.signalKeyUploads, 2);
    expect(
      (
        sessionId: auth.current?.account.sessionId,
        logoutRequests: adapter.logoutRequests,
        connectedState: server.connectedStateStream.valueOrNull,
      ),
      (
        sessionId: 'session',
        logoutRequests: 0,
        connectedState: ConnectedState.hasLocalTimeError,
      ),
    );

    await server.reconnectBlaze();
    expect(adapter.signalKeyUploads, 3);
  });

  test('a startup 401 with synchronized clocks clears login', () async {
    await prepareSignalKeyUpload();
    adapter.serverTimeOffset = Duration.zero;

    await initServer();

    expect(auth.current, isNull);
    expect(adapter.logoutRequests, 0);
    expect(server.connectedStateStream.valueOrNull, isNull);
  });

  for (final (description, malformed) in [
    ('plain text', false),
    ('malformed JSON', true),
  ]) {
    test(
      'a startup HTTP 401 ($description) without server time shows a clock error',
      () async {
        await prepareSignalKeyUpload();
        adapter
          ..respondWithHttp401 = true
          ..malformedHttp401 = malformed;

        try {
          await initServer();
        } finally {
          expect(
            (
              sessionId: auth.current?.account.sessionId,
              logoutRequests: adapter.logoutRequests,
              connectedState: server.connectedStateStream.valueOrNull,
            ),
            (
              sessionId: 'session',
              logoutRequests: 0,
              connectedState: ConnectedState.hasLocalTimeError,
            ),
          );
          expect(adapter.signalKeyUploads, 1);
        }
      },
    );

    test(
      'a startup HTTP 401 ($description) with synchronized clocks clears login',
      () async {
        await prepareSignalKeyUpload();
        adapter
          ..respondWithHttp401 = true
          ..malformedHttp401 = malformed
          ..serverTimeOffset = Duration.zero;

        try {
          await initServer();
        } finally {
          expect(
            (
              sessionId: auth.current?.account.sessionId,
              logoutRequests: adapter.logoutRequests,
              connectedState: server.connectedStateStream.valueOrNull,
            ),
            (sessionId: null, logoutRequests: 0, connectedState: null),
          );
          expect(adapter.signalKeyUploads, 1);
        }
      },
    );
  }

  test('an upgrade required during startup is reported to the UI', () async {
    await prepareSignalKeyUpload();
    adapter.errorCode = oldVersion;

    await initServer();

    expect(auth.current?.account.sessionId, 'session');
    expect(server.isUpdateRequired.valueOrNull, isTrue);
    expect(server.connectedStateStream.valueOrNull, isNull);
  });

  test('a missing local Signal identity clears login', () async {
    final signalDatabase = SignalDatabase.get;
    await signalDatabase.delete(signalDatabase.identities).go();
    server.uploadSignalKeys = true;

    await expectLater(initServer(), throwsA(isA<InvalidKeyException>()));

    expect(adapter.signalKeyUploads, 0);
    expect(adapter.logoutRequests, 1);
    expect(auth.current, isNull);
  });

  test(
    'manual logout completes when the session has already been revoked',
    () async {
      await initServer();
      await expectLater(
        server.signOutAndClear().timeout(const Duration(seconds: 2)),
        completes,
      );
      expect(adapter.logoutRequests, 1);
      expect(auth.signOutCount, 1);
    },
  );

  test(
    'HTTP authentication errors clear login without revoking again',
    () async {
      await initServer();
      adapter.serverTimeOffset = Duration.zero;
      await Future.wait([
        expectLater(
          server.client.accountApi.getMe(),
          throwsA(isA<MixinApiError>()),
        ),
        expectLater(
          server.client.accountApi.getMe(),
          throwsA(isA<MixinApiError>()),
        ),
      ]);
      await server.signOutAndClear();
      expect(adapter.logoutRequests, 0);
      expect(auth.signOutCount, 1);
    },
  );

  test('concurrent logout calls share one cleanup', () async {
    await initServer();
    final first = server.signOutAndClear();
    final second = server.signOutAndClear();
    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(adapter.logoutRequests, 1);
    expect(auth.signOutCount, 1);
  });

  test('concurrent sticker refreshes share one request', () async {
    await initServer();
    final gate = Completer<void>();
    adapter.stickerAlbumsGate = gate.future;

    final refreshes = [
      for (var i = 0; i < 5; i++) server.refreshSticker(force: i.isEven),
    ];
    await adapter.stickerAlbumsRequested.future;
    // Let the other calls reach the adapter if they send their own request.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(adapter.stickerAlbumsRequests, 1);

    gate.complete();
    await Future.wait(refreshes);
    expect(adapter.stickerAlbumsRequests, 1);

    await server.refreshSticker();
    expect(adapter.stickerAlbumsRequests, 1);
    await server.refreshSticker(force: true);
    expect(adapter.stickerAlbumsRequests, 2);
  });

  test('the first favorite sticker fetches only its album', () async {
    await initServer();
    final sticker = Sticker.fromJson(const {
      'sticker_id': 'added',
      'album_id': 'personal',
      'name': '',
      'asset_url': '',
      'asset_type': 'image',
      'asset_width': 1,
      'asset_height': 1,
      'created_at': '2026-01-01T00:00:00Z',
    });

    await server.saveFavoriteSticker(sticker);

    final db = database.mixinDatabase;
    expect(adapter.albumRequests, 1);
    expect(adapter.stickerAlbumsRequests, 0);
    expect(
      (await database.stickerAlbumDao.personalAlbum().getSingle()).albumId,
      'personal',
    );
    expect((await db.select(db.stickers).get()).single.stickerId, 'added');
    expect(
      (await db.select(db.stickerRelationships).get()).single.albumId,
      'personal',
    );
  });

  test('server clock skew does not clear login', () async {
    await initServer();
    adapter.serverTimeOffset = const Duration(minutes: 10);
    await expectLater(
      server.client.accountApi.getMe(),
      throwsA(isA<MixinApiError>()),
    );
    expect(auth.signOutCount, 0);
    expect(adapter.logoutRequests, 0);
  });

  test('a 401 without server time does not clear login', () async {
    await initServer();
    await expectLater(
      server.client.accountApi.getMe(),
      throwsA(isA<MixinApiError>()),
    );
    expect(auth.signOutCount, 0);
    expect(adapter.logoutRequests, 0);
  });

  test(
    'HTTP 10006 sets isUpdateRequired and blocks subsequent requests',
    () async {
      await initServer();
      adapter.errorCode = oldVersion;
      await expectLater(
        server.client.accountApi.getMe(),
        throwsA(isA<MixinApiError>()),
      );
      expect(server.isUpdateRequired.valueOrNull, isTrue);
      expect(adapter.meRequests, 1);

      await expectLater(
        server.client.accountApi.getMe(),
        throwsA(
          isA<DioException>().having(
            (e) => e.error,
            'error',
            isA<ApiUpgradeRequiredException>(),
          ),
        ),
      );
      expect(adapter.meRequests, 1);
    },
  );
}

class _TestAccountServer extends AccountServer {
  _TestAccountServer({
    required super.multiAuthNotifier,
    required super.settingChangeNotifier,
    required super.database,
    required super.currentConversationId,
    required this.adapter,
  }) : super(workerEntryPoint: _startTestWorker);

  final HttpClientAdapter adapter;
  bool uploadSignalKeys = false;

  @override
  Future<void> checkSignalKeys() async {
    client.dio.httpClientAdapter = adapter;
    client.dio.interceptors.removeWhere(
      (interceptor) => interceptor is MixinLogInterceptor,
    );
    if (uploadSignalKeys) return super.checkSignalKeys();

    // Stop initialization before starting background workers.
    final options = RequestOptions(path: '/signal/keys');
    throw MixinApiError(
      requestOptions: options,
      response: Response(requestOptions: options),
      error: MixinError(500, 500, 'Initialization stopped for test'),
    );
  }
}

Future<void> _startTestWorker(IsolateInitParams params) async {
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
  Isolate.exit();
}

DioException _signalKeyConnectionError(RequestOptions options) =>
    DioException.connectionError(
      requestOptions: options,
      reason: 'Connection lost',
    );

class _RevokedSessionAdapter implements HttpClientAdapter {
  int logoutRequests = 0;
  int signalKeyUploads = 0;
  final signalKeyAuthorizations = <String>[];
  int staleTokenRejections = 0;
  bool acceptSignalKeys = false;
  Exception Function(RequestOptions)? failNextSignalKeyUpload;
  bool respondWithHttp401 = false;
  bool malformedHttp401 = false;
  int meRequests = 0;
  int stickerAlbumsRequests = 0;
  Future<void>? stickerAlbumsGate;
  final stickerAlbumsRequested = Completer<void>();
  int albumRequests = 0;
  int errorCode = authentication;
  Duration? serverTimeOffset;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final isSignalKeyUpload =
        options.method == 'POST' && options.path == '/signal/keys';
    if (isSignalKeyUpload) {
      signalKeyUploads++;
      final authorization = options.headers['Authorization'] as String;
      signalKeyAuthorizations.add(authorization);
      if (failNextSignalKeyUpload case final fail?) {
        failNextSignalKeyUpload = null;
        throw fail(options);
      }
      if (signalKeyUploads <= staleTokenRejections) {
        // Simulate a response arriving after the token has aged by two minutes.
        final parts = authorization.split('.');
        final issuedAt =
            DateTime.now()
                .subtract(const Duration(minutes: 2))
                .millisecondsSinceEpoch ~/
            1000;
        parts[1] = base64Url.encode(utf8.encode('{"iat":$issuedAt}'));
        options.headers['Authorization'] = parts.join('.');
      } else if (acceptSignalKeys) {
        return ResponseBody.fromString(
          '{"data":null}',
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      }
    }
    if (options.path == '/logout') logoutRequests++;
    if (options.path == '/me') meRequests++;
    if (options.path == '/albums/personal') {
      albumRequests++;
      return ResponseBody.fromString(
        '{"data":{"album_id":"personal","name":"","icon_url":"",'
        '"created_at":"2026-01-01T00:00:00Z",'
        '"update_at":"2026-01-01T00:00:00Z","user_id":"user",'
        '"category":"PERSONAL","description":"","is_verified":false}}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (options.path == '/stickers/albums') {
      stickerAlbumsRequests++;
      if (!stickerAlbumsRequested.isCompleted) {
        stickerAlbumsRequested.complete();
      }
      await stickerAlbumsGate;
      return ResponseBody.fromString(
        '{"data":[]}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    // Bound the broken implementation's recursive requests without allowing
    // cleanup to complete, so the test reports the actual logout timeout.
    if (logoutRequests > 3) return Completer<ResponseBody>().future;
    final offset = serverTimeOffset;
    final serverTime = offset == null ? null : DateTime.now().add(offset);
    if (isSignalKeyUpload && respondWithHttp401) {
      return ResponseBody.fromString(
        malformedHttp401 ? '{"error":' : 'Unauthorized',
        401,
        headers: {
          Headers.contentTypeHeader: malformedHttp401
              ? [Headers.jsonContentType]
              : ['text/plain'],
          if (serverTime != null)
            'x-server-time': ['${serverTime.microsecondsSinceEpoch * 1000}'],
        },
      );
    }
    final status = errorCode == oldVersion ? 202 : 401;
    final description = errorCode == oldVersion
        ? 'Update required.'
        : 'Unauthorized';
    return ResponseBody.fromString(
      '{"error":{"status":$status,"code":$errorCode,"description":"$description"}}',
      errorCode == oldVersion ? 202 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (serverTime != null)
          'x-server-time': ['${serverTime.microsecondsSinceEpoch * 1000}'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _AuthNotifier extends MultiAuthStateNotifier {
  _AuthNotifier() : super(const MultiAuthState());

  int signOutCount = 0;

  @override
  AuthState? get current => signOutCount == 0
      ? AuthState(account: _SessionAccount(), privateKey: '')
      : null;

  @override
  void signOut() => signOutCount++;
}

class _UnusedSettings implements SettingChangeNotifier {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnusedRustApi implements RustLibApi {
  @override
  Future<rust.RequestClient> crateApiHttpRegisterClient({
    required rust.ClientSettings settings,
  }) async => _UnusedRustClient();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnusedRustClient implements rust.RequestClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SessionAccount implements Account {
  @override
  String get sessionId => 'session';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
