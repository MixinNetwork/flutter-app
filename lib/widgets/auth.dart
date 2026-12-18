import 'dart:async';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_svg/svg.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:local_auth/local_auth.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mixin_logger/mixin_logger.dart';
import 'package:pin_code_fields/pin_code_fields.dart';
import 'package:rxdart/rxdart.dart';
import 'package:vector_graphics/vector_graphics_compat.dart'
    show RenderingStrategy;

import '../account/security_key_value.dart';
import '../constants/resources.dart';
import '../ui/provider/account_server_provider.dart';
import '../utils/app_lifecycle.dart';
import '../utils/authentication.dart';
import '../utils/event_bus.dart';
import '../utils/extension/extension.dart';
import '../utils/hook.dart';
import 'dialog.dart';
import 'pin_field.dart';

const _lockDuration = Duration(minutes: 1);

enum LockEvent { lock, unlock }

/// Whether the main window shows the lock screen, for views outside it.
final appLocked = ValueNotifier(false);

class AuthGuard extends HookConsumerWidget {
  const new({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final signed = ref.watch(
      accountServerProvider.select((value) => value.hasValue),
    );

    if (signed) return _AuthGuard(child: child);

    return child;
  }
}

class _AuthGuard extends HookConsumerWidget {
  const new({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final focusNode = useFocusNode();
    final textEditingController = useTextEditingController();
    final pinController = usePinInputController(
      textController: textEditingController,
      focusNode: focusNode,
    );

    final lockMode =
        useMemoizedStream(SecurityKeyValue.instance.watchLockMode).data ??
        SecurityKeyValue.instance.lockMode;

    final isAppLockEnabled = lockMode.isEnabled;
    final hasError = useState(false);
    final lock = useState(SecurityKeyValue.instance.lockMode.isEnabled);
    final attempt = useRef(0);

    useEffect(() {
      if (!isAppLockEnabled && lock.value) {
        lock.value = false;
      }
      return null;
    }, [isAppLockEnabled]);

    // A check that ends after an unlock or relock must not affect the new state.
    useEffect(() {
      attempt.value++;
      hasError.value = false;
      return null;
    }, [lock.value]);

    useEffect(() {
      appLocked.value = lock.value;
      return null;
    }, [lock.value]);

    // A cleanup of the effect above would run after the next effect, and so
    // would mark the app as unlocked on each lock.
    useEffect(
      () =>
          () => appLocked.value = false,
      const [],
    );

    useEffect(() {
      final listen = EventBus.instance.on.whereType<LockEvent>().listen((
        event,
      ) {
        if (event == LockEvent.lock &&
            !SecurityKeyValue.instance.isAppLockEnabled) {
          return;
        }
        lock.value = event == LockEvent.lock;
      });

      return listen.cancel;
    }, []);

    useEffect(() {
      Timer? timer;
      void dispose() {
        timer?.cancel();
        timer = null;
      }

      void listener() {
        if (lock.value) return;

        final needLock = !isAppActive;

        final lockDuration =
            SecurityKeyValue.instance.lockDuration ?? _lockDuration;
        if (needLock) {
          if (lockDuration.inMinutes > 0) {
            timer = Timer(lockDuration, () {
              if (!isAppLockEnabled) {
                lock.value = false;
                return;
              }

              lock.value = !isAppActive;
            });
          }
        } else {
          dispose();
          lock.value = needLock;
        }
      }

      listener();
      appActiveListener.addListener(listener);
      return () {
        dispose();
        appActiveListener.removeListener(listener);
      };
    }, [isAppLockEnabled]);

    useEffect(() {
      focusNode.requestFocus();
      void listener() {
        if (focusNode.hasFocus) return;
        focusNode.requestFocus();
      }

      bool handler(KeyEvent _) {
        listener();
        return false;
      }

      FocusManager.instance.addListener(listener);
      appActiveListener.addListener(listener);
      ServicesBinding.instance.keyboard.addHandler(handler);
      return () {
        appActiveListener.removeListener(listener);
        FocusManager.instance.removeListener(listener);
        ServicesBinding.instance.keyboard.removeHandler(handler);
      };
    }, [lock.value]);

    return Stack(
      children: [
        child,
        if (lock.value)
          GestureDetector(
            onTap: focusNode.requestFocus,
            behavior: HitTestBehavior.translucent,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
              child: MaterialApp(
                color: Colors.transparent,
                home: Material(
                  color: Colors.transparent,
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SvgPicture.asset(
                          Resources.assetsImagesLockSvg,
                          renderingStrategy: RenderingStrategy.raster,
                          width: 68,
                          height: 68,
                          colorFilter: ColorFilter.mode(
                            context.theme.icon,
                            BlendMode.srcIn,
                          ),
                        ),
                        const SizedBox(height: 24),
                        Text(
                          lockMode is LockBiometricOnly
                              ? context.l10n.unlockMixinMessenger
                              : context.l10n.unlockWithWasscode,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: context.theme.text,
                            fontSize: 20,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (lockMode is LockPasscode) ...[
                          const SizedBox(height: 40),
                          SizedBox(
                            width: 204,
                            // height: 14,
                            child: MaterialPinField(
                              length: 6,
                              pinController: pinController,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                              ],
                              theme: borderPinTheme(
                                borderColor: context.theme.text,
                                focusedBorderColor: context.theme.text,
                                filledBorderColor: context.theme.text,
                                borderWidth: 1,
                                // (204 - 6 * 15) / 5
                                spacing: 22.8,
                                shape: MaterialPinShape.circle,
                              ),
                              obscureText: true,
                              blinkWhenObscuring: false,
                              enableHapticFeedback: false,
                              obscuringWidget: Container(
                                width: 15,
                                height: 15,
                                decoration: BoxDecoration(
                                  color: context.theme.text,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              autoFocus: true,
                              onCompleted: (value) async {
                                final currentAttempt = ++attempt.value;
                                // Clearing inside the callback would leave the
                                // field thinking it is still complete.
                                scheduleMicrotask(pinController.clear);
                                final matches = await SecurityKeyValue.instance
                                    .verifyPasscode(value);
                                if (!context.mounted ||
                                    !lock.value ||
                                    attempt.value != currentAttempt) {
                                  return;
                                }
                                if (matches) {
                                  lock.value = false;
                                } else {
                                  hasError.value = true;
                                }
                              },
                              onChanged: (value) {
                                hasError.value = false;
                              },
                            ),
                          ),
                          const SizedBox(height: 28),
                          Visibility(
                            visible: hasError.value,
                            maintainSize: true,
                            maintainAnimation: true,
                            maintainState: true,
                            child: Text(
                              context.l10n.passcodeIncorrect,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: context.theme.red,
                                fontSize: 16,
                                fontWeight: FontWeight.w400,
                              ),
                            ),
                          ),
                        ] else
                          const SizedBox(height: 28),
                        if (lockMode
                            case LockBiometricOnly() ||
                                LockPasscode(biometric: true))
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: MixinButton(
                              backgroundColor: Colors.transparent,
                              padding: const EdgeInsets.all(24),
                              onTap: () async {
                                final currentAttempt = ++attempt.value;
                                // shortcut: biometric-only users fall back to the system password; revisit once the product decides the fallback.
                                final biometricOnly =
                                    lockMode is! LockBiometricOnly;
                                try {
                                  final authenticated = await authenticate(
                                    biometricOnly: biometricOnly,
                                  );
                                  if (!context.mounted ||
                                      !lock.value ||
                                      attempt.value != currentAttempt) {
                                    return;
                                  }
                                  if (authenticated) {
                                    lock.value = false;
                                  }
                                } on LocalAuthException catch (
                                  error,
                                  stackTrace
                                ) {
                                  w('authenticate failed: $error, $stackTrace');
                                }
                              },
                              child: Text(
                                context.l10n.useBiometric,
                                style: TextStyle(color: context.theme.accent),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
