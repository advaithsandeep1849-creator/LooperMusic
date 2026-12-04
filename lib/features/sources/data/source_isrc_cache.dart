/// In-memory ISRC lookup by `song.path` for remote sources (`src:<id>:<track>`).
///
/// Avoids adding an Isar field on `Song` while letting `LyricsFetcher` and
/// `TrackMatcher` use the server-provided ISRC directly (`docs/lossless/14` §4).
class SourceIsrcCache {
  static const int _maxEntries = 2000;
  static final Map<String, String> _byPath = {};

  static void put(String path, String? isrc) {
    final clean = isrc?.trim();
    if (clean == null || clean.isEmpty) return;
    _byPath.remove(path);
    _byPath[path] = clean;
    if (_byPath.length > _maxEntries) {
      _byPath.remove(_byPath.keys.first);
    }
  }

  static String? of(String path) => _byPath[path];
}
