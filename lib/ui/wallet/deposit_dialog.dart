import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';

import '../../account/deposit_entry.dart';
import '../../constants/icon_fonts.dart';
import '../../db/dao/token_dao.dart';
import '../../utils/extension/extension.dart';
import '../../utils/hook.dart';
import '../../widgets/action_button.dart';
import '../../widgets/buttons.dart';
import '../../widgets/dialog.dart';
import '../../widgets/message/item/transfer/transfer_page.dart';
import '../../widgets/qr_code.dart';
import '../../widgets/toast.dart';
import '../provider/wallet_provider.dart';
import 'wallet_widgets.dart';

const _ethereumChainId = '43d61dcd-e413-450d-80b8-101d5e903357';
const _lightningChainId = '59c09123-95cc-3ffd-a659-0f9169074cee';
const _rippleChainId = '23dfb5a5-5d7b-48b6-905f-3970e3176e27';
const _tronChainId = '25dabac5-056a-48ff-b9f9-f67395dc407c';

const _networkTokenChainIds = {
  '6cfe566e-4aad-470b-8c9a-2fd35b49c68d', // EOS
  '64692c23-8971-4cf4-84a7-4dd1271dd887', // Solana
  '1949e683-6a08-49e2-b087-d6b72398588f', // BNB Smart Chain
  '3fb612c5-6844-3979-ae4a-5a84e79da870', // Base
  _rippleChainId,
  'b7938396-3f94-4e0a-9179-d3440718156f', // Polygon
  'eea900a8-b327-488c-8d8d-1428702fe240', // MobileCoin
  'ef660437-d915-4e27-ad3f-632bfb6ba0ee', // TON
  '1f67ac58-87ba-3571-9781-e9413c046f34', // Avalanche C-Chain
  '36d23d9e-bf4e-3ede-a12d-26f1f1f9fd2f', // HyperEVM
  '37f5a4d1-905f-3b34-8291-c37438c7dcfc', // X Layer
  'b304e03d-d004-3102-875b-8266f8407a1a', // Robinhood
};

String _depositSupporting(BuildContext context, WalletTokenItem token) {
  final l10n = context.l10n;
  return switch (token.chainId) {
    _ethereumChainId => l10n.depositTipEth,
    _tronChainId => l10n.depositTipTrx,
    _lightningChainId => l10n.depositTipLightning,
    final id
        when _networkTokenChainIds.contains(id) && token.chainName != null =>
      l10n.depositSupportingTokenOfNetwork(token.chainName!),
    _ => l10n.depositSupportingSingleToken(token.symbol),
  };
}

Future<void> showDepositDialog(BuildContext context, String assetId) =>
    showMixinDialog(
      context: context,
      backgroundColor: context.theme.background,
      child: _DepositDialog(assetId: assetId),
    );

class _DepositDialog extends HookConsumerWidget {
  const new({required this.assetId});

  final String assetId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final token = ref.watch(walletTokenProvider(assetId)).valueOrNull;
    final client = context.accountServer.client;
    final chainId = token?.chainId;
    final entry = useMemoizedFuture<SafeDepositEntry?>(
      () => chainId == null
          ? Future.value()
          : fetchDepositEntryRetrying(
              client,
              chainId: chainId,
              assetId: assetId,
              isActive: () => context.mounted,
            ),
      null,
      keys: [chainId],
    );

    final data = entry.data;
    final error = entry.error;
    final tag = data?.tag;
    final hasTag = tag != null && tag.isNotEmpty;
    final usesTag = token?.assetId == _rippleChainId;
    final supporting = token != null
        ? _depositSupporting(context, token)
        : null;

