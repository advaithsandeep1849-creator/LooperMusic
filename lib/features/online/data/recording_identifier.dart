import 'dart:math' as math;

import 'package:looper_player/features/online/domain/audio_source_provider.dart';

/// Outcome of matching a candidate recording against a requested track.
enum MatchDecision {
  accept,
  uncertain,
  reject,
}

/// Mutually incompatible release/recording variants.
enum VariantKind {
  live('live'),
  remix('remix'),
  acoustic('acoustic'),
  instrumental('instrumental'),
  demo('demo'),
  radioEdit('radio edit'),
  karaoke('karaoke');

  const VariantKind(this.label);

  final String label;
}

/// Provider-agnostic track metadata used by [RecordingIdentifier].
class RecordingCandidate {
  const RecordingCandidate({
    required this.title,
    this.artist,
    this.album,
    this.durationMs,
    this.isrc,
    this.sourceTrackId,
  });

  factory RecordingCandidate.fromQuery(RecordingQuery query) {
    return RecordingCandidate(
      title: query.title,
      artist: query.artist,
      album: query.album,
      durationMs: query.durationMs,
      isrc: query.isrc,
      sourceTrackId: query.requestId,
    );
  }

  factory RecordingCandidate.fromSourceMatch(SourceMatch match) {
    return RecordingCandidate(
      title: match.title,
      artist: match.artist,
      album: match.album,
      durationMs: match.durationMs,
      isrc: match.isrc,
      sourceTrackId: match.sourceTrackId,
    );
  }

  final String title;
  final String? artist;
  final String? album;
  final int? durationMs;
  final String? isrc;
  final String? sourceTrackId;
}

/// Detailed per-signal breakdown of a [RecordingMatchEvaluation].
class MatchScoreBreakdown {
  const MatchScoreBreakdown({
    required this.isrcMatched,
    required this.titleScore,
    required this.artistScore,
    required this.durationScore,
    required this.durationDiffMs,
    required this.variantConflicts,
    required this.overallScore,
  });

  /// `true` if both ISRCs match, `false` if they conflict, `null` if either is missing.
  final bool? isrcMatched;
  final double titleScore;
  final double? artistScore;
  final double? durationScore;
  final int? durationDiffMs;
  final Set<VariantKind> variantConflicts;
  final double overallScore;
}

/// Explainable match evaluation for a single candidate recording.
class RecordingMatchEvaluation {
  const RecordingMatchEvaluation({
    required this.decision,
    required this.score,
    required this.breakdown,
    required this.reasons,
  });

  final MatchDecision decision;
  final double score;
  final MatchScoreBreakdown breakdown;
  final List<String> reasons;
}

/// Candidate paired with its [RecordingMatchEvaluation].
class RankedRecordingCandidate {
  const RankedRecordingCandidate({
    required this.candidate,
    required this.evaluation,
  });

  final RecordingCandidate candidate;
  final RecordingMatchEvaluation evaluation;
}

/// Result of evaluating and ranking a list of candidates for a query.
class RecordingSelectionResult {
  const RecordingSelectionResult({
    required this.decision,
    required this.bestMatch,
    required this.rankedCandidates,
    required this.isAmbiguous,
    required this.reasons,
  });

  final MatchDecision decision;
  final RankedRecordingCandidate? bestMatch;
  final List<RankedRecordingCandidate> rankedCandidates;
  final bool isAmbiguous;
  final List<String> reasons;
}

/// Identifies and scores candidate recordings against a requested track using
/// ISRC-first matching, normalized metadata, variant conflict detection, and
/// duration tolerances.
class RecordingIdentifier {
  const RecordingIdentifier({
    this.acceptThreshold = 0.78,
    this.uncertainThreshold = 0.55,
    this.titleFloor = 0.50,
    this.artistFloor = 0.45,
    this.preferredDurationToleranceMs = 7000,
    this.maxDurationToleranceMs = 15000,
    this.ambiguityMargin = 0.03,
  });

  final double acceptThreshold;
  final double uncertainThreshold;
  final double titleFloor;
  final double artistFloor;
  final int preferredDurationToleranceMs;
  final int maxDurationToleranceMs;
  final double ambiguityMargin;

