import 'dart:math' as math;

import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart'
    hide ChangeNotifierProvider, Provider;
import 'package:material_ui/material_ui.dart';
import 'package:mixin_bot_sdk_dart/mixin_bot_sdk_dart.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../../account/account_server.dart';
import '../../blaze/blaze.dart';
import '../../utils/audio_message_player/audio_message_service.dart';
import '../../utils/device_transfer/device_transfer_widget.dart';
import '../../utils/extension/extension.dart';
import '../../utils/hook.dart';
import '../../utils/platform.dart';
import '../../utils/system/package_info.dart';
import '../../utils/system/text_input.dart';
import '../../widgets/automatic_keep_alive_client_widget.dart';
import '../../widgets/dialog.dart';
import '../../widgets/empty.dart';
import '../../widgets/protocol_handler.dart';
import '../../widgets/slack_width_box.dart';
import '../../widgets/toast.dart';
import '../landing/landing.dart';
import '../provider/conversation_provider.dart';
import '../provider/major_navigation_provider.dart';
import '../provider/multi_auth_provider.dart';
import '../provider/setting_provider.dart';
import '../provider/slide_category_provider.dart';
import '../setting/setting_page.dart';
import '../wallet/wallet_page.dart';
import 'app_update_item.dart';
import 'command_palette_wrapper.dart';
import 'conversation/conversation_hotkey.dart';
import 'conversation/conversation_page.dart';
import 'desktop_shell_layout.dart';
import 'left_rail_controller.dart';
import 'route/major_navigator.dart';
import 'slide_page.dart';

final _conversationPageKey = GlobalKey();

class HomePage extends HookConsumerWidget {
  const new({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final localTimeError =
        useMemoizedStream(
          () => context.accountServer.connectedStateStream
              .map((event) => event == ConnectedState.hasLocalTimeError)
              .distinct(),
          keys: [context.accountServer],
        ).data ??
        false;

    final isEmptyUserName = ref.watch(
      authAccountProvider.select((value) => value?.fullName?.isEmpty ?? true),
    );

    final updateRequired =
        useMemoizedStream(
          () => context.accountServer.isUpdateRequired,
          keys: [context.accountServer],
        ).data ??
        false;

    return DeviceTransferHandlerWidget(
      child: CommandPaletteWrapper(
        child: ConversationHotKey(
          child: Stack(
            fit: StackFit.expand,
            children: [
              // An animation below a LayoutBuilder makes it lay out again, and
              // each layout repaints up to the nearest repaint boundary.
              RepaintBoundary(
                child: LayoutBuilder(
                  builder: (context, constraints) =>
                      _HomePage(constraints: constraints),
                ),
              ),
              if (isEmptyUserName) const _SetupNameWidget(),
              if (localTimeError) const _LocalTimeError(),
              if (updateRequired) const _RequiredUpdateWidget(),
            ],
          ),
        ),
      ),
    );
  }
}

class _RequiredUpdateWidget extends HookWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final info = useMemoizedFuture(getPackageInfo, null).data;
    return Material(
      color: context.theme.background,
      child: Stack(
        children: [
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  context.l10n.updateMixin,
                  style: TextStyle(color: context.theme.text, fontSize: 16),
                ),
                const SizedBox(height: 10),
                Text(
                  context.l10n.updateMixinDescription(info?.version ?? ''),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: context.theme.text, fontSize: 14),
                ),
                const SizedBox(height: 32),
                AppUpdateButton(
                  onNoUpdate: () async {
                    await launchUrlString('https://mixin.one/messenger');
                  },
                ),
              ],
            ),
          ),
          const Positioned(bottom: 16, right: 16, child: VersionInfoWidget()),
        ],
      ),
    );
  }
}

class _LocalTimeError extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) => HookBuilder(
    builder: (context) {
      final loading = useState(false);
      return Material(
        color: context.theme.background,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                context.l10n.loadingTime,
                style: TextStyle(color: context.theme.text, fontSize: 16),
              ),
              const SizedBox(height: 24),
              if (loading.value)
                CircularProgressIndicator(color: context.theme.accent),
              if (!loading.value)
                MixinButton(
                  onTap: () async {
                    final server = context.accountServer;
                    loading.value = true;
                    try {
                      await server.reconnectBlaze();
                    } catch (error) {
                      if (context.mounted &&
                          server.startupState.value ==
                              AccountStartupState.clockError) {
                        showToastFailed(
                          error is MixinApiError && error.error is MixinError
                              ? error
                              : ToastError(context.l10n.errorNetworkTaskFailed),
                          context: context,
                        );
                      }
                    } finally {
                      if (context.mounted) loading.value = false;
                    }
                  },
                  child: Text(context.l10n.continueText),
                ),
            ],
          ),
        ),
      );
    },
  );
}

class _SetupNameWidget extends HookConsumerWidget {
  const new();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final textEditingController = useMemoized(EmojiTextEditingController.new);
    final textEditingValue = useValueListenable(textEditingController);
    return Scaffold(
      backgroundColor: context.theme.background,
      body: Center(
        child: AlertDialogLayout(
          title: Text(context.l10n.editName),
          content: DialogTextField(
            textEditingController: textEditingController,
            hintText: context.l10n.name,
            maxLength: 40,
          ),
          actions: [
            MixinButton(
              disable: textEditingValue.text.trim().isEmpty,
              onTap: () async {
                showToastLoading();
                try {
                  await context.accountServer.updateAccount(
                    fullName: textEditingController.text.trim(),
                  );
                } on MixinApiError catch (error) {
                  final mixinError = error.error! as MixinError;
                  showToastFailed(
                    ToastError(mixinError.toDisplayString(context)),
                  );
                  return;
                } catch (error) {
                  showToastFailed(null);
                  return;
                }
                showToastSuccessful();
              },
              child: Text(context.l10n.confirm),
            ),
          ],
        ),
      ),
    );
  }
}

