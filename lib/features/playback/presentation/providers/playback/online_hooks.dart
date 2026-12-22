part of 'playback_notifier.dart';

/// Online streaming hooks (docs/online/05-loading-and-errors.md).
extension _OnlineHooks on Playback {
  /// Resolve what mpv should open for [song]: its own path for local files.
  Future<PlayableSource> _sourceFor(Song song) async {
    // Another device's song: its cached copy here, else its Wi-Fi share.
    final shared = ConnectTrackDescriptor.lanSourceForPath(song.path);
    if (shared != null) {
      return PlayableSource(shared, streamed: shared.startsWith('http'));
    }
    if (!song.isRemote) return PlayableSource(song.path);
    return song.isSourced
        ? SourceResolver.instance.forSource(
            song,
            allowNetwork: _internetAllowed,
          )
        : SourceResolver.instance.forYouTube(
            song,
            allowNetwork: _internetAllowed,
          );
  }

  /// Points stream recovery at [song]: only once it is the one playing, so a
  /// next song loaded early can't switch it off for the current one.
  void _applySourceState(Song song, PlayableSource source) {
    _onlineStreamed = song.isRemote && source.streamed;
    if (song.isRemote && _onlineRecoveryPath != song.path) {
      _onlineRecoveryPath = song.path;
      _onlineRecoveries = 0;
    }
  }

  /// The stream in use for [song] failed: the next resolve picks another.
  void _dropStream(Song song) {
    final activeCfg = SourceResolver.instance.activeConfigIdFor(song.path);
    if (song.isSourced || (activeCfg != null && activeCfg != 'youtube')) {
      SourceResolver.instance.markFailed(song.path, activeCfg);
    } else if (song.videoId != null) {
      StreamResolver.instance.invalidate(song.videoId!);
    }
  }

  /// An online song could not start: say so once and move on. A run of
  /// failures (offline, YouTube refusing the device) stops instead of
  /// spinning through the whole queue.
  Future<void> _onOnlineFailure(Song song, Object error) async {
    LoggerHelper.write('Online playback failed for ${song.path}', error);
    _onlineFailStreak++;
    final reason = switch (error) {
      UnplayableException(:final reason) => reason,
      StreamUnavailableException(:final message) => message,
      TimeoutException() => 'took too long to load',
      SocketException() => 'no connection',
      _ => 'could not load',
    };
    if (_onlineFailStreak >= 4) {
      _onlineFailStreak = 0;
      _showErrorSnackBar(
        'Online playback stopped: $reason',
        (l10n) => l10n.onlinePlaybackStopped(reason),
      );
      await _pauseAtPlaybackEnd();
      return;
    }
    _showErrorSnackBar(
      'Skipped ${song.title}: $reason',
      (l10n) => l10n.onlineSongSkipped(song.title, reason),
    );
    await skipNext(isManual: false);
  }

  /// A streamed song that "ended" well before its length was cut off (an
  /// expired URL or a refused identity mid-file). Re-resolve and continue
  /// from the same position, at most twice per song.
  bool _tryRecoverOnline(Song? song) {
    if (song == null || !song.isRemote || !_onlineStreamed) return false;
    final pos = _pendingSeek ?? playbackState.position;
    final dur = song.duration != null
        ? Duration(milliseconds: song.duration!)
        : player.state.playback.duration;
    if (dur <= Duration.zero || dur - pos < const Duration(seconds: 5)) {
      return false;
    }
    if (_onlineRecoveries >= 2) return false;
    _onlineRecoveries++;
    LoggerHelper.write(
      'Online stream ended early at $pos (mpv: ${player.state.playback.position}, state: ${playbackState.position}, pending: $_pendingSeek) of $dur, recovering ${song.path}',
    );
    _dropStream(song);
    unawaited(play(song, initialPosition: pos));
    return true;
  }

  /// Next, next, next: what the app queued is not what the user wants now.
  /// Waits for the skipping to pause, then swaps those songs for others.
  void _replanIfRestless() {
    _replanTimer?.cancel();
    final skips = ListeningSession.mood.run.length;
    if (skips < _skipsAtReplan) _skipsAtReplan = 0;
    if (skips - _skipsAtReplan < 3) return;
    _replanTimer = Timer(const Duration(milliseconds: 1500), () {
      final current = playbackState.currentSong;
      if (_soloQueue || current == null || _autoAdded.isEmpty) return;
      _skipsAtReplan = skips;
      if (current.isOnline) {
        _extendOnlineQueue(current, replaceAutoAdded: true);
      } else {
        _dropAutoAdded();
        unawaited(_ensureDynamicQueue());
      }
    });
  }

