/// Estimates how far the other device's clock is ahead of this one, from
/// ping round trips.
///
/// Wi-Fi power saving holds single packets back for 100 ms and more, in one
/// direction only, which shifts that sample's offset by half of it. So the
/// shortest round trip of the last minute wins, never just the newest one.
class ConnectClock {
  static const _windowMs = 60000;
  final List<({int at, int rtt, int offset})> _samples = [];

  bool get isReady => _samples.isNotEmpty;

  int get offsetMs => _samples.isEmpty
      ? 0
      : _samples.reduce((a, b) => b.rtt <= a.rtt ? b : a).offset;

  /// [t0] ping sent, [t1] the other device's clock when it answered, [t2]
  /// answer received (epoch ms).
  void add(int t0, int t1, int t2) {
    final rtt = t2 - t0;
    if (rtt < 0 || rtt > 5000) return;
    _samples
      ..removeWhere((s) => (t2 - s.at).abs() > _windowMs)
      ..add((at: t2, rtt: rtt, offset: t1 - (t0 + t2) ~/ 2));
  }

  void reset() => _samples.clear();
}

/// Decides how to keep local playback on the other device's timeline: jump,
/// play slightly faster or slower, or leave it alone.
///
/// Drift is local minus remote position: negative means this device is late.
class ConnectDriftCorrector {
  static const _maxSeeksInRow = 3;

  final List<int> _window = [];
  bool _justSought = false;
  int _seeksInRow = 0;
  double _rate = 1;

  /// How far ahead to aim a jump. A seek takes 100-300 ms before sound comes
  /// out, so aiming at "now" always landed late, and in 0ms mode that
  /// lateness set off the next seek, without end. Learned from each jump.
  int seekLeadMs = 0;

  void onSeek() {
    _window.clear();
    _justSought = true;
    _rate = 1;
  }

  /// Forgets the measurements (paused, buffering), keeps the learned lead.
  void pause() {
    _window.clear();
    _justSought = false;
    _seeksInRow = 0;
    _rate = 1;
  }

  ({bool seek, double rate}) add(int driftMs, {required bool tight}) {
    _window.add(driftMs);
    if (_window.length > (tight ? 5 : 1)) _window.removeAt(0);
    // One late reading must not change the speed: go by the median.
    if (tight && _window.length < 3) return (seek: false, rate: _rate);
    final sorted = [..._window]..sort();
    final drift = sorted[sorted.length ~/ 2];
    final off = drift.abs();

    if (_justSought) {
      _justSought = false;
      if (off < 2000) seekLeadMs = (seekLeadMs - drift).clamp(0, 1500);
    }

    if (off <= (tight ? 150 : 600)) {
      _seeksInRow = 0;
    } else if (_seeksInRow < _maxSeeksInRow) {
      _seeksInRow++;
      return (seek: true, rate: 1);
    }

    // Start correcting late and stop early, or the speed flips all the time.
    final nudging = _rate != 1;
    final deadZone = nudging ? (tight ? 4 : 15) : (tight ? 12 : 40);
    final crossedOver = nudging && (_rate > 1) == (drift > 0);
    if (off <= deadZone || crossedOver) {
      _rate = 1;
    } else {
      // Steps of 0.5%, so the speed is not rewritten on every reading.
      final steps = (off / (tight ? 3000 : 4000) * 200).round().clamp(1, 8);
      _rate = 1 + (drift > 0 ? -steps : steps) / 200;
    }
    return (seek: false, rate: _rate);
  }
}
