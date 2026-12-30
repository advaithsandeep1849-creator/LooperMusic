import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:looper_player/ui/widgets/common/notice_messenger.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'package:looper_player/core/utils/app_links.dart';
import 'package:looper_player/core/services/update/github_release.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/providers/providers.dart';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:looper_player/core/utils/l10n.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

class UpdateService {
  static const repoUrl = AppLinks.githubReleasesApi;
  static const fallbackHtmlUrl = AppLinks.githubReleasesWeb;

  static const _channel = MethodChannel('com.looper.music/updates');
  static const _notifiedVersionKey = 'update_notified_version';

  static bool _restartPromptShowing = false;

  /// Checks for a newer release, using whichever source this build is
  /// distributed through:
  ///  - Play build (Android `play` flavor): Google Play's In-App Updates API.
  ///    It never contacts GitHub.
  ///  - GitHub build (Android `github` flavor): the latest GitHub
  ///    release. The native side answers 'unsupported' for this flavor.
  ///
  /// This only ever links to the release page. The Android github build goes
  /// through `apkUpdateProvider` instead, which downloads and installs it.
  static Future<void> checkForUpdates() async {
    if (Platform.isAndroid) {
      _channel.setMethodCallHandler(_onNativeCall);
      if (await _checkPlayUpdate()) return;
    }
    await _checkGitHub();
  }

  static Future<void> _onNativeCall(MethodCall call) async {
    if (call.method == 'onUpdateDownloaded') _showRestartSnackbar();
  }

