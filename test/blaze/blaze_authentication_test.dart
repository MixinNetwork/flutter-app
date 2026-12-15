@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_app/blaze/blaze.dart';
import 'package:flutter_app/blaze/blaze_message.dart';
import 'package:flutter_app/blaze/blaze_message_param.dart';
import 'package:flutter_app/blaze/blaze_signal_key_message.dart';
import 'package:flutter_app/blaze/vo/message_result.dart';
import 'package:flutter_app/constants/constants.dart';
import 'package:flutter_app/crypto/encrypted/encrypted_protocol.dart';
import 'package:flutter_app/crypto/signal/signal_protocol.dart';
import 'package:flutter_app/db/dao/message_dao.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/extension/job.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart';
import 'package:flutter_app/enum/message_category.dart';
import 'package:flutter_app/utils/mixin_api_client.dart';
import 'package:flutter_app/utils/proxy.dart';
import 'package:flutter_app/workers/job/ack_job.dart';
import 'package:flutter_app/workers/job/flood_job.dart';
import 'package:flutter_app/workers/job/sending_job.dart';
import 'package:flutter_app/workers/job/session_ack_job.dart';
import 'package:flutter_app/workers/sender.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart' hide Conversation;
import 'package:uuid/uuid.dart';

void main() {
  for (final (sessionValid, disposeDuringConfirmation, loginByPhoneNumber) in [
    (false, false, false),
    (true, false, false),
    (true, true, false),
    (false, false, true),
  ]) {
    test(
      loginByPhoneNumber
          ? 'Blaze signs phone number login sessions with FULL scope'
          : disposeDuringConfirmation
          ? 'Disposing Blaze during session confirmation prevents reconnect'
          : sessionValid
          ? 'Blaze authentication retries are delayed and use fresh tokens'
          : 'Blaze authentication failure confirms the session over HTTP',
      () async {
        final database = Database(
          MixinDatabase(NativeDatabase.memory()),
          FtsDatabase(NativeDatabase.memory()),
        );
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final sockets = <WebSocket>[];
        final tokens = <String?>[];
        final deviceIds = <String?>[];
        final connectionTimes = <Duration>[];
        final stopwatch = Stopwatch()..start();
        final secondConnection = Completer<void>();
        final serverSubscription = server.listen((request) async {
          final socket = await WebSocketTransformer.upgrade(request);
          sockets.add(socket);
          connectionTimes.add(stopwatch.elapsed);
          tokens.add(request.headers.value(HttpHeaders.authorizationHeader));
          deviceIds.add(request.headers.value('Mixin-Device-Id'));
          if (sockets.length == 2) secondConnection.complete();
          socket.add(
            gzip.encode(
              utf8.encode(
                jsonEncode({
                  'id': 'auth-error',
                  'action': 'ERROR',
                  'error': {
                    'status': 401,
                    'code': 401,
                    'description': 'Unauthorized',
                  },
                }),
              ),
            ),
          );
        });
        final confirmed = Completer<void>();
        final adapter = _AuthenticationAdapter(
          confirmed,
          sessionValid: sessionValid,
        );
        if (disposeDuringConfirmation) adapter.responseGate = Completer<void>();
        final client = Client(accessToken: 'test', httpLogLevel: null);
        client.dio.httpClientAdapter = adapter;
        final httpClient = HttpClient();
        late Blaze blaze;
        var disposed = false;
        addTearDown(() async {
          if (!disposed) blaze.dispose();
          client.dio.close();
          for (final socket in sockets) {
            await socket.close();
          }
          await serverSubscription.cancel();
          await server.close(force: true);
          httpClient.close(force: true);
          await database.dispose();
        });

        await HttpOverrides.runZoned(() async {
          blaze = Blaze(
            'user',
            'session',
            base64Encode(List.filled(64, 1)),
            database,
            client,
            'test',
            'test-device',
            _UnusedAckJob(),
            _UnusedFloodJob(),
            loginByPhoneNumber: loginByPhoneNumber,
            upgradeGate: ApiUpgradeGate(),
          );
          await blaze.connect();
          await confirmed.future.timeout(const Duration(seconds: 2));
          if (disposeDuringConfirmation) {
            blaze.dispose();
            disposed = true;
            adapter.responseGate!.complete();
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(adapter.meRequests, 1);
          expect(sockets, hasLength(1));
          expect(deviceIds.first, 'test-device');
          expect(_tokenScope(tokens.first), loginByPhoneNumber ? scpFull : scp);
          expect(
            blaze.connectedStateStream.value,
            isNot(ConnectedState.connected),
          );
          if (disposeDuringConfirmation) {
            expect(
              blaze.connectedStateStream.value,
              ConnectedState.disconnected,
            );
            return;
          }
          if (sessionValid) {
            await secondConnection.future.timeout(const Duration(seconds: 7));
            expect(
              connectionTimes[1] - connectionTimes[0],
              greaterThanOrEqualTo(const Duration(seconds: 5)),
            );
            // Compare without printing either Authorization header on failure.
            expect(
              tokens[0] == tokens[1],
              isFalse,
              reason: 'A rejected Blaze token must not be reused',
            );
            await Future<void>.delayed(const Duration(milliseconds: 200));
            expect(sockets, hasLength(2));
            expect(adapter.meRequests, 2);
          }
        }, createHttpClient: (_) => _RedirectClient(httpClient, server.port));
      },
    );
  }

  test('Blaze sends CREATE_MESSAGE payloads as unpadded base64url', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final frames = <Map<String, dynamic>>[];
    final serverSubscription = server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      await for (final frame in socket.cast<List<int>>()) {
        final message =
            jsonDecode(utf8.decode(gzip.decode(frame))) as Map<String, dynamic>;
        frames.add(message);
        socket.add(
          gzip.encode(
            utf8.encode(
              jsonEncode({'id': message['id'], 'action': message['action']}),
            ),
          ),
        );
      }
    });
    final client = Client(accessToken: 'test', httpLogLevel: null);
    client.dio.httpClientAdapter = _ConnectedAdapter(
      _AuthenticationAdapter(Completer<void>(), sessionValid: true),
    );
    final httpClient = HttpClient();
    late Blaze blaze;
    addTearDown(() async {
      blaze.dispose();
      client.dio.close();
      await serverSubscription.cancel();
      await server.close(force: true);
      httpClient.close(force: true);
      await database.dispose();
    });

    await HttpOverrides.runZoned(() async {
      blaze = Blaze(
        'user',
        'session',
        base64Encode(List.filled(64, 1)),
        database,
        client,
        'test',
        'test-device',
        _UnusedAckJob(),
        _UnusedFloodJob(),
        loginByPhoneNumber: false,
        upgradeGate: ApiUpgradeGate(),
      );
      final connected = blaze.connectedStateStream.firstWhere(
        (state) => state == ConnectedState.connected,
      );
      await blaze.connect();
      await connected.timeout(const Duration(seconds: 5));
      expect(frames.single['action'], kListPendingMessage);

      final signal = _FixtureSignalProtocol();
      final sender = _WireSender(signal, blaze, client, database);
      final ackJob = SessionAckJob(
        database: database,
        userId: 'user',
        primarySessionId: 'primary',
        sender: sender,
      );
      final read = createAckJob(
        kCreateMessage,
        'read',
        MessageStatus.read,
        expireAt: 42,
      );
      expect(jsonDecode(read.blazeMessage!), {
        'message_id': 'read',
        'status': 'READ',
        'expire_at': 42,
      });
      await ackJob.insertJob([
        read,
        await createMentionReadAckJob('chat', 'mention'),
      ]);
      await ackJob.run(await ackJob.fetchJobs());
      expect(await ackJob.fetchJobs(), isEmpty);
      final ack = frames.last['params'] as Map<String, dynamic>;
      expect(ack['category'], MessageCategory.plainJson);
      expect(ack['recipient_id'], 'user');
      expect(ack['session_id'], 'primary');
      final ackPayload = jsonDecode(
        utf8.decode(_decodeWireData(ack['data_base64'] as String)),
      ) as Map<String, dynamic>;
      expect(ackPayload['action'], kAcknowledgeMessageReceipts);
      expect(
        ackPayload['ack_messages'],
        unorderedEquals([
          {'message_id': 'read', 'status': 'READ', 'expire_at': 42},
          {
            'message_id': 'mention',
            'status': 'MENTION_READ',
            'expire_at': null,
          },
        ]),
      );

      final createdAt = DateTime.utc(2026);
      await database.mixinDatabase
          .into(database.mixinDatabase.conversations)
          .insert(
            Conversation(
              conversationId: 'chat',
              ownerId: 'recipient',
              category: ConversationCategory.contact,
              status: ConversationStatus.success,
              createdAt: createdAt,
            ),
          );
      final sendingJob = SendingJob(
        database: database,
        sender: sender,
        userId: 'user',
        sessionId: 'session',
        privateKey: ed.generateKey().privateKey,
        signalProtocol: signal,
        deleteAttachment: (_) {},
      );
      for (final (category, content) in [
        (MessageCategory.plainContact, '+/8='),
        (MessageCategory.encryptedText, 'héllo'),
      ]) {
        await database.mixinDatabase
            .into(database.mixinDatabase.messages)
            .insert(
              Message(
                messageId: category,
                conversationId: 'chat',
                userId: 'user',
                category: category,
                content: content,
                status: MessageStatus.sending,
                createdAt: createdAt,
              ),
            );
        await sendingJob.run([
          Job(
            jobId: category,
            action: kSendingMessage,
            priority: 5,
            blazeMessage: category,
            createdAt: createdAt,
            runCount: 0,
          ),
        ]);
        final params = frames.last['params'] as Map<String, dynamic>;
        expect(params['category'], category);
        final dataBase64 = params['data_base64'] as String;
        if (category == MessageCategory.plainContact) {
          expect(dataBase64, '-_8');
        } else {
          expect(sender.syncCount, 1);
          final bytes = _decodeWireData(dataBase64);
          for (final (sessionId, key) in sender.encryptionSessions) {
            expect(
              EncryptedProtocol().decryptMessage(
                key.privateKey,
                Uuid.parse(sessionId),
                bytes,
              ),
              utf8.encode(content),
            );
          }
        }
      }

      const resendId = '11111111-1111-4111-8111-111111111111';
      final retry = await signal.encryptSessionMessage(
        SendingMessage(
          messageId: resendId,
          conversationId: 'chat',
          userId: 'user',
          category: MessageCategory.signalText,
          content: 'retry',
          status: MessageStatus.read,
          createdAt: createdAt,
        ),
        'recipient',
        resendMessageId: resendId,
        sessionId: resendId,
      );
      await sender.deliver(retry);
      final retryParams = frames.last['params'] as Map<String, dynamic>;
      expect(retryParams['session_id'], resendId);
      expect(retryParams['category'], MessageCategory.signalText);
      expect(_decodeWireData(retryParams['data_base64'] as String), [
        3,
        2,
        1,
        0,
        0,
        0,
        0,
        0,
        ...utf8.encode(resendId),
        251,
        255,
      ]);
      final wireParams = frames
          .where((frame) => frame['action'] == kCreateMessage)
          .map((frame) => frame['params'] as Map<String, dynamic>)
          .toList();
      expect(wireParams, hasLength(4));
      for (final params in wireParams) {
        expect(params, isNot(contains('data')));
        expect(params['data_base64'], matches(r'^[A-Za-z0-9_-]+$'));
      }

      final call = BlazeMessage(
        id: 'call',
        action: kCreateCall,
        params: BlazeMessageParam(data: '+/8='),
      );
      expect((await blaze.sendMessage(call))?.id, call.id);
      final callParams = frames.last['params'] as Map<String, dynamic>;
      expect(callParams['data'], '+/8=');
      expect(callParams, isNot(contains('data_base64')));

      final keyBatch = createSignalKeyMessage(
        createSignalKeyMessageParam('chat', [
          createBlazeSignalKeyMessage('recipient', '+/8=', sessionId: resendId),
        ], 'checksum'),
      );
      expect((await blaze.sendMessage(keyBatch))?.id, keyBatch.id);
      final signalBatchParams = frames.last['params'] as Map<String, dynamic>;
      final signalKey =
          (signalBatchParams['messages'] as List<dynamic>).single
              as Map<String, dynamic>;
      expect(signalKey['data'], '+/8=');
      expect(signalKey, isNot(contains('data_base64')));

      final noPayload = createParamBlazeMessage(BlazeMessageParam());
      expect((await blaze.sendMessage(noPayload))?.id, noPayload.id);
      final noPayloadParams = frames.last['params'] as Map<String, dynamic>;
      expect(noPayloadParams, isNot(contains('data')));
      expect(noPayloadParams, isNot(contains('data_base64')));

      final emptyPayload = createParamBlazeMessage(
        createPlainJsonParam('chat', 'user', []),
      );
      expect((await blaze.sendMessage(emptyPayload))?.id, emptyPayload.id);
      final emptyPayloadParams = frames.last['params'] as Map<String, dynamic>;
      expect(emptyPayloadParams, isNot(contains('data')));
      expect(emptyPayloadParams['data_base64'], '');
      expect(sender.requests, wireParams);
    }, createHttpClient: (_) => _RedirectClient(httpClient, server.port));
  });

  test('Blaze signs a new token when it reconnects after a drop', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <WebSocket>[];
    final tokens = <String?>[];
    final requestIds = <String?>[];
    final secondConnection = Completer<void>();
    final serverSubscription = server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      tokens.add(request.headers.value(HttpHeaders.authorizationHeader));
      requestIds.add(request.headers.value('X-Request-Id'));
      if (sockets.length == 2) {
        secondConnection.complete();
        return;
      }
      // A message without an error marks the connection as connected; then
      // the server drops it, as the network or the server can.
      socket.add(
        gzip.encode(
          utf8.encode(
            jsonEncode({'id': 'ok', 'action': 'LIST_PENDING_MESSAGES'}),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await socket.close();
    });
    final adapter = _ConnectedAdapter(
      _AuthenticationAdapter(Completer<void>(), sessionValid: true),
    );
    final client = Client(accessToken: 'test', httpLogLevel: null);
    client.dio.httpClientAdapter = adapter;
    final httpClient = HttpClient();
    late Blaze blaze;
    addTearDown(() async {
      blaze.dispose();
      client.dio.close();
      for (final socket in sockets) {
        await socket.close();
      }
      await serverSubscription.cancel();
      await server.close(force: true);
      httpClient.close(force: true);
      await database.dispose();
    });

    await HttpOverrides.runZoned(() async {
      blaze = Blaze(
        'user',
        'session',
        base64Encode(List.filled(64, 1)),
        database,
        client,
        'test',
        'test-device',
        _UnusedAckJob(),
        _UnusedFloodJob(),
        loginByPhoneNumber: false,
        upgradeGate: ApiUpgradeGate(),
      );
      await blaze.connect();
      await secondConnection.future.timeout(const Duration(seconds: 8));
      // Check without printing either Authorization header on failure.
      for (final token in tokens) {
        expect(
          token?.startsWith('Bearer ') == true && token!.length > 7,
          isTrue,
          reason: 'Each connection must send a bearer token',
        );
      }
      expect(
        tokens[0] == tokens[1],
        isFalse,
        reason: 'Each connection must sign its own token',
      );
      for (var i = 0; i < 2; i++) {
        expect(requestIds[i], isNotNull);
        expect(
          _tokenClaim(tokens[i], 'jti'),
          requestIds[i],
          reason: 'The server rejects a jti that is not the X-Request-Id',
        );
      }
    }, createHttpClient: (_) => _RedirectClient(httpClient, server.port));
  });

  test('Blaze handshake HTTP 202 confirms upgrade over HTTP and stops reconnecting', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var handshakeAttempts = 0;
    final serverSubscription = server.listen((request) async {
      handshakeAttempts++;
      request.response
        ..statusCode = HttpStatus.accepted
        ..headers.contentType = ContentType.json
        ..write(
          '{"error":{"status":202,"code":10006,"description":"Update required."}}',
        );
      await request.response.close();
    });

    final upgradeTriggered = Completer<void>();
    var upgradeCalls = 0;
    late Blaze blaze;
    final upgradeGate = ApiUpgradeGate(
      onRequired: () {
        upgradeCalls++;
        blaze.stopForUpgrade();
        if (!upgradeTriggered.isCompleted) upgradeTriggered.complete();
      },
    );

    final adapter = _OldVersionAdapter();
    final client = Client(
      accessToken: 'test',
      httpLogLevel: null,
      interceptors: [
        InterceptorsWrapper(
          onError: (error, handler) {
            final mixinError = error is MixinApiError ? error.error : null;
            if (mixinError is MixinError && mixinError.code == oldVersion) {
              upgradeGate.require();
            }
            handler.next(error);
          },
        ),
      ],
    );
    client.dio.httpClientAdapter = adapter;
    final httpClient = HttpClient();

    addTearDown(() async {
      blaze.dispose();
      client.dio.close();
      await serverSubscription.cancel();
      await server.close(force: true);
      httpClient.close(force: true);
      await database.dispose();
    });

    await HttpOverrides.runZoned(() async {
      blaze = Blaze(
        'user',
        'session',
        base64Encode(List.filled(64, 1)),
        database,
        client,
        'test',
        'test-device',
        _UnusedAckJob(),
        _UnusedFloodJob(),
        loginByPhoneNumber: false,
        upgradeGate: upgradeGate,
      );
      await blaze.connect();
      await upgradeTriggered.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(handshakeAttempts, 1);
      expect(adapter.meRequests, 1);
      expect(upgradeGate.isRequired, isTrue);
      expect(upgradeCalls, 1);
      expect(blaze.connectedStateStream.value, ConnectedState.disconnected);
    }, createHttpClient: (_) => _RedirectClient(httpClient, server.port));
  });

  test('Blaze aborts a stalled /me probe socket and retries on the next HTTP 202', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    final wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var handshakeAttempts = 0;
    final wsServerSubscription = wsServer.listen((request) async {
      handshakeAttempts++;
      request.response
        ..statusCode = HttpStatus.accepted
        ..headers.contentType = ContentType.json
        ..write(
          '{"error":{"status":202,"code":10006,"description":"Update required."}}',
        );
      await request.response.close();
    });

    final apiServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    var meConnections = 0;
    final firstMeSocketClosed = Completer<void>();
    final openSockets = <Socket>[];
    final apiServerSubscription = apiServer.listen((socket) {
      meConnections++;
      openSockets.add(socket);
      final attempt = meConnections;
      if (attempt == 1) {
        socket.listen(
          (_) {},
          onDone: () {
            if (!firstMeSocketClosed.isCompleted) {
              firstMeSocketClosed.complete();
            }
          },
        );
        return;
      }
      const body =
          '{"error":{"status":202,"code":10006,"description":"Update required."}}';
      socket.write(
        'HTTP/1.1 202 Accepted\r\n'
        'content-type: application/json\r\n'
        'content-length: ${body.length}\r\n'
        'connection: close\r\n\r\n'
        '$body',
      );
      unawaited(socket.flush().then((_) => socket.close()));
    });

    final upgradeTriggered = Completer<void>();
    var upgradeCalls = 0;
    late Blaze blaze;
    final upgradeGate = ApiUpgradeGate(
      onRequired: () {
        upgradeCalls++;
        blaze.stopForUpgrade();
        if (!upgradeTriggered.isCompleted) upgradeTriggered.complete();
      },
    );

    final client = Client(
      accessToken: 'test',
      httpLogLevel: null,
      interceptors: [
        InterceptorsWrapper(
          onError: (error, handler) {
            final mixinError = error is MixinApiError ? error.error : null;
            if (mixinError is MixinError && mixinError.code == oldVersion) {
              upgradeGate.require();
            }
            handler.next(error);
          },
        ),
      ],
    );
    client.dio.options.baseUrl = 'http://127.0.0.1:${apiServer.port}';
    final apiHttpClient = HttpClient();
    client.dio.httpClientAdapter = AbortableHttpClientAdapter(
      IOClient(apiHttpClient),
    );
    final wsHttpClient = HttpClient();

    addTearDown(() async {
      blaze.dispose();
      client.dio.close(force: true);
      apiHttpClient.close(force: true);
      wsHttpClient.close(force: true);
      for (final socket in openSockets) {
        socket.destroy();
      }
      await wsServerSubscription.cancel();
      await wsServer.close(force: true);
      await apiServerSubscription.cancel();
      await apiServer.close();
      await database.dispose();
    });

    await HttpOverrides.runZoned(() async {
      blaze = Blaze(
        'user',
        'session',
        base64Encode(List.filled(64, 1)),
        database,
        client,
        'test',
        'test-device',
        _UnusedAckJob(),
        _UnusedFloodJob(),
        loginByPhoneNumber: false,
        upgradeGate: upgradeGate,
        handshakeConfirmTimeout: const Duration(milliseconds: 100),
      );
      await blaze.connect();
      await firstMeSocketClosed.future.timeout(const Duration(seconds: 2));
      await upgradeTriggered.future.timeout(const Duration(seconds: 8));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(handshakeAttempts, 2);
      expect(meConnections, 2);
      expect(upgradeGate.isRequired, isTrue);
      expect(upgradeCalls, 1);
      expect(blaze.connectedStateStream.value, ConnectedState.disconnected);
    }, createHttpClient: (_) => _RedirectClient(wsHttpClient, wsServer.port));
  });
}

