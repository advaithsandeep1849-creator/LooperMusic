import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/domain/stream_format.dart';

/// What to ask a source for, decided once per play from the connection.
sealed class StreamRequest {
  const StreamRequest();

  String get tierKey;
}

/// Bit-exact. A source that cannot should return null, not a transcode.
final class LosslessRequest extends StreamRequest {
  const LosslessRequest();

  @override
  String get tierKey => 'lossless';
}

/// The source's best lossy copy.
final class BestRequest extends StreamRequest {
  const BestRequest();

  @override
  String get tierKey => 'high';
}

/// A copy at or under [maxKbps]. Mobile data.
final class CappedRequest extends StreamRequest {
  const CappedRequest(this.maxKbps);
  final int maxKbps;

  @override
  String get tierKey => maxKbps <= 128 ? 'low' : 'high';
}

sealed class SourceHealth {
  const SourceHealth();
}

final class HealthOk extends SourceHealth {
  const HealthOk([this.detail]);
  final String? detail;
}

/// Down or slow. Stays enabled, retried on the next song.
final class HealthUnreachable extends SourceHealth {
  const HealthUnreachable(this.reason);
  final String reason;
}

/// Wrong URL, refused credentials, BitChord-only. Shown as broken.
final class HealthRejected extends SourceHealth {
  const HealthRejected(this.reason);
  final String reason;
}

enum StreamTransport { progressive, hls, dash }

/// Target metadata for matching a recording across sources.
class MatchTarget {
  const MatchTarget({
    required this.title,
    this.artist = '',
    this.album,
    this.durationMs,
    this.explicit,
  });

  final String title;
  final String artist;
  final String? album;
  final int? durationMs;
  final bool? explicit;

  factory MatchTarget.fromSong(Song song) => MatchTarget(
        title: song.title,
        artist: song.artist ?? '',
        album: song.album,
        durationMs: song.duration,
      );
}

/// A URL mpv can open, and what the source says is on the end of it.
class SourceStream {
  const SourceStream(
    this.url, {
    this.format = const StreamFormat(),
    this.headers = const {},
    this.durationSec,
    this.configId,
    this.transport = StreamTransport.progressive,
    this.seekable = true,
    this.userAgent,
    this.loudnessDb,
  });

  final String url;
  final StreamFormat format;

  /// Sent with every request mpv makes for this URL.
  final Map<String, String> headers;

  /// What the catalogue says the length is, for the duration check.
  final int? durationSec;

  /// Set by the resolver, never by the source.
  final String? configId;

  final StreamTransport transport;
  final bool seekable;
  final String? userAgent;
  final double? loudnessDb;

  SourceStream copyWith({
    String? url,
    StreamFormat? format,
    Map<String, String>? headers,
    int? durationSec,
    String? configId,
    StreamTransport? transport,
    bool? seekable,
    String? userAgent,
    double? loudnessDb,
  }) {
    return SourceStream(
      url ?? this.url,
      format: format ?? this.format,
      headers: headers ?? this.headers,
      durationSec: durationSec ?? this.durationSec,
      configId: configId ?? this.configId,
      transport: transport ?? this.transport,
      seekable: seekable ?? this.seekable,
      userAgent: userAgent ?? this.userAgent,
      loudnessDb: loudnessDb ?? this.loudnessDb,
    );
  }
}

/// Interface for any remote music source (YouTube, Subsonic, Jellyfin, Addon).
///
/// Port of BitChord's `MusicSource.kt`, cut to what Looper uses.
abstract interface class MusicSource {
  String get configId;
  SourceKind get kind;
  String get displayName;

  Future<SourceHealth> health();

  /// Rows already tagged `src:<configId>:<trackId>` (or `yt:<id>` for YouTube).
  /// [request] is null for the search box (show the best the source has).
  Future<List<Song>> search(
    String query, {
    int limit = 25,
    StreamRequest? request,
    MatchTarget? target,
  });

  /// `null` = this source does not have it (a miss, not an error).
  /// May throw; the resolver treats a throw as a miss plus a log line.
  Future<SourceStream?> stream(String trackId, StreamRequest request);
}