  static final RegExp _isrcPrefixRe = RegExp(r'^ISRC[:\s-]*', caseSensitive: false);
  static final RegExp _nonAlnumRe = RegExp(r'[^A-Z0-9]');
  static final RegExp _validIsrcRe = RegExp(r'^[A-Z]{2}[A-Z0-9]{3}\d{7}$');
  static final RegExp _featInBracketsRe = RegExp(
    r'[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\s+([^\)\]]+)[\)\]]',
    caseSensitive: false,
  );
  static final RegExp _featTrailingRe = RegExp(
    r'\s+(?:feat\.?|ft\.?|featuring)\s+(.+)$',
    caseSensitive: false,
  );
  static final RegExp _noiseParenRe = RegExp(
    r'[\(\[]\s*(?:remaster(?:ed)?(?:\s+\d{4})?|\d{4}\s+remaster(?:ed)?|deluxe(?:\s+edition)?|explicit|clean|bonus\s+track|original\s+mix|album\s+version|album\s+mix)\s*[\)\]]',
    caseSensitive: false,
  );
  static final RegExp _artistSplitRe = RegExp(
    r'\s*(?:,|&|;|\+|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\bvs\.?\b|\s+x\s+|\s+/\s+)\s*',
    caseSensitive: false,
  );

  static final Map<VariantKind, List<RegExp>> _variantPatterns = {
    VariantKind.live: [
      RegExp(r'[\(\[]\s*live(?:\b[^\)\]]*)?[\)\]]', caseSensitive: false),
      RegExp(r'(?:^|[\s\-–:/])[-–:/]\s*live\b', caseSensitive: false),
      RegExp(
        r'\blive\s+(?:at|in|from|on|version|session|recording|performance|concert)\b',
        caseSensitive: false,
      ),
      RegExp(r'\bunplugged\b', caseSensitive: false),
      RegExp(r'\bin\s+concert\b', caseSensitive: false),
    ],
    VariantKind.remix: [
      RegExp(
        r'[\(\[]\s*[^\)\]]*\b(?:remix(?:ed)?|rmx|rework|bootleg|(?:vip|club|dub|extended)\s+mix|mashup)\b[^\)\]]*[\)\]]',
        caseSensitive: false,
      ),
      RegExp(
        r'[-–:/]\s*[^\n]*\b(?:remix(?:ed)?|rmx|rework|bootleg|(?:vip|club|dub|extended)\s+mix|mashup)\b',
        caseSensitive: false,
      ),
      RegExp(r'\b(?:remix(?:ed)?|rmx|mashup)\s*$', caseSensitive: false),
    ],
    VariantKind.acoustic: [
      RegExp(r'\bacoustic\b', caseSensitive: false),
      RegExp(r'\bstripped\b', caseSensitive: false),
      RegExp(r'\b(?:piano|guitar)\s+version\b', caseSensitive: false),
    ],
    VariantKind.instrumental: [
      RegExp(r'\binstrumental\b', caseSensitive: false),
      RegExp(r'\binst\.?\b', caseSensitive: false),
    ],
    VariantKind.demo: [
      RegExp(r'[\(\[]\s*[^\)\]]*\bdemo\b[^\)\]]*[\)\]]', caseSensitive: false),
      RegExp(r'[-–:/]\s*[^\n]*\bdemo\b', caseSensitive: false),
      RegExp(r'\bdemo\s+(?:version|mix|recording|tape)\b', caseSensitive: false),
      RegExp(r'\bdemo\s*$', caseSensitive: false),
      RegExp(r'\brough\s+mix\b', caseSensitive: false),
      RegExp(r'\bearly\s+version\b', caseSensitive: false),
    ],
    VariantKind.radioEdit: [
      RegExp(r'\bradio\s+(?:edit|version|mix)\b', caseSensitive: false),
      RegExp(r'\bsingle\s+(?:edit|version)\b', caseSensitive: false),
      RegExp(r'\bclean\s+(?:edit|version)\b', caseSensitive: false),
      RegExp(r'[\(\[]\s*edit\s*[\)\]]', caseSensitive: false),
    ],
    VariantKind.karaoke: [
      RegExp(r'\bkaraoke\b', caseSensitive: false),
      RegExp(r'\bbacking\s+track\b', caseSensitive: false),
      RegExp(r'\bin\s+the\s+style\s+of\b', caseSensitive: false),
    ],
  };

  /// Normalizes an ISRC string (trimming, removing `ISRC:` prefix, spaces,
  /// and hyphens, and uppercasing). Returns `null` if empty or malformed
  /// (must match ISO 3901 12-character format `CCXXXYYNNNNN`).
  static String? normalizeIsrc(String? raw) {
    if (raw == null) return null;
    var cleaned = raw.trim().replaceFirst(_isrcPrefixRe, '');
    cleaned = cleaned.toUpperCase().replaceAll(_nonAlnumRe, '');
    if (!_validIsrcRe.hasMatch(cleaned)) return null;
    return cleaned;
  }

