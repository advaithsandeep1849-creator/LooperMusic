import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/microg/domain/auth_session.dart';
import 'package:looper_player/features/microg/data/microg_platform.dart';
import 'package:looper_player/features/microg/domain/auth_state.dart';
import 'package:looper_player/features/microg/presentation/providers/auth_provider.dart';
import 'package:looper_player/features/microg/presentation/screens/web_login_screen.dart';
import 'package:looper_player/l10n/app_localizations.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/data/sync_queue.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

/// Settings > Online music > Google account: sign in (microG or Google's
/// page), see who is signed in, sign out.
class AccountManagementScreen extends ConsumerStatefulWidget {
  const AccountManagementScreen({super.key});

  @override
  ConsumerState<AccountManagementScreen> createState() =>
      _AccountManagementScreenState();
}

class _AccountManagementScreenState
    extends ConsumerState<AccountManagementScreen> {
  MicrogInfo? _microg;

  @override
  void initState() {
    super.initState();
    MicrogPlatform.detect().then((m) {
      if (mounted) setState(() => _microg = m);
    });
  }

  TextStyle _title() =>
      AppFonts.jostStyle(color: Colors.white, fontWeight: FontWeight.w500);
  TextStyle _sub() => AppFonts.jostStyle(color: Colors.white54, fontSize: 12);

  Future<void> _microgSignIn(MicrogInfo info) async {
    final link = await ref.read(authProvider.notifier).microgLink(info);
    if (link == null || !mounted) return;
    await _webSignIn(
      WebLoginScreen(startUrl: link.url, microgAccount: link.account),
    );
  }

  Future<void> _webSignIn([
    WebLoginScreen screen = const WebLoginScreen(),
  ]) async {
    final session = await Navigator.of(
      context,
    ).push<AuthSession>(riseRoute(screen));
    if (session != null) {
      await ref.read(authProvider.notifier).saveWebSession(session);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final auth = ref.watch(authProvider);
    final notifier = ref.read(authProvider.notifier);
    final busy = auth.status == AuthStatus.authenticating;
    final microg = _microg;

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(
        title: Text(l10n.accountTitle, style: _title()),
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: l10n.accountPrivacyTitle,
            onPressed: () => showTaskDialog<void>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                backgroundColor: Theme.of(
                  dialogContext,
                ).colorScheme.surfaceContainer,
                title: Text(l10n.accountPrivacyTitle),
                content: Text(l10n.accountPrivacyBody),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text(
                      MaterialLocalizations.of(dialogContext).okButtonLabel,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.s8),
        children: [
          if (busy) const LinearProgressIndicator(),
          if (auth.status == AuthStatus.expired)
            _note(l10n.accountExpired, Colors.orangeAccent),
          if (auth.error case final error?)
            _note(l10n.accountSignInFailed(error), Colors.redAccent),
          if (auth.status == AuthStatus.signedIn) ...[
            ListTile(
              leading: const Icon(
                LucideIcons.circleUser,
                color: Colors.white70,
              ),
              title: Text(
                auth.session?.displayName ?? l10n.accountSignedIn,
                style: _title(),
              ),
              subtitle: Text(
                auth.session?.microgAccount != null
                    ? '${auth.session?.microgAccount} · microG'
                    : l10n.accountSignedIn,
                style: _sub(),
              ),
            ),
            SwitchListTile(
              secondary: const Icon(
                LucideIcons.userCheck,
                color: Colors.white70,
              ),
              title: Text(l10n.accountUseForOnline, style: _title()),
              subtitle: Text(l10n.accountUseForOnlineDesc, style: _sub()),
              value: ref.watch(
                onlineSettingsProvider.select((s) => s.useAccount),
              ),
              onChanged: (on) {
                AppHaptics.selection();
                ref
                    .read(onlineSettingsProvider.notifier)
                    .setUseAccount(on)
                    .then((_) {
                      if (on) ref.read(authProvider.notifier).resync();
                    });
              },
            ),
            SwitchListTile(
              secondary: const Icon(LucideIcons.eyeOff, color: Colors.white70),
              title: Text(l10n.privateSession, style: _title()),
              subtitle: Text(l10n.privateSessionDesc, style: _sub()),
              value: ref.watch(
                onlineSettingsProvider.select((s) => s.isPrivateSession),
              ),
              onChanged: (on) {
                AppHaptics.selection();
                ref.read(onlineSettingsProvider.notifier).setPrivateSession(on);
              },
            ),
            SwitchListTile(
              secondary: const Icon(LucideIcons.history, color: Colors.white70),
              title: Text(l10n.sendPlaysToYouTube, style: _title()),
              subtitle: Text(l10n.sendPlaysToYouTubeDesc, style: _sub()),
              value: ref.watch(
                onlineSettingsProvider.select((s) => s.sendHistoryToYouTube),
              ),
              onChanged: (on) {
                AppHaptics.selection();
                ref
                    .read(onlineSettingsProvider.notifier)
                    .setSendHistoryToYouTube(on);
              },
            ),
            SwitchListTile(
              secondary: const Icon(
                LucideIcons.thumbsDown,
                color: Colors.white70,
              ),
              title: Text(l10n.sendDislikesToYouTube, style: _title()),
              subtitle: Text(l10n.sendDislikesToYouTubeDesc, style: _sub()),
              value: ref.watch(
                onlineSettingsProvider.select((s) => s.sendDislikesToYouTube),
              ),
              onChanged: (on) {
                AppHaptics.selection();
                ref
                    .read(onlineSettingsProvider.notifier)
                    .setSendDislikesToYouTube(on);
              },
            ),
            ValueListenableBuilder<int>(
              valueListenable: SyncQueue.instance.pendingCount,
              builder: (context, pending, _) {
                if (pending == 0) return const SizedBox.shrink();
                return ListTile(
                  leading: const Icon(
                    LucideIcons.refreshCw,
                    color: Colors.white70,
                  ),
                  title: Text(
                    l10n.pendingSyncChanges(pending),
                    style: _title(),
                  ),
                  subtitle: Text(l10n.tapToSyncNow, style: _sub()),
                  onTap: () => SyncQueue.instance.drain(force: true),
                );
              },
            ),
            ListTile(
              leading: const Icon(LucideIcons.logOut, color: Colors.white70),
              title: Text(l10n.accountSignOut, style: _title()),
              subtitle: Text(l10n.accountSignOutDesc, style: _sub()),
              onTap: notifier.signOut,
            ),
          ] else ...[
            if (microg != null && microg.usable)
              ListTile(
                enabled: !busy,
                leading: const Icon(
                  LucideIcons.shieldCheck,
                  color: Colors.white70,
                ),
                title: Text(l10n.accountSignInMicrog, style: _title()),
                subtitle: Text(l10n.accountSignInMicrogDesc, style: _sub()),
                onTap: () => _microgSignIn(microg),
              ),
            ListTile(
              enabled: !busy,
              leading: Icon(
                Platform.isAndroid
                    ? LucideIcons.logIn
                    : LucideIcons.clipboardPaste,
                color: Colors.white70,
              ),
              title: Text(
                Platform.isAndroid
                    ? l10n.accountSignInWeb
                    : l10n.accountPasteCookies,
                style: _title(),
              ),
              subtitle: Text(
                Platform.isAndroid
                    ? l10n.accountSignInWebDesc
                    : l10n.accountPasteCookiesDesc,
                style: _sub(),
              ),
              onTap: () => _webSignIn(),
            ),
          ],
          Padding(
            padding: const EdgeInsets.all(AppSpacing.s16),
            child: Text(l10n.accountRisk, style: _sub()),
          ),
        ],
      ),
    );
  }

  Widget _note(String text, Color color) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.s16,
      vertical: AppSpacing.s8,
    ),
    child: Text(text, style: AppFonts.jostStyle(color: color, fontSize: 13)),
  );
}
