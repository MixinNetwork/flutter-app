import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_app/constants/brightness_theme_data.dart';
import 'package:flutter_app/db/dao/token_dao.dart';
import 'package:flutter_app/generated/l10n.dart';
import 'package:flutter_app/ui/wallet/wallet_page.dart';
import 'package:flutter_app/ui/wallet/wallet_widgets.dart';
import 'package:flutter_app/widgets/brightness_observer.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    hide GlobalCupertinoLocalizations, GlobalMaterialLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

WalletTokenItem _token(String symbol) => WalletTokenItem(
  assetId: symbol.toLowerCase(),
  kernelAssetId: 'k-${symbol.toLowerCase()}',
  symbol: symbol,
  name: symbol,
  iconUrl: '',
  priceUsd: '1',
  changeUsd: '0',
  chainId: 'chain',
  confirmations: 1,
  dust: '0',
  balance: '10',
  hidden: true,
);

Widget _body(List<WalletTokenItem> tokens) => MaterialApp(
  localizationsDelegates: const [
    Localization.delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ],
  supportedLocales: Localization.delegate.supportedLocales,
  locale: const Locale('en'),
  home: BrightnessData(
    value: 0,
    brightnessThemeData: lightBrightnessThemeData,
    child: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 400,
        height: 400,
        child: HiddenTokensBody(
          tokens: tokens,
          itemBuilder: (context, token) =>
              Align(alignment: Alignment.centerLeft, child: Text(token.symbol)),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('a single hidden token stays at the top', (tester) async {
    await tester.pumpWidget(_body([_token('DOGE')]));
    await tester.pumpAndSettle();

    final rowTop = tester
        .getTopLeft(find.byType(AnimatedRows<WalletTokenItem>))
        .dy;
    expect(rowTop, 0);
  });

  testWidgets('the empty state stays centered', (tester) async {
    await tester.pumpWidget(_body(const []));
    await tester.pumpAndSettle();

    final bodyRect = tester.getRect(find.byType(HiddenTokensBody));
    final textCenter = tester.getCenter(find.text('No hidden assets'));
    expect(textCenter.dy, closeTo(bodyRect.center.dy, 40));
  });
}
