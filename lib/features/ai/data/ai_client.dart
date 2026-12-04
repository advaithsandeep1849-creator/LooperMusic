import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../domain/ai_models.dart';

class AiClientException implements Exception {
  const AiClientException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

abstract class AiClient {
  Future<String> generateText({
    required String systemPrompt,
    required String userPrompt,
    double temperature = 0.3,
    int maxTokens = 2048,
  });

  Future<List<String>> fetchAvailableModels();

  Future<String> testConnection();
}

class AiClientFactory {
  static AiClient create({
    required AiProviderConfig config,
    required String apiKey,
    http.Client? httpClient,
  }) {
    final client = httpClient ?? http.Client();
    switch (config.provider) {
      case AiProviderType.gemini:
        return GeminiAiClient(
          apiKey: apiKey,
          model: config.model,
          baseUrl: config.baseUrl,
          httpClient: client,
        );
      case AiProviderType.ollama:
      case AiProviderType.groq:
      case AiProviderType.openai:
      case AiProviderType.deepseek:
      case AiProviderType.openrouter:
      case AiProviderType.mistral:
      case AiProviderType.custom:
        return OpenAiCompatibleClient(
          provider: config.provider,
          apiKey: apiKey,
          model: config.model,
          baseUrl: config.baseUrl,
          httpClient: client,
        );
    }
  }
}

class GeminiAiClient implements AiClient {
  GeminiAiClient({
    required this.apiKey,
    required this.model,
    required this.baseUrl,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final String baseUrl;
  final http.Client _http;

  static const _timeout = Duration(seconds: 45);

  String get _cleanBase => baseUrl.replaceAll(RegExp(r'/+$'), '');

  @override
  Future<String> generateText({
    required String systemPrompt,
    required String userPrompt,
    double temperature = 0.3,
    int maxTokens = 2048,
  }) async {
    if (apiKey.trim().isEmpty) {
      throw const AiClientException('Gemini API key is missing.');
    }
    final cleanModel = model.replaceFirst('models/', '');
    final uri = Uri.parse(
      '$_cleanBase/models/$cleanModel:generateContent?key=$apiKey',
    );
    final body = jsonEncode({
      'systemInstruction': {
        'parts': [
          {'text': systemPrompt},
        ],
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            {'text': userPrompt},
          ],
        },
      ],
      'generationConfig': {
        'temperature': temperature,
        'maxOutputTokens': maxTokens,
      },
    });

    final response = await _http
        .post(uri, headers: {'Content-Type': 'application/json'}, body: body)
        .timeout(_timeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AiClientException(
        _extractHttpError('Google Gemini', response.statusCode, response.body),
        statusCode: response.statusCode,
      );
    }

    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    final candidates = decoded['candidates'] as List? ?? const [];
    if (candidates.isEmpty) {
      throw const AiClientException('Gemini returned no candidates.');
    }
    final content = candidates.first['content'] as Map<String, dynamic>?;
    final parts = content?['parts'] as List? ?? const [];
    final text = parts
        .map((p) => (p as Map)['text']?.toString() ?? '')
        .join()
        .trim();
    if (text.isEmpty) {
      throw const AiClientException('Gemini returned an empty response.');
    }
    return text;
  }

