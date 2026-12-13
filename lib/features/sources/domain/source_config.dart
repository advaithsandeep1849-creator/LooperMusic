/// Kinds of music sources Looper supports.
enum SourceKind {
  addon(needsServer: true, canServeLossless: true),
  subsonic(needsServer: true, canServeLossless: true),
  jellyfin(needsServer: true, canServeLossless: true),
  jiosaavn(needsServer: false, canServeLossless: false),
  monochrome(needsServer: false, canServeLossless: true),
  youtube(needsServer: false, canServeLossless: false);

  const SourceKind({required this.needsServer, required this.canServeLossless});

  final bool needsServer;
  final bool canServeLossless;
}

class AddonOption {
  const AddonOption({required this.value, required this.label});

  final String value;
  final String label;

  Map<String, dynamic> toJson() => {'value': value, 'label': label};

  factory AddonOption.fromJson(Map<String, dynamic> json) => AddonOption(
    value: json['value']?.toString() ?? '',
    label: json['label']?.toString() ?? json['value']?.toString() ?? '',
  );
}

class AddonSetting {
  const AddonSetting({
    required this.key,
    this.type = 'select',
    this.defaultValue,
    this.options = const [],
  });

  final String key;
  final String type;
  final String? defaultValue;
  final List<AddonOption> options;

  Map<String, dynamic> toJson() => {
    'key': key,
    'type': type,
    if (defaultValue != null) 'default': defaultValue,
    if (options.isNotEmpty) 'options': [for (final o in options) o.toJson()],
  };

  factory AddonSetting.fromJson(Map<String, dynamic> json) {
    final rawOpts = json['options'];
    return AddonSetting(
      key: json['key']?.toString() ?? '',
      type: json['type']?.toString() ?? 'select',
      defaultValue: json['default']?.toString(),
      options: rawOpts is List
          ? [
              for (final o in rawOpts)
                if (o is Map<String, dynamic>) AddonOption.fromJson(o),
            ]
          : const [],
    );
  }
}

class AddonPolicy {
  const AddonPolicy({
    this.id,
    this.name,
    this.version,
    this.resources = const [],
    this.settings = const [],
    this.allowDownloads = true,
    this.checkValidLossless = false,
    this.bitchordAuth = false,
    this.hasManifest = true,
  });

  final String? id;
  final String? name;
  final String? version;
  final List<String> resources;
  final List<AddonSetting> settings;
  final bool allowDownloads;
  final bool checkValidLossless;
  final bool bitchordAuth;
  final bool hasManifest;

  Map<String, dynamic> toJson() => {
    if (id != null) 'id': id,
    if (name != null) 'name': name,
    if (version != null) 'version': version,
    'resources': resources,
    'settings': [for (final s in settings) s.toJson()],
    'allowDownloads': allowDownloads,
    'checkValidLossless': checkValidLossless,
    'bitchordAuth': bitchordAuth,
    'hasManifest': hasManifest,
  };

  factory AddonPolicy.fromJson(Map<String, dynamic> json) {
    final rawRes = json['resources'];
    final rawSet = json['settings'];
    return AddonPolicy(
      id: json['id']?.toString(),
      name: json['name']?.toString(),
      version: json['version']?.toString(),
      resources: rawRes is List
          ? [for (final r in rawRes) r.toString()]
          : const [],
      settings: rawSet is List
          ? [
              for (final s in rawSet)
                if (s is Map<String, dynamic>) AddonSetting.fromJson(s),
            ]
          : const [],
      allowDownloads: json['allowDownloads'] as bool? ?? true,
      checkValidLossless: json['checkValidLossless'] as bool? ?? false,
      bitchordAuth: json['bitchordAuth'] as bool? ?? false,
      hasManifest: json['hasManifest'] as bool? ?? true,
    );
  }
}

/// Configuration for one music source, stored in `LocalJsonStore` under `sources`.
class SourceConfig {
  const SourceConfig({
    required this.id,
    required this.kind,
    required this.label,
    this.baseUrl = '',
    this.username,
    this.secretRef,
    this.enabled = true,
    this.pickedQuality,
    this.policy,
  });

  /// Fixed id for the built-in YouTube source.
  static const youtubeId = 'youtube';

