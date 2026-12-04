import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:looper_player/features/online/data/flac_verifier.dart';
import 'package:looper_player/features/online/data/open_subsonic_client.dart';
import 'package:looper_player/features/online/domain/audio_source_provider.dart';

/// Structured failure classification used to decide whether a failed FLAC
/// download should be retried or marked permanently failed.
class FailureClassification {
  const FailureClassification({
    required this.isTransient,
    required this.reasonCode,
    required this.message,
    this.retryAfter,
  });

  final bool isTransient;
  final String reasonCode;
  final String message;
  final Duration? retryAfter;
}

/// Classifies download exceptions into transient (retryable) vs permanent
/// failures.
abstract final class FailureClassifier {
  static FailureClassification classify(Object error) {
    if (error is DownloadCancelledException) {
      return const FailureClassification(
        isTransient: false,
        reasonCode: 'cancelled',
        message: 'Download cancelled',
      );
    }
    if (error is FlacIntegrityException) {
      return FailureClassification(
        isTransient: false,
        reasonCode: 'flac_integrity',
        message: error.toString(),
      );
    }
    if (error is OpenSubsonicAuthException) {
      return FailureClassification(
        isTransient: false,
        reasonCode: 'auth',
        message: error.toString(),
      );
    }
    if (error is OpenSubsonicNotFoundException) {
      return FailureClassification(
        isTransient: false,
        reasonCode: 'not_found',
        message: error.toString(),
      );
    }
    if (error is OpenSubsonicFormatException) {
      return FailureClassification(
        isTransient: false,
        reasonCode: 'unsupported_format',
        message: error.toString(),
      );
    }
    if (error is OpenSubsonicVersionException ||
        error is OpenSubsonicProtocolException) {
      return FailureClassification(
        isTransient: false,
        reasonCode: 'protocol',
        message: error.toString(),
      );
    }
    if (error is OpenSubsonicStorageException) {
      return FailureClassification(
        isTransient: false,
        reasonCode: 'storage',
        message: error.toString(),
      );
    }
    if (error is OpenSubsonicHttpException) {
      final code = error.code;
      final reason = code == 408
          ? 'http_408'
          : code == 429
          ? 'http_429'
          : (code != null && code >= 500)
          ? 'http_5xx'
          : (code != null && code >= 400 && code < 500)
          ? 'http_4xx'
          : 'http_transient';
      return FailureClassification(
        isTransient: !error.isPermanent,
        reasonCode: reason,
        message: error.toString(),
        retryAfter: error.retryAfter,
      );
    }
    if (error is OpenSubsonicUnexpectedResponseException) {
      return FailureClassification(
        isTransient: !error.isPermanent,
        reasonCode: 'unexpected_response',
        message: error.toString(),
      );
    }
    if (error is SocketException) {
      return FailureClassification(
        isTransient: true,
        reasonCode: 'network',
        message: 'Network error: ${error.message}',
      );
    }
    if (error is TimeoutException) {
      return FailureClassification(
        isTransient: true,
        reasonCode: 'timeout',
        message: error.message ?? 'Request timed out',
      );
    }
    if (error is http.ClientException) {
      return FailureClassification(
        isTransient: true,
        reasonCode: 'http_client',
        message: error.message,
      );
    }
    return FailureClassification(
      isTransient: false,
      reasonCode: 'permanent_error',
      message: error.toString(),
    );
  }
}

/// Bounded exponential backoff with jitter and `Retry-After` support.
class RetryPolicy {
  RetryPolicy({
    this.maxRetries = 5,
    this.initialDelay = const Duration(seconds: 2),
    this.maxDelay = const Duration(minutes: 5),
    this.maxRetryAfter = const Duration(minutes: 10),
    this.startupStaggerStep = const Duration(milliseconds: 350),
    this.jitterFactor = 0.25,
    DateTime Function()? clock,
    double Function()? randomDouble,
  }) : clock = clock ?? DateTime.now,
       _randomDouble = randomDouble ?? _defaultRandom;

  static final Random _rng = Random();
  static double _defaultRandom() => _rng.nextDouble();

  final int maxRetries;
  final Duration initialDelay;
  final Duration maxDelay;
  final Duration maxRetryAfter;
  final Duration startupStaggerStep;
  final double jitterFactor;
  final DateTime Function() clock;
  final double Function() _randomDouble;

  /// Computes the delay for 1-based [attempt], applying bounded exponential
  /// backoff, symmetric jitter in `[1 - jitterFactor, 1 + jitterFactor]`, and
  /// respecting server-provided [retryAfter] capped at [maxRetryAfter].
  Duration computeDelay({required int attempt, Duration? retryAfter}) {
    final exponent = (attempt - 1).clamp(0, 20);
    final rawMs = initialDelay.inMilliseconds * (1 << exponent);
    final cappedMs = min(rawMs, maxDelay.inMilliseconds);

    final unit = _randomDouble().clamp(0.0, 1.0);
    final jitterMultiplier = 1.0 + (unit * 2.0 - 1.0) * jitterFactor;
    final jitteredMs = (cappedMs * jitterMultiplier).round().clamp(
      0,
      maxDelay.inMilliseconds,
    );

    var delay = Duration(milliseconds: jitteredMs);
    if (retryAfter != null) {
      final clampedRetryAfterMs = retryAfter.inMilliseconds.clamp(
        0,
        maxRetryAfter.inMilliseconds,
      );
      if (clampedRetryAfterMs > delay.inMilliseconds) {
        delay = Duration(milliseconds: clampedRetryAfterMs);
      }
    }
    return delay;
  }

  /// Returns the next retry timestamp, or `null` if [currentRetryCount] has
  /// reached [maxRetries].
  DateTime? computeNextRetryAt({
    required int currentRetryCount,
    Duration? retryAfter,
  }) {
    if (currentRetryCount >= maxRetries) return null;
    final delay = computeDelay(
      attempt: currentRetryCount + 1,
      retryAfter: retryAfter,
    );
    return clock().add(delay);
  }
}
