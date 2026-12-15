import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/motion.dart';
import 'package:looper_player/features/settings/domain/progress_bar_style.dart';

/// Interactive seek track rendering the 6 custom [ProgressBarDesign] styles
/// (`waveform`, `rhythmWave`, `scallop`, `morse`, `stretchPill`, `bowedString`).
///
/// Used by [ExpressiveSlider] (Classic, Lyrics, Settings preview) as well as
/// Studio, Vista, Immersive, Linear, Card, Capsule, Disc, Fullbleed,
/// Asymmetric, and M3 Expressive Now Playing layouts whenever
/// `ProgressBarStyle.hasCustomDesign` is true.
class StyledSeekTrack extends StatefulWidget {
  final ProgressBarDesign design;
  final double fraction;
  final double? bufferFraction;
  final bool isPlaying;
  final Color activeColor;
  final double inactiveOpacity;
  final double height;
  final double scale;
  final ValueChanged<double> onTapSeek;
  final ValueChanged<double> onScrubStart;
  final ValueChanged<double> onScrubUpdate;
  final VoidCallback onScrubEnd;

  const StyledSeekTrack({
    super.key,
    required this.design,
    required this.fraction,
    this.bufferFraction,
    required this.isPlaying,
    required this.activeColor,
    this.inactiveOpacity = ProgressBarStyle.defaultInactiveOpacity,
    this.height = 36,
    this.scale = 1.0,
    required this.onTapSeek,
    required this.onScrubStart,
    required this.onScrubUpdate,
    required this.onScrubEnd,
  });

  @override
  State<StyledSeekTrack> createState() => _StyledSeekTrackState();
}