  @override
  Future<List<String>> fetchAvailableModels() async {
    if (apiKey.trim().isEmpty) {
      return AiProviderType.gemini.presetModels;
    }
    final uri = Uri.parse('$_cleanBase/models?key=$apiKey');
    final response = await _http.get(uri).timeout(const Duration(seconds: 15));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AiClientException(
        _extractHttpError('Google Gemini', response.statusCode, response.body),
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    final models = (decoded['models'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .where((m) {
          final methods = (m['supportedGenerationMethods'] as List? ?? const [])
              .map((e) => e.toString())
              .toList();
          return methods.contains('generateContent');
        })
        .map((m) => (m['name'] as String? ?? '').replaceFirst('models/', ''))
        .where((name) => name.isNotEmpty)
        .toList();
    return models.isEmpty ? AiProviderType.gemini.presetModels : models;
  }

  @override
  Future<String> testConnection() async {
    final sw = Stopwatch()..start();
    final reply = await generateText(
      systemPrompt: 'Reply with OK only.',
      userPrompt: 'Ping',
      temperature: 0.0,
      maxTokens: 256,
    );
    sw.stop();
    return 'Connected to $model (${sw.elapsedMilliseconds}ms): $reply';
  }
}

class OpenAiCompatibleClient implements AiClient {
  OpenAiCompatibleClient({
    required this.provider,
    required this.apiKey,
    required this.model,
    required this.baseUrl,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final AiProviderType provider;
  final String apiKey;
  final String model;
  final String baseUrl;
  final http.Client _http;

  Duration get _timeout => provider == AiProviderType.ollama
      ? const Duration(seconds: 90)
      : const Duration(seconds: 45);

  String get _cleanBase {
    var b = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (provider == AiProviderType.ollama && b.endsWith('/v1')) {
      b = b.substring(0, b.length - 3);
    }
    return b;
  }

  String get _chatUrl {
    if (provider == AiProviderType.ollama) {
      return '$_cleanBase/v1/chat/completions';
    }
    return '$_cleanBase/chat/completions';
  }

  Map<String, String> _headers() {
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (apiKey.trim().isNotEmpty) {
      headers['Authorization'] = 'Bearer ${apiKey.trim()}';
    }
    return headers;
  }

  @override
  Future<String> generateText({
    required String systemPrompt,
    required String userPrompt,
    double temperature = 0.3,
    int maxTokens = 2048,
  }) async {
    if (provider.requiresApiKey && apiKey.trim().isEmpty) {
      throw AiClientException('${provider.displayName} API key is missing.');
    }

    final body = jsonEncode({
      'model': model,
      'temperature': temperature,
      'max_tokens': maxTokens,
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userPrompt},
      ],
    });

    final response = await _http
        .post(Uri.parse(_chatUrl), headers: _headers(), body: body)
        .timeout(_timeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AiClientException(
        _extractHttpError(
          provider.displayName,
          response.statusCode,
          response.body,
        ),
        statusCode: response.statusCode,
      );
    }

    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    final choices = decoded['choices'] as List? ?? const [];
    if (choices.isEmpty) {
      throw AiClientException('${provider.displayName} returned no choices.');
    }
    final message = choices.first['message'] as Map<String, dynamic>?;
    final content = (message?['content'] ?? '').toString().trim();
    if (content.isEmpty) {
      throw AiClientException(
        '${provider.displayName} returned an empty response.',
      );
    }
    return content;
  }

  @override
  Future<List<String>> fetchAvailableModels() async {
    if (provider == AiProviderType.ollama) {
      final uri = Uri.parse('$_cleanBase/api/tags');
      final response = await _http
          .get(uri, headers: _headers())
          .timeout(const Duration(seconds: 10));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw AiClientException(
          _extractHttpError('Ollama', response.statusCode, response.body),
          statusCode: response.statusCode,
        );
      }
      final decoded = jsonDecode(response.body) as Map<String, dynamic>;
      final models = (decoded['models'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((m) => (m['name'] as String? ?? '').trim())
          .where((name) => name.isNotEmpty)
          .toList();
      return models.isEmpty ? provider.presetModels : models;
    }

    if (provider.requiresApiKey && apiKey.trim().isEmpty) {
      return provider.presetModels;
    }

    final uri = Uri.parse('$_cleanBase/models');
    final response = await _http
        .get(uri, headers: _headers())
        .timeout(const Duration(seconds: 15));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AiClientException(
        _extractHttpError(
          provider.displayName,
          response.statusCode,
          response.body,
        ),
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    final rawModels = (decoded['data'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((m) => (m['id'] as String? ?? '').trim())
        .where((id) => id.isNotEmpty)
        .toList();

    final chatModels = rawModels.where((id) {
      final lower = id.toLowerCase();
      return !lower.contains('whisper') &&
          !lower.contains('orpheus') &&
          !lower.contains('prompt-guard') &&
          !lower.contains('safeguard') &&
          !lower.contains('tts') &&
          !lower.contains('embedding');
    }).toList()
      ..sort((a, b) {
        int rank(String s) {
          final l = s.toLowerCase();
          if (l.contains('gpt-oss-20b') || l.contains('llama-3.1-8b')) return 0;
          if (l.contains('llama-3.3') || l.contains('gpt-oss-120b')) return 1;
          if (l.contains('qwen') || l.contains('llama') || l.contains('mistral')) {
            return 2;
          }
          return 3;
        }
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : a.compareTo(b);
      });

    final models = chatModels.isNotEmpty ? chatModels : rawModels;
    return models.isEmpty ? provider.presetModels : models;
  }

  @override
  Future<String> testConnection() async {
    final sw = Stopwatch()..start();
    if (provider == AiProviderType.ollama) {
      // Verify server reachability first, then test generation with selected model.
      await fetchAvailableModels();
    }
    final reply = await generateText(
      systemPrompt: 'Reply with OK only.',
      userPrompt: 'Ping',
      temperature: 0.0,
      maxTokens: 256,
    );
    sw.stop();
    return 'Connected to $model (${sw.elapsedMilliseconds}ms): $reply';
  }
}

String _extractHttpError(String provider, int statusCode, String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) {
      final err = decoded['error'];
      if (err is Map<String, dynamic> && err['message'] != null) {
        return '$provider ($statusCode): ${err['message']}';
      }
      if (err is String && err.isNotEmpty) {
        return '$provider ($statusCode): $err';
      }
    }
  } catch (_) {}
  if (statusCode == 401 || statusCode == 403) {
    return '$provider ($statusCode): Invalid or unauthorized API key.';
  }
  if (statusCode == 429) {
    return '$provider (429): Rate limit / quota exceeded. Try again shortly.';
  }
  return '$provider HTTP $statusCode: ${body.length > 160 ? body.substring(0, 160) : body}';
}
