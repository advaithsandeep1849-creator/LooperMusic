// Ported from BitChord's `TrackMatcher.kt` (GPLv3, github.com/kushagrasinghx/BitChord).
// Keeps Looper's `creditedArtists` for credit splitting.

import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/search/domain/artist_credits.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';

class ParsedTitle {
  const ParsedTitle({
    required this.words,
    required this.versions,
    required this.context,
  });

  final List<String> words;
  final Set<String> versions;
  final Set<String> context;
}

/// Strict "same recording" matcher across catalogues (`docs/lossless/05`).
abstract final class TrackMatcher {
  static const _versionTokens = {
    'live',
    'remix',
    'acoustic',
    'instrumental',
    'remaster',
    'remastered',
    'edit',
    'version',
    'mix',
    'cover',
    'karaoke',
    'sped',
    'slowed',
    'reverb',
    '8d',
    'demo',
    'unplugged',
    'deluxe',
    'mono',
    'stereo',
    'extended',
    'dub',
  };

  static final _bracketGroup = RegExp(r'[(\[]([^)\]]+)[)\]]');
  static final _dashTail = RegExp(r'\s+-\s+(.+)$');
  static final _nonAlnum = RegExp(r'[^a-z0-9\s]');
  static final _multiSpace = RegExp(r'\s+');

  /// Folds accents/diacritics to ASCII and lowercases.
  static String fold(String input) {
    final lower = input.toLowerCase();
    final sb = StringBuffer();
    for (final code in lower.runes) {
      sb.write(_foldRune(code));
    }
    return sb.toString();
  }

  static String _foldRune(int r) {
    return switch (r) {
      >= 0xE0 && <= 0xE5 => 'a',
      0xE7 => 'c',
      >= 0xE8 && <= 0xEB => 'e',
      >= 0xEC && <= 0xEF => 'i',
      0xF1 => 'n',
      >= 0xF2 && <= 0xF6 || 0xF8 => 'o',
      >= 0xF9 && <= 0xFC => 'u',
      0xFD || 0xFF => 'y',
      _ => String.fromCharCode(r),
    };
  }

  static List<String> _tokens(String raw) {
    final cleaned = fold(raw).replaceAll(_nonAlnum, ' ').trim();
    if (cleaned.isEmpty) return const [];
    return cleaned.split(_multiSpace).where((t) => t.isNotEmpty).toList();
  }

  static ParsedTitle parseTitle(String raw) {
    final versions = <String>{};
    final context = <String>{};

    var base = raw;
    for (final m in _bracketGroup.allMatches(raw)) {
      final inner = m.group(1) ?? '';
      for (final tok in _tokens(inner)) {
        if (_versionTokens.contains(tok)) {
          versions.add(tok == 'remastered' ? 'remaster' : tok);
        } else if (tok != 'from' &&
            tok != 'feat' &&
            tok != 'ft' &&
            tok != 'featuring' &&
            tok != 'official' &&
            tok != 'audio' &&
            tok != 'video') {
          context.add(tok);
        }
      }
    }
    base = base.replaceAll(_bracketGroup, ' ');

    final dashMatch = _dashTail.firstMatch(base);
    if (dashMatch != null) {
      final tail = dashMatch.group(1) ?? '';
      final tailToks = _tokens(tail);
      final hasVersion = tailToks.any(_versionTokens.contains);
      if (hasVersion) {
        for (final tok in tailToks) {
          if (_versionTokens.contains(tok)) {
            versions.add(tok == 'remastered' ? 'remaster' : tok);
          } else {
            context.add(tok);
          }
        }
        base = base.substring(0, dashMatch.start);
      }
    }

    // Also strip trailing unbracketed "feat. ..."
    final featIdx = base.toLowerCase().indexOf(
      RegExp(r'\s(?:feat\.?|ft\.?|featuring)\s'),
    );
    if (featIdx != -1) {
      base = base.substring(0, featIdx);
    }

    final words = <String>[];
    for (final tok in _tokens(base)) {
      if (_versionTokens.contains(tok)) {
        versions.add(tok == 'remastered' ? 'remaster' : tok);
      } else {
        words.add(tok);
      }
    }

    return ParsedTitle(words: words, versions: versions, context: context);
  }