  /// Extracts [VariantKind] markers present in [title] (and optionally [album]).
  static Set<VariantKind> detectVariants(String title, {String? album}) {
    final variants = <VariantKind>{};
    for (final entry in _variantPatterns.entries) {
      final kind = entry.key;
      final patterns = entry.value;
      if (patterns.any((re) => re.hasMatch(title))) {
        variants.add(kind);
        continue;
      }
      // Check album for release-wide live/karaoke/instrumental indicators.
      if (album != null &&
          album.isNotEmpty &&
          (kind == VariantKind.live ||
              kind == VariantKind.karaoke ||
              kind == VariantKind.instrumental) &&
          patterns.any((re) => re.hasMatch(album))) {
        variants.add(kind);
      }
    }
    return variants;
  }

  /// Evaluates a single [candidate] against [query].
  RecordingMatchEvaluation evaluate(
    RecordingCandidate query,
    RecordingCandidate candidate,
  ) {
    final reasons = <String>[];

    // 1. ISRC check (first-class signal; missing ISRC is never a mismatch).
    final queryIsrc = normalizeIsrc(query.isrc);
    final candIsrc = normalizeIsrc(candidate.isrc);
    bool? isrcMatched;
    if (queryIsrc != null && candIsrc != null) {
      isrcMatched = queryIsrc == candIsrc;
      if (isrcMatched) {
        reasons.add('Exact ISRC match ($queryIsrc)');
      } else {
        reasons.add('Conflicting ISRC ($queryIsrc vs $candIsrc)');
      }
    } else {
      reasons.add('ISRC unavailable on one or both tracks; using metadata');
    }

    // 2. Variant conflict detection.
    final queryVariants = detectVariants(query.title, album: query.album);
    final candVariants = detectVariants(candidate.title, album: candidate.album);
    final variantConflicts = <VariantKind>{
      ...queryVariants.difference(candVariants),
      ...candVariants.difference(queryVariants),
    };
    if (variantConflicts.isNotEmpty) {
      final labels = variantConflicts.map((v) => v.label).join(', ');
      reasons.add('Variant conflict detected: $labels');
    }

    // 3. Title normalization & scoring (extracting featured artists as well).
    final queryTitleParsed = _parseTitle(query.title);
    final candTitleParsed = _parseTitle(candidate.title);
    final titleScore = _similarity(
      queryTitleParsed.cleanTitle,
      candTitleParsed.cleanTitle,
    );
    reasons.add('Title similarity: ${(titleScore * 100).round()}%');

    // 4. Artist normalization & featuring-artist-aware scoring.
    final queryArtists = _parseArtists(
      query.artist,
      extraFeatured: queryTitleParsed.featuredArtists,
    );
    final candArtists = _parseArtists(
      candidate.artist,
      extraFeatured: candTitleParsed.featuredArtists,
    );
    final double? artistScore;
    if (queryArtists.isEmpty || candArtists.isEmpty) {
      artistScore = null;
      reasons.add('Artist metadata incomplete; not penalizing missing artist');
    } else {
      artistScore = _scoreArtistLists(queryArtists, candArtists);
      reasons.add('Artist similarity: ${(artistScore * 100).round()}%');
    }

    // 5. Duration scoring.
    final int? durationDiffMs;
    final double? durationScore;
    if (query.durationMs != null &&
        query.durationMs! > 0 &&
        candidate.durationMs != null &&
        candidate.durationMs! > 0) {
      durationDiffMs = (query.durationMs! - candidate.durationMs!).abs();
      durationScore = _scoreDuration(durationDiffMs);
      reasons.add('Duration difference: ${durationDiffMs}ms');
    } else {
      durationDiffMs = null;
      durationScore = null;
      reasons.add('Duration metadata incomplete');
    }

    // 6. Combine signals and determine decision.
    if (isrcMatched == true) {
      // Exact ISRC match is authoritative when metadata is compatible, but
      // actively contradictory title/artist/duration or variant conflicts
      // downgrade to uncertain to guard against mislabeled ISRC tags.
      final metadataContradicts = titleScore < titleFloor ||
          (artistScore != null && artistScore < artistFloor) ||
          (durationDiffMs != null && durationDiffMs > maxDurationToleranceMs);
      if (metadataContradicts) {
        reasons.add(
          'Exact ISRC match, but metadata contradicts; downgraded to uncertain',
        );
      }
      final hasConflict = variantConflicts.isNotEmpty || metadataContradicts;
      final score = hasConflict ? 0.68 : 1.0;
      final decision =
          hasConflict ? MatchDecision.uncertain : MatchDecision.accept;
      return RecordingMatchEvaluation(
        decision: decision,
        score: score,
        breakdown: MatchScoreBreakdown(
          isrcMatched: true,
          titleScore: titleScore,
          artistScore: artistScore,
          durationScore: durationScore,
          durationDiffMs: durationDiffMs,
          variantConflicts: variantConflicts,
          overallScore: score,
        ),
        reasons: reasons,
      );
    }

    if (isrcMatched == false) {
      final score = _weightedScore(
        titleScore: titleScore,
        artistScore: artistScore,
        durationScore: durationScore,
      ) *
          0.35;
      return RecordingMatchEvaluation(
        decision: MatchDecision.reject,
        score: score,
        breakdown: MatchScoreBreakdown(
          isrcMatched: false,
          titleScore: titleScore,
          artistScore: artistScore,
          durationScore: durationScore,
          durationDiffMs: durationDiffMs,
          variantConflicts: variantConflicts,
          overallScore: score,
        ),
        reasons: reasons,
      );
    }

    final rawOverall = _weightedScore(
      titleScore: titleScore,
      artistScore: artistScore,
      durationScore: durationScore,
    );

    var overall = rawOverall;
    if (variantConflicts.isNotEmpty) {
      overall = math.min(overall, 0.30);
    }

    final hasHardReject = variantConflicts.isNotEmpty ||
        titleScore < titleFloor ||
        (artistScore != null && artistScore < artistFloor) ||
        (durationDiffMs != null && durationDiffMs > maxDurationToleranceMs);

    final MatchDecision decision;
    if (hasHardReject || overall < uncertainThreshold) {
      decision = MatchDecision.reject;
      if (titleScore < titleFloor) {
        reasons.add('Rejected: title similarity below floor ($titleFloor)');
      }
      if (artistScore != null && artistScore < artistFloor) {
        reasons.add('Rejected: artist mismatch below floor ($artistFloor)');
      }
      if (durationDiffMs != null && durationDiffMs > maxDurationToleranceMs) {
        reasons.add(
          'Rejected: duration difference (${durationDiffMs}ms) exceeds ${maxDurationToleranceMs}ms',
        );
      }
    } else if (artistScore == null && durationScore == null) {
      // Never auto-accept based solely on title when all corroborating metadata
      // (ISRC, artist, duration) is missing.
      decision = MatchDecision.uncertain;
      overall = math.min(overall, acceptThreshold - 0.05);
      reasons.add('Uncertain: title-only match without ISRC, artist, or duration');
    } else if (overall >= acceptThreshold) {
      decision = MatchDecision.accept;
    } else {
      decision = MatchDecision.uncertain;
    }

    return RecordingMatchEvaluation(
      decision: decision,
      score: overall,
      breakdown: MatchScoreBreakdown(
        isrcMatched: null,
        titleScore: titleScore,
        artistScore: artistScore,
        durationScore: durationScore,
        durationDiffMs: durationDiffMs,
        variantConflicts: variantConflicts,
        overallScore: overall,
      ),
      reasons: reasons,
    );
  }

