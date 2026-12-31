import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../constants/resources.dart';
import '../../db/database_event_bus.dart';
import '../../db/mixin_database.dart';
import '../../ui/home/conversation/conversation_focus.dart';
import '../../ui/home/conversation_info_destination.dart';
import '../../utils/extension/extension.dart';
import '../../utils/hook.dart';
import '../../utils/logger.dart';
import '../action_button.dart';
import '../avatar_view/avatar_view.dart';
import '../buttons.dart';
import '../conversation/badges_widget.dart';
import '../dialog.dart';
import '../high_light_text.dart';
import '../menu.dart';
import '../more_extended_text.dart';
import '../toast.dart';
import '../user_selector/conversation_selector.dart';

Future<void> showUserDialog(
  BuildContext context,
  String? userId, [
  String? identityNumber,
]) async {
  var _userId = userId;
  assert(_userId != null || identityNumber != null);

  final existed = await context.database.userDao.hasUser(
    _userId ?? identityNumber!,
  );
  if (existed) {
    Toast.dismiss();
    _userId ??=
        (await context.database.userDao.findMultiUserIdsByIdentityNumbers([
          identityNumber!,
        ])).first;
    await showMixinDialog(
      context: context,
      child: UserDialog(userId: _userId),
    );
    return;
  }

  showToastLoading();

  User? user;
  if (_userId != null) {
    user = (await context.accountServer.refreshUsers([
      _userId,
    ], force: true))?.firstOrNull;
  }

  if (user == null && identityNumber != null) {
    user = (await context.accountServer.updateUserByIdentityNumber(
      identityNumber,
    ))?.firstOrNull;
  }

  if (user == null) {
    showToastFailed(ToastError(context.l10n.userNotFound));
    return;
  }

  _userId ??= (await context.database.userDao.findMultiUserIdsByIdentityNumbers(
    [identityNumber!],
  )).first;

  Toast.dismiss();
  await showMixinDialog(
    context: context,
    child: UserDialog(userId: _userId, refreshUser: false),
  );
}

class UserDialog extends StatelessWidget {
  const new({
    required this.userId,
    super.key,
    this.refreshUser = true,
    this.showMainWindow,
  });

  final String userId;
  final bool refreshUser;
  final Future<BuildContext?> Function()? showMainWindow;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Row(
              children: [
                Spacer(),
                Padding(
                  padding: EdgeInsets.only(right: 12, top: 12),
                  child: MixinCloseButton(),
                ),
              ],
            ),
            _UserProfileLoader(
              userId,
              refreshUser: refreshUser,
              showMainWindow: showMainWindow,
            ),
          ],
        ),
      ),
    ],
  );
}

class _UserProfileLoader extends HookConsumerWidget {
  const new(this.userId, {this.refreshUser = true, this.showMainWindow});

  final String userId;
  final bool refreshUser;
  final Future<BuildContext?> Function()? showMainWindow;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accountServer = context.accountServer;
    final user = useMemoizedStream(
      () => accountServer.database.userDao
          .userById(userId)
          .watchSingleOrNullWithStream(
            eventStreams: [
              DataBaseEventBus.instance.watchUpdateUserStream([userId]),
            ],
            duration: kDefaultThrottleDuration,
          ),
      keys: [userId],
    ).data;

    useEffect(() {
      if (refreshUser) {
        accountServer.refreshUsers([userId], force: true);
      }
    }, [userId, refreshUser]);

    if (user == null) return const SizedBox();
    return _UserProfileBody(user: user, showMainWindow: showMainWindow);
  }
}

class _UserProfileBody extends StatelessWidget {
  const new({required this.user, this.showMainWindow});

  final User user;
  final Future<BuildContext?> Function()? showMainWindow;

  @override
  Widget build(BuildContext context) {
    final anonymous = user.identityNumber == '0';
    final biographyIsNotEmpty = !(user.biography?.isEmpty ?? true);

    final isDeactivated = user.isDeactivated ?? false;
    return AnimatedSize(
      duration: const Duration(milliseconds: 150),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AltCopyLink(
            link: 'mixin://users/${user.userId}',
            child: AvatarWidget(
              size: 90,
              avatarUrl: user.avatarUrl,
              userId: user.userId,
              name: user.fullName,
            ),
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: CustomSelectableArea(
                    child: CustomText(
                      user.fullName ?? '',
                      style: TextStyle(
                        color: context.theme.text,
                        fontSize: 16,
                        height: 1,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
                BadgesWidget(
                  verified: user.isVerified ?? false,
                  isBot: !anonymous && user.appId != null,
                  membership: user.membership,
                ),
              ],
            ),
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!anonymous)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: CustomSelectableText(
                    context.l10n.contactMixinId(user.identityNumber),
                    style: TextStyle(
                      color: context.theme.secondaryText,
                      fontSize: 12,
                    ),
                  ),
                ),
              if (!anonymous && user.isStranger && !isDeactivated)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: _AddToContactsButton(user: user),
                ),
              if (biographyIsNotEmpty && !isDeactivated)
                Padding(
                  padding: const EdgeInsets.only(top: 20),
                  child: _BioText(biography: user.biography ?? ''),
                ),
              if (isDeactivated)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 12,
                  ),
                  alignment: Alignment.center,
                  margin: const EdgeInsets.only(top: 20, right: 20, left: 20),
                  decoration: BoxDecoration(
                    color: context.theme.listSelected,
                    borderRadius: const BorderRadius.all(Radius.circular(8)),
                  ),
                  child: Text(
                    context.l10n.userDeleteHint,
                    style: TextStyle(color: context.theme.red),
                  ),
                ),
              if (!anonymous)
                Padding(
                  padding: const EdgeInsets.only(top: 24),
                  child: _UserProfileButtonBar(
                    user: user,
                    showMainWindow: showMainWindow,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 56),
        ],
      ),
    );
  }
}