  /// Builds 1-2 search queries from [target], stripping packaging tails.
  static List<String> queries(MatchTarget target) {
    final parsed = parseTitle(target.title);
    final titleQuery = parsed.words.isNotEmpty
        ? parsed.words.join(' ')
        : _tokens(target.title).join(' ');
    if (titleQuery.isEmpty) return const [];

    final primaryArtist = _primaryArtist(target.artist);
    if (primaryArtist.isNotEmpty) {
      return ['$primaryArtist $titleQuery', titleQuery];
    }
    return [titleQuery];
  }

  static String _primaryArtist(String raw) {
    if (raw.trim().isEmpty) return '';
    final dummy = Song()
      ..path = ''
      ..title = ''
      ..artist = raw;
    final credits = creditedArtists(dummy);
    final pick = credits.length > 1 ? credits[1] : raw;
    return _tokens(pick).join(' ');
  }

  static Set<String> _foldedCredits(String title, String artist) {
    final dummy = Song()
      ..path = ''
      ..title = title
      ..artist = artist;
    final out = <String>{};
    for (final c in creditedArtists(dummy)) {
      final norm = _tokens(c).join(' ');
      if (norm.isNotEmpty) out.add(norm);
    }
    return out;
  }

  /// Scores [candidate] against [target], or returns `null` if rejected.
  static int? score(Song candidate, MatchTarget target) {
    final candTitle = parseTitle(candidate.title);
    final targTitle = parseTitle(target.title);

    if (candTitle.words.isEmpty || targTitle.words.isEmpty) return null;
    if (candTitle.words.join(' ') != targTitle.words.join(' ')) return null;

    // Versions must match both ways (live/remix/sped/slowed/etc.).
    if (candTitle.versions.length != targTitle.versions.length ||
        !candTitle.versions.containsAll(targTitle.versions)) {
      return null;
    }

    var points = 100;

    // Artist check
    final candArtistRaw = candidate.artist?.trim() ?? '';
    final targArtistRaw = target.artist.trim();
    if (candArtistRaw.isNotEmpty && targArtistRaw.isNotEmpty) {
      final candCredits = _foldedCredits(candidate.title, candArtistRaw);
      final targCredits = _foldedCredits(target.title, targArtistRaw);
      final shared = candCredits.intersection(targCredits);
      if (shared.isEmpty) return null;

      final candFull = _tokens(candArtistRaw).join(' ');
      final targFull = _tokens(targArtistRaw).join(' ');
      if (candFull == targFull) {
        points += 25;
      } else {
        points += 10;
        if (candCredits.length != targCredits.length) {
          points -= 30;
        }
      }
    }

    // Duration check
    if (candidate.duration != null &&
        candidate.duration! > 0 &&
        target.durationMs != null &&
        target.durationMs! > 0) {
      final diffMs = (candidate.duration! - target.durationMs!).abs();
      if (diffMs > 30000) return null;
      if (diffMs <= 3000) {
        points += 40;
      } else {
        points += 15;
      }
    }

    // Album tie-break
    if (candidate.album != null &&
        target.album != null &&
        _tokens(candidate.album!).join(' ') ==
            _tokens(target.album!).join(' ')) {
      points += 35;
    }

    // Context tie-break
    if (candTitle.context.isNotEmpty &&
        targTitle.context.isNotEmpty &&
        candTitle.context.intersection(targTitle.context).isNotEmpty) {
      points += 20;
    }

    return points;
  }

  /// Filters out non-matches and returns candidates sorted best-first.
  static List<Song> ranked(List<Song> candidates, MatchTarget target) {
    final scored = <(Song song, int score, int idx)>[];
    for (var i = 0; i < candidates.length; i++) {
      final s = score(candidates[i], target);
      if (s != null) scored.add((candidates[i], s, i));
    }
    scored.sort((a, b) {
      final cmp = b.$2.compareTo(a.$2);
      return cmp != 0 ? cmp : a.$3.compareTo(b.$3);
    });
    return [for (final item in scored) item.$1];
  }
}
