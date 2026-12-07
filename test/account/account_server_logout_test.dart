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
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/crypto/privacy_key_value.dart';
import 'package:flutter_app/crypto/signal/signal_database.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart' hide Sticker;
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/landing/landing.dart';
import 'package:flutter_app/ui/provider/account_server_provider.dart';
import 'package:flutter_app/ui/provider/multi_auth_provider.dart';
import 'package:flutter_app/ui/provider/setting_provider.dart';
import 'package:flutter_app/utils/auth_token_utils.dart';
import 'package:flutter_app/utils/file.dart';
import 'package:flutter_app/utils/hive_key_values.dart';
import 'package:flutter_app/utils/mixin_api_client.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_app/workers/isolate_event.dart';
import 'package:flutter_app/workers/message_worker_isolate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' show ClientException;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart'
    show InvalidKeyException;
import 'package:material_ui/material_ui.dart' show MaterialApp, SizedBox;
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:rhttp/src/rust/api/client.dart' as rust;
import 'package:rhttp/src/rust/frb_generated.dart';
import 'package:stream_channel/isolate_channel.dart';

const _startupTimeout = Duration(seconds: 20);

void initializeAccountServerTestPlatform() {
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
}

void main() {
  initializeAccountServerTestPlatform();

  late AccountServerTestFixture server;
  late _AuthNotifier auth;
  late _RevokedSessionAdapter adapter;
  late Database database;
  late Directory directory;

  Future<void> initServer({List<Duration>? retryDelays}) => withRetryDelays(
    () => server.initServer(
      'user',
      'session',
      '123',
      base64Encode(List.filled(64, 1)),
    ),
    retryDelays,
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
    server = AccountServerTestFixture(
      multiAuthNotifier: auth,
      settingChangeNotifier: _UnusedSettings(),
      database: database,
      currentConversationId: () => null,
      adapter: adapter,
      uploadSignalKeys: false,
    );
    addTearDown(() async {
      final workerExited = server.jobSubscribers.isEmpty
          ? null
          : server.connectedStateStream
                .firstWhere((state) => state == ConnectedState.disconnected)
                .timeout(const Duration(seconds: 2));
      await server.stop();
      await workerExited;
      await Future.wait(server.jobSubscribers.map((s) => s.cancel()));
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

  test('Continue retries the Signal upload and starts the worker', () async {
    await prepareSignalKeyUpload();
    await initServer();
    adapter.acceptSignalKeys = true;

    await Future.wait([server.reconnectBlaze(), server.reconnectBlaze()]);

    await expectWorkerStarted();
    expect(adapter.signalKeyUploads, 2);
    expect(auth.current?.account.sessionId, 'session');
  });

  for (final inSync in [false, true]) {
    test(
      'Continue with a concurrent /me 401 ${inSync ? 'signs out when in sync' : 'starts the worker without server time'}',
      () async {
        await prepareSignalKeyUpload();
        await initServer();
        final uploadStarted = Completer<void>();
        final response = Completer<ResponseBody>();
        adapter
          ..signalKeyUploadFailures[2] = (_) {
            uploadStarted.complete();
            return response.future;
          }
          ..meResponse = () => ResponseBody.fromString(
            'Unauthorized',
            401,
            headers: {
              if (inSync)
                'x-server-time': [
                  '${DateTime.now().microsecondsSinceEpoch * 1000}',
                ],
            },
          );

        final continuation = server.reconnectBlaze();
        await uploadStarted.future.timeout(_startupTimeout);
        try {
          await expectLater(
            server.client.accountApi.getMe(),
            throwsA(isA<DioException>()),
          );
        } finally {
          response.complete(
            ResponseBody.fromString(
              '{"data":null}',
              200,
              headers: {
                Headers.contentTypeHeader: [Headers.jsonContentType],
              },
            ),
          );
          await continuation.timeout(_startupTimeout);
        }

        expect(adapter.meRequests, 1);
        expect(adapter.signalKeyUploads, 2);
        expect(adapter.logoutRequests, 0);
        if (inSync) {
          expect(auth.current, isNull);
          expect(server.startupState.value, AccountStartupState.signedOut);
          expect(server.checkSignalKeyTimer, isNull);
        } else {
          expect(auth.current?.account.sessionId, 'session');
          expect(
            (
              server.startupState.value,
              PrivacyKeyValue.instance.hasPushSignalKeys,
            ),
            (AccountStartupState.ready, true),
          );
          await expectWorkerStarted();
        }
      },
    );
  }

  test('a stale-token startup 401 retries with a fresh token', () async {
    await prepareSignalKeyUpload();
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

  for (final (description, rejectUpload) in [
    ('bad data', _signalKeyBadData),
    ('a transport error', _signalKeyConnectionError),
    for (final status in [408, 425, 429])
      (
        'HTTP $status',
        (RequestOptions _) => ResponseBody.fromString('Try again', status),
      ),
  ]) {
    test('Continue makes one upload attempt after $description', () async {
      await prepareSignalKeyUpload();
      await initServer();
      adapter.repeatedSignalKeyFailure = rejectUpload;

      await expectLater(
        server.reconnectBlaze().timeout(const Duration(seconds: 3)),
        throwsA(isA<DioException>()),
      );

      expect(adapter.signalKeyUploads, 2);
      expect(auth.current?.account.sessionId, 'session');
      expect(adapter.logoutRequests, 0);
      expect(
        server.connectedStateStream.valueOrNull,
        ConnectedState.hasLocalTimeError,
      );
      expect(PrivacyKeyValue.instance.hasPushSignalKeys, isFalse);

      adapter
        ..repeatedSignalKeyFailure = null
        ..acceptSignalKeys = true;
      await server.reconnectBlaze().timeout(const Duration(seconds: 3));

      await expectWorkerStarted();
      expect(adapter.signalKeyUploads, 3);
      expect(
        adapter.signalKeyPayloads,
        everyElement(adapter.signalKeyPayloads.first),
      );
      expect(auth.current?.account.sessionId, 'session');
      expect(adapter.logoutRequests, 0);
    });
  }

  test(
    'a delayed token on Continue leaves the next attempt to the user',
    () async {
      await prepareSignalKeyUpload();
      await initServer();
      adapter
        ..respondWithHttp401 = true
        ..staleTokenRejections = 2
        ..acceptSignalKeys = true;

      await server.reconnectBlaze().timeout(const Duration(seconds: 3));

      expect(adapter.signalKeyUploads, 2);
      expect(auth.current?.account.sessionId, 'session');
      expect(adapter.logoutRequests, 0);
      expect(
        server.connectedStateStream.valueOrNull,
        ConnectedState.hasLocalTimeError,
      );

      await server.reconnectBlaze().timeout(const Duration(seconds: 3));

      await expectWorkerStarted();
      expect(adapter.signalKeyUploads, 3);
    },
  );

  for (final (description, rejectUpload) in [
    ('bad data', _signalKeyBadData),
    (
      'HTTP 400',
      (RequestOptions _) => ResponseBody.fromString('Bad request', 400),
    ),
  ]) {
    test('startup waits for manual Retry after $description', () async {
      await prepareSignalKeyUpload();
      adapter
        ..acceptSignalKeys = true
        ..signalKeyUploadFailures[1] = rejectUpload;
      final retryDelays = <Duration>[];

      await initServer(retryDelays: retryDelays).timeout(_startupTimeout);

      expect(retryDelays, isEmpty);
      expect(auth.current?.account.sessionId, 'session');
      expect(adapter.logoutRequests, 0);
      expect(adapter.signalKeyUploads, 1);
      expect(PrivacyKeyValue.instance.hasPushSignalKeys, isFalse);
      expect(server.startupState.value, AccountStartupState.retryRequired);

      await Future.wait([
        server.retryInitialization(),
        server.retryInitialization(),
      ]);

      await expectWorkerStarted();
      expect(adapter.signalKeyUploads, 2);
      expect(
        adapter.signalKeyPayloads,
        everyElement(adapter.signalKeyPayloads.first),
      );
    });
  }

  testWidgets('the startup screen offers Retry after permanent rejection', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await prepareSignalKeyUpload();
      adapter
        ..acceptSignalKeys = true
        ..signalKeyUploadFailures[1] = _signalKeyBadData;
      await initServer();
    });
    final opener = _LandingOpener(server);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [accountServerProvider.overrideWith((_) => opener)],
        child: const BrightnessData(
          value: 0,
          brightnessThemeData: lightBrightnessThemeData,
          child: MaterialApp(
            localizationsDelegates: [Localization.delegate],
            home: LandingPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final retry = find.text('Retry');
    expect(retry, findsOneWidget);
    expect(find.text(Localization.current.chatHintE2e), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(retry);
      await opener.recovery!.timeout(_startupTimeout);
      await expectWorkerStarted();
    });
    expect(adapter.signalKeyUploads, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'manual Retry backs off on a transient failure and stops on permanent rejection',
    () async {
      await prepareSignalKeyUpload();
      adapter
        ..acceptSignalKeys = true
        ..signalKeyUploadFailures[1] = _signalKeyBadData
        ..signalKeyUploadFailures[2] = _signalKeyConnectionError
        ..signalKeyUploadFailures[3] = _signalKeyBadData;
      final retryDelays = <Duration>[];
      await initServer(retryDelays: retryDelays).timeout(_startupTimeout);

      await withRetryDelays(
        server.retryInitialization,
        retryDelays,
      ).timeout(_startupTimeout);

      expect(retryDelays, [const Duration(seconds: 2)]);
      expect(server.startupState.value, AccountStartupState.retryRequired);
      expect(adapter.signalKeyUploads, 3);
      expect(auth.current?.account.sessionId, 'session');
      await server.retryInitialization();
      await expectWorkerStarted();
      expect(adapter.signalKeyUploads, 4);
    },
  );

  for (final upgrade in [false, true]) {
    test(
      'Continue clears the clock screen after ${upgrade ? 'upgrade required' : 'sign-out'}',
      () async {
        await prepareSignalKeyUpload();
        await initServer();
        expect(
          server.connectedStateStream.valueOrNull,
          ConnectedState.hasLocalTimeError,
        );
        if (upgrade) {
          adapter.errorCode = oldVersion;
        } else {
          adapter.serverTimeOffset = Duration.zero;
        }

        await server.reconnectBlaze();

        expect(auth.current?.account.sessionId, upgrade ? 'session' : isNull);
        expect(
          server.isUpdateRequired.valueOrNull,
          upgrade ? isTrue : isNot(true),
        );
        expect(
          server.connectedStateStream.valueOrNull,
          isNot(ConnectedState.hasLocalTimeError),
        );
      },
    );
  }

  test('oldVersion arriving after stop does not publish an upgrade', () async {
    await prepareSignalKeyUpload();
    final requested = Completer<void>();
    final response = Completer<ResponseBody>();
    adapter.signalKeyUploadFailures[1] = (_) {
      requested.complete();
      return response.future;
    };
    final initialization = initServer();
    await requested.future;
    await server.stop();
    response.complete(
      ResponseBody.fromString(
        '{"error":{"status":202,"code":$oldVersion}}',
        202,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ),
    );
    await initialization.timeout(_startupTimeout);

    expect(server.isUpdateRequired.valueOrNull, isNot(true));
    expect(auth.current?.account.sessionId, 'session');
    expect(adapter.signalKeyUploads, 1);
  });

  for (final (description, failUpload, staleTokenRejections) in [
    ('Dio connection error', _signalKeyConnectionError, 0),
    (
      'Dio connection timeout',
      (RequestOptions options) => throw DioException.connectionTimeout(
        timeout: tenSecond,
        requestOptions: options,
      ),
      0,
    ),
    (
      'HTTP adapter connection error',
      (RequestOptions _) => throw ClientException('Connection lost'),
      0,
    ),
    (
      'HTTP 500',
      (RequestOptions _) => ResponseBody.fromString('Server error', 500),
      0,
    ),
    (
      'API error 500',
      (RequestOptions _) => ResponseBody.fromString(
        '{"error":{"status":500,"code":500,"description":"Server error"}}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ),
      0,
    ),
    for (final status in [408, 425, 429])
      (
        'HTTP $status',
        (RequestOptions _) => ResponseBody.fromString('Try again', status),
        0,
      ),
    (
      'HTTP 400 body-stream failure',
      (RequestOptions _) => ResponseBody(
        Stream<Uint8List>.error(ClientException('Response body interrupted')),
        400,
      ),
      0,
    ),
    ('fresh-token retry connection error', _signalKeyConnectionError, 1),
  ]) {
    test('startup recovers from a $description without signing out', () async {
      await prepareSignalKeyUpload();
      adapter
        ..respondWithHttp401 = true
        ..staleTokenRejections = staleTokenRejections
        ..acceptSignalKeys = true;
      adapter.signalKeyUploadFailures[staleTokenRejections + 1] = failUpload;
      adapter.signalKeyUploadFailures[staleTokenRejections + 2] = failUpload;
      final retryDelays = <Duration>[];

      try {
        await initServer(retryDelays: retryDelays).timeout(_startupTimeout);
      } finally {
        expect(
          (auth.current?.account.sessionId, adapter.logoutRequests),
          ('session', 0),
        );
      }

      expect(retryDelays, List.filled(2, const Duration(seconds: 2)));
      expect(adapter.signalKeyUploads, staleTokenRejections + 3);
      expect(PrivacyKeyValue.instance.hasPushSignalKeys, isTrue);
      await expectWorkerStarted();
    });
  }

  test('stopping startup prevents another upload and keeps login', () async {
    await prepareSignalKeyUpload();
    final firstUpload = Completer<void>();
    adapter
      ..signalKeyUploadFailures[1] = (options) {
        firstUpload.complete();
        return _signalKeyConnectionError(options);
      }
      ..acceptSignalKeys = true;

    final initialization = initServer().timeout(_startupTimeout);
    await firstUpload.future;
    await server.stop();
    await initialization;

    expect(adapter.signalKeyUploads, 1);
    expect(auth.current?.account.sessionId, 'session');
    expect(adapter.logoutRequests, 0);
    expect(server.connectedStateStream.valueOrNull, isNull);
    expect(PrivacyKeyValue.instance.hasPushSignalKeys, isFalse);
  });

  test('a Signal upload queued after stop never reaches the adapter', () async {
    await initServer();
    await server.stop();
    adapter.acceptSignalKeys = true;

    await expectLater(
      server.client.accountApi.pushSignalKeys({}),
      throwsA(
        isA<DioException>().having(
          (error) => error.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    expect(adapter.signalKeyUploads, 0);
  });

  test('an in-sync 401 arriving after stop keeps login', () async {
    await prepareSignalKeyUpload();
    final uploadStarted = Completer<void>();
    final response = Completer<ResponseBody>();
    adapter.signalKeyUploadFailures[1] = (_) {
      uploadStarted.complete();
      return response.future;
    };

    final initialization = initServer().timeout(_startupTimeout);
    await uploadStarted.future;
    await server.stop();
    response.complete(
      ResponseBody.fromString(
        'Unauthorized',
        401,
        headers: {
          'x-server-time': ['${DateTime.now().microsecondsSinceEpoch * 1000}'],
        },
      ),
    );
    await initialization;

    expect(adapter.signalKeyUploads, 1);
    expect(auth.current?.account.sessionId, 'session');
    expect(adapter.logoutRequests, 0);
    expect(server.connectedStateStream.valueOrNull, isNull);
  });

  test('a startup 401 with synchronized clocks clears login', () async {
    await prepareSignalKeyUpload();
    adapter.serverTimeOffset = Duration.zero;

    await initServer();

    expect(auth.current, isNull);
    expect(adapter.logoutRequests, 0);
    expect(server.connectedStateStream.valueOrNull, isNull);
  });

  for (final (description, body) in [
    ('plain text', 'Unauthorized'),
    ('malformed JSON', '{"error":'),
  ]) {
    test(
      'a startup HTTP 401 ($description) without server time shows a clock error',
      () async {
        await prepareSignalKeyUpload();
        adapter
          ..respondWithHttp401 = true
          ..http401Body = body;

        try {
          await initServer().timeout(_startupTimeout);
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
          ..http401Body = body
          ..serverTimeOffset = Duration.zero;

        try {
          await initServer().timeout(_startupTimeout);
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

  for (final (description, offset) in [
    ('missing server time', null),
    ('two minutes of clock skew', const Duration(minutes: 2)),
    ('synchronized clocks', Duration.zero),
  ]) {
    test('a truncated HTTP 401 body honors $description', () async {
      await prepareSignalKeyUpload();
      adapter.acceptSignalKeys = true;
      adapter.signalKeyUploadFailures[1] = (_) => ResponseBody(
        (() async* {
          yield Uint8List.fromList(utf8.encode('{"error":'));
          throw ClientException('Response body interrupted');
        })(),
        401,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          if (offset != null)
            'x-server-time': [
              '${DateTime.now().add(offset).microsecondsSinceEpoch * 1000}',
            ],
        },
      );
      final retryDelays = <Duration>[];

      await initServer(retryDelays: retryDelays).timeout(_startupTimeout);

      final inSync = offset == Duration.zero;
      expect(
        server.startupState.value,
        inSync ? AccountStartupState.signedOut : AccountStartupState.clockError,
      );
      expect(
        server.connectedStateStream.valueOrNull,
        inSync ? isNull : ConnectedState.hasLocalTimeError,
      );
      expect(auth.current?.account.sessionId, inSync ? isNull : 'session');
      expect(retryDelays, isEmpty);
      expect(adapter.signalKeyUploads, 1);
      expect(adapter.logoutRequests, 0);
    });
  }

  test('a delayed HTTP 401 body preserves the response clock sample', () async {
    await prepareSignalKeyUpload();
    adapter.signalKeyUploadFailures[1] = (_) {
      final serverTime = DateTime.now().add(const Duration(seconds: 61));
      return ResponseBody(
        Stream.fromFuture(
          Future<Uint8List>.delayed(
            const Duration(seconds: 2),
            () => Uint8List.fromList(utf8.encode('{"error":')),
          ),
        ),
        401,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          'x-server-time': ['${serverTime.microsecondsSinceEpoch * 1000}'],
        },
      );
    };

    await initServer().timeout(_startupTimeout);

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
  });

  test('an upgrade required during startup is reported to the UI', () async {
    await prepareSignalKeyUpload();
    adapter.errorCode = oldVersion;

    await initServer().timeout(_startupTimeout);

    expect(auth.current?.account.sessionId, 'session');
    expect(adapter.signalKeyUploads, 1);
    expect(adapter.logoutRequests, 0);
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

Future<void> withRetryDelays(
  Future<void> Function() run,
  List<Duration>? delays,
) {
  if (delays == null) return run();
  return runZoned(
    run,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, delay, callback) {
        if (delay >= const Duration(seconds: 2) && delay != tenSecond) {
          delays.add(delay);
          return parent.createTimer(zone, Duration.zero, callback);
        }
        return parent.createTimer(zone, delay, callback);
      },
    ),
  );
}

class _LandingOpener extends AccountServerOpener {
  _LandingOpener(this.startingServer);

  @override
  final AccountServer startingServer;
  Future<void>? recovery;

  @override
  Future<void> retryInitialization() =>
      recovery = startingServer.retryInitialization();
}

class AccountServerTestFixture extends AccountServer {
  AccountServerTestFixture({
    required super.multiAuthNotifier,
    required super.settingChangeNotifier,
    required super.database,
    required super.currentConversationId,
    required this.adapter,
    super.workerEntryPoint = _startTestWorker,
    this.uploadSignalKeys = true,
  });

  final HttpClientAdapter adapter;
  bool uploadSignalKeys;
  bool adapterInstalled = false;

  @override
  Future<void> checkSignalKeys({bool retryDelayedToken = true}) async {
    client.dio.httpClientAdapter = adapter;
    adapterInstalled = true;
    client.dio.interceptors.removeWhere(
      (interceptor) => interceptor is MixinLogInterceptor,
    );
    if (uploadSignalKeys) {
      return super.checkSignalKeys(retryDelayedToken: retryDelayedToken);
    }

    // The adapter reports a clock error before any worker starts.
    await client.accountApi.getSignalKeyCount();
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

ResponseBody _signalKeyConnectionError(RequestOptions options) =>
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'Connection lost',
    );

ResponseBody _signalKeyBadData(RequestOptions _) => ResponseBody.fromString(
  '{"error":{"status":400,"code":$badData,"description":"Bad data"}}',
  200,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
  },
);

class _RevokedSessionAdapter implements HttpClientAdapter {
  int logoutRequests = 0;
  int signalKeyUploads = 0;
  final signalKeyAuthorizations = <String>[];
  final signalKeyPayloads = <Object?>[];
  int staleTokenRejections = 0;
  bool acceptSignalKeys = false;
  final signalKeyUploadFailures =
      <int, FutureOr<ResponseBody> Function(RequestOptions)>{};
  FutureOr<ResponseBody> Function(RequestOptions)? repeatedSignalKeyFailure;
  bool respondWithHttp401 = false;
  String? http401Body = 'Unauthorized';
  int meRequests = 0;
  ResponseBody Function()? meResponse;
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
      signalKeyPayloads.add(options.data);
      final authorization = options.headers['Authorization'] as String;
      signalKeyAuthorizations.add(authorization);
      final failure =
          signalKeyUploadFailures.remove(signalKeyUploads) ??
          repeatedSignalKeyFailure;
      if (failure != null) return failure(options);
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
    if (options.path == '/me') {
      meRequests++;
      final response = meResponse;
      if (response != null) return response();
    }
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
      final body = http401Body;
      final contentType = body == 'Unauthorized'
          ? 'text/plain'
          : Headers.jsonContentType;
      final headers = {
        Headers.contentTypeHeader: [contentType],
        if (serverTime != null)
          'x-server-time': ['${serverTime.microsecondsSinceEpoch * 1000}'],
      };
      if (body == null) {
        return ResponseBody(
          Stream<Uint8List>.error(ClientException('Response body interrupted')),
          401,
          headers: headers,
        );
      }
      return ResponseBody.fromString(body, 401, headers: headers);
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