String? _tokenScope(String? authorization) => _tokenClaim(authorization, 'scp');

String? _tokenClaim(String? authorization, String claim) {
  final payload = authorization!.substring('Bearer '.length).split('.')[1];
  final json = utf8.decode(base64Url.decode(base64Url.normalize(payload)));
  return (jsonDecode(json) as Map<String, dynamic>)[claim] as String?;
}

class _RedirectClient implements HttpClient {
  new(this.delegate, this.port);
  final HttpClient delegate;
  final int port;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      delegate.openUrl(method, Uri.http('127.0.0.1:$port', url.path));

  @override
  set findProxy(String Function(Uri url)? value) {}

  @override
  String? get userAgent => delegate.userAgent;

  @override
  set userAgent(String? value) => delegate.userAgent = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AuthenticationAdapter implements HttpClientAdapter {
  new(this.confirmed, {required this.sessionValid});
  final bool sessionValid;
  final Completer<void> confirmed;
  int meRequests = 0;
  Completer<void>? responseGate;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/me') {
      meRequests++;
      if (!confirmed.isCompleted) confirmed.complete();
    }
    await responseGate?.future;
    if (sessionValid) {
      return ResponseBody.fromString(
        jsonEncode({
          'data': {
            'user_id': 'user',
            'identity_number': '123',
            'session_id': 'session',
            'created_at': '2026-01-01T00:00:00Z',
            for (final key in [
              'phone',
              'biography',
              'mute_until',
              'pin_token',
              'pin_token_base64',
              'code_id',
              'code_url',
              'device_status',
              'receive_message_source',
              'accept_conversation_source',
              'accept_search_source',
              'fiat_currency',
              'tip_key_base64',
            ])
              key: '',
            for (final key in [
              'is_verified',
              'is_scam',
              'has_safe',
              'has_pin',
              'has_emergency_contact',
            ])
              key: false,
            'transfer_notification_threshold': 0,
            'transfer_confirmation_threshold': 0,
            'tip_counter': 0,
          },
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    return ResponseBody.fromString(
      '{"error":{"status":401,"code":401,"description":"Unauthorized"}}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Uint8List _decodeWireData(String data) => base64.decode(base64.normalize(data));

class _WireSender extends Sender {
  new(SignalProtocol signal, Blaze blaze, Client client, Database db)
    : super(
        signal,
        blaze,
        client,
        'session',
        'user',
        db,
        upgradeGate: ApiUpgradeGate(),
      );

  final requests = <Object?>[];
  final encryptionSessions = [
    ('22222222-2222-4222-8222-222222222222', ed.generateKey()),
    ('33333333-3333-4333-8333-333333333333', ed.generateKey()),
  ];
  int syncCount = 0;

  @override
  Future<void> syncConversation(String conversationId) async {
    syncCount++;
    await database.participantSessionDao.insertAll([
      for (final (index, (sessionId, key)) in encryptionSessions.indexed)
        ParticipantSessionData(
          conversationId: conversationId,
          userId: index == 0 ? 'recipient' : 'user',
          sessionId: sessionId,
          publicKey: base64Encode(
            publicKeyToCurve25519(Uint8List.fromList(key.publicKey.bytes)),
          ),
        ),
    ]);
  }

  @override
  Future<MessageResult> deliver(BlazeMessage message) async {
    final result = await super.deliver(message);
    requests.add(message.toJson()['params']);
    return result;
  }
}

class _FixtureSignalProtocol extends SignalProtocol {
  new() : super('user');

  @override
  Future<CiphertextMessage> encryptSession(
    Uint8List content,
    String destination,
    int deviceId,
  ) async => _FixtureCiphertext();
}

class _FixtureCiphertext implements CiphertextMessage {
  @override
  int getType() => CiphertextMessage.whisperType;

  @override
  Uint8List serialize() => Uint8List.fromList([251, 255]);
}

// Answers /me as a valid session and every other request, such as the
// offset refresh after connecting, with an empty list.
class _ConnectedAdapter implements HttpClientAdapter {
  new(this.me);
  final _AuthenticationAdapter me;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    if (options.path == '/me') {
      return me.fetch(options, requestStream, cancelFuture);
    }
    return Future.syncValue(
      ResponseBody.fromString(
        '{"data":[]}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ),
    );
  }

  @override
  void close({bool force = false}) {}
}

class _OldVersionAdapter implements HttpClientAdapter {
  int meRequests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/me') {
      meRequests++;
    }
    return ResponseBody.fromString(
      '{"error":{"status":202,"code":10006,"description":"Update required."}}',
      202,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _UnusedAckJob implements AckJob {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnusedFloodJob implements FloodJob {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
