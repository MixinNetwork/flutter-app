import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' hide Key;
import 'package:intl/intl.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

import '../constants/constants.dart';
import 'logger.dart';
import 'platform.dart';
import 'property/setting_property.dart';
import 'proxy.dart';
import 'system/package_info.dart';

const tenSecond = Duration(seconds: 10);

const kRequestTimeStampKey = 'requestTimeStamp';
const kResponseTimeStampKey = 'responseTimeStamp';
const kResponseBodyReadFailedKey = 'responseBodyReadFailed';

Future<String>? _userAgentFuture;
Future<String?> _deviceId = getDeviceId();

Future<String> _getUserAgent() {
  final future = _userAgentFuture ??= generateUserAgent();
  return future.catchError((Object error, StackTrace stackTrace) {
    if (identical(_userAgentFuture, future)) {
      _userAgentFuture = null;
    }
    Error.throwWithStackTrace(error, stackTrace);
  });
}

class ApiUpgradeRequiredException implements Exception {
  const ApiUpgradeRequiredException();

  @override
  String toString() => 'API upgrade required';
}

class ApiUpgradeGate {
  ApiUpgradeGate({this._onRequired, this._canRequire});

  final void Function()? _onRequired;
  final bool Function()? _canRequire;
  bool _required = false;

  bool get isRequired => _required;

  void require() {
    if (_required || _canRequire?.call() == false) return;
    _required = true;
    _onRequired?.call();
  }

  DioException error(RequestOptions options) => DioException(
    requestOptions: options,
    type: DioExceptionType.cancel,
    error: const ApiUpgradeRequiredException(),
  );
}

Client createClient({
  required String userId,
  required String sessionId,
  required String privateKey,
  // Hive didn't support multi isolate.
  required bool loginByPhoneNumber,
  List<Interceptor> interceptors = const [],
  ApiUpgradeGate? upgradeGate,
}) {
  final client = Client(
    userId: userId,
    sessionId: sessionId,
    sessionPrivateKey: Key.fromBase64(privateKey),
    scp: loginByPhoneNumber ? scpFull : scp,
    dioOptions: BaseOptions(
      connectTimeout: tenSecond,
      receiveTimeout: tenSecond,
      sendTimeout: tenSecond,
      followRedirects: false,
    ),
    // ignore: avoid_redundant_argument_values
    httpLogLevel: kReleaseMode ? null : HttpLogLevel.all,
    jsonDecodeCallback: jsonDecode,
    interceptors: [
      if (upgradeGate != null)
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (upgradeGate.isRequired) {
              handler.reject(upgradeGate.error(options));
              return;
            }
            handler.next(options);
          },
          onError: (error, handler) {
            final mixinError = error is MixinApiError ? error.error : null;
            if (mixinError is MixinError && mixinError.code == oldVersion) {
              upgradeGate.require();
            }
            handler.next(error);
          },
        ),
      ...interceptors,
      InterceptorsWrapper(
        onRequest: (options, handler) {
          options.extra[kRequestTimeStampKey] = DateTime.now();
          handler.next(options);
        },
        onError: (e, handler) {
          final requestTimeStamp =
              e.requestOptions.extra[kRequestTimeStampKey] as DateTime?;
          DateTime? serverTimeStamp;

          final serverTime = int.tryParse(
            e.response?.headers.value('x-server-time') ?? '',
          );
          if (serverTime != null) {
            serverTimeStamp = DateTime.fromMicrosecondsSinceEpoch(
              serverTime ~/ 1000,
            );
          }
          final requestId = e.response?.headers.value('x-request-id') ?? '';
          w(
            'request error ${e.requestOptions.uri}, x-request-id = $requestId\n'
            'requestTimeStamp = ${requestTimeStamp?.outputFormat()} '
            'serverTimeStamp = ${serverTimeStamp?.outputFormat()} '
            'now = ${DateTime.now().outputFormat()}',
          );
          handler.next(e);
        },
      ),
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          options.headers['User-Agent'] = await _getUserAgent();
          options.headers['Mixin-Device-Id'] = await _deviceId;
          options.headers['Accept-Language'] =
              PlatformDispatcher.instance.locale.languageCode;
          handler.next(options);
        },
      ),
    ],
  );
  client.dio.transformer = _HttpErrorBodyTransformer(client.dio.transformer);
  return client;
}

class _HttpErrorBodyTransformer extends Transformer {
  _HttpErrorBodyTransformer(this._delegate);

  final Transformer _delegate;

  @override
  Future<String> transformRequest(RequestOptions options) =>
      _delegate.transformRequest(options);

  @override
  Future<dynamic> transformResponse(
    RequestOptions options,
    ResponseBody responseBody,
  ) async {
    responseBody.extra[kResponseTimeStampKey] = DateTime.now();
    final statusOk = options.validateStatus(responseBody.statusCode);
    if (!statusOk) {
      responseBody.stream = responseBody.stream.handleError(
        (Object error, StackTrace stackTrace) {
          responseBody.extra[kResponseBodyReadFailedKey] = true;
          Error.throwWithStackTrace(error, stackTrace);
        },
      );
    }
    try {
      return await _delegate.transformResponse(options, responseBody);
    } catch (_) {
      if (statusOk) rethrow;
      // Dio attaches the status and headers to its error after this returns.
      return null;
    }
  }
}

final _formatter = DateFormat('yyyy-MM-dd HH:mm:ss.SSS');

extension _DateTimeFormatter on DateTime {
  String outputFormat() => _formatter.format(this);
}

extension ClientExt on Client {
  void configProxySetting(SettingPropertyStorage settingProperties) {
    var proxyConfig = settingProperties.activatedProxy;
    settingProperties.addListener(() {
      final config = settingProperties.activatedProxy;
      if (config != proxyConfig) {
        proxyConfig = config;
        dio.applyProxy(config);
      }
    });
    dio.applyProxy(proxyConfig);
  }
}
