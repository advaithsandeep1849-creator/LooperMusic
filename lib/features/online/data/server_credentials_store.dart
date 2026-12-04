import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';

/// Non-sensitive metadata for a user-configured OpenSubsonic server.
/// Stored in [LocalJsonStore]; credentials are never stored here.
class OpenSubsonicServerConfig {
  const OpenSubsonicServerConfig({
    required this.serverId,
    required this.displayName,
    required this.baseUrl,
    this.allowInsecureHttp = false,
    this.serverType,
    this.apiVersion,
    this.isOpenSubsonic = false,
    this.supportsFormPost = false,
  });

  final String serverId;
  final String displayName;
  final String baseUrl;
  final bool allowInsecureHttp;
  final String? serverType;
  final String? apiVersion;
  final bool isOpenSubsonic;
  final bool supportsFormPost;

  OpenSubsonicServerConfig copyWith({
    String? serverId,
    String? displayName,
    String? baseUrl,
    bool? allowInsecureHttp,
    String? serverType,
    String? apiVersion,
    bool? isOpenSubsonic,
    bool? supportsFormPost,
  }) {
    return OpenSubsonicServerConfig(
      serverId: serverId ?? this.serverId,
      displayName: displayName ?? this.displayName,
      baseUrl: baseUrl ?? this.baseUrl,
      allowInsecureHttp: allowInsecureHttp ?? this.allowInsecureHttp,
      serverType: serverType ?? this.serverType,
      apiVersion: apiVersion ?? this.apiVersion,
      isOpenSubsonic: isOpenSubsonic ?? this.isOpenSubsonic,
      supportsFormPost: supportsFormPost ?? this.supportsFormPost,
    );
  }

  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'displayName': displayName,
    'baseUrl': baseUrl,
    'allowInsecureHttp': allowInsecureHttp,
    if (serverType != null) 'serverType': serverType,
    if (apiVersion != null) 'apiVersion': apiVersion,
    'isOpenSubsonic': isOpenSubsonic,
    'supportsFormPost': supportsFormPost,
  };

  factory OpenSubsonicServerConfig.fromJson(Map<String, dynamic> json) {
    return OpenSubsonicServerConfig(
      serverId: json['serverId'] as String? ?? '',
      displayName: json['displayName'] as String? ?? '',
      baseUrl: json['baseUrl'] as String? ?? '',
      allowInsecureHttp: json['allowInsecureHttp'] as bool? ?? false,
      serverType: json['serverType'] as String?,
      apiVersion: json['apiVersion'] as String?,
      isOpenSubsonic: json['isOpenSubsonic'] as bool? ?? false,
      supportsFormPost: json['supportsFormPost'] as bool? ?? false,
    );
  }
}

/// Sensitive server credentials stored exclusively in [SecureKeyValueStorage].
class OpenSubsonicCredentials {
  const OpenSubsonicCredentials({
    required this.username,
    this.password,
    this.apiKey,
  });

  final String username;
  final String? password;
  final String? apiKey;

  bool get hasSecret =>
      (password != null && password!.isNotEmpty) ||
      (apiKey != null && apiKey!.isNotEmpty);

  Map<String, dynamic> toJson() => {
    'username': username,
    if (password != null) 'password': password,
    if (apiKey != null) 'apiKey': apiKey,
  };

  factory OpenSubsonicCredentials.fromJson(Map<String, dynamic> json) {
    return OpenSubsonicCredentials(
      username: json['username'] as String? ?? '',
      password: json['password'] as String?,
      apiKey: json['apiKey'] as String?,
    );
  }

  @override
  String toString() =>
      'OpenSubsonicCredentials(username: $username, '
      'hasPassword: ${password != null && password!.isNotEmpty}, '
      'hasApiKey: ${apiKey != null && apiKey!.isNotEmpty})';
}

