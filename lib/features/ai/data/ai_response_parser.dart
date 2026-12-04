import 'dart:convert';

/// Cleans LLM responses (including reasoning `<think>` tags and markdown fences)
/// and extracts JSON arrays or objects reliably.
class AiResponseParser {
  static String stripChatter(String raw) {
    var cleaned = raw.trim();
    // Strip reasoning model <think>...</think> blocks.
    cleaned = cleaned.replaceAll(
      RegExp(r'<think>[\s\S]*?</think>', caseSensitive: false),
      '',
    );
    // Strip markdown code fences.
    cleaned = cleaned
        .replaceAll(RegExp(r'```json\s*', caseSensitive: false), '')
        .replaceAll('```', '')
        .trim();
    return cleaned;
  }

  static List<dynamic>? extractJsonArray(String raw) {
    final cleaned = stripChatter(raw);
    final start = cleaned.indexOf('[');
    final end = cleaned.lastIndexOf(']');
    if (start == -1 || end <= start) return null;
    final slice = cleaned.substring(start, end + 1);
    try {
      final decoded = jsonDecode(slice);
      return decoded is List ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? extractJsonObject(String raw) {
    final cleaned = stripChatter(raw);
    final start = cleaned.indexOf('{');
    final end = cleaned.lastIndexOf('}');
    if (start == -1 || end <= start) return null;
    final slice = cleaned.substring(start, end + 1);
    try {
      final decoded = jsonDecode(slice);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}