class _StyledSeekTrackState extends State<StyledSeekTrack>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  double _phase = 0.0;
  Duration _lastElapsed = Duration.zero;
  bool _isDragging = false;

  // Bowed string vertical offset & spring velocity (in logical px).
  double _bowBend = 0.0;
  double _bowVelocity = 0.0;

  bool get _needsContinuousTicker =>
      (widget.design == ProgressBarDesign.rhythmWave ||
          widget.design == ProgressBarDesign.scallop) &&
      widget.isPlaying;

  bool get _needsBowSpring =>
      widget.design == ProgressBarDesign.bowedString &&
      (!_isDragging && (_bowBend.abs() > 0.05 || _bowVelocity.abs() > 0.05));

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant StyledSeekTrack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.design != widget.design ||
        oldWidget.isPlaying != widget.isPlaying) {
      if (widget.design != ProgressBarDesign.bowedString) {
        _bowBend = 0.0;
        _bowVelocity = 0.0;
      }
      _syncTicker();
    }
  }

  void _syncTicker() {
    final shouldRun = _needsContinuousTicker || _needsBowSpring;
    if (shouldRun && !_ticker.isActive) {
      _lastElapsed = Duration.zero;
      _ticker.start();
    } else if (!shouldRun && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    final dt = _lastElapsed == Duration.zero
        ? 1 / 60.0
        : (elapsed - _lastElapsed).inMicroseconds / 1e6;
    _lastElapsed = elapsed;
    final clampedDt = dt.clamp(0.0, 0.05);

    bool changed = false;
    if (_needsContinuousTicker) {
      _phase += clampedDt * 4.2;
      changed = true;
    }

    if (_needsBowSpring) {
      // Damped harmonic spring back to center.
      final stepScale = clampedDt * 60.0;
      final force = -0.24 * _bowBend;
      _bowVelocity =
          (_bowVelocity + force * stepScale) * math.pow(0.78, stepScale);
      _bowBend += _bowVelocity * stepScale;
      if (_bowBend.abs() < 0.05 && _bowVelocity.abs() < 0.05) {
        _bowBend = 0.0;
        _bowVelocity = 0.0;
      }
      changed = true;
    }

    if (changed && mounted) {
      setState(() {});
    }
    if (!_needsContinuousTicker && !_needsBowSpring && _ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  double _fractionAt(Offset localPos, double width) {
    if (width <= 0) return 0.0;
    return (localPos.dx / width).clamp(0.0, 1.0);
  }

  void _updateBowFromPointer(Offset localPos, double height) {
    if (widget.design != ProgressBarDesign.bowedString) return;
    final midY = height / 2;
    final maxBend = (height * 0.42).clamp(10.0, 18.0);
    _bowBend = (localPos.dy - midY).clamp(-maxBend, maxBend);
    _bowVelocity = 0.0;
  }

  void _handlePanStart(DragStartDetails d, BoxConstraints box) {
    setState(() {
      _isDragging = true;
      _updateBowFromPointer(d.localPosition, box.maxHeight);
    });
    widget.onScrubStart(_fractionAt(d.localPosition, box.maxWidth));
    _syncTicker();
  }

  void _handlePanUpdate(DragUpdateDetails d, BoxConstraints box) {
    setState(() {
      _updateBowFromPointer(d.localPosition, box.maxHeight);
    });
    widget.onScrubUpdate(_fractionAt(d.localPosition, box.maxWidth));
  }

  void _handlePanEnd() {
    setState(() => _isDragging = false);
    widget.onScrubEnd();
    _syncTicker();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = Motion.reducedOf(context);
    final f = widget.fraction.clamp(0.0, 1.0);
    final effectivePhase = reduced ? 0.0 : _phase;
    final effectivePlaying = widget.isPlaying && !reduced;

    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, box) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) =>
                widget.onTapSeek(_fractionAt(d.localPosition, box.maxWidth)),
            onPanStart: (d) => _handlePanStart(d, box),
            onPanUpdate: (d) => _handlePanUpdate(d, box),
            onPanEnd: (_) => _handlePanEnd(),
            onPanCancel: _handlePanEnd,
            child: RepaintBoundary(
              child: CustomPaint(
                size: Size(box.maxWidth, box.maxHeight),
                painter: _StyledSeekPainter(
                  design: widget.design,
                  fraction: f,
                  bufferFraction: widget.bufferFraction,
                  isPlaying: effectivePlaying,
                  isDragging: _isDragging,
                  phase: effectivePhase,
                  bowBend: _bowBend,
                  activeColor: widget.activeColor,
                  inactiveColor: Colors.white.withValues(
                    alpha: widget.inactiveOpacity.clamp(0.08, 0.4),
                  ),
                  bufferColor: Colors.white.withValues(
                    alpha: (widget.inactiveOpacity * 1.9).clamp(0.15, 0.45),
                  ),
                  scale: widget.scale,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _StyledSeekPainter extends CustomPainter {
  final ProgressBarDesign design;
  final double fraction;
  final double? bufferFraction;
  final bool isPlaying;
  final bool isDragging;
  final double phase;
  final double bowBend;
  final Color activeColor;
  final Color inactiveColor;
  final Color bufferColor;
  final double scale;

  const _StyledSeekPainter({
    required this.design,
    required this.fraction,
    required this.bufferFraction,
    required this.isPlaying,
    required this.isDragging,
    required this.phase,
    required this.bowBend,
    required this.activeColor,
    required this.inactiveColor,
    required this.bufferColor,
    required this.scale,
  });

  static const List<int> _morseWeights = [
    1,
    3,
    1,
    1,
    2,
    1,
    4,
    1,
    2,
    1,
    1,
    3,
    2,
    1,
    1,
    4,
    1,
    2,
    1,
    3,
    1,
    1,
    2,
    1,
  ];

  static double _waveformHeight(int i, int count) {
    final env = math.sin((i / count) * math.pi) * 0.45 + 0.55;
    final wave = (math.sin(i * 0.68) * math.cos(i * 0.27)).abs();
    return ((0.18 + wave * 0.82) * env).clamp(0.15, 1.0);
  }

  static double _songRhythmEnvelope(double tNorm) {
    final section =
        0.35 +
        0.35 * math.sin(tNorm * math.pi) +
        0.25 * math.sin(tNorm * math.pi * 3.1 - 0.6) +
        0.20 * math.cos(tNorm * math.pi * 7.2);
    final beat = 0.65 + 0.35 * math.sin(tNorm * math.pi * 18).abs();
    return (section * beat).clamp(0.22, 1.15);
  }

  @override
  void paint(Canvas canvas, Size size) {
    switch (design) {
      case ProgressBarDesign.waveform:
        _paintWaveform(canvas, size);
      case ProgressBarDesign.rhythmWave:
        _paintRhythmWave(canvas, size);
      case ProgressBarDesign.scallop:
        _paintScallop(canvas, size);
      case ProgressBarDesign.morse:
        _paintMorse(canvas, size);
      case ProgressBarDesign.stretchPill:
        _paintStretchPill(canvas, size);
      case ProgressBarDesign.bowedString:
        _paintBowedString(canvas, size);
      case ProgressBarDesign.classic:
        break;
    }
  }

  void _paintWaveform(Canvas canvas, Size size) {
    const int barCount = 54;
    final double gap = 2.5 * scale;
    final double barW = math.max(
      1.5,
      (size.width - gap * (barCount - 1)) / barCount,
    );
    final double maxH = (size.height * 0.82).clamp(16.0, 34.0 * scale);
    final double midY = size.height / 2;
    final int activeIdx = (fraction * barCount).floor().clamp(0, barCount - 1);
    final int? bufIdx = bufferFraction != null
        ? (bufferFraction! * barCount).floor()
        : null;

    final paint = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < barCount; i++) {
      final double normH = _waveformHeight(i, barCount);
      final bool isHead = i == activeIdx;
      final double h = math.max(
        4.0 * scale,
        normH * maxH * (isHead ? 1.12 : 1.0),
      );
      final double x = i * (barW + gap);
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(x + barW / 2, midY),
          width: barW,
          height: h,
        ),
        Radius.circular(barW / 2),
      );

      if (isHead) {
        paint.color = Colors.white;
      } else if (i < activeIdx) {
        paint.color = activeColor;
      } else if (bufIdx != null && i <= bufIdx) {
        paint.color = bufferColor;
      } else {
        paint.color = inactiveColor;
      }
      canvas.drawRRect(rect, paint);
    }
  }

  void _paintRhythmWave(Canvas canvas, Size size) {
    final double midY = size.height / 2;
    final double pad = 6.0 * scale;
    final double usable = math.max(1.0, size.width - pad * 2);
    final double headX = pad + usable * fraction;
    final double motionGain = isPlaying ? 1.0 : 0.25;

    // Inactive straight track
    canvas.drawLine(
      Offset(headX, midY),
      Offset(size.width - pad, midY),
      Paint()
        ..color = inactiveColor
        ..strokeWidth = 3.0 * scale
        ..strokeCap = StrokeCap.round,
    );

    // Smooth continuous wave across full played portion, reversed direction (+ phase)
    final path = Path();
    const double step = 2.0;
    for (double x = pad; x <= headX; x += step) {
      final double tNorm = ((x - pad) / usable).clamp(0.0, 1.0);
      final double startFade = math.sin(
        ((x - pad) / (16.0 * scale)).clamp(0.0, 1.0) * (math.pi / 2),
      );
      final double endFade = math.sin(
        ((headX - x) / (14.0 * scale)).clamp(0.0, 1.0) * (math.pi / 2),
      );
      final double env =
          _songRhythmEnvelope(tNorm) * startFade * endFade * motionGain;
      final double y =
          midY + math.sin(tNorm * 38.0 + phase) * (8.0 * scale * env);
      if (x == pad) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    path.lineTo(headX, midY);

    canvas.drawPath(
      path,
      Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.5 * scale
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

    // Playhead dot
    canvas.drawCircle(
      Offset(headX, midY),
      (isDragging ? 6.5 : 5.0) * scale,
      Paint()..color = Colors.white,
    );
  }

  void _paintScallop(Canvas canvas, Size size) {
    final double midY = size.height / 2;
    final double pad = 6.0 * scale;
    final double usable = math.max(1.0, size.width - pad * 2);
    final double headX = pad + usable * fraction;
    final double amp = isPlaying ? 5.0 * scale : 1.5 * scale;

    canvas.drawLine(
      Offset(headX, midY),
      Offset(size.width - pad, midY),
      Paint()
        ..color = inactiveColor
        ..strokeWidth = 3.8 * scale
        ..strokeCap = StrokeCap.round,
    );

    for (final sign in const [1.0, -1.0]) {
      final path = Path();
      for (double x = pad; x <= headX; x += 2.0) {
        // Reversed wave direction (+ phase)
        final double y =
            midY + sign * math.sin((x - pad) * (0.16 / scale) + phase) * amp;
        if (x == pad) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = sign > 0 ? activeColor : activeColor.withValues(alpha: 0.42)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.8 * scale
          ..strokeCap = StrokeCap.round,
      );
    }

    // Rotating M3 diamond thumb
    final double sz = (isDragging ? 11.0 : 9.0) * scale;
    canvas.save();
    canvas.translate(headX, midY);
    canvas.rotate(math.pi / 4 + (isDragging ? 0.35 : 0.0));
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset.zero, width: sz, height: sz),
        Radius.circular(2.5 * scale),
      ),
      Paint()..color = Colors.white,
    );
    canvas.restore();
  }

  void _paintMorse(Canvas canvas, Size size) {
    final double midY = size.height / 2;
    final double gap = 4.0 * scale;
    final int totalWeight = _morseWeights.fold(0, (a, b) => a + b);
    final double usable = math.max(
      1.0,
      size.width - gap * (_morseWeights.length - 1),
    );
    final double unitW = usable / totalWeight;
    final int activeIdx = (fraction * _morseWeights.length).floor().clamp(
      0,
      _morseWeights.length - 1,
    );

    final paint = Paint()..style = PaintingStyle.fill;
    double x = 0;
    for (int i = 0; i < _morseWeights.length; i++) {
      final double w = _morseWeights[i] * unitW;
      final bool isHead = i == activeIdx;
      final double h = (isHead ? 11.0 : 5.0) * scale;
      paint.color = isHead
          ? Colors.white
          : (i < activeIdx ? activeColor : inactiveColor);

      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(x + w / 2, midY),
            width: math.max(2.0, w),
            height: h,
          ),
          Radius.circular(h / 2),
        ),
        paint,
      );
      x += w + gap;
    }
  }

  void _paintStretchPill(Canvas canvas, Size size) {
    final double midY = size.height / 2;
    final double pillW = (isDragging ? 26.0 : 18.0) * scale;
    final double pillH = (isDragging ? 11.0 : 9.0) * scale;
    final double sideGap = 5.0 * scale;
    final double halfSpan = pillW / 2 + sideGap;
    final double centerX = (fraction * size.width).clamp(
      halfSpan,
      math.max(halfSpan, size.width - halfSpan),
    );

    final double leftEnd = centerX - halfSpan;
    if (leftEnd > 2.0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(0, midY - 3.0 * scale, leftEnd, midY + 3.0 * scale),
          Radius.circular(3.0 * scale),
        ),
        Paint()..color = activeColor,
      );
    }

    final double rightStart = centerX + halfSpan;
    if (rightStart < size.width - 2.0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(
            rightStart,
            midY - 2.0 * scale,
            size.width,
            midY + 2.0 * scale,
          ),
          Radius.circular(2.0 * scale),
        ),
        Paint()..color = inactiveColor,
      );
    }

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(centerX, midY),
          width: pillW,
          height: pillH,
        ),
        Radius.circular(pillH / 2),
      ),
      Paint()..color = Colors.white,
    );
  }

  void _paintBowedString(Canvas canvas, Size size) {
    final double midY = size.height / 2;
    final double pad = 6.0 * scale;
    final double usable = math.max(1.0, size.width - pad * 2);
    final double headX = pad + usable * fraction;
    final double thumbY = midY + bowBend;

    final inactivePath = Path()
      ..moveTo(headX, thumbY)
      ..quadraticBezierTo(
        (headX + size.width - pad) / 2,
        midY + bowBend * 0.35,
        size.width - pad,
        midY,
      );
    canvas.drawPath(
      inactivePath,
      Paint()
        ..color = inactiveColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.8 * scale
        ..strokeCap = StrokeCap.round,
    );

    final activePath = Path()
      ..moveTo(pad, midY)
      ..quadraticBezierTo(
        (pad + headX) / 2,
        midY + bowBend * 0.35,
        headX,
        thumbY,
      );
    canvas.drawPath(
      activePath,
      Paint()
        ..color = activeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.2 * scale
        ..strokeCap = StrokeCap.round,
    );

    canvas.drawCircle(
      Offset(headX, thumbY),
      (isDragging ? 7.5 : 6.0) * scale,
      Paint()..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant _StyledSeekPainter old) =>
      old.design != design ||
      old.fraction != fraction ||
      old.bufferFraction != bufferFraction ||
      old.isPlaying != isPlaying ||
      old.isDragging != isDragging ||
      old.phase != phase ||
      old.bowBend != bowBend ||
      old.activeColor != activeColor ||
      old.inactiveColor != inactiveColor ||
      old.bufferColor != bufferColor ||
      old.scale != scale;
}
