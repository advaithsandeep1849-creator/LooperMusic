import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/features/sources/data/source_cache.dart';

enum SourceQuality { lossless, high, low }

/// Settings for lossless and multi-source playback (`docs/lossless/08`, `09`).
/// Kept in `LocalJsonStore` under `source_settings` so no Isar migration is needed.
class SourceSettings {
  const SourceSettings({
    this.qualityWifi = SourceQuality.lossless,
    this.qualityMobile = SourceQuality.high,
    this.losslessOnlyOnLosslessOutputs = false,
    this.substituteYoutube = true,
    this.downloadQuality = SourceQuality.lossless,
    this.sourceCacheLimitMB = 2048,
    this.upgradeWhilePlaying = false,
  });

  final SourceQuality qualityWifi;
  final SourceQuality qualityMobile;
  final bool losslessOnlyOnLosslessOutputs;
  final bool substituteYoutube;
  final SourceQuality downloadQuality;
  final int sourceCacheLimitMB;
  final bool upgradeWhilePlaying;

  SourceSettings copyWith({
    SourceQuality? qualityWifi,
    SourceQuality? qualityMobile,
    bool? losslessOnlyOnLosslessOutputs,
    bool? substituteYoutube,
    SourceQuality? downloadQuality,
    int? sourceCacheLimitMB,
    bool? upgradeWhilePlaying,
  }) {
    return SourceSettings(
      qualityWifi: qualityWifi ?? this.qualityWifi,
      qualityMobile: qualityMobile ?? this.qualityMobile,
      losslessOnlyOnLosslessOutputs:
          losslessOnlyOnLosslessOutputs ?? this.losslessOnlyOnLosslessOutputs,
      substituteYoutube: substituteYoutube ?? this.substituteYoutube,
      downloadQuality: downloadQuality ?? this.downloadQuality,
      sourceCacheLimitMB: sourceCacheLimitMB ?? this.sourceCacheLimitMB,
      upgradeWhilePlaying: upgradeWhilePlaying ?? this.upgradeWhilePlaying,
    );
  }

  Map<String, dynamic> toJson() => {
        'qualityWifi': qualityWifi.name,
        'qualityMobile': qualityMobile.name,
        'losslessOnlyOnLosslessOutputs': losslessOnlyOnLosslessOutputs,
        'substituteYoutube': substituteYoutube,
        'downloadQuality': downloadQuality.name,
        'sourceCacheLimitMB': sourceCacheLimitMB,
        'upgradeWhilePlaying': upgradeWhilePlaying,
      };

  static SourceQuality _parseQ(Object? raw, SourceQuality fallback) =>
      SourceQuality.values.firstWhere(
        (q) => q.name == raw?.toString(),
        orElse: () => fallback,
      );

  factory SourceSettings.fromJson(Map<String, dynamic> json) => SourceSettings(
        qualityWifi: _parseQ(json['qualityWifi'], SourceQuality.lossless),
        qualityMobile: _parseQ(json['qualityMobile'], SourceQuality.high),
        losslessOnlyOnLosslessOutputs:
            json['losslessOnlyOnLosslessOutputs'] as bool? ?? false,
        substituteYoutube: json['substituteYoutube'] as bool? ?? true,
        downloadQuality:
            _parseQ(json['downloadQuality'], SourceQuality.lossless),
        sourceCacheLimitMB: (json['sourceCacheLimitMB'] as num?)?.toInt() ?? 2048,
        upgradeWhilePlaying: json['upgradeWhilePlaying'] as bool? ?? false,
      );
}

class SourceSettingsNotifier extends Notifier<SourceSettings> {
  static const _key = 'source_settings';
  static SourceSettings current = const SourceSettings();

  @override
  SourceSettings build() {
    _load();
    return current;
  }

  Future<void> _load() async {
    final json = await LocalJsonStore.read(_key);
    if (json != null) {
      final loaded = SourceSettings.fromJson(json);
      current = loaded;
      SourceCache.instance.limitMB = loaded.sourceCacheLimitMB;
      state = loaded;
    }
  }

  Future<void> update(SourceSettings next) async {
    current = next;
    SourceCache.instance.limitMB = next.sourceCacheLimitMB;
    state = next;
    await LocalJsonStore.write(_key, next.toJson());
  }
}

final sourceSettingsProvider =
    NotifierProvider<SourceSettingsNotifier, SourceSettings>(
  SourceSettingsNotifier.new,
);
