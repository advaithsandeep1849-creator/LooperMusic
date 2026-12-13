/// What to do about the next song at this moment.
enum NextSongAction { none, load, retry }

/// When the next song is loaded, so an online one is ready 30 s before the
/// current one ends.
class NextSongPolicy {
  NextSongPolicy._();

  /// Load the next online song once the current one is fully downloaded...
  static const loadAt = Duration(seconds: 90);

  /// ...or now, even while it still needs the network.
  static const loadAnywayAt = Duration(seconds: 60);

  /// Still not ready: try another stream, once.
  static const retryAt = Duration(seconds: 45);

  /// Too late for another try to help.
  static const _noRetryUnder = Duration(seconds: 20);

  /// What a load that began late gets before it is given up on.
  static const _patience = Duration(seconds: 15);

  /// [attempts] counts the loads begun for this song, also failed ones;
  /// [sinceLoad] is the age of the last one. Local songs load once,
  /// [localWindow] before the end.
  static NextSongAction actionFor({
    required Duration remaining,
    required bool nextIsRemote,
    required bool currentFullyCached,
    required bool loading,
    required bool loaded,
    required bool ready,
    required int attempts,
    required Duration localWindow,
    Duration? sinceLoad,
  }) {
    if (attempts == 0 && !loading && !loaded) {
      final window = !nextIsRemote
          ? localWindow
          : currentFullyCached
          ? loadAt
          : loadAnywayAt;
      return remaining <= window ? NextSongAction.load : NextSongAction.none;
    }
    final retry =
        nextIsRemote &&
        attempts == 1 &&
        !(loaded && ready) &&
        remaining <= retryAt &&
        remaining >= _noRetryUnder &&
        (sinceLoad == null || sinceLoad >= _patience);
    return retry ? NextSongAction.retry : NextSongAction.none;
  }

  /// Open, with the fade and 10 s more (or the whole file) downloaded.
  static bool isReady({
    required Duration duration,
    required bool buffering,
    required bool fullyCached,
    required Duration bufferedAhead,
    required Duration fadeLength,
  }) =>
      duration > Duration.zero &&
      !buffering &&
      (fullyCached || bufferedAhead >= fadeLength + const Duration(seconds: 10));

  /// Whether the loaded song is still the one that plays next.
  static bool stillValid({
    required String loadedPath,
    required String? nextPath,
    required bool skipCrossfade,
  }) => !skipCrossfade && loadedPath == nextPath;
}
