import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/ai_models.dart';

/// Persists BYOK AI provider settings, secure API keys, and cached song AI tags.
class AiSettingsStore {
  AiSettingsStore({
    FlutterSecureStorage? secureStorage,
    Future<Directory> Function()? supportDirProvider,
  })  : _secureStorage = secureStorage ?? const FlutterSecureStorage(),
        _supportDirProvider =
            supportDirProvider ?? getApplicationSupportDirectory;

  static final AiSettingsStore instance = AiSettingsStore();

  static String _apiKeyName(AiProviderType p) => 'looper_ai_api_key_${p.id}';

  final FlutterSecureStorage _secureStorage;
  final Future<Directory> Function() _supportDirProvider;

  Map<String, dynamic>? _settingsCache;
  Map<String, SongAiTag>? _tagCache;

  Future<File> _settingsFile() async {
    final dir = await _supportDirProvider();
    return File('${dir.path}${Platform.pathSeparator}ai_settings.json');
  }

  Future<Map<String, dynamic>> _loadSettings() async {
    if (_settingsCache != null) {
      return Map<String, dynamic>.from(_settingsCache!);
    }
    try {
      final file = await _settingsFile();
      if (!await file.exists()) {
        _settingsCache = {};
        return {};
      }
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) {
        _settingsCache = {};
        return {};
      }
      final decoded = jsonDecode(raw);
      _settingsCache =
          decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
      return Map<String, dynamic>.from(_settingsCache!);
    } catch (_) {
      _settingsCache = {};
      return {};
    }
  }

  Future<void> _saveSettings(Map<String, dynamic> data) async {
    _settingsCache = Map<String, dynamic>.from(data);
    final file = await _settingsFile();
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    await file.writeAsString(jsonEncode(data));
  }

  Future<AiProviderType> getActiveProvider() async {
    final data = await _loadSettings();
    return AiProviderType.fromId(data['activeProvider'] as String?);
  }

  Future<void> setActiveProvider(AiProviderType provider) async {
    final data = await _loadSettings();
    data['activeProvider'] = provider.id;
    await _saveSettings(data);
  }

  Future<String> getModel(AiProviderType provider) async {
    final data = await _loadSettings();
    final models = (data['models'] as Map?)?.cast<String, dynamic>();
    final saved = (models?[provider.id] as String?)?.trim();
    return (saved == null || saved.isEmpty) ? provider.defaultModel : saved;
  }

  Future<void> setModel(AiProviderType provider, String model) async {
    final data = await _loadSettings();
    final models =
        Map<String, dynamic>.from((data['models'] as Map?) ?? const {});
    models[provider.id] = model.trim();
    data['models'] = models;
    await _saveSettings(data);
  }

  Future<String> getBaseUrl(AiProviderType provider) async {
    final data = await _loadSettings();
    final urls = (data['baseUrls'] as Map?)?.cast<String, dynamic>();
    final saved = (urls?[provider.id] as String?)?.trim();
    return (saved == null || saved.isEmpty) ? provider.defaultBaseUrl : saved;
  }

  Future<void> setBaseUrl(AiProviderType provider, String baseUrl) async {
    final data = await _loadSettings();
    final urls =
        Map<String, dynamic>.from((data['baseUrls'] as Map?) ?? const {});
    urls[provider.id] = baseUrl.trim();
    data['baseUrls'] = urls;
    await _saveSettings(data);
  }

  Future<String> getApiKey(AiProviderType provider) async {
    try {
      return (await _secureStorage.read(key: _apiKeyName(provider)))?.trim() ??
          '';
    } catch (_) {
      return '';
    }
  }

  Future<void> setApiKey(AiProviderType provider, String apiKey) async {
    final trimmed = apiKey.trim();
    if (trimmed.isEmpty) {
      await _secureStorage.delete(key: _apiKeyName(provider));
    } else {
      await _secureStorage.write(key: _apiKeyName(provider), value: trimmed);
    }
  }

  Future<AiProviderConfig> loadActiveConfig() async {
    final provider = await getActiveProvider();
    return loadConfigFor(provider);
  }

  Future<AiProviderConfig> loadConfigFor(AiProviderType provider) async {
    final model = await getModel(provider);
    final baseUrl = await getBaseUrl(provider);
    final apiKey = await getApiKey(provider);
    return AiProviderConfig(
      provider: provider,
      model: model,
      baseUrl: baseUrl,
      hasApiKey: apiKey.isNotEmpty,
    );
  }

  Future<File> _tagsFile() async {
    final dir = await _supportDirProvider();
    return File('${dir.path}${Platform.pathSeparator}ai_song_tags.json');
  }

  Future<Map<String, SongAiTag>> loadSongTags() async {
    if (_tagCache != null) return Map<String, SongAiTag>.from(_tagCache!);
    try {
      final file = await _tagsFile();
      if (!await file.exists()) {
        _tagCache = {};
        return {};
      }
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) {
        _tagCache = {};
        return {};
      }
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final map = <String, SongAiTag>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map<String, dynamic>) {
          final tag = SongAiTag.fromJson(entry.value as Map<String, dynamic>);
          if (tag.songPath.isNotEmpty) {
            map[entry.key] = tag;
          }
        }
      }
      _tagCache = map;
      return Map<String, SongAiTag>.from(map);
    } catch (_) {
      _tagCache = {};
      return {};
    }
  }

  Future<void> saveSongTags(Map<String, SongAiTag> updates) async {
    final existing = await loadSongTags();
    existing.addAll(updates);
    _tagCache = existing;
    final file = await _tagsFile();
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    final payload = <String, dynamic>{
      for (final entry in existing.entries) entry.key: entry.value.toJson(),
    };
    await file.writeAsString(jsonEncode(payload));
  }

  Future<void> clearSongTags() async {
    _tagCache = {};
    final file = await _tagsFile();
    if (await file.exists()) {
      await file.delete();
    }
  }
}