  /// Runs the Play flow. Returns false only when this build has no Play
  /// integration (github flavor), so the caller should check GitHub instead;
  /// any other outcome - including errors - is final, because a Play build
  /// must not fall back to GitHub.
  static Future<bool> _checkPlayUpdate() async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'checkPlayUpdate',
      );
      switch (result?['status']) {
        case 'unsupported':
          return false;
        case 'downloaded':
          _showRestartSnackbar();
        case 'notAllowed' || 'failed':
          // Play won't run its in-app flow here, so point the user at the
          // store listing instead. ('declined' is deliberately silent - the
          // user just said no.)
          await _announce(
            key: 'play:${result?['versionCode']}',
            message: currentL10n().updateAvailableOnPlay,
            url: AppLinks.playStoreWeb,
          );
      }
    } catch (e) {}
    return true;
  }

  static Future<void> _checkGitHub() async {
    try {
      final release = await fetchNewerRelease();
      if (release != null) await announceRelease(release);
    } catch (e) {}
  }

  /// The newest build on GitHub, without comparing it to this one: the latest
  /// release, or on Android the APKs uploaded by hand to `media/<edition>/`
  /// when those are newer. Throws when neither can be reached.
  static Future<GithubRelease> fetchLatestRelease() async {
    final found = (await Future.wait([
      _fetchRelease().then<GithubRelease?>((r) => r, onError: (_) => null),
      if (Platform.isAndroid)
        _fetchMediaBuild().then<GithubRelease?>((r) => r, onError: (_) => null),
    ])).whereType<GithubRelease>().toList();
    if (found.isEmpty) throw const HttpException('GitHub unreachable');
    // On a tie the release wins (it has notes), unless its APKs aren't up yet.
    return found.reduce(
      (a, b) =>
          b.tag.isNotEmpty &&
              (a.waitingForMyApk || isNewerVersion(a.tag, b.tag))
          ? b
          : a,
    );
  }

  static Future<dynamic> _getJson(String url) async {
    final response = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw HttpException('GitHub answered ${response.statusCode}');
    }
    return json.decode(response.body);
  }

  static Future<GithubRelease> _fetchRelease() async => GithubRelease.fromJson(
    await _getJson(repoUrl) as Map<String, dynamic>,
    fallbackHtmlUrl: fallbackHtmlUrl,
  );

  static Future<GithubRelease> _fetchMediaBuild() async {
    final build = GithubRelease.fromContents(
      await _getJson('${AppLinks.githubMediaBuildsApi}/$apkEdition')
          as List<dynamic>,
      htmlUrl: '${AppLinks.githubMediaBuildsWeb}/$apkEdition',
    );
    if (build.tag.isEmpty) return build;
    return GithubRelease(
      tag: build.tag,
      htmlUrl: build.htmlUrl,
      notes: await _fetchMediaNotes(build.tag),
      apks: build.apks,
    );
  }

  /// `media/release-notes/<tag>.md` (the same file the release workflow
  /// uses), or '' when it is missing or unreachable.
  static Future<String> _fetchMediaNotes(String tag) async {
    try {
      final response = await http
          .get(Uri.parse('${AppLinks.githubMediaRaw}/release-notes/$tag.md'))
          .timeout(const Duration(seconds: 20));
      return response.statusCode == 200 ? response.body.trim() : '';
    } catch (_) {
      return '';
    }
  }

  /// The latest GitHub release when it is newer than this build, null when
  /// this build is up to date. Throws when GitHub can't be reached.
  static Future<GithubRelease?> fetchNewerRelease() async {
    final PackageInfo packageInfo = await PackageInfo.fromPlatform();
    final release = await fetchLatestRelease();
    if (release.tag.isEmpty ||
        release.waitingForMyApk ||
        !isNewerVersion(packageInfo.version, release.tag)) {
      return null;
    }
    return release;
  }

  /// Points the user at [release]'s page - what builds that can't install an
  /// APK themselves get instead of the in-app update sheet.
  static Future<void> announceRelease(GithubRelease release) => _announce(
    key: release.tag,
    message: currentL10n().updateAvailableOnGithub(release.tag),
    url: release.htmlUrl,
  );

  /// Tells the user an update exists. On Android that is a system
  /// notification, posted once per [key] (a release) so it doesn't repeat on
  /// every launch; if notifications are off, or on the desktop, it falls back
  /// to the snackbar.
  static Future<void> _announce({
    required String key,
    required String message,
    required String url,
  }) async {
    if (Platform.isAndroid) {
      if (await LocalJsonStore.read(_notifiedVersionKey) == key) return;

      final posted = await _channel.invokeMethod<bool>(
        'showUpdateNotification',
        {'title': currentL10n().updateAvailable, 'body': message, 'url': url},
      );
      if (posted == true) {
        await LocalJsonStore.write(_notifiedVersionKey, key);
        return;
      }
    }
    _showSnackbar(
      title: currentL10n().updateAvailableTitle,
      message: message,
      actionLabel: currentL10n().visit,
      onAction: () async {
        try {
          await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        } catch (e) {}
      },
    );
  }

  /// Play finished downloading an update; it takes effect after a restart.
  static void _showRestartSnackbar() {
    if (_restartPromptShowing) return; // resume + launch check can both fire
    _restartPromptShowing = true;
    final controller = _showSnackbar(
      title: currentL10n().updateDownloaded,
      message: currentL10n().restartToInstallUpdate,
      actionLabel: currentL10n().restart,
      duration: const Duration(seconds: 30),
      onAction: () async {
        try {
          await _channel.invokeMethod('completePlayUpdate');
        } catch (e) {}
      },
    );
    if (controller == null) {
      _restartPromptShowing = false;
    } else {
      controller.closed.then((_) => _restartPromptShowing = false);
    }
  }

  static ScaffoldFeatureController<SnackBar, SnackBarClosedReason>?
  _showSnackbar({
    required String title,
    required String message,
    required String actionLabel,
    required VoidCallback onAction,
    Duration duration = kNoticeStays,
  }) {
    final state = scaffoldMessengerKey.currentState;
    if (state == null) return null;

    return state.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.xl),
        ),
        duration: duration,
        content: Row(
          children: [
            const Icon(Icons.system_update_alt, color: AppColors.green),
            const SizedBox(width: AppSpacing.s12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s2),
                  Text(
                    message,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
        action: SnackBarAction(
          label: actionLabel,
          textColor: AppColors.green,
          onPressed: onAction,
        ),
      ),
    );
  }
}