  /// Fixed id for the built-in JioSaavn source.
  static const jiosaavnId = 'jiosaavn';

  /// Fixed id for the built-in Monochrome source.
  static const monochromeId = 'monochrome';

  /// 8 chars `[a-z0-9]` (never `:`), or `youtube` for the built-in source.
  final String id;
  final SourceKind kind;
  final String label;

  /// Origin only (`scheme://host[:port]`) for addons with secret paths, or
  /// server base URL for Subsonic/Jellyfin. No secrets here.
  final String baseUrl;
  final String? username;
  final String? secretRef;
  final bool enabled;
  final String? pickedQuality;
  final AddonPolicy? policy;

  bool get isYouTube => id == youtubeId;

  /// Built in: no server, no editor, cannot be removed.
  bool get isBuiltIn =>
      isYouTube || id == jiosaavnId || id == monochromeId;

  bool get canServeLossless {
    if (!kind.canServeLossless) return false;
    return true;
  }

  SourceConfig copyWith({
    String? id,
    SourceKind? kind,
    String? label,
    String? baseUrl,
    String? username,
    String? secretRef,
    bool? enabled,
    String? pickedQuality,
    AddonPolicy? policy,
    bool clearPickedQuality = false,
    bool clearPolicy = false,
  }) {
    return SourceConfig(
      id: id ?? this.id,
      kind: kind ?? this.kind,
      label: label ?? this.label,
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      secretRef: secretRef ?? this.secretRef,
      enabled: enabled ?? this.enabled,
      pickedQuality: clearPickedQuality
          ? null
          : (pickedQuality ?? this.pickedQuality),
      policy: clearPolicy ? null : (policy ?? this.policy),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    'label': label,
    'baseUrl': baseUrl,
    if (username != null) 'username': username,
    if (secretRef != null) 'secretRef': secretRef,
    'enabled': enabled,
    if (pickedQuality != null) 'pickedQuality': pickedQuality,
    if (policy != null) 'policy': policy!.toJson(),
  };

  factory SourceConfig.fromJson(Map<String, dynamic> json) {
    final kindStr = json['kind']?.toString() ?? 'youtube';
    final kind = SourceKind.values.firstWhere(
      (k) => k.name == kindStr,
      orElse: () => SourceKind.addon,
    );
    final rawPolicy = json['policy'];
    return SourceConfig(
      id: json['id']?.toString() ?? '',
      kind: kind,
      label: json['label']?.toString() ?? '',
      baseUrl: json['baseUrl']?.toString() ?? '',
      username: json['username']?.toString(),
      secretRef: json['secretRef']?.toString(),
      enabled: json['enabled'] as bool? ?? true,
      pickedQuality: json['pickedQuality']?.toString(),
      policy: rawPolicy is Map<String, dynamic>
          ? AddonPolicy.fromJson(rawPolicy)
          : null,
    );
  }

  static const youtubeDefault = SourceConfig(
    id: youtubeId,
    kind: SourceKind.youtube,
    label: 'YouTube Music',
    enabled: true,
  );

  /// Off until the user turns it on; 320 kbps AAC beats YouTube's ~160 Opus.
  static const jiosaavnDefault = SourceConfig(
    id: jiosaavnId,
    kind: SourceKind.jiosaavn,
    label: 'JioSaavn',
    enabled: false,
  );

  /// Off until the user turns it on; serves FLAC lossless audio.
  static const monochromeDefault = SourceConfig(
    id: monochromeId,
    kind: SourceKind.monochrome,
    label: 'Monochrome',
    enabled: false,
  );
}

/// Helpers for `src:<configId>:<trackId>` song paths.
///
/// `trackId` itself may contain `:` (e.g. `qb:123`), so splitting always stops
/// after the first two colons.
abstract final class SourcePath {
  static const prefix = 'src:';

  static String format(String configId, String trackId) =>
      '$prefix$configId:$trackId';

  static ({String configId, String trackId})? parse(String path) {
    if (!path.startsWith(prefix)) return null;
    final rest = path.substring(prefix.length);
    final idx = rest.indexOf(':');
    if (idx <= 0 || idx >= rest.length - 1) return null;
    final configId = rest.substring(0, idx);
    final trackId = rest.substring(idx + 1);
    return (configId: configId, trackId: trackId);
  }
}