/// Abstract key-value secure storage for dependency injection in tests.
abstract interface class SecureKeyValueStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Production [SecureKeyValueStorage] backed by `flutter_secure_storage`.
class FlutterSecureKeyValueStorage implements SecureKeyValueStorage {
  const FlutterSecureKeyValueStorage([
    this._storage = const FlutterSecureStorage(),
  ]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Abstract non-sensitive config store for testability.
abstract interface class ServerConfigStore {
  Future<Map<String, dynamic>?> readState();
  Future<void> writeState(Map<String, dynamic> state);
}

/// Production [ServerConfigStore] backed by [LocalJsonStore].
class LocalJsonServerConfigStore implements ServerConfigStore {
  const LocalJsonServerConfigStore();

  static const _storeKey = 'opensubsonic_servers_v1';

  @override
  Future<Map<String, dynamic>?> readState() async {
    final raw = await LocalJsonStore.read(_storeKey);
    if (raw is Map) {
      return Map<String, dynamic>.from(raw);
    }
    return null;
  }

  @override
  Future<void> writeState(Map<String, dynamic> state) =>
      LocalJsonStore.write(_storeKey, state);
}

/// Validation error for server URL or security policy violations.
class ServerUrlValidationException implements Exception {
  const ServerUrlValidationException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Coordinates multi-server [OpenSubsonicServerConfig] metadata and
/// per-server [OpenSubsonicCredentials] in secure storage.
class ServerCredentialsStore {
  ServerCredentialsStore({
    SecureKeyValueStorage? secureStorage,
    ServerConfigStore? configStore,
  }) : _secureStorage = secureStorage ?? const FlutterSecureKeyValueStorage(),
       _configStore = configStore ?? const LocalJsonServerConfigStore();

  static final ServerCredentialsStore instance = ServerCredentialsStore();

  final SecureKeyValueStorage _secureStorage;
  final ServerConfigStore _configStore;

  static const _credPrefix = 'opensubsonic_creds_';

  /// Normalizes and validates a server URL, requiring HTTPS unless
  /// [allowInsecureHttp] is explicitly enabled by the user.
  static String validateAndNormalizeUrl(
    String rawUrl, {
    required bool allowInsecureHttp,
  }) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      throw const ServerUrlValidationException('Server URL cannot be empty');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw const ServerUrlValidationException(
        'Enter a valid server URL (e.g. https://music.example.com)',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') {
      throw const ServerUrlValidationException(
        'Only HTTPS (or explicitly enabled LAN HTTP) URLs are supported',
      );
    }
    if (scheme == 'http' && !allowInsecureHttp) {
      throw const ServerUrlValidationException(
        'HTTPS is required by default. Enable "Allow insecure HTTP" only for trusted LAN servers.',
      );
    }
    var normalized = uri.toString();
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  /// Generates a stable server identifier from a normalized URL + username.
  static String buildServerId(String normalizedUrl, String username) {
    final host = Uri.parse(normalizedUrl).host.toLowerCase();
    final port = Uri.parse(normalizedUrl).hasPort
        ? '_${Uri.parse(normalizedUrl).port}'
        : '';
    final cleanUser = username.trim().toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9_-]'),
      '_',
    );
    return 'subsonic_$host${port}_$cleanUser';
  }

  Future<({List<OpenSubsonicServerConfig> servers, String? activeServerId})>
  loadState() async {
    final raw = await _configStore.readState();
    if (raw == null) {
      return (servers: <OpenSubsonicServerConfig>[], activeServerId: null);
    }
    final rawList = raw['servers'];
    final servers = <OpenSubsonicServerConfig>[];
    if (rawList is List) {
      for (final item in rawList) {
        if (item is Map) {
          final cfg = OpenSubsonicServerConfig.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (cfg.serverId.isNotEmpty && cfg.baseUrl.isNotEmpty) {
            servers.add(cfg);
          }
        }
      }
    }
    final activeId = raw['activeServerId'] as String?;
    return (servers: servers, activeServerId: activeId);
  }

  Future<OpenSubsonicServerConfig?> getActiveServer() async {
    final state = await loadState();
    if (state.servers.isEmpty) return null;
    if (state.activeServerId != null) {
      for (final s in state.servers) {
        if (s.serverId == state.activeServerId) return s;
      }
    }
    return state.servers.first;
  }

  Future<OpenSubsonicCredentials?> getCredentials(String serverId) async {
    final raw = await _secureStorage.read('$_credPrefix$serverId');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return OpenSubsonicCredentials.fromJson(
          Map<String, dynamic>.from(decoded),
        );
      }
    } catch (_) {}
    return null;
  }

  Future<void> saveServer(
    OpenSubsonicServerConfig config,
    OpenSubsonicCredentials credentials, {
    bool setActive = true,
  }) async {
    validateAndNormalizeUrl(
      config.baseUrl,
      allowInsecureHttp: config.allowInsecureHttp,
    );
    await _secureStorage.write(
      '$_credPrefix${config.serverId}',
      jsonEncode(credentials.toJson()),
    );
    final current = await loadState();
    final updated = [
      for (final s in current.servers)
        if (s.serverId != config.serverId) s,
      config,
    ];
    final activeId = setActive
        ? config.serverId
        : (current.activeServerId ?? config.serverId);
    await _configStore.writeState({
      'activeServerId': activeId,
      'servers': [for (final s in updated) s.toJson()],
    });
  }

  Future<void> setActiveServer(String serverId) async {
    final current = await loadState();
    if (!current.servers.any((s) => s.serverId == serverId)) return;
    await _configStore.writeState({
      'activeServerId': serverId,
      'servers': [for (final s in current.servers) s.toJson()],
    });
  }

  Future<void> deleteServer(String serverId) async {
    await _secureStorage.delete('$_credPrefix$serverId');
    final current = await loadState();
    final remaining = [
      for (final s in current.servers)
        if (s.serverId != serverId) s,
    ];
    final nextActive = current.activeServerId == serverId
        ? (remaining.isNotEmpty ? remaining.first.serverId : null)
        : current.activeServerId;
    await _configStore.writeState({
      'activeServerId': nextActive,
      'servers': [for (final s in remaining) s.toJson()],
    });
  }
}
