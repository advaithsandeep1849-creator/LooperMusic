import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:isar_community/isar.dart';
import 'db_service.dart';
import '../../utils/logger_helper.dart';
import 'local_json_store.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/features/playback/presentation/providers/equalizer/equalizer_notifier.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/services/haptics/haptic_snack_bar.dart';
import 'package:looper_player/features/playlists/data/m3u_parser.dart';
import 'package:looper_player/features/playlists/data/playlist_formats.dart';
import 'package:looper_player/features/microg/data/account_auth.dart';
import 'package:looper_player/features/microg/domain/auth_session.dart';
import 'package:looper_player/features/microg/presentation/providers/auth_provider.dart';
import 'backup_crypto.dart';
import 'package:looper_player/features/settings/domain/progress_bar_style.dart';
import 'package:looper_player/features/settings/presentation/providers/settings_notifier.dart';
import 'package:looper_player/features/analyze/presentation/providers/analyze_notifier.dart';

import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/theme/app_tokens.dart';

class ImportExportService {
  // Bumped from 1 -> 2 to add play stats, custom EQ presets and excluded
  // folders. importLibraryData() still accepts a version-1 file - every new
  // section is optional there, defaulting to empty rather than failing.
  static const _backupVersion = 3;

  static Future<void> exportLibraryData(BuildContext context) async {
    LoggerHelper.write(
      'ImportExportService: Starting library backup export...',
    );
    final messenger = ScaffoldMessenger.of(context);
    // Empty: a plain backup. A password encrypts it and adds the account.
    final password = await _askPassword(context, export: true);
    if (password == null) return;
    try {
      // 1. Get all liked songs
      final likedSongs = await DbService.isar.songs
          .filter()
          .isFavoriteEqualTo(true)
          .findAll();
      final favoritesJson = likedSongs
          .map(
            (s) => {
              'path': s.path,
              'title': s.title,
              'artist': s.artist,
              'album': s.album,
            },
          )
          .toList();
      LoggerHelper.write(
        'ImportExportService: Found ${likedSongs.length} favorited songs to export.',
      );

      // 2. Get all playlists
      final playlists = await DbService.isar.playlists.where().findAll();
      final playlistsJson = playlists
          .map(
            (p) => {
              'name': p.name,
              'songPaths': p.songPaths,
              'dateCreated': p.dateCreated.toIso8601String(),
              'dateModified': p.dateModified.toIso8601String(),
              'lastPlayed': p.lastPlayed?.toIso8601String(),
            },
          )
          .toList();
      LoggerHelper.write(
        'ImportExportService: Found ${playlists.length} playlists to export.',
      );

      // 3. Play stats - without this, everything the Analyze tab shows
      // (play counts, listening time) silently resets on reinstall/device
      // switch, which was the biggest gap in what this backup covered.
      final playedSongs = await DbService.isar.songs
          .filter()
          .playCountGreaterThan(0)
          .findAll();
      final statsJson = playedSongs
          .map(
            (s) => {
              'path': s.path,
              'title': s.title,
              'artist': s.artist,
              'album': s.album,
              'playCount': s.playCount,
              'totalListenedMs': s.totalListenedMs,
            },
          )
          .toList();
      LoggerHelper.write(
        'ImportExportService: Found ${playedSongs.length} songs with play stats to export.',
      );

      // 4. Custom EQ presets and excluded scan folders - both already store
      // themselves as plain JSON (see LocalJsonStore), so they drop straight
      // into the backup as-is.
      final customEqPresets =
          await LocalJsonStore.read('custom_eq_presets') ?? [];
      final excludedFolders =
          await LocalJsonStore.read('excluded_folders') ?? [];

      // 5. App settings (theme, player, EQ, pins...), as Isar exports them.
      final settingsJson = await DbService.isar.appSettings
          .where()
          .exportJson();
      // The custom wave-bar kind lives in a small file, not in AppSettings.
      final barKind = ProgressBarKindStore.current;
      final playEvents = await DbService.isar.playEvents.where().findAll();
      final playEventsJson = playEvents
          .map(
            (e) => {
              'songPath': e.songPath,
              'songTitle': e.songTitle,
              'artist': e.artist,
              'album': e.album,
              'genre': e.genre,
              'durationMs': e.durationMs,
              'listenedMs': e.listenedMs,
              'playedAt': e.playedAt.toIso8601String(),
            },
          )
          .toList();

      // 6. Construct JSON structure
      final backup = {
        'version': _backupVersion,
        'favorites': favoritesJson,
        'playlists': playlistsJson,
        'playStats': statsJson,
        'playEvents': playEventsJson,
        'customEqPresets': customEqPresets,
        'excludedFolders': excludedFolders,
        if (settingsJson.isNotEmpty) 'settings': _jsonSafe(settingsJson.first),
        if (barKind != null) 'progressBarKind': barKind.name,
      };

      String jsonStr = const JsonEncoder.withIndent('  ').convert(backup);
      if (password.isNotEmpty) {
        final auth = AccountAuth.instance;
        final session = auth.signedIn ? auth.state.value.session : null;
        if (session != null) backup['account'] = session.toJson();
        final envelope = await _withProgress(
          context,
          currentL10n().backupEncrypting,
          BackupCrypto.encrypt(jsonEncode(backup), password),
        );
        jsonStr = const JsonEncoder.withIndent('  ').convert(envelope);
        LoggerHelper.write(
          'ImportExportService: Backup encrypted '
          '(account ${session != null ? 'included' : 'not signed in'}).',
        );
      }

      // 6. Write to temp directory
      final tempDir = await getTemporaryDirectory();
      final file = File('${tempDir.path}/looper_player_backup.json');
      await file.writeAsString(jsonStr);
      LoggerHelper.write(
        'ImportExportService: Serialised backup written to: ${file.path}',
      );

      // 7. Native Share
      await Share.shareXFiles([
        XFile(file.path),
      ], subject: 'Looper Music Backup');
      LoggerHelper.write(
        'ImportExportService: Shared backup file successfully.',
      );
    } catch (e, stack) {
      LoggerHelper.write(
        'ImportExportService: Failed to export library data',
        e,
        stack,
      );
      messenger.showHapticSnackBar(
        AppHaptics.error,
        SnackBar(
          content: Text(currentL10n().backupExportFailed),
          backgroundColor: Colors.red.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  static Future<void> importLibraryData(
    BuildContext context,
    WidgetRef ref,
  ) async {
    LoggerHelper.write(
      'ImportExportService: Starting library backup import...',
    );
    final messenger = ScaffoldMessenger.of(context);
    try {
      // 1. Pick file
      // Any type: shared or saved copies often lose the JSON MIME type, and
      // the picker then hides them. The content is checked below.
      final result = await FilePicker.pickFile();

      if (result == null) {
        LoggerHelper.write(
          'ImportExportService: Import cancelled by user (no file selected).',
        );
        return;
      }

      LoggerHelper.write(
        'ImportExportService: User selected file: ${result.name} '
        '(${result.path ?? 'no path'})',
      );

      // Read through the picker, not the file path: on Android the picked
      // file is a content URI whose path can be null or unusable, while
      // readAsBytes() follows the URI. A saved/shared copy may also carry
      // a BOM or a legacy encoding - decode tolerantly.
      final content = _decodeText(await _readPickedBytes(result));
      Map<String, dynamic> backup = jsonDecode(content);
      if (BackupCrypto.isEncrypted(backup)) {
        backup = await _decryptBackup(context, backup) ?? const {};
        if (backup.isEmpty) return;
      }

      // Any known-or-newer integer version: sections are all optional, so a
      // backup from a newer Looper build restores what this build knows
      // instead of being rejected outright.
      final version = backup['version'];
      if (version is! int || version < 1) {
        throw 'Unsupported backup version: ${backup['version']}';
      }

      // Each section restores independently: one bad section (settings from
      // another build, a malformed entry, ...) must not sink the favorites,
      // playlists and stats that came before it. Failures are logged.
      Future<T> section<T>(
        String name,
        Future<T> Function() body,
        T fallback,
      ) async {
        try {
          return await body();
        } catch (e, stack) {
          LoggerHelper.write(
            'ImportExportService: section $name failed, continuing',
            e,
            stack,
          );
          return fallback;
        }
      }

      final favoritesMerged = await section(
        'favorites',
        () => _importFavorites(backup),
        0,
      );
      final playlistsCreated = await section(
        'playlists',
        () => _importPlaylists(backup),
        0,
      );
      final statsMerged = await section(
        'playStats',
        () => _importPlayStats(backup),
        0,
      );
      final eventsImported = await section(
        'playEvents',
        () => _importPlayEvents(backup),
        0,
      );
      if (eventsImported > 0) {
        ref.invalidate(playEventsProvider);
      }
      await section('customEqPresets', () async {
        await _importCustomEqPresets(ref, backup);
        return 0;
      }, 0);
      await section('excludedFolders', () async {
        await _importExcludedFolders(ref, backup);
        return 0;
      }, 0);
      final settings = backup['settings'];
      if (settings is Map &&
          context.mounted &&
          await _confirmRestoreSettings(context)) {
        await section('settings', () async {
          await DbService.isar.writeTxn(
            () => DbService.isar.appSettings.importJson([
              {..._asStringMap(settings), 'id': 0},
            ]),
          );
          // Reload from Isar and apply immediately: invalidating alone would
          // rebuild from the launch-time preloaded copy and revert to it.
          final restored = await ref
              .read(settingsProvider.notifier)
              .reloadFromStorage();
          // Restore the custom wave-bar kind too. Backups without it (older
          // or upstream builds) fall back to the restored Flat/Wave choice
          // instead of keeping this device's custom style.
          ProgressBarKind? kind;
          final kindName = backup['progressBarKind'];
          if (kindName is String) {
            for (final k in ProgressBarKind.values) {
              if (k.name == kindName) {
                kind = k;
                break;
              }
            }
          }
          await ProgressBarKindStore.save(
            kind ??
                (restored.disableSquiggle
                    ? ProgressBarKind.flat
                    : ProgressBarKind.wave),
          );
          LoggerHelper.write('ImportExportService: Settings restored.');
          return 0;
        }, 0);
      }
      final account = AuthSession.fromJson(backup['account']);
      bool? accountRestored;
      if (account != null) {
        accountRestored = await section('account', () async {
          // Checked with YouTube like a fresh sign-in, then sealed on this
          // device; a backup of an expired session leaves the account as is.
          await ref.read(authProvider.notifier).saveWebSession(account);
          final auth = AccountAuth.instance;
          final restored =
              auth.signedIn &&
              auth.state.value.session?.cookie == account.cookie;
          LoggerHelper.write(
            'ImportExportService: Account restore '
            '${restored ? 'succeeded' : 'failed'}.',
          );
          return restored;
        }, null);
      }

      // Trigger Library ref scan / updates to sync UI
      ref
          .read(libraryProvider.notifier)
          .scanSavedFolders(showVisualIndicator: false);
      messenger.showHapticSnackBar(
        AppHaptics.success,
        SnackBar(
          content: Text(
            [
              currentL10n().backupImportedSummary(
                favoritesMerged,
                statsMerged,
                playlistsCreated,
              ),
              if (accountRestored == true) currentL10n().backupAccountRestored,
              if (accountRestored == false)
                currentL10n().backupAccountNotRestored,
            ].join('\n'),
          ),
          backgroundColor: Colors.green.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e, stack) {
      LoggerHelper.write(
        'ImportExportService: Failed to import library data',
        e,
        stack,
      );
      messenger.showHapticSnackBar(
        AppHaptics.error,
        SnackBar(
          content: Text(currentL10n().backupImportFailed),
          backgroundColor: Colors.red.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Settings > Backups & Logs > Import Playlist, and the Playlists screen:
  /// each picked playlist file (any [PlaylistFormats] format) becomes a new
  /// playlist named after the file
  /// ("Road trip (2)" when that name is taken), holding the tracks that
  /// are in the library, in the file's order.
  static Future<void> importM3uPlaylists(BuildContext context) async {
    LoggerHelper.write('ImportExportService: Starting M3U playlist import...');
    final messenger = ScaffoldMessenger.of(context);
    try {
      // FileType.any, not a custom extension filter: Android has no MIME
      // type for .m3u8 on every version, which makes the filter throw.
      final picked = await FilePicker.pickFiles();
      // Not path != null: Android SAF picks can arrive without a usable
      // path. The bytes are read through the picker below.
      final files = picked
          .where((f) => PlaylistFormats.isSupported(f.name))
          .toList();

      if (picked.isEmpty) {
        LoggerHelper.write('ImportExportService: M3U import cancelled.');
        return;
      }
      if (files.isEmpty) throw 'No playlist file selected';

      final songs = await DbService.isar.songs.where().findAll();
      final matcher = M3uSongMatcher(songs);
      final taken = (await DbService.isar.playlists.where().findAll())
          .map((p) => p.name)
          .toSet();

      final toPut = <Playlist>[];
      int found = 0;
      int total = 0;
      for (final m3u in files) {
        final entries = PlaylistFormats.parse(
          m3u.name,
          await _readPickedBytes(m3u),
        );
        final playlistDir = m3u.path == null
            ? null
            : File(m3u.path!).parent.path;
        final paths = <String>[];
        for (final entry in entries) {
          final song = matcher.match(entry, playlistDir: playlistDir);
          if (song != null && !paths.contains(song.path)) paths.add(song.path);
        }
        total += entries.length;
        found += paths.length;
        LoggerHelper.write(
          'ImportExportService: ${m3u.name}: matched ${paths.length} of '
          '${entries.length} entries.',
        );
        if (paths.isEmpty) continue;

        final dot = m3u.name.lastIndexOf('.');
        final baseName = m3u.name.substring(0, dot).trim();
        final name = uniquePlaylistName(
          baseName.isEmpty ? m3u.name : baseName,
          taken,
        );
        taken.add(name);
        final now = DateTime.now();
        toPut.add(
          Playlist()
            ..name = name
            ..songPaths = paths
            ..dateCreated = now
            ..dateModified = now,
        );
      }

      if (toPut.isEmpty) {
        messenger.showHapticSnackBar(
          AppHaptics.error,
          SnackBar(
            content: Text(currentL10n().m3uImportNoSongs),
            backgroundColor: Colors.red.shade800,
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }

      await DbService.isar.writeTxn(
        () => DbService.isar.playlists.putAll(toPut),
      );
      messenger.showHapticSnackBar(
        AppHaptics.success,
        SnackBar(
          content: Text(
            toPut.length == 1
                ? currentL10n().m3uImportedSummary(
                    toPut.first.name,
                    found,
                    total,
                  )
                : currentL10n().m3uImportedMany(toPut.length, found, total),
          ),
          backgroundColor: Colors.green.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e, stack) {
      LoggerHelper.write(
        'ImportExportService: Failed to import M3U playlist',
        e,
        stack,
      );
      messenger.showHapticSnackBar(
        AppHaptics.error,
        SnackBar(
          content: Text(currentL10n().m3uImportFailed),
          backgroundColor: Colors.red.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Asks for the backup password, until it is right or the user cancels.
  /// Null when cancelled.
  static Future<Map<String, dynamic>?> _decryptBackup(
    BuildContext context,
    Map<String, dynamic> envelope,
  ) async {
    String? error;
    while (context.mounted) {
      final password = await _askPassword(context, error: error);
      if (password == null || password.isEmpty) return null;
      try {
        return jsonDecode(
          await _withProgress(
            context,
            currentL10n().backupDecrypting,
            BackupCrypto.decrypt(envelope, password),
          ),
        );
      } on BackupPasswordException {
        error = currentL10n().backupWrongPassword;
      }
    }
    return null;
  }

  /// The password dialog. [export]: optional, with a confirm field, and an
  /// empty answer means a plain backup. Otherwise it unlocks a backup.
  /// Null when cancelled.
  static Future<String?> _askPassword(
    BuildContext context, {
    bool export = false,
    String? error,
  }) {
    final l10n = currentL10n();
    final first = TextEditingController();
    final second = TextEditingController();
    String? mismatch;
    bool hidden = true;
    return showTaskDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) {
          final empty = first.text.isEmpty && second.text.isEmpty;
          void submit() {
            if (export && first.text != second.text) {
              setState(() => mismatch = l10n.backupPasswordMismatch);
              return;
            }
            if (!export && first.text.isEmpty) return;
            Navigator.pop(context, first.text);
          }

          InputDecoration field(String hint, {String? errorText}) =>
              InputDecoration(
                hintText: hint,
                errorText: errorText,
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.06),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.lg),
                  borderSide: BorderSide.none,
                ),
                suffixIcon: IconButton(
                  icon: Icon(
                    hidden
                        ? Icons.visibility_rounded
                        : Icons.visibility_off_rounded,
                    size: 20,
                  ),
                  onPressed: () => setState(() => hidden = !hidden),
                ),
              );

          return AlertDialog(
            backgroundColor: AppColors.grey16,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.xxxl),
            ),
            title: Row(
              children: [
                const Icon(Icons.lock_rounded, size: 22),
                const SizedBox(width: AppSpacing.s10),
                Expanded(
                  child: Text(
                    export
                        ? l10n.backupPasswordTitle
                        : l10n.enterBackupPassword,
                    style: const TextStyle(fontSize: 19),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (export) ...[
                  Text(
                    l10n.backupPasswordDesc,
                    style: const TextStyle(color: Colors.white60, fontSize: 13),
                  ),
                  const SizedBox(height: AppSpacing.s16),
                ],
                TextField(
                  controller: first,
                  obscureText: hidden,
                  autofocus: true,
                  onChanged: (_) => setState(() => mismatch = null),
                  onSubmitted: (_) => export ? null : submit(),
                  decoration: field(
                    l10n.backupPasswordHint,
                    errorText: export ? null : error,
                  ),
                ),
                if (export) ...[
                  const SizedBox(height: AppSpacing.s10),
                  TextField(
                    controller: second,
                    obscureText: hidden,
                    onChanged: (_) => setState(() => mismatch = null),
                    onSubmitted: (_) => submit(),
                    decoration: field(
                      l10n.backupPasswordConfirm,
                      errorText: mismatch,
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l10n.cancel),
              ),
              FilledButton(
                onPressed: !export && first.text.isEmpty ? null : submit,
                child: Text(
                  export
                      ? (empty
                            ? l10n.backupWithoutPassword
                            : l10n.backupLockAndExport)
                      : l10n.unlock,
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Runs [work] behind a small blocking "[label]..." dialog: the key
  /// derivation takes a couple of seconds.
  static Future<T> _withProgress<T>(
    BuildContext context,
    String label,
    Future<T> work,
  ) async {
    if (!context.mounted) return work;
    final navigator = Navigator.of(context, rootNavigator: true);
    showTaskDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: AppColors.grey16,
          content: Row(
            children: [
              const SizedBox(
                width: AppSpacing.s22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              ),
              const SizedBox(width: AppSpacing.s18),
              Expanded(child: Text(label)),
            ],
          ),
        ),
      ),
    );
    try {
      return await work;
    } finally {
      navigator.pop();
    }
  }

  static Future<bool> _confirmRestoreSettings(BuildContext context) async {
    final l10n = currentL10n();
    return await showTaskDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: AppColors.grey16,
            title: Text(l10n.restoreSettingsTitle),
            content: Text(l10n.restoreSettingsDesc),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(l10n.keepMySettings),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l10n.restoreSettings),
              ),
            ],
          ),
        ) ??
        false;
  }

  /// [json] without non-finite doubles, which JSON cannot hold (unset
  /// settings are NaN; Isar reads a missing key back as unset).
  static Object? _jsonSafe(Object? json) => switch (json) {
    final Map m => {
      for (final e in m.entries)
        if (!(e.value is double && !(e.value as double).isFinite))
          e.key: _jsonSafe(e.value),
    },
    final List l => [
      for (final v in l) v is double && !v.isFinite ? 0.0 : _jsonSafe(v),
    ],
    _ => json,
  };

  /// Bytes of a picked file, following its content URI when it has no
  /// usable path (Android SAF picks often have none).
  static Future<Uint8List> _readPickedBytes(PlatformFile file) async {
    try {
      return await file.readAsBytes();
    } catch (_) {
      final path = file.path;
      if (path == null) rethrow;
      return File(path).readAsBytes();
    }
  }

  /// Backup text as saved/shared: UTF-8 normally, Latin-1 for older copies,
  /// either way without a leading BOM (which jsonDecode rejects).
  static String _decodeText(Uint8List bytes) {
    try {
      return utf8.decode(bytes).replaceFirst('\uFEFF', '');
    } on FormatException {
      return latin1.decode(bytes).replaceFirst('\uFEFF', '');
    }
  }

  /// A decoded JSON object as a string-keyed map, or an empty map when the
  /// value is not an object (hand-edited or newer backups vary).
  static Map<String, dynamic> _asStringMap(Object? value) {
    if (value is! Map) return const {};
    return {
      for (final e in value.entries)
        if (e.key is String) e.key as String: e.value,
    };
  }

  static String? _asString(Object? value) => value is String ? value : null;

  /// An integer a backup stored as int, double or numeric text.
  static int? _asInt(Object? value) => switch (value) {
    int v => v,
    double v => v.toInt(),
    String v => int.tryParse(v),
    _ => null,
  };

  static DateTime? _asDate(Object? value) =>
      value is String ? DateTime.tryParse(value) : null;

  /// Finds the local song a backup entry refers to: by path first, falling
  /// back to title+artist since a restored/moved library can have drifted
  /// paths (different drive letter, re-mounted SD card, ...).
  static Future<Song?> _findSong(Map<String, dynamic> entry) async {
    final path = _asString(entry['path']);
    final title = _asString(entry['title']);
    final artist = _asString(entry['artist']);
    if (path == null) return null;

    final byPath = await DbService.isar.songs
        .filter()
        .pathEqualTo(path)
        .findFirst();
    if (byPath != null) return byPath;

    if (title != null && artist != null) {
      return DbService.isar.songs
          .filter()
          .titleEqualTo(title)
          .and()
          .artistEqualTo(artist)
          .findFirst();
    }
    return null;
  }

  static Future<int> _importFavorites(Map<String, dynamic> backup) async {
    final favorites = backup['favorites'] as List<dynamic>? ?? [];
    LoggerHelper.write(
      'ImportExportService: Parsing ${favorites.length} favorited songs from backup.',
    );

    // Collected into one batch instead of a writeTxn per song - each
    // separate transaction used to add up on a large backup for no benefit,
    // since nothing here depends on a previous entry's write succeeding.
    final toUpdate = <Song>[];
    for (final fav in favorites) {
      final song = await _findSong(_asStringMap(fav));
      if (song != null && !song.isFavorite) {
        song.isFavorite = true;
        toUpdate.add(song);
      }
    }
    if (toUpdate.isNotEmpty) {
      await DbService.isar.writeTxn(
        () => DbService.isar.songs.putAll(toUpdate),
      );
    }
    LoggerHelper.write(
      'ImportExportService: Merged ${toUpdate.length} favorites.',
    );
    return toUpdate.length;
  }

  static Future<int> _importPlaylists(Map<String, dynamic> backup) async {
    final playlists = backup['playlists'] as List<dynamic>? ?? [];
    LoggerHelper.write(
      'ImportExportService: Parsing ${playlists.length} playlists from backup.',
    );

    final toPut = <Playlist>[];
    for (final pl in playlists) {
      final entry = _asStringMap(pl);
      final name = _asString(entry['name']);
      final rawPaths = entry['songPaths'];
      final songPaths = rawPaths is List
          ? rawPaths.whereType<String>().toList()
          : <String>[];
      final dateCreatedStr = _asString(entry['dateCreated']);
      final dateModifiedStr = _asString(entry['dateModified']);
      final lastPlayedStr = _asString(entry['lastPlayed']);
      if (name == null || name.isEmpty) continue;

      final dateCreated = _asDate(dateCreatedStr) ?? DateTime.now();

      var playlist = await DbService.isar.playlists
          .filter()
          .nameEqualTo(name)
          .findFirst();
      if (playlist == null) {
        playlist = Playlist()
          ..name = name
          ..songPaths = songPaths
          ..dateCreated = dateCreated
          ..dateModified = _asDate(dateModifiedStr) ?? DateTime.now();
      } else {
        final mergedPaths = Set<String>.from(playlist.songPaths)
          ..addAll(songPaths);
        playlist.songPaths = mergedPaths.toList();
        playlist.dateModified = DateTime.now();
      }
      final lastPlayed = lastPlayedStr != null
          ? DateTime.tryParse(lastPlayedStr)
          : null;
      if (lastPlayed != null &&
          (playlist.lastPlayed == null ||
              lastPlayed.isAfter(playlist.lastPlayed!))) {
        playlist.lastPlayed = lastPlayed;
      }
      toPut.add(playlist);
    }
    if (toPut.isNotEmpty) {
      await DbService.isar.writeTxn(
        () => DbService.isar.playlists.putAll(toPut),
      );
    }
    LoggerHelper.write(
      'ImportExportService: Synced ${toPut.length} playlists.',
    );
    return toPut.length;
  }

  static Future<int> _importPlayStats(Map<String, dynamic> backup) async {
    final stats = backup['playStats'] as List<dynamic>? ?? [];
    if (stats.isEmpty) return 0;
    LoggerHelper.write(
      'ImportExportService: Parsing ${stats.length} play-stat entries from backup.',
    );

    final toUpdate = <Song>[];
    for (final entry in stats) {
      final map = _asStringMap(entry);
      final song = await _findSong(map);
      if (song == null) continue;

      // Take the higher of the two rather than overwriting outright - a
      // restore should never make a song look *less* played than it
      // actually is on this device.
      final importedPlayCount = _asInt(map['playCount']) ?? 0;
      final importedListenedMs = _asInt(map['totalListenedMs']) ?? 0;
      final changed =
          importedPlayCount > song.playCount ||
          importedListenedMs > song.totalListenedMs;
      if (!changed) continue;

      song.playCount = importedPlayCount > song.playCount
          ? importedPlayCount
          : song.playCount;
      song.totalListenedMs = importedListenedMs > song.totalListenedMs
          ? importedListenedMs
          : song.totalListenedMs;
      toUpdate.add(song);
    }
    if (toUpdate.isNotEmpty) {
      await DbService.isar.writeTxn(
        () => DbService.isar.songs.putAll(toUpdate),
      );
    }
    LoggerHelper.write(
      'ImportExportService: Merged play stats for ${toUpdate.length} songs.',
    );
    return toUpdate.length;
  }

  static Future<int> _importPlayEvents(Map<String, dynamic> backup) async {
    final raw = backup['playEvents'] as List<dynamic>? ?? const [];
    if (raw.isEmpty) return 0;

    final existing = await DbService.isar.playEvents.where().findAll();
    final seenKeys = <String>{
      for (final e in existing)
        '${e.songPath}|${e.playedAt.millisecondsSinceEpoch}',
    };

    final allSongs = await DbService.isar.songs.where().findAll();
    final byPath = <String, Song>{for (final s in allSongs) s.path: s};
    final byTitleArtist = <String, Song>{};
    for (final s in allSongs) {
      final key =
          '${s.title.trim().toLowerCase()}|${(s.artist ?? '').trim().toLowerCase()}';
      byTitleArtist.putIfAbsent(key, () => s);
    }

    final toInsert = <PlayEvent>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final songPath = (_asString(item['songPath']) ?? '').trim();
      final songTitle = (_asString(item['songTitle']) ?? '').trim();
      final artist = _asString(item['artist']);
      final album = _asString(item['album']);
      final playedAtMs = _asInt(item['playedAtMs']);
      final playedAtRaw = item['playedAt']?.toString();
      final playedAt = playedAtRaw != null
          ? DateTime.tryParse(playedAtRaw)
          : (playedAtMs != null
                ? DateTime.fromMillisecondsSinceEpoch(playedAtMs)
                : null);
      if (playedAt == null || (songPath.isEmpty && songTitle.isEmpty)) continue;

      final titleArtistKey =
          '${songTitle.toLowerCase()}|${(artist ?? '').trim().toLowerCase()}';
      final matched = byPath[songPath] ?? byTitleArtist[titleArtistKey];
      final resolvedPath = matched?.path ?? songPath;
      if (resolvedPath.isEmpty) continue;

      final dedupKey = '$resolvedPath|${playedAt.millisecondsSinceEpoch}';
      if (!seenKeys.add(dedupKey)) continue;

      final event = PlayEvent()
        ..songId = matched?.id
        ..songPath = resolvedPath
        ..songTitle =
            matched?.title ?? (songTitle.isNotEmpty ? songTitle : 'Unknown')
        ..artist = matched?.artist ?? artist
        ..album = matched?.album ?? album
        ..genre = matched?.genre ?? _asString(item['genre'])
        ..durationMs = matched?.duration ?? _asInt(item['durationMs'])
        ..listenedMs = _asInt(item['listenedMs']) ?? 0
        ..playedAt = playedAt;
      toInsert.add(event);
    }

    if (toInsert.isNotEmpty) {
      await DbService.isar.writeTxn(
        () => DbService.isar.playEvents.putAll(toInsert),
      );
    }
    LoggerHelper.write(
      'ImportExportService: Imported ${toInsert.length} play events.',
    );
    return toInsert.length;
  }

  static Future<void> _importCustomEqPresets(
    WidgetRef ref,
    Map<String, dynamic> backup,
  ) async {
    final raw = backup['customEqPresets'] as List<dynamic>? ?? [];
    if (raw.isEmpty) return;
    // Skip entries that do not have the shape fromJson needs instead of
    // failing the whole restore on one preset.
    final imported = <CustomEqPreset>[];
    for (final entry in raw) {
      final map = _asStringMap(entry);
      if (map['name'] is! String || map['gains'] is! List) continue;
      try {
        imported.add(CustomEqPreset.fromJson(map));
      } catch (e) {
        LoggerHelper.write(
          'ImportExportService: skipping malformed EQ preset',
          e,
        );
      }
    }
    await ref.read(customEqPresetsProvider.notifier).mergeFrom(imported);
  }

  static Future<void> _importExcludedFolders(
    WidgetRef ref,
    Map<String, dynamic> backup,
  ) async {
    final raw = backup['excludedFolders'] as List<dynamic>? ?? [];
    if (raw.isEmpty) return;
    await ref
        .read(excludedFoldersProvider.notifier)
        .mergeFrom(raw.whereType<String>().toList());
  }
}