class _HomePage extends HookConsumerWidget {
  const new({required this.constraints});

  final BoxConstraints constraints;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final userCollapse = ref.watch(
      settingProvider.select((value) => value.collapsedSidebar),
    );

    final shellLayout = DesktopShellLayout.resolve(
      maxWidth: constraints.maxWidth,
      userCollapse: userCollapse,
      isPhone: kPlatformIsIphone,
    );

    final leftRailController = useMemoized(
      () => LeftRailController(shellLayout),
    );

    final hasDrawer = useListenable(leftRailController);

    // The rail widths the current animation moves between.
    final railFrom = useRef(shellLayout.slideWidth);
    final railTo = useRef(shellLayout.slideWidth);
    if (railTo.value != shellLayout.slideWidth) {
      railFrom.value = railTo.value;
      railTo.value = shellLayout.slideWidth;
    }
    final slidePage = SlidePage(showCollapse: shellLayout.showCollapseControl);

    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: leftRailController),
        Provider(
          create: (context) => AudioMessagePlayService(context.accountServer),
          dispose: (context, service) => service.dispose(),
        ),
      ],
      child: Scaffold(
        backgroundColor: context.theme.primary,
        drawerEnableOpenDragGesture: false,
        drawer: hasDrawer.value && shellLayout.hasDrawer
            ? Drawer(
                child: Container(
                  width: kSlidePageMaxWidth,
                  color: context.theme.primary,
                  child: const SlidePage(showCollapse: false),
                ),
              )
            : null,
        body: SafeArea(
          child: AppProtocolHandler(
            child: TweenAnimationBuilder(
              tween: Tween<double>(end: shellLayout.slideWidth),
              duration: const Duration(milliseconds: 200),
              onEnd: () => leftRailController.sync(shellLayout),
              // Built once, so the frames of the animation only lay them out.
              child: RepaintBoundary(
                child: MajorNavigator(
                  switchWidth: DesktopShellLayout.mainRouteSwitchWidth,
                  leftPage: MaterialPage(
                    key: const ValueKey('center'),
                    name: 'center',
                    child: SizedBox(
                      key: _conversationPageKey,
                      width: kConversationListWidth,
                      child: const _CenterPage(),
                    ),
                  ),
                  rightEmptyPage: MaterialPage(
                    key: const ValueKey('empty'),
                    name: 'empty',
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: context.theme.chatBackground,
                      ),
                      child: const _EmptyPage(),
                    ),
                  ),
                ),
              ),
              builder: (context, value, navigator) {
                final animating = value != shellLayout.slideWidth;
                // The widest the rail gets in this animation, and the
                // narrowest, so neither side lays out again in each frame.
                final widest = math.max(railFrom.value, railTo.value);
                final narrowest = math.min(railFrom.value, railTo.value);
                return Row(
                  // Tight constraints make the navigator's LayoutBuilder a
                  // relayout boundary, and the repaint boundary keeps the rail
                  // and the scaffold out of its repaints.
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: value,
                      child: value == 0
                          ? null
                          // The rail keeps its expanded layout while it
                          // collapses or expands, and the clip shows the
                          // part that fits; it changes layout at the end.
                          : ClipRect(
                              child: OverflowBox(
                                alignment: Alignment.centerLeft,
                                minWidth: kSlidePageMinWidth,
                                maxWidth: animating
                                    ? math.max(widest, kSlidePageMinWidth)
                                    : shellLayout.slideMaxWidth,
                                child: slidePage,
                              ),
                            ),
                    ),
                    Expanded(
                      // The pages keep the width they have when the rail is
                      // narrowest, and the rail covers or reveals their edge.
                      child: SlackWidthBox(
                        slack: animating ? math.max(0, value - narrowest) : 0,
                        child: navigator,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyPage extends ConsumerWidget {
  const new();

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      ref.watch(
        slideCategoryStateProvider.select(
          (value) => value.type.hasConversations,
        ),
      )
      ? Empty(text: context.l10n.pickAConversation)
      : const SizedBox.shrink();
}

class _CenterPage extends HookConsumerWidget {
  const new();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final routeMode = DesktopShellLayout.mainRouteModeOf(context);
    final type = ref.watch(
      slideCategoryStateProvider.select((value) => value.type),
    );
    // Builds the wallet only after the user opens it, so that it does not
    // query or sync for users who never open it.
    final walletOpened = useRef(false);
    if (type == SlideCategoryType.wallet) walletOpened.value = true;

    ref.listen(slideCategoryStateProvider, (previous, next) {
      final majorNavigationNotifier = context.providerContainer.read(
        majorNavigationProvider.notifier,
      );

      if (!next.type.hasConversations && !routeMode) {
        ref.read(conversationProvider.notifier).unselected();
      }
      majorNavigationNotifier.syncCategory(next.type, routeMode: routeMode);
    });

    return RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.theme.primary,
          border: Border(right: BorderSide(color: context.theme.divider)),
        ),
        child: IndexedStack(
          index: switch (type) {
            SlideCategoryType.setting => 1,
            SlideCategoryType.wallet => 2,
            _ => 0,
          },
          sizing: StackFit.expand,
          children: [
            const AutomaticKeepAliveClientWidget(child: ConversationPage()),
            const AutomaticKeepAliveClientWidget(child: SettingPage()),
            if (walletOpened.value)
              const AutomaticKeepAliveClientWidget(child: WalletPage())
            else
              const SizedBox.shrink(),
          ],
        ),
      ),
    );
  }
}
