import 'dart:io';

/// URL validation, LAN/loopback detection, and token redaction (`docs/lossless/10`).
abstract final class UrlPolicy {
  static const _blockedSchemes = {
    'file',
    'fd',
    'lavf',
    'av',
    'memory',
    'ytdl',
    'edl',
    'data',
    'javascript',
  };

  /// Returns `scheme://host/***` so tokens in path or query never hit logs.
  static String redact(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) {
      return '***';
    }
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host}$port/***';
  }

  /// Returns `scheme://host[:port]` (no path, no query, no credentials).
  static String originOf(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) return '';
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme.toLowerCase()}://${uri.host}$port';
  }

  static bool isLoopbackOrLan(Uri uri) {
    final host = uri.host.toLowerCase();
    if (host == 'localhost' || host == '127.0.0.1' || host == '::1') {
      return true;
    }
    if (host.endsWith('.local')) return true;
    final addr = InternetAddress.tryParse(host);
    if (addr == null || addr.type != InternetAddressType.IPv4) return false;
    final b = addr.rawAddress;
    // 127.0.0.0/8
    if (b[0] == 127) return true;
    // 10.0.0.0/8
    if (b[0] == 10) return true;
    // 192.168.0.0/16
    if (b[0] == 192 && b[1] == 168) return true;
    // 172.16.0.0/12 (172.16..172.31)
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
    // Tailscale CGNAT 100.64.0.0/10 (100.64..100.127)
    if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return true;
    return false;
  }

  /// Checks whether [rawUrl] is safe to connect to as a source or stream.
  static ({bool allowed, bool isLanCleartext, String? error}) validate(
    String rawUrl,
  ) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return (allowed: false, isLanCleartext: false, error: 'Invalid URL');
    }
    final scheme = uri.scheme.toLowerCase();
    if (_blockedSchemes.contains(scheme)) {
      return (
        allowed: false,
        isLanCleartext: false,
        error: 'Blocked URL scheme: $scheme',
      );
    }
    if (scheme == 'https') {
      return (allowed: true, isLanCleartext: false, error: null);
    }
    if (scheme == 'http') {
      if (isLoopbackOrLan(uri)) {
        return (allowed: true, isLanCleartext: true, error: null);
      }
      return (
        allowed: false,
        isLanCleartext: false,
        error: 'HTTPS is required for public hosts',
      );
    }
    return (
      allowed: false,
      isLanCleartext: false,
      error: 'Unsupported URL scheme: $scheme',
    );
  }

  static bool isAllowedStreamUrl(String rawUrl) => validate(rawUrl).allowed;
}