  /// Convenience overload for [RecordingQuery] and [SourceMatch].
  RecordingMatchEvaluation evaluateSourceMatch(
    RecordingQuery query,
    SourceMatch match,
  ) {
    return evaluate(
      RecordingCandidate.fromQuery(query),
      RecordingCandidate.fromSourceMatch(match),
    );
  }

  /// Evaluates, ranks, and selects the best candidate from [candidates],
  /// flagging ambiguous near-ties as [MatchDecision.uncertain].
  RecordingSelectionResult identifyBest(
    RecordingCandidate query,
    List<RecordingCandidate> candidates,
  ) {
    if (candidates.isEmpty) {
      return const RecordingSelectionResult(
        decision: MatchDecision.reject,
        bestMatch: null,
        rankedCandidates: [],
        isAmbiguous: false,
        reasons: ['No candidates provided'],
      );
    }

    final ranked = candidates
        .map(
          (c) => RankedRecordingCandidate(
            candidate: c,
            evaluation: evaluate(query, c),
          ),
        )
        .toList()
      ..sort((a, b) {
        final decisionOrder = _decisionRank(b.evaluation.decision)
            .compareTo(_decisionRank(a.evaluation.decision));
        if (decisionOrder != 0) return decisionOrder;
        final aIsrc = a.evaluation.breakdown.isrcMatched == true ? 1 : 0;
        final bIsrc = b.evaluation.breakdown.isrcMatched == true ? 1 : 0;
        if (aIsrc != bIsrc) return bIsrc.compareTo(aIsrc);
        return b.evaluation.score.compareTo(a.evaluation.score);
      });

    final best = ranked.first;
    var isAmbiguous = false;
    var finalDecision = best.evaluation.decision;
    final reasons = List<String>.from(best.evaluation.reasons);

    if (ranked.length > 1 && best.evaluation.decision != MatchDecision.reject) {
      final second = ranked[1];
      final sameNonRejectTier =
          second.evaluation.decision == best.evaluation.decision;
      final closeScore =
          (best.evaluation.score - second.evaluation.score).abs() <=
              ambiguityMargin;
      final bestHasIsrc = best.evaluation.breakdown.isrcMatched == true;
      final secondHasIsrc = second.evaluation.breakdown.isrcMatched == true;
      final duplicateId = best.candidate.sourceTrackId != null &&
          best.candidate.sourceTrackId == second.candidate.sourceTrackId;
      if (sameNonRejectTier &&
          closeScore &&
          !duplicateId &&
          !(bestHasIsrc && !secondHasIsrc)) {
        isAmbiguous = true;
        finalDecision = MatchDecision.uncertain;
        reasons.add(
          'Ambiguous match: top 2 candidates scored within $ambiguityMargin',
        );
      }
    }

    return RecordingSelectionResult(
      decision: finalDecision,
      bestMatch: best,
      rankedCandidates: ranked,
      isAmbiguous: isAmbiguous,
      reasons: reasons,
    );
  }