  /// Removes upcoming songs the app queued; the user's own choices stay.
  void _dropAutoAdded() {
    // A next song already loaded for a crossfade has to stay.
    final first =
        _currentIndex + 1 + _manualQueueCount + (_nextIsArmed ? 1 : 0);
    for (var i = _playlist.length - 1; i >= first; i--) {
      final song = _playlist[i];
      if (!_autoAdded.remove(song)) continue;
      _playlist.removeAt(i);
      _originalPlaylist.removeWhere((s) => identical(s, song));
    }
    _publishQueue();
  }

  /// Queue running low on an online song: append YouTube's radio for it.
  void _extendOnlineQueue(Song current, {bool replaceAutoAdded = false}) {
    if (_extendingOnline || !_onlineNetworkAllowed) return;
    _extendingOnline = true;
    final exclude = {for (final s in _playlist) s.path};
    RecommendationEngine.queueContinuation(current, exclude, limit: 20)
        .then((fetched) {
          // Anchored to the queue that asked: a queue replaced meanwhile
          // never gets the old song's radio.
          final more = continuationToAppend(
            requestedFor: current.path,
            queueThen: exclude,
            currentNow: playbackState.currentSong?.path,
            queueNow: [for (final s in _playlist) s.path],
            fetched: fetched,
          );
          if (more.isEmpty) return;
          if (replaceAutoAdded) _dropAutoAdded();
          _autoAdded.addAll(more);
          // Appended at the end, never mixed into a shuffled user queue.
          _playlist.addAll(more);
          _originalPlaylist.addAll(more);
          _publishQueue();
          unawaited(_saveQueueState());
          _prefetchOnline();
        })
        .catchError((Object e) {
          LoggerHelper.write('Could not extend the online queue', e);
        })
        .whenComplete(() => _extendingOnline = false);
  }

  bool get _onlineNetworkAllowed =>
      onlineAvailable &&
      OnlineSettingsNotifier.current.enabled &&
      _internetAllowed;

  /// Without a crossfade: downloads the next online [song] while the current
  /// one ends, so it opens from the phone. Returns whether it is there; null
  /// when the settings don't allow it.
  Future<bool?> _preloadNext(Song song) async {
    final s = OnlineSettingsNotifier.current;
    if (!_onlineNetworkAllowed || !s.preload) return null;
    if (!s.preloadOnMobile && await isNetworkMetered()) return null;
    if (s.preferLocal && await OnlinePlayback.localTwin(song) != null) {
      return true;
    }
    final resolver = SourceResolver.instance;
    final id = song.videoId;
    final forced = resolver.forcedConfigFor(song.path);
    if (forced == null) {
      await resolver.preload(song);
      if (await resolver.isDownloaded(song)) return true;
      final pick = resolver.chosenStreamFor(song.path);
      if (pick != null || id == null) {
        // Only whole files can be kept; other streams play from the network.
        return pick != null && pick.transport != StreamTransport.progressive
            ? null
            : false;
      }
    } else if (forced != SourceConfig.youtubeId || id == null) {
      return null; // the user's own "Play from" pick is streamed
    }
    return await OnlineCache.instance.download(id, song: song) != null;
  }

  void _prefetchOnline() {
    if (_currentIndex < 0 || !_onlineNetworkAllowed) return;
    final upcoming = _playlist.skip(_currentIndex + 1).take(3).toList();
    unawaited(() async {
      // Next song's source picked now, so its skip starts at once.
      final next = upcoming.firstOrNull;
      if (next != null) await SourceResolver.instance.warm(next);
      // A song that will play from a source needs no YouTube copy; skipping
      // it leaves the bandwidth to the current (often FLAC) stream.
      await OnlineCache.instance.prefetch(
        upcoming.where(
          (s) => SourceResolver.instance.chosenStreamFor(s.path) == null,
        ),
      );
    }());
  }
}
