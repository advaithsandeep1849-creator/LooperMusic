import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/providers/providers.dart';
import 'package:looper_player/core/services/update/apk_installer.dart';
import 'package:looper_player/core/services/update/apk_update_notifier.dart';
import 'package:looper_player/core/services/update/update_service.dart';
import 'package:looper_player/features/connect/connect_runtime.dart';
import 'package:looper_player/features/connect/connect_status_notification.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/playback/presentation/providers/playback/playback_notifier.dart';
import 'package:looper_player/features/settings/presentation/providers/settings_notifier.dart';
import 'package:looper_player/ui/widgets/sheets/apk_update_sheet.dart';

import '../android/shell/android_main_screen.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  @override
  void initState() {
    super.initState();
    // Trigger library scan for saved folders on startup
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      // Wait for settings to load from DB
      await ref.read(settingsProvider.notifier).initialization;
      final settings = ref.read(settingsProvider);

      unawaited(_startConnect());

      // Check for application updates on GitHub
      _checkForUpdates();

      // Handle file passed via CLI arguments
      final initialFile = ref.read(startupFileProvider);
      if (initialFile != null) {
        ref.read(playbackProvider.notifier).playFromFile(initialFile);
        return;
      }
    });
  }

  /// Looper Connect opens sockets, scans the Wi-Fi and syncs likes. Doing
  /// that on the first frame competed with loading the library, so it waits
  /// for the songs; the limit keeps a slow library from holding it back.
  Future<void> _startConnect() async {
    try {
      await ref
          .read(libraryProvider.notifier)
          .loadedSongs()
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // Still loading, or it failed: Connect works without it.
    }
    ConnectStatusNotification.instance.start();
    await ConnectRuntime.instance.restoreIfEnabled();
  }

  /// The github APK downloads and installs the release itself, so it gets
  /// the update sheet; every other build is pointed at its store or the
  /// release page.
  Future<void> _checkForUpdates() async {
    if (!ApkInstaller.supported) return UpdateService.checkForUpdates();
    final prompt = await ref.read(apkUpdateProvider.notifier).checkOnLaunch();
    if (prompt && mounted) showApkUpdateSheet(context);
  }

  @override
  Widget build(BuildContext context) => const AndroidMainScreen();
}
