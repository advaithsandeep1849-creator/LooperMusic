import 'dart:math';

import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/features/sources/data/addon/addon_client.dart';
import 'package:looper_player/features/sources/data/addon/addon_source.dart';
import 'package:looper_player/features/sources/data/jellyfin/jellyfin_api.dart';
import 'package:looper_player/features/sources/data/jellyfin/jellyfin_source.dart';
import 'package:looper_player/features/sources/data/jiosaavn/jiosaavn_source.dart';
import 'package:looper_player/features/sources/data/monochrome/monochrome_source.dart';
import 'package:looper_player/features/sources/data/secret_store.dart';
import 'package:looper_player/features/sources/data/subsonic/subsonic_api.dart';
import 'package:looper_player/features/sources/data/subsonic/subsonic_source.dart';
import 'package:looper_player/features/sources/data/youtube_source.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';

/// Manages ordered [SourceConfig] entries in `LocalJsonStore` (`sources`) and
/// lazily builds [MusicSource] instances (`docs/lossless/02`).
class SourceRegistry {
  SourceRegistry._();
  static final instance = SourceRegistry._();

  static const _storeKey = 'sources';

  static const _defaults = [
    SourceConfig.monochromeDefault,
    SourceConfig.jiosaavnDefault,
    SourceConfig.youtubeDefault,
  ];

  List<SourceConfig> _configs = List.of(_defaults);
  final Map<String, MusicSource> _instances = {};
  final Set<String> _sessionRejected = {};
  final Set<String> _sessionDowngraded = {};
  bool _loaded = false;

  /// Optional builder hooks registered by addon / jellyfin modules.
  MusicSource? Function(SourceConfig config, String? secret)? extraBuilder;

  /// Optional lossless-output gate check (`07`). Defaults to true until Phase 5.
  bool Function()? isLosslessOutputConnected;

  List<SourceConfig> get configs => List.unmodifiable(_configs);

  /// An enabled source above YouTube that can beat it: lossless, or
  /// JioSaavn's 320 kbps AAC.
  bool get hasBetterAboveYouTube {
    final ytIndex = _configs.indexWhere((c) => c.isYouTube);
    final limit = ytIndex == -1 ? _configs.length : ytIndex;
    for (var i = 0; i < limit; i++) {
      final c = _configs[i];
      if (c.enabled && canBeatYouTube(c.kind)) return true;
    }
    return false;
  }

  static bool canBeatYouTube(SourceKind kind) =>
      kind.canServeLossless || kind == SourceKind.jiosaavn;

  /// Enabled configs in user priority order, excluding gated/rejected ones.
  List<SourceConfig> get activeConfigs {
    final result = <SourceConfig>[];
    final normal = <SourceConfig>[];
    final downgraded = <SourceConfig>[];
    for (final c in _configs) {
      if (!c.enabled) continue;
      if (c.policy?.bitchordAuth == true) continue;
      if (_sessionRejected.contains(c.id)) continue;
      if (c.policy?.checkValidLossless == true &&
          isLosslessOutputConnected != null &&
          !isLosslessOutputConnected!()) {
        continue;
      }
      if (_sessionDowngraded.contains(c.id)) {
        downgraded.add(c);
      } else {
        normal.add(c);
      }
    }
    result.addAll(normal);
    result.addAll(downgraded);
    return result;
  }

