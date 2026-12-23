import 'package:drift/native.dart';
import 'package:flutter_app/account/account_server.dart';
import 'package:flutter_app/db/database.dart';
import 'package:flutter_app/db/fts_database.dart';
import 'package:flutter_app/db/mixin_database.dart' hide Fiat;
import 'package:flutter_app/ui/provider/account_server_provider.dart';
import 'package:flutter_app/ui/provider/multi_auth_provider.dart';
import 'package:flutter_app/ui/provider/transfer_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

class _FakeAccount extends Fake implements Account {
  @override
  String get fiatCurrency => 'EUR';
}

class _FakeAccountServer extends Fake implements AccountServer {
  new(this.database);

  @override
  final Database database;
}

class _ReadyAccountServer extends AccountServerOpener {
  new(Database database) {
    state = AsyncValue.data(_FakeAccountServer(database));
  }
}

void main() {
  test('a missing rate is null, and an update does not remove it', () async {
    final database = Database(
      MixinDatabase(NativeDatabase.memory()),
      FtsDatabase(NativeDatabase.memory()),
    );
    addTearDown(database.dispose);
    final container = ProviderContainer(
      overrides: [
        accountServerProvider.overrideWith(
          (ref) => _ReadyAccountServer(database),
        ),
        multiAuthStateNotifierProvider.overrideWith(
          (ref) => MultiAuthStateNotifier(
            MultiAuthState(
              auths: {AuthState(account: _FakeAccount(), privateKey: '')},
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final rates = <AsyncValue<double?>>[];
    container.listen(fiatRateProvider, (_, rate) => rates.add(rate));

    await pumpEventQueue();
    expect(rates.single.hasValue, isTrue);
    expect(rates.single.value, isNull);

    for (final rate in [0.8, 0.9]) {
      await database.fiatDao.insertAllSdkFiat([Fiat(code: 'EUR', rate: rate)]);
      await pumpEventQueue();
    }
    expect([for (final rate in rates) rate.value], [null, 0.8, 0.9]);
  });
}