  static int _decisionRank(MatchDecision decision) {
    switch (decision) {
      case MatchDecision.accept:
        return 2;
      case MatchDecision.uncertain:
        return 1;
      case MatchDecision.reject:
        return 0;
    }
  }

  double _weightedScore({
    required double titleScore,
    required double? artistScore,
    required double? durationScore,
  }) {
    var weightSum = 0.45;
    var scoreSum = titleScore * 0.45;

    if (artistScore != null) {
      weightSum += 0.35;
      scoreSum += artistScore * 0.35;
    }
    if (durationScore != null) {
      weightSum += 0.20;
      scoreSum += durationScore * 0.20;
    }
    return (scoreSum / weightSum).clamp(0.0, 1.0);
  }

  double _scoreDuration(int diffMs) {
    if (diffMs <= 2000) return 1.0;
    if (diffMs <= 5000) return 0.85;
    if (diffMs <= preferredDurationToleranceMs) return 0.70;
    if (diffMs <= 12000) return 0.40;
    if (diffMs <= maxDurationToleranceMs) return 0.20;
    return 0.0;
  }

  static _ParsedTitle _parseTitle(String rawTitle) {
    final featured = <String>[];
    var work = _normalizeText(rawTitle);

    work = work.replaceAllMapped(_featInBracketsRe, (m) {
      final group = m.group(1);
      if (group != null && group.trim().isNotEmpty) {
        featured.addAll(_splitArtists(group));
      }
      return ' ';
    });

    work = work.replaceAllMapped(_featTrailingRe, (m) {
      final group = m.group(1);
      if (group != null && group.trim().isNotEmpty) {
        featured.addAll(_splitArtists(group));
      }
      return '';
    });

    work = work.replaceAll(_noiseParenRe, ' ');
    work = _stripPunctuation(work);

    return _ParsedTitle(cleanTitle: work, featuredArtists: featured);
  }

  static List<String> _parseArtists(
    String? rawArtist, {
    List<String> extraFeatured = const [],
  }) {
    final result = <String>[];
    if (rawArtist != null && rawArtist.trim().isNotEmpty) {
      final normalized = _normalizeText(rawArtist);
      if (normalized != 'unknown artist' && normalized != 'various artists') {
        result.addAll(_splitArtists(normalized));
      }
    }
    for (final feat in extraFeatured) {
      final cleaned = _stripLeadingThe(_stripPunctuation(_normalizeText(feat)));
      if (cleaned.isNotEmpty && !result.contains(cleaned)) {
        result.add(cleaned);
      }
    }
    return result;
  }

