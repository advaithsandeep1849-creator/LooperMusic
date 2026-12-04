import 'package:looper_player/core/services/storage/db_service.dart';

/// Supported BYOK AI providers (local & cloud).
enum AiProviderType {
  ollama(
    id: 'ollama',
    displayName: 'Ollama (Local)',
    defaultBaseUrl: 'http://192.168.1.100:11434',
    defaultModel: 'llama3.2',
    requiresApiKey: false,
    hasCustomUrl: true,
    presetModels: ['llama3.2', 'llama3.1', 'qwen2.5:7b', 'mistral', 'gemma2'],
  ),
  groq(
    id: 'groq',
    displayName: 'Groq (Free Tier / Fast)',
    defaultBaseUrl: 'https://api.groq.com/openai/v1',
    defaultModel: 'llama-3.3-70b-versatile',
    requiresApiKey: true,
    hasCustomUrl: false,
    presetModels: [
      'llama-3.3-70b-versatile',
      'llama-3.1-8b-instant',
      'mixtral-8x7b-32768',
      'gemma2-9b-it',
    ],
  ),
  gemini(
    id: 'gemini',
    displayName: 'Google Gemini',
    defaultBaseUrl: 'https://generativelanguage.googleapis.com/v1beta',
    defaultModel: 'gemini-2.5-flash',
    requiresApiKey: true,
    hasCustomUrl: false,
    presetModels: [
      'gemini-2.5-flash',
      'gemini-2.5-pro',
      'gemini-2.0-flash',
    ],
  ),
  openai(
    id: 'openai',
    displayName: 'OpenAI',
    defaultBaseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-4o-mini',
    requiresApiKey: true,
    hasCustomUrl: false,
    presetModels: ['gpt-4o-mini', 'gpt-4o', 'gpt-4.1-mini'],
  ),
  deepseek(
    id: 'deepseek',
    displayName: 'DeepSeek',
    defaultBaseUrl: 'https://api.deepseek.com/v1',
    defaultModel: 'deepseek-chat',
    requiresApiKey: true,
    hasCustomUrl: false,
    presetModels: ['deepseek-chat', 'deepseek-reasoner'],
  ),
  openrouter(
    id: 'openrouter',
    displayName: 'OpenRouter',
    defaultBaseUrl: 'https://openrouter.ai/api/v1',
    defaultModel: 'meta-llama/llama-3.3-70b-instruct:free',
    requiresApiKey: true,
    hasCustomUrl: false,
    presetModels: [
      'meta-llama/llama-3.3-70b-instruct:free',
      'google/gemini-2.0-flash-exp:free',
      'qwen/qwen-2.5-72b-instruct:free',
    ],
  ),
  mistral(
    id: 'mistral',
    displayName: 'Mistral',
    defaultBaseUrl: 'https://api.mistral.ai/v1',
    defaultModel: 'mistral-small-latest',
    requiresApiKey: true,
    hasCustomUrl: false,
    presetModels: ['mistral-small-latest', 'mistral-medium-latest'],
  ),
  custom(
    id: 'custom',
    displayName: 'Custom (OpenAI-Compatible)',
    defaultBaseUrl: 'http://localhost:8000/v1',
    defaultModel: 'default',
    requiresApiKey: false,
    hasCustomUrl: true,
    presetModels: [],
  );

  const AiProviderType({
    required this.id,
    required this.displayName,
    required this.defaultBaseUrl,
    required this.defaultModel,
    required this.requiresApiKey,
    required this.hasCustomUrl,
    required this.presetModels,
  });

  final String id;
  final String displayName;
  final String defaultBaseUrl;
  final String defaultModel;
  final bool requiresApiKey;
  final bool hasCustomUrl;
  final List<String> presetModels;

  static AiProviderType fromId(String? id) {
    return AiProviderType.values.firstWhere(
      (p) => p.id == id,
      orElse: () => AiProviderType.groq,
    );
  }
}

/// Whether the user wants to generate a playback Queue or a saved Playlist.
enum AiOutputTarget { queue, playlist }

/// Cached semantic/audio-vibe metadata for an offline [Song].
class SongAiTag {
  const SongAiTag({
    required this.songPath,
    required this.subgenres,
    required this.energy,
    required this.moods,
    required this.vibe,
    required this.analyzedAt,
  });

  final String songPath;
  final List<String> subgenres;
  final double energy; // 0.0 (ambient/calm) .. 1.0 (intense/aggressive)
  final List<String> moods;
  final String vibe;
  final DateTime analyzedAt;

  bool get isHighEnergy => energy >= 0.7;

  Map<String, dynamic> toJson() => {
        'songPath': songPath,
        'subgenres': subgenres,
        'energy': energy,
        'moods': moods,
        'vibe': vibe,
        'analyzedAt': analyzedAt.toIso8601String(),
      };

  factory SongAiTag.fromJson(Map<String, dynamic> json) {
    final rawEnergy = (json['energy'] as num?)?.toDouble() ?? 0.5;
    return SongAiTag(
      songPath: json['songPath'] as String? ?? '',
      subgenres: (json['subgenres'] as List? ?? const [])
          .map((e) => e.toString().trim().toLowerCase())
          .where((e) => e.isNotEmpty)
          .toList(),
      energy: rawEnergy.clamp(0.0, 1.0),
      moods: (json['moods'] as List? ?? const [])
          .map((e) => e.toString().trim().toLowerCase())
          .where((e) => e.isNotEmpty)
          .toList(),
      vibe: (json['vibe'] as String? ?? '').trim(),
      analyzedAt: DateTime.tryParse(json['analyzedAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}

/// Non-secret configuration for the active AI provider.
class AiProviderConfig {
  const AiProviderConfig({
    required this.provider,
    required this.model,
    required this.baseUrl,
    this.hasApiKey = false,
  });

  final AiProviderType provider;
  final String model;
  final String baseUrl;
  final bool hasApiKey;

  bool get isReady =>
      model.trim().isNotEmpty &&
      (!provider.hasCustomUrl || baseUrl.trim().isNotEmpty) &&
      (!provider.requiresApiKey || hasApiKey);

  AiProviderConfig copyWith({
    AiProviderType? provider,
    String? model,
    String? baseUrl,
    bool? hasApiKey,
  }) {
    return AiProviderConfig(
      provider: provider ?? this.provider,
      model: model ?? this.model,
      baseUrl: baseUrl ?? this.baseUrl,
      hasApiKey: hasApiKey ?? this.hasApiKey,
    );
  }
}

/// Result returned by the AI generator for preview & refinement.
class AiGenerationResult {
  const AiGenerationResult({
    required this.songs,
    required this.suggestedName,
    required this.target,
    required this.prompt,
    this.requestedCount,
    this.analyzedOnTheFlyCount = 0,
    this.note,
  });

  final List<Song> songs;
  final String suggestedName;
  final AiOutputTarget target;
  final String prompt;
  final int? requestedCount;
  final int analyzedOnTheFlyCount;
  final String? note;

  AiGenerationResult copyWith({
    List<Song>? songs,
    String? suggestedName,
    AiOutputTarget? target,
    String? prompt,
    int? requestedCount,
    int? analyzedOnTheFlyCount,
    String? note,
  }) {
    return AiGenerationResult(
      songs: songs ?? this.songs,
      suggestedName: suggestedName ?? this.suggestedName,
      target: target ?? this.target,
      prompt: prompt ?? this.prompt,
      requestedCount: requestedCount ?? this.requestedCount,
      analyzedOnTheFlyCount:
          analyzedOnTheFlyCount ?? this.analyzedOnTheFlyCount,
      note: note ?? this.note,
    );
  }
}