  static String generateId() {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final rng = Random.secure();
    return List.generate(8, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  Future<List<SourceConfig>> load() async {
    if (_loaded) return configs;
    final raw = await LocalJsonStore.read(_storeKey);
    final items = raw?['items'];
    if (items is List && items.isNotEmpty) {
      final parsed = <SourceConfig>[];
      for (final item in items) {
        if (item is Map<String, dynamic>) {
          final cfg = SourceConfig.fromJson(item);
          if (cfg.id.isNotEmpty) parsed.add(cfg);
        }
      }
      if (!parsed.any((c) => c.isYouTube)) {
        parsed.add(SourceConfig.youtubeDefault);
      }
      // Older saves predate JioSaavn / Monochrome: slot them above YouTube, off.
      if (!parsed.any((c) => c.id == SourceConfig.jiosaavnId)) {
        parsed.insert(
          parsed.indexWhere((c) => c.isYouTube),
          SourceConfig.jiosaavnDefault,
        );
      }
      if (!parsed.any((c) => c.id == SourceConfig.monochromeId)) {
        final anchor = parsed.indexWhere(
          (c) => c.id == SourceConfig.jiosaavnId || c.isYouTube,
        );
        parsed.insert(
          anchor == -1 ? parsed.length : anchor,
          SourceConfig.monochromeDefault,
        );
      }
      _configs = parsed;
    } else {
      _configs = List.of(_defaults);
    }
    _loaded = true;
    return configs;
  }

  Future<void> _save() async {
    await LocalJsonStore.write(_storeKey, {
      'items': [for (final c in _configs) c.toJson()],
    });
  }

  Future<void> add(SourceConfig config, {String? secret}) async {
    await load();
    var next = config;
    if (secret != null && secret.isNotEmpty) {
      final ref = config.secretRef ?? 'src_${config.id}';
      await SecretStore.save(ref, secret);
      next = config.copyWith(secretRef: ref);
    }
    _configs = [next, ..._configs];
    _instances.remove(next.id);
    _sessionRejected.remove(next.id);
    await _save();
  }

  Future<void> update(SourceConfig config, {String? secret}) async {
    await load();
    var next = config;
    if (secret != null && secret.isNotEmpty) {
      final ref = config.secretRef ?? 'src_${config.id}';
      await SecretStore.save(ref, secret);
      next = config.copyWith(secretRef: ref);
    }
    _configs = [
      for (final c in _configs)
        if (c.id == next.id) next else c,
    ];
    _instances.remove(next.id);
    _sessionRejected.remove(next.id);
    await _save();
  }

  Future<void> remove(String configId) async {
    if (configId == SourceConfig.youtubeId ||
        configId == SourceConfig.jiosaavnId ||
        configId == SourceConfig.monochromeId) {
      return;
    }
    await load();
    final target = _configs.where((c) => c.id == configId).firstOrNull;
    if (target?.secretRef != null) {
      await SecretStore.delete(target!.secretRef!);
    }
    _configs = [
      for (final c in _configs)
        if (c.id != configId) c,
    ];
    _instances.remove(configId);
    _sessionRejected.remove(configId);
    _sessionDowngraded.remove(configId);
    await _save();
  }

  Future<void> reorder(int oldIndex, int newIndex) async {
    await load();
    final list = List<SourceConfig>.from(_configs);
    if (oldIndex < newIndex) newIndex -= 1;
    if (oldIndex < 0 ||
        oldIndex >= list.length ||
        newIndex < 0 ||
        newIndex >= list.length) {
      return;
    }
    final item = list.removeAt(oldIndex);
    list.insert(newIndex, item);
    _configs = list;
    await _save();
  }

  void markRejected(String configId) {
    if (configId != SourceConfig.youtubeId) {
      _sessionRejected.add(configId);
    }
  }

  void markDowngraded(String configId) {
    if (configId != SourceConfig.youtubeId) {
      _sessionDowngraded.add(configId);
    }
  }

  SourceConfig? configFor(String configId) {
    for (final c in _configs) {
      if (c.id == configId) return c;
    }
    return null;
  }

  Future<MusicSource?> sourceFor(String configId) async {
    final existing = _instances[configId];
    if (existing != null) return existing;
    final cfg = configFor(configId);
    if (cfg == null) return null;
    final built = await buildSource(cfg);
    if (built != null) _instances[configId] = built;
    return built;
  }

  Future<MusicSource?> buildSource(SourceConfig cfg) async {
    if (cfg.isYouTube || cfg.kind == SourceKind.youtube) {
      return const YouTubeSource();
    }
    final secret = cfg.secretRef != null
        ? await SecretStore.load(cfg.secretRef!)
        : null;
    if (cfg.kind == SourceKind.jiosaavn) {
      return JioSaavnSource(config: cfg);
    }
    if (cfg.kind == SourceKind.monochrome) {
      return MonochromeSource(config: cfg);
    }
    if (cfg.kind == SourceKind.subsonic) {
      return SubsonicSource(
        config: cfg,
        api: SubsonicApi(
          baseUrl: cfg.baseUrl,
          username: cfg.username ?? '',
          secret: secret ?? '',
          isApiKey: (cfg.username ?? '').isEmpty && (secret ?? '').isNotEmpty,
        ),
      );
    }
    if (cfg.kind == SourceKind.jellyfin) {
      return JellyfinSource(
        config: cfg,
        api: JellyfinApi(baseUrl: cfg.baseUrl, accessToken: secret ?? ''),
      );
    }
    if (cfg.kind == SourceKind.addon) {
      final effectiveUrl = (secret != null && secret.isNotEmpty)
          ? secret
          : cfg.baseUrl;
      return AddonSource(
        config: cfg,
        client: AddonClient(baseUrl: effectiveUrl, sourceLabel: cfg.label),
      );
    }
    return extraBuilder?.call(cfg, secret);
  }

  Future<List<MusicSource>> activeSources() async {
    await load();
    final list = <MusicSource>[];
    for (final c in activeConfigs) {
      final s = await sourceFor(c.id);
      if (s != null) list.add(s);
    }
    return list;
  }
}