    return SizedBox(
      width: 400,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 12, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    context.l10n.depositToken(token?.symbol ?? ''),
                    style: TextStyle(
                      color: context.theme.text,
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const MixinCloseButton(),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  if (hasTag) ...[
                    _EntryCard(
                      label: usesTag ? context.l10n.tag : context.l10n.memo,
                      value: tag,
                      warning: usesTag
                          ? context.l10n.depositTagNotice
                          : context.l10n.depositMemoNotice,
                      token: token,
                      error: null,
                    ),
                  ],
                  _EntryCard(
                    label: context.l10n.address,
                    value: data?.destination,
                    warning: hasTag
                        ? (usesTag
                              ? context.l10n.depositTagAddressNotice(
                                  token?.symbol ?? '',
                                )
                              : context.l10n.depositMemoAddressNotice(
                                  token?.symbol ?? '',
                                ))
                        : null,
                    supporting: supporting,
                    token: token,
                    error: error,
                  ),
                  if (token != null)
                    _Notes(
                      token: token,
                      identityNumber: context.accountServer.identityNumber,
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The card of one deposit value, laid out as on iOS: the label and the
/// value, the QR code with the token icon, and the copy action. Its size
/// does not change when the value loads.
class _EntryCard extends StatelessWidget {
  const new({
    required this.label,
    required this.value,
    required this.token,
    required this.error,
    this.warning,
    this.supporting,
  });

  final String label;
  final String? value;
  final String? warning;
  final String? supporting;
  final WalletTokenItem? token;
  final Object? error;

  @override
  Widget build(BuildContext context) {
    final value = this.value;
    final error = this.error;
    final token = this.token;
    return WalletCard(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              label,
              style: TextStyle(
                color: context.theme.secondaryText,
                fontSize: 14,
              ),
            ),
            const SizedBox(height: 8),
            // A long address, such as MobileCoin's, grows the card in one
            // motion instead of a jump.
            AnimatedSize(
              duration: kWalletMotion,
              curve: kWalletCurve,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: kWalletMotion,
                layoutBuilder: (current, previous) =>
                    Stack(children: [...previous, ?current]),
                child: SelectionArea(
                  key: ValueKey(value),
                  child: Text.rich(
                    TextSpan(
                      text: value ?? '',
                      children: [
                        if (value != null)
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Padding(
                              padding: const EdgeInsetsDirectional.only(
                                start: 4,
                              ),
                              // Keeps the button out of the selection and
                              // its text cursor.
                              child: SelectionContainer.disabled(
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: Tooltip(
                                    message: context.l10n.copy,
                                    child: ActionButton(
                                      size: 18,
                                      padding: const EdgeInsets.all(2),
                                      onTap: () async {
                                        await Clipboard.setData(
                                          ClipboardData(text: value),
                                        );
                                        if (context.mounted) {
                                          showToastSuccessful(context: context);
                                        }
                                      },
                                      child: Icon(
                                        IconFonts.copy,
                                        size: 18,
                                        color: context.theme.icon,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    style: TextStyle(
                      color: context.theme.text,
                      // As on iOS, a longer value uses a smaller size.
                      fontSize: switch (value?.length ?? 0) {
                        > 120 => 12,
                        > 100 => 14,
                        _ => 16,
                      },
                      height: 1.35,
                    ),
                  ),
                ),
              ),
            ),
            if (warning != null) ...[
              const SizedBox(height: 8),
              Text(
                warning!,
                style: TextStyle(color: context.theme.red, fontSize: 13),
              ),
            ],
            const SizedBox(height: 24),
            Center(
              child: SizedBox.square(
                dimension: 200,
                child: AnimatedSwitcher(
                  duration: kWalletMotion,
                  switchInCurve: kWalletCurve,
                  child: value != null
                      ? Stack(
                          key: ValueKey(value),
                          alignment: Alignment.center,
                          children: [
                            ClipRRect(
                              borderRadius: const BorderRadius.all(
                                Radius.circular(8),
                              ),
                              child: QrCode(data: value, dimension: 200),
                            ),
                            if (token != null)
                              Container(
                                width: 48,
                                height: 48,
                                alignment: Alignment.center,
                                decoration: const BoxDecoration(
                                  color: Colors.white,
                                  shape: BoxShape.circle,
                                ),
                                child: SymbolIconWithBorder(
                                  symbolUrl: token.iconUrl,
                                  chainUrl: token.chainIconUrl,
                                  size: 40,
                                  chainSize: 12,
                                ),
                              ),
                          ],
                        )
                      : error != null
                      ? Center(
                          key: const ValueKey('error'),
                          child: Text(
                            ToastError.errorToString(context, error),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: context.theme.red,
                              fontSize: 14,
                            ),
                          ),
                        )
                      : const Center(
                          key: ValueKey('loading'),
                          child: SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                ),
              ),
            ),
            if (supporting != null) ...[
              const SizedBox(height: 16),
              Text(
                supporting!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: context.theme.secondaryText,
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

class _Notes extends StatelessWidget {
  const new({required this.token, required this.identityNumber});

  final WalletTokenItem token;
  final String identityNumber;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final lightningAddress = '$identityNumber@mixin.id';
    return WalletCard(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 20,
          children: [
            if (token.chainId == _lightningChainId)
              _InfoItem(
                label: l10n.lightningAddress,
                value: lightningAddress,
                onCopy: () async {
                  await Clipboard.setData(
                    ClipboardData(text: lightningAddress),
                  );
                  if (context.mounted) {
                    showToastSuccessful(context: context);
                  }
                },
              ),
            _InfoItem(
              label: l10n.asset,
              value: '${token.name} (${token.symbol})',
            ),
            if (token.chainName != null)
              _InfoItem(label: l10n.network, value: token.chainName!),
            _InfoItem(
              label: l10n.minimumDeposit,
              value: '${token.dust.numberFormat()} ${token.symbol}',
            ),
            _InfoItem(
              label: l10n.blockConfirmations,
              value: '${token.confirmations}',
              tooltip: l10n.depositConfirmation(
                token.confirmations,
                token.confirmations,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoItem extends StatelessWidget {
  const new({
    required this.label,
    required this.value,
    this.tooltip,
    this.onCopy,
  });

  final String label;
  final String value;
  final String? tooltip;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label.toUpperCase(),
            style: TextStyle(color: context.theme.secondaryText, fontSize: 14),
          ),
          if (tooltip != null) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: tooltip,
              child: Icon(
                Icons.info_outline,
                size: 16,
                color: context.theme.secondaryText,
              ),
            ),
          ],
        ],
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: SelectionArea(
              child: Text(
                value,
                style: TextStyle(color: context.theme.text, fontSize: 16),
              ),
            ),
          ),
          if (onCopy != null)
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Tooltip(
                message: context.l10n.copy,
                child: ActionButton(
                  size: 18,
                  padding: const EdgeInsets.all(2),
                  onTap: onCopy,
                  child: Icon(
                    IconFonts.copy,
                    size: 18,
                    color: context.theme.icon,
                  ),
                ),
              ),
            ),
        ],
      ),
    ],
  );
}