class AltCopyLink extends HookWidget {
  const new({required this.link, required this.child, super.key});

  final String? link;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final copyOnTap = useRef(false);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        copyOnTap.value =
            link != null &&
            HardwareKeyboard.instance.logicalKeysPressed.hasAltKey;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapCancel: () {
          copyOnTap.value = false;
        },
        onTap: () {
          if (!copyOnTap.value) return;
          copyOnTap.value = false;
          final text = link;
          if (text == null) return;
          Clipboard.setData(ClipboardData(text: text));
          showToastSuccessful(context: context);
        },
        child: child,
      ),
    );
  }
}

class _BioText extends StatelessWidget {
  const new({required this.biography});

  final String biography;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(maxHeight: 120, minWidth: 160),
    child: SingleChildScrollView(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 36),
        child: MoreExtendedText(
          biography,
          style: TextStyle(
            color: context.theme.text,
            fontSize: 14,
            height: 1.5,
          ),
        ),
      ),
    ),
  );
}

class _AddToContactsButton extends StatelessWidget {
  const new({required this.user});

  final User user;

  @override
  Widget build(BuildContext context) => DialogAddOrJoinButton(
    onTap: () {
      assert(user.fullName != null, ' username should not be null.');
      runFutureWithToast(
        context.accountServer.addUser(user.userId, user.fullName),
      );
    },
    title: Text(
      user.isBot
          ? context.l10n.addBotWithPlus
          : context.l10n.addContactWithPlus,
      style: TextStyle(fontSize: 12, color: context.theme.accent),
    ),
  );
}

class _UserProfileButtonBar extends StatelessWidget {
  const new({required this.user, this.showMainWindow});

  final User user;
  final Future<BuildContext?> Function()? showMainWindow;

  /// Where the buttons act: this dialog, or the main window once the dialog
  /// is closed when it is shown in a browser window.
  Future<BuildContext?> _actionContext(BuildContext context) async {
    final show = showMainWindow;
    if (show == null) return context;
    Navigator.pop(context);
    final main = await show();
    return main != null && main.mounted ? main : null;
  }

  @override
  Widget build(BuildContext context) {
    final isSelf = user.userId == context.accountServer.userId;
    final children = [
      ActionButton(
        name: Resources.assetsImagesInviteShareSvg,
        size: 30,
        onTap: () async {
          final target = await _actionContext(context);
          if (target == null) return;
          await shareUser(target, user);
        },
        color: context.theme.icon,
      ),
      if (!isSelf)
        ActionButton(
          name: Resources.assetsImagesChatSmallSvg,
          size: 30,
          onTap: () async {
            if (user.userId == context.accountServer.userId) {
              // skip self.
              return;
            }
            final target = await _actionContext(context);
            if (target == null) return;
            await ConversationFocus.selectUser(target, user.userId);
            if (target == context) Navigator.pop(context);
          },
          color: context.theme.icon,
        ),
      if (!isSelf)
        ActionButton(
          name: Resources.assetsImagesInformationSvg,
          size: 30,
          onTap: () async {
            final target = await _actionContext(context);
            if (target == null) return;
            await ConversationFocus.selectUser(
              target,
              user.userId,
              initialChatSidePage: ConversationInfoDestination.infoPage,
            );
            if (target == context) Navigator.pop(context);
          },
          color: context.theme.icon,
        ),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 45),
      child: Row(
        mainAxisAlignment: children.length == 1
            ? MainAxisAlignment.center
            : MainAxisAlignment.spaceBetween,
        children: children,
      ),
    );
  }
}

/// Selects a conversation and shares the user's contact card.
Future<void> shareUser(BuildContext context, User user) async {
  final result = await showConversationSelector(
    context: context,
    singleSelect: true,
    title: context.l10n.shareContact,
    onlyContact: false,
    action: CustomPopupMenuButton(
      alignment: Alignment.bottomCenter,
      itemBuilder: (context) => [
        CustomPopupMenuItem(
          icon: Resources.assetsImagesContextMenuCopySvg,
          title: context.l10n.copyLink,
          value: null,
        ),
      ],
      onSelected: (_) async {
        final codeUrl = user.codeUrl;
        if (codeUrl == null) {
          e('codeUrl is null: $user');
          return;
        }
        i('share contact ${user.userId} $codeUrl');
        await Clipboard.setData(ClipboardData(text: codeUrl));
      },
      color: context.theme.icon,
      icon: Resources.assetsImagesInviteShareSvg,
    ),
  );

  if (!context.mounted || result == null || result.isEmpty) return;
  final conversationId = result.first.conversationId;

  await runFutureWithToast(
    context.accountServer.sendContactMessage(
      user.userId,
      user.fullName,
      result.first.encryptCategory!,
      conversationId: conversationId,
      recipientId: result.first.userId,
    ),
  );
}
