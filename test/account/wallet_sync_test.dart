import 'package:decimal/decimal.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_app/account/wallet_sync.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart' hide SafeSnapshot;
import 'package:flutter_test/flutter_test.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

SafeUtxoOutput _output(String asset, String amount, {String? inscription}) =>
    SafeUtxoOutput(
      outputId: '',
      transactionHash: '',
      outputIndex: 0,
      asset: asset,
      sequence: 0,
      amount: amount,
      mask: '',
      keys: const [],
      receivers: const [],
      receiversHash: '',
      receiversThreshold: 1,
      extra: '',
      state: 'unspent',
      createdAt: '',
      updatedAt: '',
      signedBy: '',
      signedAt: '',
      spentAt: '',
      inscriptionHash: inscription,
    );

void main() {
  test('a sync asked for during a failed sync still runs', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    addTearDown(database.dispose);
    var requests = 0;
    final sync = WalletSync(
      client: Client(
        interceptors: [
          InterceptorsWrapper(
            onRequest: (options, handler) {
              requests++;
              handler.reject(DioException(requestOptions: options));
            },
          ),
        ],
      ),
      database: database,
      userId: 'me',
      refreshUsers: (_) async {},
    );

    await Future.wait([sync.syncBalances(), sync.syncBalances()]);
    expect(requests, 2);
    await sync.syncBalances();
    expect(requests, 3, reason: 'no retry without another call');
  });

  test('sums the outputs of each asset without rounding', () {
    final balances = <String, Decimal>{};
    sumOutputs(balances, [_output('a', '0.1'), _output('b', '5')]);
    sumOutputs(balances, [_output('a', '0.2')]);
    expect(balances.map((k, v) => MapEntry(k, v.toString())), {
      'a': '0.3',
      'b': '5',
    });
  });

  test('skips outputs that hold an inscription', () {
    final balances = <String, Decimal>{};
    sumOutputs(balances, [
      _output('a', '1'),
      _output('a', '0.00000001', inscription: 'hash'),
      _output('a', '2', inscription: ''),
    ]);
    expect(balances['a'].toString(), '3');
  });
}
