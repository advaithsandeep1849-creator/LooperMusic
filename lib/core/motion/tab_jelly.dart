import 'package:flutter/physics.dart';

/// How far (in seconds) one navbar-tap jelly runs; the tab controller's 0..1
/// covers this span.
const Duration kTabJellyDuration = Duration(milliseconds: 700);

// Arrives in ~0.2 s, overshoots about 5 % of the width, then settles.
final _travel = SpringSimulation(
  SpringDescription.withDampingRatio(mass: 1, stiffness: 225, ratio: 0.68),
  0,
  1,
  0,
);

// Looser than the travel, so the page is still wobbling when it lands.
// The start velocity sets the size: about 9 % stretch at the peak.
final _wobble = SpringSimulation(
  SpringDescription.withDampingRatio(mass: 1, stiffness: 260, ratio: 0.35),
  0,
  0,
  2.3,
);

/// The jelly at [t] (0..1): `travel` goes 0 -> 1 with an overshoot, `stretch`
/// is the extra width (negative = squashed). Exactly at rest at both ends.
({double travel, double stretch}) tabJelly(double t) {
  if (t <= 0) return (travel: 0, stretch: 0);
  if (t >= 1) return (travel: 1, stretch: 0);
  final s = t * kTabJellyDuration.inMilliseconds / 1000;
  return (travel: _travel.x(s), stretch: _wobble.x(s));
}