  static List<String> _splitArtists(String normalized) {
    return normalized
        .split(_artistSplitRe)
        .map((part) => _stripLeadingThe(_stripPunctuation(part)))
        .where((part) => part.isNotEmpty)
        .toSet()
        .toList();
  }

  static double _scoreArtistLists(List<String> a, List<String> b) {
    final setA = a.toSet();
    final setB = b.toSet();
    if (setA.length == setB.length && setA.containsAll(setB)) {
      return 1.0;
    }

    // Primary artist exact match with shared/partial featured artists.
    final primarySim = _similarity(a.first, b.first);
    final intersection = setA.intersection(setB).length;
    if (intersection > 0) {
      final union = setA.union(setB).length;
      final jaccard = intersection / union;
      // Subset match (e.g. "Daft Punk" vs "Daft Punk, Pharrell Williams").
      final isSubset = setA.containsAll(setB) || setB.containsAll(setA);
      if (isSubset && primarySim >= 0.9) {
        return 0.88 + 0.12 * jaccard;
      }
      return math.max(primarySim * 0.75 + jaccard * 0.25, jaccard);
    }

    // Compare best pair similarity across artist lists.
    var bestPair = primarySim;
    for (final artistA in a) {
      for (final artistB in b) {
        final sim = _similarity(artistA, artistB);
        if (sim > bestPair) bestPair = sim;
      }
    }
    return bestPair;
  }

  static String _normalizeText(String input) {
    var s = input.toLowerCase().trim();
    const replacements = {
      'á': 'a',
      'à': 'a',
      'â': 'a',
      'ä': 'a',
      'ã': 'a',
      'å': 'a',
      'é': 'e',
      'è': 'e',
      'ê': 'e',
      'ë': 'e',
      'í': 'i',
      'ì': 'i',
      'î': 'i',
      'ï': 'i',
      'ó': 'o',
      'ò': 'o',
      'ô': 'o',
      'ö': 'o',
      'õ': 'o',
      'ú': 'u',
      'ù': 'u',
      'û': 'u',
      'ü': 'u',
      'ñ': 'n',
      'ç': 'c',
      '’': "'",
      '‘': "'",
      '“': '"',
      '”': '"',
      '–': '-',
      '—': '-',
    };
    replacements.forEach((k, v) {
      s = s.replaceAll(k, v);
    });
    return s.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _stripPunctuation(String input) {
    return input
        .replaceAll("'", '')
        .replaceAll(RegExp(r'[^\w\s]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String _stripLeadingThe(String input) {
    if (input.startsWith('the ') && input.length > 4) {
      return input.substring(4);
    }
    return input;
  }

  /// Combines token Jaccard and normalized Levenshtein similarity.
  static double _similarity(String a, String b) {
    if (a.isEmpty || b.isEmpty) return 0.0;
    if (a == b) return 1.0;

    final tokensA = a.split(' ').where((t) => t.isNotEmpty).toSet();
    final tokensB = b.split(' ').where((t) => t.isNotEmpty).toSet();
    final tokenInter = tokensA.intersection(tokensB).length;
    final tokenUnion = tokensA.union(tokensB).length;
    final tokenJaccard = tokenUnion == 0 ? 0.0 : tokenInter / tokenUnion;

    final maxLen = math.max(a.length, b.length);
    final dist = _levenshtein(a, b);
    final charSim = maxLen == 0 ? 1.0 : (1.0 - dist / maxLen);

    return (tokenJaccard * 0.45 + charSim * 0.55).clamp(0.0, 1.0);
  }

  static int _levenshtein(String s, String t) {
    final m = s.length;
    final n = t.length;
    if (m == 0) return n;
    if (n == 0) return m;

    var prev = List<int>.generate(n + 1, (j) => j);
    var curr = List<int>.filled(n + 1, 0);

    for (var i = 1; i <= m; i++) {
      curr[0] = i;
      final sc = s.codeUnitAt(i - 1);
      for (var j = 1; j <= n; j++) {
        final cost = sc == t.codeUnitAt(j - 1) ? 0 : 1;
        curr[j] = math.min(
          math.min(curr[j - 1] + 1, prev[j] + 1),
          prev[j - 1] + cost,
        );
      }
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[n];
  }
}

class _ParsedTitle {
  const _ParsedTitle({
    required this.cleanTitle,
    required this.featuredArtists,
  });

  final String cleanTitle;
  final List<String> featuredArtists;
}
