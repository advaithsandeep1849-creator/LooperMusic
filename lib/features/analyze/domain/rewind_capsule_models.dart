import 'package:looper_player/core/services/storage/db_service.dart';

enum RewindPeriodType { monthly, yearly }

class RewindPeriod {
  const RewindPeriod({
    required this.type,
    required this.year,
    this.month,
  });

  final RewindPeriodType type;
  final int year;
  final int? month;

  DateTime get start => type == RewindPeriodType.monthly
      ? DateTime(year, month ?? 1, 1)
      : DateTime(year, 1, 1);

  DateTime get end => type == RewindPeriodType.monthly
      ? DateTime(year, (month ?? 1) + 1, 1)
      : DateTime(year + 1, 1, 1);

  String get label {
    if (type == RewindPeriodType.yearly) return '$year Rewind';
    const months = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December',
    ];
    final m = (month ?? 1).clamp(1, 12);
    return '${months[m - 1]} $year';
  }

  @override
  bool operator ==(Object other) =>
      other is RewindPeriod &&
      other.type == type &&
      other.year == year &&
      other.month == month;

  @override
  int get hashCode => Object.hash(type, year, month);
}

class GlobalBenchmarkResult {
  const GlobalBenchmarkResult({
    required this.userHours,
    required this.globalAverageHours,
    required this.estimatedTopPercent,
    required this.topArtistEstimatedPercent,
    required this.benchmarkSourceNote,
  });

  final double userHours;
  final double globalAverageHours;
  final double estimatedTopPercent; // e.g. 4.5 => Top 4.5%
  final double? topArtistEstimatedPercent;
  final String benchmarkSourceNote;

  String get percentileHeadline {
    if (estimatedTopPercent < 1.0) {
      return 'Top ${estimatedTopPercent.toStringAsFixed(1)}%';
    }
    return 'Top ${estimatedTopPercent.round()}%';
  }

  /// Computes an estimated global listener percentile against published IFPI
  /// global music listening averages (~20.7 hrs/week ≈ 89.7 hrs/month,
  /// ~1,076 hrs/year across all audio).
  static GlobalBenchmarkResult compute({
    required Duration totalListeningTime,
    required RewindPeriodType periodType,
    Duration? topArtistDuration,
  }) {
    final userHours = totalListeningTime.inMinutes / 60.0;
    final globalAvg = periodType == RewindPeriodType.monthly ? 89.7 : 1076.0;

    // Smooth log-ratio mapping around global streaming listener distribution:
    // 0h -> 99%, 0.5x avg -> 45%, 1x avg -> 22%, 2x avg -> 6%, 3x+ avg -> 0.5..2%
    final ratio = globalAvg > 0 ? (userHours / globalAvg) : 0.0;
    final double topPct;
    if (userHours <= 0.05) {
      topPct = 99.0;
    } else if (ratio >= 3.0) {
      topPct = (2.0 / (ratio - 1.0)).clamp(0.1, 2.0);
    } else if (ratio >= 1.5) {
      topPct = 12.0 - ((ratio - 1.5) / 1.5) * 10.0;
    } else if (ratio >= 0.75) {
      topPct = 35.0 - ((ratio - 0.75) / 0.75) * 23.0;
    } else if (ratio >= 0.25) {
      topPct = 70.0 - ((ratio - 0.25) / 0.5) * 35.0;
    } else {
      topPct = 98.0 - (ratio / 0.25) * 28.0;
    }

    double? artistPct;
    if (topArtistDuration != null && topArtistDuration.inMinutes > 0) {
      final artistHours = topArtistDuration.inMinutes / 60.0;
      final artistThreshold =
          periodType == RewindPeriodType.monthly ? 15.0 : 120.0;
      final artistRatio = artistHours / artistThreshold;
      artistPct = (25.0 / (artistRatio + 0.35)).clamp(0.1, 50.0);
    }

    return GlobalBenchmarkResult(
      userHours: userHours,
      globalAverageHours: globalAvg,
      estimatedTopPercent: topPct.clamp(0.1, 99.0),
      topArtistEstimatedPercent: artistPct,
      benchmarkSourceNote:
          'Estimated vs. IFPI Global Music Report (~20.7 hrs/wk global average)',
    );
  }
}

class CleanedTrackSuggestion {
  const CleanedTrackSuggestion({
    required this.songPath,
    required this.originalTitle,
    required this.originalArtist,
    required this.cleanedTitle,
    required this.cleanedArtist,
    this.savedToLibrary = false,
  });

  final String songPath;
  final String originalTitle;
  final String? originalArtist;
  final String cleanedTitle;
  final String cleanedArtist;
  final bool savedToLibrary;

  CleanedTrackSuggestion copyWith({bool? savedToLibrary}) {
    return CleanedTrackSuggestion(
      songPath: songPath,
      originalTitle: originalTitle,
      originalArtist: originalArtist,
      cleanedTitle: cleanedTitle,
      cleanedArtist: cleanedArtist,
      savedToLibrary: savedToLibrary ?? this.savedToLibrary,
    );
  }
}

class RewindTopSong {
  const RewindTopSong({
    required this.song,
    required this.displayTitle,
    required this.displayArtist,
    required this.playCount,
    required this.listened,
  });

  final Song song;
  final String displayTitle;
  final String displayArtist;
  final int playCount;
  final Duration listened;
}

class RewindTopArtist {
  const RewindTopArtist({
    required this.artist,
    required this.playCount,
    required this.listened,
    this.artPath,
  });

  final String artist;
  final int playCount;
  final Duration listened;
  final String? artPath;
}

class RewindCapsuleData {
  const RewindCapsuleData({
    required this.period,
    required this.totalListeningTime,
    required this.totalPlays,
    required this.uniqueSongs,
    required this.uniqueArtists,
    required this.longestStreakDays,
    required this.peakDayPart,
    required this.topSongs,
    required this.topArtists,
    required this.topGenres,
    required this.globalBenchmark,
    this.aiPersonalityTitle,
    this.aiPersonalityBlurb,
    this.cleanedSuggestions = const [],
    this.usedAi = false,
  });

  final RewindPeriod period;
  final Duration totalListeningTime;
  final int totalPlays;
  final int uniqueSongs;
  final int uniqueArtists;
  final int longestStreakDays;
  final String peakDayPart;
  final List<RewindTopSong> topSongs;
  final List<RewindTopArtist> topArtists;
  final List<({String genre, int count})> topGenres;
  final GlobalBenchmarkResult globalBenchmark;
  final String? aiPersonalityTitle;
  final String? aiPersonalityBlurb;
  final List<CleanedTrackSuggestion> cleanedSuggestions;
  final bool usedAi;

  bool get hasData => totalPlays > 0 && topSongs.isNotEmpty;

  RewindCapsuleData copyWith({
    List<CleanedTrackSuggestion>? cleanedSuggestions,
  }) {
    return RewindCapsuleData(
      period: period,
      totalListeningTime: totalListeningTime,
      totalPlays: totalPlays,
      uniqueSongs: uniqueSongs,
      uniqueArtists: uniqueArtists,
      longestStreakDays: longestStreakDays,
      peakDayPart: peakDayPart,
      topSongs: topSongs,
      topArtists: topArtists,
      topGenres: topGenres,
      globalBenchmark: globalBenchmark,
      aiPersonalityTitle: aiPersonalityTitle,
      aiPersonalityBlurb: aiPersonalityBlurb,
      cleanedSuggestions: cleanedSuggestions ?? this.cleanedSuggestions,
      usedAi: usedAi,
    );
  }
}
